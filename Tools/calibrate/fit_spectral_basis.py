#!/usr/bin/env python3
"""Fit the 16-band Swift tables from a local copy of the official CIE data.

Requires NumPy and SciPy. The derived tables are CC BY-SA 4.0.
"""
import hashlib
from pathlib import Path
import sys

import numpy as np
from scipy.optimize import minimize

if len(sys.argv) != 2:
    raise SystemExit("Usage: fit_spectral_basis.py CIE_xyz_1931_2deg.csv")
source = Path(sys.argv[1])
checksum = hashlib.sha256(source.read_bytes()).hexdigest()
if checksum != "fa663e3535a7e0763a745993a1f0a192eb0275ac46ad2d1befd7626841e713c1":
    raise SystemExit("Expected the official CIE observer dataset (DOI 10.25039/CIE.DS.xvudnb9b).")
data = np.loadtxt(source, delimiter=",")
wavelengths = np.linspace(380, 720, 16)
observer = np.stack([np.interp(wavelengths, data[:, 0], data[:, column]) for column in (1, 2, 3)])
linear_rgb_to_xyz = np.array([
    [.4123907993, .3575843394, .1804807884],
    [.2126390059, .7151686788, .0721923154],
    [.0193308187, .1191947798, .9505321522],
])
curvature = np.diff(np.eye(16), n=2, axis=0)
spectra = []
for index, center in enumerate([620, 550, 465]):
    target = linear_rgb_to_xyz[:, index]
    prior = np.exp(-.5 * ((wavelengths - center) / 26) ** 2)
    prior *= target[1] / (observer[1] @ prior)

    def objective(spectrum):
        return np.sum((spectrum - prior) ** 2) + 3 * np.sum((curvature @ spectrum) ** 2)

    fit = minimize(
        objective, prior, bounds=[(0, None)] * 16,
        constraints=[{"type": "eq", "fun": lambda spectrum: observer @ spectrum - target}],
        method="SLSQP", options={"ftol": 1e-13, "maxiter": 500},
    )
    if not fit.success:
        raise SystemExit(fit.message)
    spectra.append(fit.x)

for label, matrix in [("linearSRGBBasis", np.array(spectra).T), ("observer", observer.T)]:
    print(label)
    for row in matrix:
        print("        [" + ", ".join(f"{value:.8f}" for value in row) + "],")
