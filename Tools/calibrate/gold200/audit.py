"""Audit the archived Gold 200 fit and isolate the value of a hue-only fit.

Run with the same scratch directory as eval.py, after reproducing its renders.
"""
import json

import numpy as np

from eval import chroma, linear, p, samples

# Orthonormal opponent coordinates of centered log RGB. The Euclidean norm
# measures distance from gray without privileging green as the denominator.
OPPONENT = np.array([[1, 0, -1], [1, -2, 1]]) / np.sqrt([[2], [6]])


def opponent(log_ratios):
    return log_ratios @ OPPONENT[:, [0, 2]].T


def directions(colors):
    return colors / np.maximum(np.linalg.norm(colors, axis=1, keepdims=True), 1e-12)


def cross(a, b):
    return a[:, 0] * b[:, 1] - a[:, 1] * b[:, 0]


def angle_error(a, b):
    return np.degrees(np.abs(np.arctan2(cross(a, b), (a * b).sum(axis=1)))).mean()


def main():
    matrix = np.array(json.loads((p / 'matrix.json').read_text()))
    print('Archived matrix singular values in its fitted coordinates:', np.linalg.svd(matrix, compute_uv=False))
    scenes = {}
    for frame in (13, 17, 18):
        baseline, reference = samples(frame, 'run')
        fitted, _ = samples(frame, 'after')
        original = chroma(linear(baseline))
        archived = chroma(linear(fitted))
        print(f'{frame} mean change in log(B/G): {(archived - original)[:, 1].mean():+.4f}')
        print(f'{frame} median log-ratio chroma, baseline and archived: '
              f'{np.median(np.linalg.norm(original, axis=1)):.4f}, '
              f'{np.median(np.linalg.norm(archived, axis=1)):.4f}')
        source, target, output = map(opponent, (original, chroma(reference), archived))
        # Hue is poorly determined close to gray. Apply the same subset to
        # every method, with the threshold fixed before fitting the rotation.
        colored = (np.linalg.norm(source, axis=1) >= 0.1) & (np.linalg.norm(target, axis=1) >= 0.1)
        scenes[frame] = source[colored], target[colored], output[colored]

    # Equal scene weights. A rotation fixes gray, preserves opponent chroma,
    # and fits only direction. Scene 18 contributes only to evaluation.
    alignment = np.zeros(2)
    for frame in (13, 17):
        source, target, _ = scenes[frame]
        a, b = directions(source), directions(target)
        alignment += [(a * b).sum(axis=1).mean(), cross(a, b).mean()]
    theta = np.arctan2(alignment[1], alignment[0])
    c, s = np.cos(theta), np.sin(theta)
    rotation = np.array([[c, -s], [s, c]])
    print(f'Fitted rotation: {np.degrees(theta):+.2f} degrees')
    for frame, (source, target, archived) in scenes.items():
        rotated = source @ rotation.T
        print(f'{frame} mean hue error in {len(source)} colored patches '
              f'(baseline / archived / rotation): '
              f'{angle_error(source, target):.2f} / {angle_error(archived, target):.2f} / '
              f'{angle_error(rotated, target):.2f} degrees')


if __name__ == '__main__':
    main()
