#!/usr/bin/env python3
"""Measure rendered wedge response, RMS grain and optical return on a chart run."""
import json
from pathlib import Path
import statistics
import struct
import subprocess
import sys
import tempfile

def report(run):
    meta = json.loads((run / "report.json").read_text())
    if meta["input"] != "Synthetic scene" or (meta["width"], meta["height"]) != (900, 600):
        raise ValueError("Expected a standard synthetic scene")
    with tempfile.TemporaryDirectory() as directory:
        bitmap = Path(directory) / "scan.bmp"
        subprocess.run(["sips", "-s", "format", "bmp", str(run / "scan.tiff"), "--out", str(bitmap)],
                       check=True, capture_output=True)
        data = bitmap.read_bytes()
    offset = struct.unpack_from("<I", data, 10)[0]
    width, height = struct.unpack_from("<ii", data, 18)
    bits = struct.unpack_from("<H", data, 28)[0]
    if width != 900 or abs(height) != 600 or bits not in (24, 32):
        raise ValueError("Unsupported scan bitmap")
    row_bytes = ((width * bits + 31) // 32) * 4

    def rgb(x, y):
        row = y if height < 0 else height - 1 - y
        start = offset + row * row_bytes + x * (bits // 8)
        blue, green, red = data[start:start + 3]
        return red, green, blue

    wedge = []
    for step in range(21):
        center = int((step + .5) * width / 21)
        samples = [rgb(x, y) for x in range(center - 8, center + 9) for y in range(35, 95)]
        channels = list(zip(*samples))
        wedge.append({
            "sceneLinear": 2 ** (step / 2 - 8),
            "meanSRGB8": [statistics.fmean(values) for values in channels],
            "rmsSRGB8": [statistics.pstdev(values) for values in channels],
        })

    exposure = (run / "exposure.bin").read_bytes()

    def reflected(x, y):
        return struct.unpack_from("<e", exposure, (y * width + x) * 8 + 6)[0]

    return {
        "stock": meta["stock"]["id"], "quality": meta["settings"]["quality"],
        "spectralBands": meta["spectralBands"], "crystalEvaluations": meta["crystalEvaluations"],
        "stageSeconds": meta["stages"], "wedge": wedge,
        "reflectedLightAt15Pixels": {
            name: reflected(x + 15, 260) - reflected(x + 35, 260)
            for name, x in zip(("white", "red", "green", "blue"), (112, 337, 562, 787))
        },
    }


if __name__ == "__main__":
    if len(sys.argv) < 2:
        raise SystemExit("Usage: scan_metrics.py CHART_RUN_DIRECTORY [CHART_RUN_DIRECTORY ...]")
    print(json.dumps([report(Path(arg)) for arg in sys.argv[1:]], indent=2))
