import Foundation

@main struct Measure {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard (1...2).contains(args.count) else {
            throw FilmError.message("Usage: measure RESOURCES [SYNTHETIC_RUN_DIRECTORY]")
        }

        let stocks = try Stock.load(resources: URL(fileURLWithPath: args[0])).filter { !$0.isNeutral }
        let primaryXYZ: [(SIMD3<Float>, SIMD3<Float>)] = [
            ([1, 0, 0], [0.4123908, 0.2126390, 0.01933082]),
            ([0, 1, 0], [0.3575843, 0.7151687, 0.1191948]),
            ([0, 0, 1], [0.1804808, 0.07219232, 0.9505322])
        ]
        var xyzError: Float = 0
        for (input, target) in primaryXYZ {
            let delta = SpectralFilm.tristimulus(input) - target
            xyzError = max(xyzError, abs(delta.x), abs(delta.y), abs(delta.z))
        }
        guard xyzError < 0.000001,
              SpectralFilm.linearSRGBBasis.allSatisfy({ min($0.x, $0.y, $0.z) >= 0 }) else {
            throw FilmError.message("The spectral basis does not preserve nonnegative sRGB colorimetry.")
        }
        var summaries: [String: Any] = [:]
        for stock in stocks {
            let spectrum = SpectralFilm(stock: stock)
            let calibration = ScanCalibration(stock: stock, spectrum: spectrum)
            let wedge = [calibration.fog, calibration.shadow, calibration.lowerMid, calibration.middle,
                         calibration.highlight, calibration.white]
            for channel in 0..<3 {
                let values = wedge.map { $0[channel] }
                guard values.allSatisfy({ $0.isFinite && $0 >= 0 }),
                      zip(values, values.dropFirst()).allSatisfy({ $0 < $1 }) else {
                    throw FilmError.message("Non-monotonic sensitometry in \(stock.name).")
                }
            }
            for band in spectrum.bands {
                let sum = band.taps0.x + 2 * (band.taps0.y + band.taps0.z + band.taps0.w)
                    + 2 * (band.taps4.x + band.taps4.y + band.taps4.z + band.taps4.w + band.taps8.x)
                guard abs(sum - 1) < 0.00001, band.optics.x >= 0, band.optics.x < 1 else {
                    throw FilmError.message("The optical kernel does not conserve its normalized energy.")
                }
            }
            let shortBand = spectrum.bands[2]
            let longBand = spectrum.bands[12]
            guard shortBand.optics.y < longBand.optics.y else {
                throw FilmError.message("Long and short wavelengths have the same spatial spread.")
            }
            let normalShutter = stock.reciprocityGains(seconds: 1 / 60)
            let longShutter = stock.reciprocityGains(seconds: 30)
            guard normalShutter == SIMD3(repeating: 1), min(longShutter.x, longShutter.y, longShutter.z) > 0,
                  max(longShutter.x, longShutter.y, longShutter.z) < 1 else {
                throw FilmError.message("Unexpected long-exposure behavior in \(stock.name).")
            }
            summaries[stock.id] = [
                "densityAnchorsRGB": wedge, "cloudRadiusMicrons": stock.cloudRadiusMicrons,
                "reciprocityAt30Seconds": [longShutter.x, longShutter.y, longShutter.z],
                "backscatterAt425nm": shortBand.optics.x, "backscatterAt652nm": longBand.optics.x
            ]
        }
        let fast = EmulsionPopulation.probabilities(exposure: 0.07, area: 1, fog: 0,
                                                    rate: 2.3, fast: true).latent
        let slow = EmulsionPopulation.probabilities(exposure: 0.07, area: 1, fog: 0,
                                                    rate: 2.3, fast: false).latent
        guard fast > 3 * slow else { throw FilmError.message("Fast and slow responses are too similar.") }
        var result: [String: Any] = ["stocks": summaries, "fastToSlowActivationAt0_07": fast / slow,
                                       "maxLinearSRGBToXYZError": xyzError]
        if args.count == 2 {
            let run = URL(fileURLWithPath: args[1])
            let report = try JSONDecoder().decode(Report.self, from: Data(contentsOf: run.appending(path: "report.json")))
            guard report.input == .chart, (5...7).contains(report.engine), report.width == 900, report.height == 600,
                  report.settings.push == 0, (report.settings.brightnessEV ?? 0) == 0 else {
                throw FilmError.message("Compare a standard spectral chart run without push or brightness changes.")
            }
            result["metalVsCPU"] = try compareExposure(report: report, run: run)
        }
        let json = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: json, as: UTF8.self))
    }

    /// Independent direct 2-D convolution at selected center, halo and background samples.
    private static func compareExposure(report: Report, run: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: run.appending(path: "exposure.bin"), options: .mappedIfSafe)
        guard data.count == 900 * 600 * 8 else { throw FilmError.message("Unexpected exposure file size.") }
        let bands = SpectralFilm(stock: report.stock).bands
        let sensitivities = SIMD3(report.stock.sensitivity[0], report.stock.sensitivity[1], report.stock.sensitivity[2])
        let footprint = 2 * report.stock.baseMicrons * 900 / 36_000
        let lamps: [SIMD3<Float>] = [[25, 25, 25], [30, 0.02, 0.01], [0.01, 25, 0.02], [0.01, 0.02, 25]]
        func chart(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let x = min(899, max(0, x)), y = min(599, max(0, y))
            let lamp = x / 225
            let dx = x - (lamp * 225 + 112)
            let dy = y - 260
            return dx * dx + dy * dy < 169 ? lamps[lamp] : [0.018, 0.024, 0.038]
        }
        func offset(_ t: Int) -> Int { Int((Float(t) * max(0.5, footprint / 4)).rounded()) }
        func dot(_ x: SIMD3<Float>, _ y: SIMD3<Float>) -> Float {
            let p = x * y
            return p.x + p.y + p.z
        }
        func xyz(_ x: SIMD4<Float>) -> SIMD3<Float> { [x.x, x.y, x.z] }
        let coordinates = [112, 337, 562, 787].flatMap { x in [0, 12, 15, 23, 36].map { (x + $0, 260) } }
        var maxError: Float = 0
        for (x, y) in coordinates {
            var expected = SIMD3<Float>.zero
            var returned = SIMD3<Float>.zero
            for band in bands {
                let weights = [band.taps0.x, band.taps0.y, band.taps0.z, band.taps0.w,
                               band.taps4.x, band.taps4.y, band.taps4.z, band.taps4.w, band.taps8.x]
                let source = xyz(band.source)
                var reflected: Float = 0
                for dy in -8...8 {
                    for dx in -8...8 {
                        let value = dot(chart(x + offset(dx), y + offset(dy)), source)
                        reflected += value * weights[abs(dx)] * weights[abs(dy)]
                    }
                }
                reflected *= band.optics.x
                let scatter = 0.04 + 0.035 * (720 - band.optics.z) / 340
                let neighbors = chart(x - 1, y) + chart(x + 1, y) + chart(x, y - 1) + chart(x, y + 1)
                let direct = dot(chart(x, y) * (1 - 4 * scatter) + scatter * neighbors, source)
                expected += (direct + reflected) * xyz(band.response)
                returned += reflected * xyz(band.response)
            }
            expected *= sensitivities
            if report.stock.silver { expected = SIMD3(repeating: dot(expected, SpectralFilm.silverWeights)) }
            let reference = [expected.x, expected.y, expected.z, dot(returned * sensitivities, SpectralFilm.silverWeights)]
            for (channel, value) in reference.enumerated() {
                let byte = (y * 900 + x) * 8 + 2 * channel
                let actual = Float(Float16(bitPattern: UInt16(data[byte]) | UInt16(data[byte + 1]) << 8))
                let error = abs(actual - value)
                maxError = max(maxError, error)
                guard error <= 0.003 + 0.002 * abs(value) else {
                    throw FilmError.message("Spectral exposure mismatch at (\(x), \(y)) channel \(channel). CPU \(value), Metal \(actual).")
                }
            }
        }
        return ["pixelsCompared": coordinates.count, "maxAbsoluteError": maxError,
                "tolerance": "0.003 + 0.002 × abs(reference)"]
    }
}
