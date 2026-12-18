"""Produce scratch-only renderer resources for the Gold 200 calibration."""
import argparse
import json
from pathlib import Path
import shutil


def replace(source, marker, block):
    if source.count(marker) != 1:
        raise ValueError(f'Expected one Metal calibration insertion point: {marker}')
    return source.replace(marker, marker + block)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('source', type=Path)
    parser.add_argument('destination', type=Path)
    parser.add_argument('--led', action='store_true')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--fit', type=Path, help='Reproduce the original GPU-only experiment')
    mode.add_argument('--shared-fit', type=Path, help='Use the same dye profile for the GPU and print calibration')
    args = parser.parse_args()
    source = (args.source / 'Emulsion.metal.txt').read_text()
    fit = args.fit or args.shared_fit
    profile = json.loads(fit.read_text()) if fit else {}
    gains = profile.get('dye_gains')
    if args.fit:
        formatted = ', '.join(f'{gain:.9f}f' for gain in gains)
        source = replace(source, '        float3 amount = developed * (0.975f - f.emulsion.y) + developed.gbr * f.emulsion.y;',
                         f'\n        amount *= float3({formatted});')
    if args.led:
        source = replace(source, '    float3 transmitted, measured;', '\n    float3 ledDensity = 0;')
        source = replace(source, '        measured = -log10(max(0.00001f, transmitted / base));', '''
        // Narrow-band LED approximation at the measured peak wavelengths.
        float3 wavelengths = float3(625, 522, 455);
        float3 cyan = (wavelengths - 633) / 51;
        float3 magenta = (wavelengths - 545) / 35;
        float3 yellow = (wavelengths - 449) / 43;
        ledDensity = amount.x * exp(-0.5f * cyan * cyan)
                   + amount.y * exp(-0.5f * magenta * magenta)
                   + amount.z * exp(-0.5f * yellow * yellow);
''')
        if args.shared_fit:
            # The stock profile scales the sampled spectral table. Apply the
            # same factors to the analytic LED peaks used by this diagnostic.
            formatted = ', '.join(f'{gain:.9f}f' for gain in gains)
            source = replace(source, '        float3 yellow = (wavelengths - 449) / 43;',
                             f'\n        amount *= float3({formatted});')
        marker = '    float3 encoded = select('
        if source.count(marker) != 1:
            raise ValueError('Expected one positive scan output')
        source = source.replace(marker, '    scan = clamp(ledDensity / 3, 0.0f, 1.0f);\n' + marker)
    shutil.copytree(args.source, args.destination)
    (args.destination / 'Emulsion.metal.txt').write_text(source)
    if args.shared_fit:
        path = args.destination / 'Stocks.json'
        stocks = json.loads(path.read_text())
        stock = next(stock for stock in stocks if stock['id'] == 'daybreak')
        stock['dyeDensityGains'] = gains
        if 'dye_exponent' in profile:
            stock['dyeDensityExponent'] = profile['dye_exponent']
        path.write_text(json.dumps(stocks) + '\n')


if __name__ == '__main__':
    main()
