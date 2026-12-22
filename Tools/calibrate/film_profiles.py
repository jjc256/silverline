"""Reproduce the manufacturer-based spectral tables in Stocks.json.

Requires NumPy and PyMuPDF. Pass a folder containing portra.pdf and ektar.pdf
from Kodak's E-4050 / E-4046 publications. Motion-picture and monochrome
curves below are coarse readings of the cited technical graphs, not lab data.
"""
import json
import sys
from pathlib import Path

import numpy as np
import pymupdf

WAVELENGTHS = np.linspace(380, 720, 16)


def vector_points(drawing):
    points = []
    for kind, *p in drawing["items"]:
        if kind == "l":
            points.extend((tuple(p[0]), tuple(p[1])))
        elif kind == "c":
            a, b, c, d = (np.array(tuple(point)) for point in p)
            for t in np.linspace(0, 1, 33):
                points.append(tuple((1-t)**3*a + 3*(1-t)**2*t*b + 3*(1-t)*t*t*c + t**3*d))
    return np.array(sorted(set(points)))


def kodak_still(path, axes, base_axes):
    page = pymupdf.open(path)[3]
    left, right, top, bottom, maximum = axes
    curves = [d for d in page.get_drawings()
              if len(d['items']) > 10 and d['width'] is not None and d['width'] > .8
              and left < d['rect'].x0 < d['rect'].x1 < right
              and top < d['rect'].y0 < d['rect'].y1 < bottom and d['rect'].height > 40]
    assert len(curves) == 3, len(curves)
    samples = []
    for curve in sorted(curves, key=lambda d: d['rect'].x1, reverse=True):
        points = vector_points(curve)
        wavelength = 250 + (points[:, 0] - left) * 500 / (right-left)
        log_sensitivity = (bottom-points[:, 1]) * maximum / (bottom-top)
        logs = np.interp(WAVELENGTHS, wavelength, log_sensitivity, left=-6, right=-6)
        samples.append(10 ** (logs - max(log_sensitivity)))
    bl, br, bt, bb = base_axes
    base_curves = [d for d in page.get_drawings() if d['width'] is not None and d['width'] > .8
                   and len(d['items']) > 10 and d['rect'].x0 >= bl - 1 and d['rect'].x1 <= br + 1
                   and bt < d['rect'].y0 < d['rect'].y1 < bb and d['rect'].width > 150]
    assert len(base_curves) == 2
    points = vector_points(max(base_curves, key=lambda d: d['rect'].y0))
    wavelengths = 400 + (points[:, 0]-bl)*300/(br-bl)
    base = np.interp(WAVELENGTHS, wavelengths, (bb-points[:, 1])*2.5/(bb-bt))
    return {'sensitivity': np.round(np.array(samples).T, 6).tolist(), 'baseDensity': np.round(base, 3).tolist()}


def sampled_log(anchors):
    x, y = np.array(anchors).T
    s = np.interp(WAVELENGTHS, x, y, left=-6, right=-6)
    return 10 ** (s-max(y))


def sampled_linear(anchors):
    x, y = np.array(anchors).T
    return np.interp(WAVELENGTHS, x, y, left=0, right=0)


# H-1-5219 (2022), page 4. Read approximately to 0.1 log sensitivity.
# Dye curves are peak-normalized by Kodak; ECN-2 data are a proxy for 800T's base emulsion.
vision500 = {
    'sensitivity': [
        [(510,.6),(525,.8),(550,.6),(565,1),(580,1.7),(600,2.2),(620,2.4),(635,2.35),(650,2.45),(665,2.3),(680,1.7)],
        [(450,1),(470,1.25),(485,1.9),(500,2.3),(525,2.55),(550,2.8),(565,2.65),(580,2.4),(595,.8),(600,.7)],
        [(370,2.5),(380,2.8),(400,3.2),(420,3.17),(440,3.1),(460,3.07),(475,3.05),(490,2.8),(500,2.3),(520,1.4),(530,.7),(545,.6)],
    ],
    'dyes': [
        [(400,0),(450,0),(500,.03),(550,.17),(600,.38),(650,.86),(680,1),(700,.92),(750,.44),(800,.05)],
        [(400,.15),(450,0),(480,.3),(500,.55),(520,.87),(540,1),(560,.86),(580,.48),(600,.2),(650,.04),(700,0)],
        [(380,.45),(400,.7),(425,.98),(450,1),(475,.76),(500,.38),(525,.12),(550,.05),(600,0)],
    ]
}
# H-1-5207 (2026), page 4. Daylight-balanced ECN-2 emulsion.
vision250 = {
    'sensitivity': [
        [(530,0),(550,.06),(575,.55),(590,1.6),(600,1.98),(620,2.18),(640,2.2),(650,2.38),(660,2.34),(670,2.15),(690,1.3),(700,.15)],
        [(400,.62),(425,.45),(440,.34),(460,.5),(470,.65),(480,1),(500,1.85),(520,2.08),(550,2.42),(565,2.2),(575,2.1),(590,1.4),(600,.3)],
        [(360,1.55),(375,1.85),(390,2.2),(400,2.38),(420,2.31),(440,2.38),(450,2.33),(465,2.46),(475,2.34),(485,1.6),(500,1),(520,.05)],
    ],
    'dyes': [
        [(400,0),(450,0),(500,.03),(550,.16),(600,.4),(650,.86),(685,1),(700,.94),(750,.5),(800,.14)],
        [(400,.03),(450,.04),(480,.2),(500,.45),(520,.78),(540,1),(560,.86),(580,.44),(600,.19),(650,.07),(700,.04),(800,0)],
        [(380,.38),(400,.62),(425,.96),(445,1),(470,.78),(490,.43),(520,.13),(550,.04),(600,0)],
    ]
}
# Ilford HP5 Plus (Nov 2018), p. 1, and Delta 3200 (June 2025), p. 1.
# Both graphs use a tungsten wedge spectrogram and a linear relative response scale.
hp5 = [(350,0),(380,.35),(400,.7),(450,.79),(480,.8),(500,.76),(530,.89),(580,1),(605,.9),(630,.95),(655,0)]
delta = [(355,0),(380,.55),(400,.78),(450,.89),(475,.9),(500,.81),(520,.82),(550,.96),(575,.98),(610,.94),(650,.96),(665,.83),(680,.38),(695,0)]


def cinema(data):
    return {'sensitivity': np.round(np.array([sampled_log(a) for a in data['sensitivity']]).T, 6).tolist(),
            'dyeAbsorption': np.round(np.array([sampled_linear(a) for a in data['dyes']]).T, 4).tolist()}


def monochrome(anchors):
    curve = sampled_linear(anchors)
    return {'sensitivity': np.round(np.repeat(curve[:, None], 3, axis=1), 4).tolist()}


if __name__ == '__main__':
    folder = Path(sys.argv[1])
    profiles = {
        'velvet': kodak_still(folder/'portra.pdf', (76.214,276.727,343.059,494.555,4), (357.12,541.76,103.71,288.06)),
        'summit': kodak_still(folder/'ektar.pdf', (74.188,274.651,356.559,508.036,3), (357.45,541.78,106.02,290.39)),
        'nightshift': cinema(vision500), 'phase': cinema(vision250),
        'argent': monochrome(hp5), 'reportage': monochrome(delta),
    }
    print(json.dumps(profiles, indent=2))
