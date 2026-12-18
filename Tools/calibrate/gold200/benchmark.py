"""Compare unchanged stock renders against the same Gold 200 positive patches."""
import argparse
import json
from pathlib import Path

import cv2
import numpy as np

from positive import matched_positive_regions, patch_colors, read, render_image

STOCKS = ('daybreak', 'velvet', 'summit', 'nightshift', 'argent', 'reportage', 'phase')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('scratch', type=Path)
    scratch = parser.parse_args().scratch
    work = scratch / 'density'
    runs = work / 'stock-benchmark'
    scenes = {}
    for frame in (13, 17, 18):
        size = (1080, 720) if frame == 13 else (433, 650)
        sources = {stock: render_image(runs / f'{frame}-{stock}.txt') for stock in STOCKS}
        daybreak_run = Path((runs / f'{frame}-daybreak.txt').read_text().strip())
        sources['raw_preview'] = read(daybreak_run / 'linear.jpg')
        images = {name: cv2.resize(image, size, interpolation=cv2.INTER_AREA)
                  for name, image in sources.items()}
        regions, reference = matched_positive_regions(work, scratch, frame, images['daybreak'], size)
        errors = {}
        for name, image in images.items():
            delta = patch_colors(image, regions) - reference
            errors[name] = {
                'mean_oklab': float(np.linalg.norm(delta, axis=1).mean()),
                'lightness_mae': float(np.abs(delta[:, 0]).mean()),
                'opponent_error': float(np.linalg.norm(delta[:, 1:], axis=1).mean()),
            }
        scenes[frame] = {'patches': len(regions), 'errors': errors}
    equal_scene_means = {
        name: float(np.mean([scene['errors'][name]['mean_oklab'] for scene in scenes.values()]))
        for name in (*STOCKS, 'raw_preview')
    }
    result = {'scenes': scenes, 'equal_scene_means': equal_scene_means}
    (runs / 'results.json').write_text(json.dumps(result, indent=2) + '\n')
    for name, mean in sorted(equal_scene_means.items(), key=lambda item: item[1]):
        print(name, *(f"{v['errors'][name]['mean_oklab']:.4f}" for v in scenes.values()), f'{mean:.4f}')


if __name__ == '__main__':
    main()
