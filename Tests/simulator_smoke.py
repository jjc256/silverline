#!/usr/bin/env python3
"""Run the built Debug app's deterministic Metal fixture on one booted simulator."""
import hashlib
import json
import plistlib
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import time
import uuid

BUNDLE = "app.silverline.filmcamera"


def sim(*arguments, env=None, check=True):
    import os

    return subprocess.run(
        ["xcrun", "simctl", *arguments], text=True, capture_output=True,
        check=check, env={**os.environ, **(env or {})},
    ).stdout.strip()


def read_json(path):
    return json.loads(path.read_text())


def wait(predicate, timeout=90):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.15)
    raise AssertionError("Timed out waiting for the development fixture")


def fixture(container, stock, literal=False, existing=None, change_stock=False, brighten=False):
    token = existing or str(uuid.uuid4()).upper()
    library = container / "Library/Application Support" / f"Fixture-{token}"
    sim("terminate", "booted", BUNDLE, check=False)
    flags = ["--develop-test-frame", stock]
    if not literal:
        flags.append("--equivalent")
    if change_stock:
        flags.append("--change-stock")
    if brighten:
        flags.append("--brighten")
    sim("launch", "booted", BUNDLE, *flags, env={"SIMCTL_CHILD_SILVERLINE_TEST_RUN": token})
    manifest = wait(lambda: next(library.glob("*/frame.json"), None))

    def complete():
        frame = read_json(manifest)
        stopped = frame["state"] == "Paused" and (existing is None or frame.get("error"))
        if frame["state"] == "Needs attention" or stopped:
            raise AssertionError(frame)
        return frame if frame["state"] == "Developed" and frame["stock"]["id"] == stock else None

    frame = wait(complete)
    run = manifest.parent / frame["finishedID"]
    report = read_json(run / "report.json")
    assert report["stock"]["id"] == stock, report
    assert report["width"] == 900 and report["height"] == 600, report
    assert report["spectralBands"] == 16 and report["nonFinitePixels"] == 0, report
    assert report["emulsionPopulationCount"] == (2 if report["stock"]["silver"] else 6), report
    crystals = report["stock"]["crystals"]
    cells = 900 * 600 * (1 if report["stock"]["silver"] else 3)
    workload = crystals if literal else min(crystals, cells * 64)
    assert report["crystalEvaluations"] == workload, report
    assert report["settings"]["quality"] == ("Literal" if literal else "Equivalent"), report
    for filename in ("linear.jpg", "negative.jpg", "scan.heic", "scan.jpg", "scan.tiff",
                     "recipe.json", "report.json", "exposure.bin"):
        assert (run / filename).stat().st_size > 0, filename
    assert (manifest.parent / "Original.json").read_bytes() == b"{}"
    assert (run / "exposure.bin").stat().st_size == 900 * 600 * 8
    return token, manifest, run


def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def halo(run, x, channel):
    values = (run / "exposure.bin").read_bytes()

    def exposure(offset):
        return struct.unpack_from("<e", values, (260 * 900 + x + offset) * 8 + channel * 2)[0]

    return max(0, exposure(15) - exposure(35))


def gray_patch(run, columns=range(488, 500), rows=range(40, 90)):
    """Average a wedge step in an uncompressed copy of the rendered scan."""
    with tempfile.TemporaryDirectory() as temporary:
        bmp = Path(temporary) / "scan.bmp"
        subprocess.run(["sips", "-s", "format", "bmp", str(run / "scan.tiff"), "--out", str(bmp)],
                       check=True, capture_output=True)
        data = bmp.read_bytes()
    offset = struct.unpack_from("<I", data, 10)[0]
    width, height = struct.unpack_from("<ii", data, 18)
    bits = struct.unpack_from("<H", data, 28)[0]
    assert width == 900 and abs(height) == 600 and bits in (24, 32)
    row_bytes = ((width * bits + 31) // 32) * 4
    values = []
    for y in rows:
        row = y if height < 0 else height - 1 - y
        for x in columns:
            start = offset + row * row_bytes + x * (bits // 8)
            values.append(data[start:start + 3])
    return tuple(sum(pixel[channel] for pixel in values) / len(values) for channel in (2, 1, 0))


def main():
    app = Path(sys.argv[1]).resolve()
    with (app / "Info.plist").open("rb") as plist:
        assert plistlib.load(plist).get("NSPhotoLibraryAddUsageDescription")
    sim("install", "booted", str(app))
    container = Path(sim("get_app_container", "booted", BUNDLE, "data"))
    token, manifest, normal = fixture(container, "nightshift")
    gray = gray_patch(normal)
    assert all(107 < value < 128 for value in gray), f"18% step exposed incorrectly: {gray}"
    assert max(gray) - min(gray) < 4, f"18% step has a color cast: {gray}"
    _, _, repeat = fixture(container, "nightshift")
    for name in ("recipe.json", "exposure.bin", "scan.tiff"):
        assert digest(normal / name) == digest(repeat / name), f"Nondeterministic {name}"
    _, _, reverse = fixture(container, "phase")
    assert halo(normal, 337, 0) > halo(normal, 787, 2) + 0.05, "Expected a wider red halo"
    assert halo(reverse, 787, 0) > halo(reverse, 337, 2) + 0.05, "Expected a wider blue halo"
    fixture(container, "argent", literal=True)

    # Recreate the durable state after interruption with an exposure checkpoint.
    original_hash = digest(normal / "scan.tiff")
    checkpoint_hash = digest(normal / "exposure.bin")
    frame = read_json(manifest)
    frame["state"] = "Developing"
    frame.pop("finishedID")
    manifest.write_text(json.dumps(frame))
    (normal / "scan.tiff").unlink()
    _, _, resumed = fixture(container, "nightshift", existing=token)
    assert resumed == normal
    assert digest(resumed / "exposure.bin") == checkpoint_hash
    assert digest(resumed / "scan.tiff") == original_hash
    _, changed_manifest, changed = fixture(container, "phase", existing=token, change_stock=True)
    assert changed_manifest == manifest and changed != normal
    assert read_json(changed_manifest)["finishedStock"]["id"] == "phase"
    assert read_json(normal / "report.json")["stock"]["id"] == "nightshift"
    assert digest(normal / "scan.tiff") == original_hash
    _, _, daybreak = fixture(container, "daybreak")
    _, _, velvet = fixture(container, "velvet")
    _, _, summit = fixture(container, "summit")
    _, _, reportage = fixture(container, "reportage")
    warm_gray = gray_patch(daybreak)
    assert warm_gray[0] > warm_gray[2] + 3, warm_gray
    for center, channel, minimum in ((112, 0, 85), (337, 1, 60), (562, 2, 75)):
        patch = gray_patch(daybreak, range(center - 8, center + 9), range(500, 520))
        assert patch[channel] == max(patch) and max(patch) - min(patch) > minimum, patch
    shadow = range(230, 244)
    assert sum(gray_patch(velvet, shadow)) > sum(gray_patch(summit, shadow)) + 20
    silver_gray = gray_patch(reportage)
    assert max(silver_gray) - min(silver_gray) < 1, silver_gray
    _, _, brightened = fixture(container, "nightshift", brighten=True)
    assert sum(gray_patch(brightened)) > sum(gray) + 40
    photos_result = manifest.parent.parent / "photos-result.txt"
    for action, expected in (("revoke", "Allow Silverline to add photos in iPhone Settings."),
                             ("grant", "saved")):
        photos_result.unlink(missing_ok=True)
        sim("terminate", "booted", BUNDLE, check=False)
        sim("privacy", "booted", action, "photos-add", BUNDLE)
        sim("launch", "booted", BUNDLE, "--develop-test-frame", "--save-test-frame-to-photos",
            env={"SIMCTL_CHILD_SILVERLINE_TEST_RUN": token})
        assert wait(lambda: photos_result.read_text() if photos_result.exists() else None) == expected
    sim("terminate", "booted", BUNDLE, check=False)
    sim("launch", "booted", BUNDLE, "--develop-test-frame", "--delete-test-frame",
        env={"SIMCTL_CHILD_SILVERLINE_TEST_RUN": token})
    wait(lambda: not manifest.parent.exists())
    assert repeat.exists(), "Deleting one frame must preserve other frames"
    print("Passed: PhotoKit save and denied permission, scan brightness, frame deletion, all seven stocks, color patch separation, scenario-specific contrast, neutral gray, exports, "
          "deterministic replay, reversed halation, literal silver, recovery and stock switching.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: simulator_smoke.py /path/to/Debug-iphonesimulator/Silverline.app")
    main()
