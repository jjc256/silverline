"""Fit nonnegative dye gains against flat-fielded Gold 200 optical densities."""
import argparse
import json
from pathlib import Path

import cv2
import numpy as np
import rawpy
from scipy.optimize import least_squares

from eval import points
from fit import linear

FRAMES = (13, 17, 18)
TRAIN = (13, 17)
WAVELENGTHS = np.array([625, 522, 455])
LED_RESPONSE = np.exp(-0.5 * ((WAVELENGTHS[:, None] - [633, 545, 449]) / [51, 35, 43]) ** 2)


def load_scan(folder):
    channels = []
    for index, name in enumerate(('red', 'green', 'blue')):
        with rawpy.imread(str(next(folder.glob(f'*-{name}-*.ARW')))) as raw:
            y, x = np.argwhere(raw.raw_pattern == index)[0]
            plane = raw.raw_image_visible[y::2, x::2].astype(np.float32)
            plane -= raw.black_level_per_channel[index]
            channels.append(cv2.resize(plane, (1100, 734), interpolation=cv2.INTER_AREA))
    return np.stack(channels, axis=-1)


def real_density(folder, flat):
    corrected = load_scan(folder) / flat
    border = np.concatenate((corrected[35:690, 6:16], corrected[35:690, -12:-4]), axis=1)
    clear = np.median(border, axis=(0, 1))
    return -np.log10(np.clip(corrected / clear, 1e-4, 1))


def sample(image, coordinates, radius):
    return np.array([np.median(image[y-radius:y+radius+1, x-radius:x+radius+1], axis=(0, 1))
                     for x, y in coordinates])


def simulated_scan(work, frame, tag='led'):
    run = Path((work / f'{tag}{frame}.txt').read_text().strip())
    encoded = cv2.imread(str(run / 'scan.tiff'), cv2.IMREAD_COLOR)[:, :, ::-1] / 255
    return 3 * linear(encoded)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('scratch', type=Path)
    parser.add_argument('--power', action='store_true', help='Fit one shared dye-density exponent')
    args = parser.parse_args()
    scratch = args.scratch
    work = scratch / 'density'
    root = next(scratch.glob('gold200-*'))
    flat = cv2.GaussianBlur(load_scan(root / 'clear-base'), (0, 0), sigmaX=24)
    flat = np.maximum(flat / np.median(flat, axis=(0, 1)), 0.1)
    barn = np.load(work / 'barn-homography.npy')
    orientation = int(np.load(work / 'barn-orientation.npy'))
    inverse_led = np.linalg.inv(LED_RESPONSE)
    def read_patches(frame):
        target = real_density(root / 'film-scans' / f'frame{frame}', flat)
        if frame == 13:
            crop = target[20:700, 42:1058]
            crop = np.flip(crop, axis=tuple(axis for axis in range(2) if orientation & (1 << axis)))
            if orientation & 4:
                crop = np.swapaxes(crop, 0, 1)
            source = cv2.resize(simulated_scan(work, frame), (1080, 720), interpolation=cv2.INTER_AREA)
            reference = cv2.warpPerspective(crop, barn, (1080, 720))
            coords = np.load(scratch / 'aligned13.npy')[:, :2].astype(int)
            baseline, measured = sample(source, coords, 8), sample(reference, coords, 8)
        else:
            source = cv2.resize(simulated_scan(work, frame), (433, 650), interpolation=cv2.INTER_AREA)
            reference = cv2.resize(cv2.flip(cv2.rotate(target, cv2.ROTATE_90_COUNTERCLOCKWISE), 1), (433, 650))
            x, y, u, v = np.array(points[frame]).T
            baseline = sample(source, zip(x, y), 5)
            measured = sample(reference, zip(u, v), 5)
        dyes = np.maximum(0, baseline @ inverse_led.T)
        return baseline, measured, dyes

    def predict(dye, parameters):
        return (dye ** parameters[3] * parameters[:3]) @ LED_RESPONSE.T

    patches = {frame: read_patches(frame) for frame in TRAIN}

    def fit(training_frames, nonlinear):
        def residual(free):
            parameters = free if nonlinear else np.r_[free, 1.]
            return np.concatenate([(predict(patches[f][2], parameters) - patches[f][1]).ravel()
                                   / np.sqrt(patches[f][0].size) for f in training_frames])

        lower = [.1, .1, .1, .25] if nonlinear else [.1, .1, .1]
        upper = [5, 5, 5, 2] if nonlinear else [5, 5, 5]
        fitted = least_squares(residual, np.ones(len(lower)), bounds=(lower, upper)).x
        return fitted if nonlinear else np.r_[fitted, 1.]

    def rmse(error):
        return float(np.sqrt(np.mean(error ** 2)))

    def cross_scene(nonlinear):
        return {str(validation): rmse(predict(patches[validation][2], fit((training,), nonlinear))
                                     - patches[validation][1])
                for training, validation in (TRAIN, TRAIN[::-1])}

    parameters = fit(TRAIN, args.power)
    report = {}
    for frame in FRAMES:
        baseline, measured, dyes = patches[frame] if frame in patches else read_patches(frame)
        report[frame] = {
            'patches': len(baseline),
            'baseline_rmse': rmse(baseline - measured),
            'fit_rmse': rmse(predict(dyes, parameters) - measured),
            'baseline_mean_error_by_led': (baseline - measured).mean(axis=0).tolist(),
            'fit_mean_error_by_led': (predict(dyes, parameters) - measured).mean(axis=0).tolist(),
        }
        # Optional GPU verification of the frozen profile on gladiolus.
        tag = 'ledpower' if args.power else 'ledgain'
        run = work / f'{tag}{frame}.txt'
        if frame == 18 and run.is_file():
            rerender = cv2.resize(simulated_scan(work, frame, tag), (433, 650), interpolation=cv2.INTER_AREA)
            x, y = np.array(points[frame])[:, :2].T
            report[frame]['rerender_rmse'] = rmse(sample(rerender, zip(x, y), 5) - measured)
    result = {'dye_gains': parameters[:3].tolist(), 'density': report}
    if args.power:
        result['dye_exponent'] = float(parameters[3])
        result['cross_scene_rmse'] = {'linear': cross_scene(False), 'power': cross_scene(True)}
    filename = 'density-power-fit.json' if args.power else 'density-fit.json'
    (work / filename).write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
