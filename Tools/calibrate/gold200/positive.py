"""Fit a separate viewing conversion against the author's rendered Gold 200 positives."""
import argparse
import json
from pathlib import Path

import cv2
import numpy as np
from scipy.optimize import least_squares

from eval import points
from fit import gray, linear

LMS = np.array([[.4122214708, .5363325363, .0514459929],
                [.2119034982, .6806995451, .1073969566],
                [.0883024619, .2817188376, .6299787005]])
LAB = np.array([[.2104542553, .7936177850, -.0040720468],
                [1.9779984951, -2.4285922050, .4505937099],
                [.0259040371, .7827717662, -.8086757660]])
LMS_INV = np.linalg.inv(LMS)
LAB_INV = np.linalg.inv(LAB)
LUMA = np.array([.2126, .7152, .0722])


def oklab(rgb):
    return np.cbrt(rgb @ LMS.T) @ LAB.T


def rgb(lab):
    return (lab @ LAB_INV.T) ** 3 @ LMS_INV.T


def read(path):
    image = cv2.imread(str(path), cv2.IMREAD_COLOR)
    if image is None:
        raise FileNotFoundError(path)
    return image[:, :, ::-1] / 255


def render_image(run_file):
    return read(Path(run_file.read_text().strip()) / 'scan.tiff')


def register(source, target):
    # Register the author's cropped positive back to the orientation and
    # coordinates of the LED negative (or the barn's digital view).
    cv2.setRNGSeed(981)
    sift = cv2.SIFT_create(nfeatures=6000, contrastThreshold=.008)
    a, da = sift.detectAndCompute(gray(source @ LUMA), None)
    b, db = sift.detectAndCompute(gray(target @ LUMA), None)
    good = [m for m, n in cv2.BFMatcher().knnMatch(da, db, k=2) if m.distance < .82 * n.distance]
    src = np.float32([a[m.queryIdx].pt for m in good])
    dst = np.float32([b[m.trainIdx].pt for m in good])
    if len(src) < 8:
        raise ValueError(f'Only {len(src)} positive registration matches')
    transform, inliers = cv2.findHomography(src, dst, cv2.RANSAC, 4)
    if transform is None or int(inliers.sum()) < 8:
        raise ValueError('Could not register the positive reference')
    return transform, int(inliers.sum())


def matched_positive_regions(work, scratch, frame, baseline, size):
    positive = cv2.resize(read(work / f'positive{frame}.jpg'), size, interpolation=cv2.INTER_AREA)
    if frame == 13:
        registration_source = baseline
        coords = np.load(scratch / 'aligned13.npy')[:, :2].astype(int)
        reference_coords = coords
        radius = 8
    else:
        film = np.load(scratch / f'film{frame}.npy')
        film = cv2.flip(cv2.rotate(film, cv2.ROTATE_90_COUNTERCLOCKWISE), 1)
        registration_source = cv2.resize(1 - film / np.percentile(film, 99, axis=(0, 1)), size)
        coordinates = np.array(points[frame])
        coords = coordinates[:, :2]
        reference_coords = coordinates[:, 2:]
        radius = 5
    transform, inliers = register(positive, registration_source)
    warped = cv2.warpPerspective(positive, transform, size)
    mask = cv2.warpPerspective(np.ones(positive.shape[:2], np.float32), transform, size)
    image_regions, target_colors = [], []
    for (x, y), (u, v) in zip(coords, reference_coords):
        a = np.s_[y-radius:y+radius+1, x-radius:x+radius+1]
        b = np.s_[v-radius:v+radius+1, u-radius:u+radius+1]
        if mask[b].min() > .99:
            image_regions.append(a)
            target_colors.append(np.median(warped[b], axis=(0, 1)))
    print(f'{frame}: {inliers} registration inliers, {len(image_regions)} positive patches')
    if len(image_regions) < 6:
        raise ValueError(f'Only {len(image_regions)} patches inside the positive for {frame}')
    return image_regions, oklab(linear(np.array(target_colors)))


def samples(work, scratch, frame, candidate_tag):
    size = (1080, 720) if frame == 13 else (433, 650)
    baseline = cv2.resize(render_image(work / f'base{frame}.txt'), size, interpolation=cv2.INTER_AREA)
    candidate = cv2.resize(render_image(work / f'{candidate_tag}{frame}.txt'), size, interpolation=cv2.INTER_AREA)
    regions, target = matched_positive_regions(work, scratch, frame, baseline, size)
    return patch_colors(baseline, regions), patch_colors(candidate, regions), target


def patch_colors(image, regions):
    return oklab(linear(np.array([np.median(image[roi], axis=(0, 1)) for roi in regions])))


def convert(lab, gamma, angle):
    c, s = np.cos(angle), np.sin(angle)
    result = np.array(lab, copy=True)
    result[..., 0] = np.clip(result[..., 0], 0, 1) ** gamma
    result[..., 1:] = result[..., 1:] @ np.array([[c, s], [-s, c]])
    return result


def in_gamut(lab):
    """Keep hue and lightness while reducing chroma only at the display boundary."""
    low, high = np.zeros(lab.shape[:-1]), np.ones(lab.shape[:-1])
    for _ in range(16):
        middle = (low + high) / 2
        probe = lab.copy()
        probe[..., 1:] *= middle[..., None]
        channels = rgb(probe)
        valid = ((channels >= -1e-7) & (channels <= 1 + 1e-7)).all(axis=-1)
        low = np.where(valid, middle, low)
        high = np.where(valid, high, middle)
    result = lab.copy()
    result[..., 1:] *= low[..., None]
    return result


def color_changes(candidate, baseline, chroma, neutral, colored):
    return {
        'median_neutral_delta_b': float(np.median((candidate[..., 2] - baseline[..., 2])[neutral])) if neutral.any() else None,
        'median_chroma_ratio': float(np.median(np.linalg.norm(candidate[..., 1:], axis=-1)[colored]
                                               / chroma[colored])) if colored.any() else None,
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('scratch', type=Path)
    parser.add_argument('--candidate', choices=('gain', 'shared', 'power'), default='gain')
    args = parser.parse_args()
    scratch = args.scratch
    candidate_tag = args.candidate
    work = scratch / 'density'
    train = [samples(work, scratch, frame, candidate_tag) for frame in (13, 17)]

    def residual(params):
        return np.concatenate([(convert(candidate, *params) - target).ravel() / np.sqrt(len(target))
                               for _, candidate, target in train])

    # Neutral colors stay neutral, and the hue rotation preserves OKLab chroma
    # before gamut mapping. Limit rotation to 15 degrees for this small dataset.
    limit = np.deg2rad(15)
    params = least_squares(residual, [1, 0], bounds=([.65, -limit], [1.5, limit])).x
    result = {'lightness_gamma': float(params[0]), 'hue_degrees': float(np.rad2deg(params[1])),
              'scenes': {}, 'iphone': {}}
    for frame, (baseline, candidate, target) in zip((13, 17, 18), [*train, samples(work, scratch, 18, candidate_tag)]):
        converted = in_gamut(convert(candidate, *params))
        result['scenes'][frame] = [float(np.linalg.norm(x - target, axis=1).mean())
                                   for x in (baseline, candidate, converted)]
    for baseline_file in sorted((work / 'iphone').glob('base-*.txt')):
        candidate_file = baseline_file.with_name(baseline_file.name.replace('base-', f'{candidate_tag}-', 1))
        lab = [oklab(linear(render_image(path)[::4, ::4])) for path in (baseline_file, candidate_file)]
        baseline, candidate = lab
        converted = in_gamut(convert(candidate, *params))
        light = (baseline[..., 0] > .2) & (baseline[..., 0] < .9)
        baseline_chroma = np.linalg.norm(baseline[..., 1:], axis=-1)
        neutral = light & (baseline_chroma < .025)
        colored = light & (baseline_chroma > .04)
        result['iphone'][baseline_file.stem[5:]] = {
            'neutral_pixels_sampled': int(neutral.sum()),
            'colored_pixels_sampled': int(colored.sum()),
            'before_positive_fit': color_changes(candidate, baseline, baseline_chroma, neutral, colored),
            'after_positive_fit': color_changes(converted, baseline, baseline_chroma, neutral, colored),
        }
    output_name = 'positive-fit.json' if candidate_tag == 'gain' else f'positive-{candidate_tag}-fit.json'
    (work / output_name).write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
