#!/usr/bin/env python3
"""Independent classic-TIFF reference for small, uncompressed 16-bit Bayer DNGs.

Reports sensor clipping and bilinear camera-RGB values before camera color
conversion. This intentionally supports the reference subset only and is used
to check sensor normalization independently of Core Image.
"""
import argparse
import json
import struct
from pathlib import Path

SIZES = {1: 1, 3: 2, 4: 4, 5: 8}
FORMATS = {1: "B", 3: "H", 4: "I", 5: "II"}


def decode(data):
    endian = {b"II": "<", b"MM": ">"}.get(bytes(data[:2]))
    if endian is None or len(data) < 8:
        raise ValueError("Invalid TIFF header")

    def unpack(code, offset):
        return struct.unpack_from(endian + code, data, offset)

    version, first = unpack("HI", 2)
    if version != 42:
        raise ValueError("Expected classic TIFF")

    def tags(offset):
        count, = unpack("H", offset)
        entries = {}
        for i in range(count):
            entry = offset + 2 + 12 * i
            key, kind, length = unpack("HHI", entry)
            size = SIZES.get(kind, 0)
            if size == 0 or length > len(data) // size:
                continue
            address = entry + 8 if size * length <= 4 else unpack("I", entry + 8)[0]
            if address + size * length > len(data):
                raise ValueError("Tag data outside file")
            values = unpack(FORMATS[kind] * length, address)
            if kind == 5:
                if any(value == 0 for value in values[1::2]):
                    raise ValueError("Invalid rational tag")
                values = tuple(num / den for num, den in zip(values[::2], values[1::2]))
            entries[key] = values
        return entries

    header = tags(first)
    directories = [header] + [tags(offset) for offset in header.get(330, ())]
    raw = next((entries for entries in directories if entries.get(262) == (32803,)), None)
    if (raw is None or raw.get(259) != (1,) or raw.get(258) != (16,)
            or raw.get(277, (1,)) != (1,) or raw.get(33421) != (2, 2)):
        raise ValueError("Expected uncompressed 16-bit, 2×2 Bayer CFA strips")
    width, = raw[256]
    height, = raw[257]
    if not (2 <= width <= 4096 and 2 <= height <= 4096):
        raise ValueError("Reference dimensions out of range")
    pattern = raw[33422]
    if sorted(pattern) != [0, 1, 1, 2]:
        raise ValueError("Unsupported CFA pattern")
    black = raw.get(50714, (0,))
    white, = raw.get(50717, (65535,))
    black_repeat = raw.get(50713, (1, 1))
    if len(black) not in (1, 4) or (len(black) == 4 and black_repeat != (2, 2)):
        raise ValueError("Unsupported black-level repeat pattern")
    if any(white <= level for level in black):
        raise ValueError("Invalid black and white levels")
    linearization = raw.get(50712, ())
    offsets, counts = raw[273], raw[279]
    if len(offsets) != len(counts):
        raise ValueError("Unequal strip offsets and byte counts")
    codes = []
    for offset, count in zip(offsets, counts):
        if count % (2 * width):
            raise ValueError("Strip does not end at a row boundary")
        codes.extend(unpack(f"{count // 2}H", offset))
    if len(codes) != width * height:
        raise ValueError("Strip lengths do not match image dimensions")

    def cell(x, y):
        return (y % 2) * 2 + x % 2

    linear = []
    clipped = 0
    for index, code in enumerate(codes):
        if linearization and code >= len(linearization):
            raise ValueError("Raw code outside linearization table")
        value = linearization[code] if linearization else code
        level = black[cell(index % width, index // width)] if len(black) == 4 else black[0]
        clipped += value >= white
        linear.append(max(0, (value - level) / (white - level)))

    def rgb(x, y):
        if not (0 <= x < width and 0 <= y < height):
            raise ValueError("Sample outside image")
        measured = pattern[cell(x, y)]
        result = []
        for channel in range(3):
            if channel == measured:
                result.append(linear[y * width + x])
                continue
            neighbors = [
                linear[i + j * width]
                for j in range(max(0, y - 1), min(height, y + 2))
                for i in range(max(0, x - 1), min(width, x + 2))
                if pattern[cell(i, j)] == channel
            ]
            result.append(sum(neighbors) / len(neighbors))
        return result

    return width, height, clipped, rgb


def self_test():
    for endian in ["<", ">"]:
        width, height = 6, 4
        black = [64, 96, 96, 128]
        pattern = [0, 1, 1, 2]
        white = 4096
        entries = {
            256: (4, [width]), 257: (4, [height]), 258: (3, [16]),
            259: (3, [1]), 262: (3, [32803]), 273: (4, [0]), 277: (3, [1]),
            278: (4, [height]), 279: (4, [width * height * 2]),
            33421: (3, [2, 2]), 33422: (1, pattern), 50706: (1, [1, 4, 0, 0]),
            50713: (3, [2, 2]), 50714: (3, black), 50717: (4, [white]),
        }
        tail = 8 + 2 + len(entries) * 12 + 4
        entries[273] = (4, [tail + 8])
        out = bytearray(b"II" if endian == "<" else b"MM")
        out.extend(struct.pack(endian + "HIH", 42, 8, len(entries)))
        for key, (kind, values) in sorted(entries.items()):
            out.extend(struct.pack(endian + "HHI", key, kind, len(values)))
            field = struct.pack(endian + FORMATS[kind] * len(values), *values)
            out.extend(struct.pack(endian + "I", tail) if len(field) > 4 else field.ljust(4, b"\0"))
        out.extend(struct.pack(endian + "I4H", 0, *black))
        expected = [.25, .5, .75]
        for y in range(height):
            for x in range(width):
                cell = y % 2 * 2 + x % 2
                code = round(black[cell] + expected[pattern[cell]] * (white - black[cell]))
                out.extend(struct.pack(endian + "H", white if x == y == 0 else code))
        decoded_width, decoded_height, clipped, rgb = decode(out)
        assert (decoded_width, decoded_height, clipped) == (width, height, 1)
        for x, y in [(1, 2), (2, 2), (3, 2), (4, 3)]:
            assert all(abs(a - b) < 0.001 for a, b in zip(rgb(x, y), expected))
        try:
            decode(out[:-1])
        except (ValueError, struct.error):
            pass
        else:
            raise AssertionError("Accepted a truncated strip")
    print("Passed: both byte orders, CFA phase, repeated black levels, clipping, bilinear RGB and truncated input.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dng", type=Path, nargs="?")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
    elif args.dng:
        try:
            width, height, clipped, rgb = decode(args.dng.read_bytes())
            print(json.dumps({"width": width, "height": height, "sensorClipped": clipped,
                              "centerCameraRGB": rgb(width // 2, height // 2)}, indent=2))
        except (ValueError, struct.error, KeyError) as error:
            parser.exit(1, f"{error}\n")
    else:
        parser.error("provide a DNG or --self-test")
