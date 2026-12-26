import Foundation
import simd

struct Stock: Codable, Identifiable, Sendable {
    let id, name: String
    let version, iso, kelvin: Int
    let crystals: UInt64
    let baseMicrons, index, backing, fog: Float
    let reverse, silver: Bool
    let attenuation, sensitivity, returnGain, sigma: [Float]
    let scenario, guide: String?
    let rendering: StockRendering?
    let scanChroma: [Float]?
    let dyeDensityGains: [Float]?
    let dyeDensityExponent: Float?
    let referenceFilm: String?
    let spectralProfile: FilmSpectralProfile?

    var isNeutral: Bool { id == "neutral" }

    var dyeDensityPower: Float {
        guard let exponent = dyeDensityExponent, exponent.isFinite, exponent > 0 else { return 1 }
        return exponent
    }

    var dyeDensityScale: SIMD3<Float> {
        guard let gains = dyeDensityGains, gains.count == 3,
              gains.allSatisfy({ $0.isFinite && $0 > 0 }) else { return SIMD3(repeating: 1) }
        return SIMD3(gains[0], gains[1], gains[2])
    }

    var label: String { name }

    func reciprocityGains(seconds: Double) -> SIMD3<Float> {
        guard seconds.isFinite, seconds > 1 else { return SIMD3(repeating: 1) }
        let logTime = log2(Float(min(seconds, 600)))
        let rates: SIMD3<Float> = silver ? SIMD3(repeating: 0.14) : [0.12, 0.16, 0.20]
        return [exp2(-logTime * rates.x), exp2(-logTime * rates.y), exp2(-logTime * rates.z)]
    }

    var cloudRadiusMicrons: Float {
        guard !isNeutral else { return 0 }
        let layers: Float = silver ? 1 : 3
        let meanAllocatedArea = 864_000_000 * layers / Float(crystals)
        return sqrt(meanAllocatedArea / .pi) * (silver ? 1 : 2.8)
    }

    var style: String {
        if let guide { return guide }
        if silver { return "Black-and-white silver film" }
        if reverse { return "Reversed color and halation" }
        return "Tungsten color with warm halation"
    }

    static func load(resources: URL? = nil) throws -> [Stock] {
        guard let url = resources?.appending(path: "Stocks.json") ?? Bundle.main.url(forResource: "Stocks", withExtension: "json") else {
            throw FilmError.message("The stock library is missing.")
        }
        return try JSONDecoder().decode([Stock].self, from: Data(contentsOf: url))
    }
}

/// Relative sensitivity and dye absorption sampled over the engine's 16 wavelengths.
/// Values are ordered red-, green-, and blue-sensitive (cyan, magenta, yellow forming).
struct FilmSpectralProfile: Codable, Sendable {
    let sensitivity: [[Float]]
    let dyeAbsorption: [[Float]]?
    let baseDensity: [Float]?
}

struct StockRendering: Codable, Sendable {
    let cloudMix, dyeCrossover, grainSpread: Float
    let printLevels, printBalance: [Float]
    var scannerCrossoverCorrection: Float? = nil
    var smoothPrintCurve: Bool? = nil
    var printChroma: Float? = nil

    static let standard = Self(cloudMix: 0.19, dyeCrossover: 0.075, grainSpread: 2.3,
                               printLevels: [0.02, 0.075, 0.18, 0.48], printBalance: [1, 1, 1])
}

enum Quality: String, Codable, CaseIterable, Sendable {
    case equivalent = "Equivalent"
    case literal = "Literal"
}

enum ScanSize: Int, Codable, CaseIterable, Sendable {
    case standard = 2160
    case fine = 3072
    case large = 4242
    case full = 8064

    static func defaultSize(for input: Input) -> ScanSize {
        if input == .proRAW && full.supported { return .full }
        return large.supported ? .large : .fine
    }

    var name: String {
        switch self {
        case .standard: "Standard · up to 3 MP"
        case .fine: "Fine · up to 6 MP"
        case .large: "Large · up to 12 MP"
        case .full: "Full · up to 43 MP"
        }
    }

    var minimumFreeBytes: Int64 {
        let maxPixels = Int64(rawValue) * Int64(rawValue) * 2 / 3
        return maxPixels * 50 + 50_000_000
    }

    var supported: Bool {
        switch self {
        case .full: ProcessInfo.processInfo.physicalMemory >= 10_000_000_000
        case .large: ProcessInfo.processInfo.physicalMemory >= 6_000_000_000
        default: true
        }
    }
}

struct Settings: Codable, Sendable, Equatable {
    var quality: Quality = .literal
    var push: Float = 0
    var time: Float = 1
    var temperature: Float = 38
    var agitation: Float = 1
    var overrideThermal = false
    var autoBalance: Bool?
    var brightnessEV: Float?
    var scanContrast: Float?
    var rawColor: Float?
    var noiseReductionStrength: Float?
    /// -1 fades the print's black to a dark gray, +1 clips the deepest shadows to black.
    var blackPoint: Float?
    var scanSize: ScanSize?
    var stabilizeVideo: Bool?
    var videoStabilizationEnabled: Bool { stabilizeVideo ?? true }

    /// Signed linear print level for `blackPoint`: negative lifts black to this
    /// level, positive maps this level to black. Full travel is 30% in sRGB.
    var blackLevel: Float {
        let amount = min(1, max(-1, blackPoint ?? 0))
        let encoded = 0.3 * abs(amount)
        let linear = encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
        return amount < 0 ? -linear : linear
    }

    /// Push/pull only scaled the light reaching the film, the same as exposure,
    /// and time, temperature and agitation set a single development rate. The
    /// editor shows exposure and time, so fold older recipes into those two.
    var editable: Settings {
        var settings = self
        if push != 0 {
            settings.brightnessEV = min(2, max(-2, (brightnessEV ?? 0) + push))
            settings.push = 0
        }
        if temperature != 38 || agitation != 1 {
            settings.time = min(2, max(0.5, time * exp((temperature - 38) * 0.085) * pow(agitation, 0.3)))
            settings.temperature = 38
            settings.agitation = 1
        }
        return settings
    }
    var rawNoiseReduction: RAWNoiseReduction {
        RAWNoiseReduction(strength: noiseReductionStrength ?? RAWNoiseReduction.automatic)
    }
}

/// A single scale running from no denoising through each channel's automatic
/// amount at the midpoint, to maximum denoising at the upper end.
struct RAWNoiseReduction: Sendable {
    static let automatic: Float = 0.5
    var strength: Float = Self.automatic

    static let disabled = Self(strength: 0)

    func amount(for automaticAmount: Float, maximum: Float = 1) -> Float {
        let level = strength.isFinite ? min(1, max(0, strength)) : Self.automatic
        if level <= Self.automatic { return automaticAmount * (2 * level) }
        return automaticAmount + (maximum - automaticAmount) * (2 * level - 1)
    }
}

enum Input: String, Codable, Sendable {
    case bayer = "Bayer RAW", proRAW = "Apple ProRAW", heic = "Processed HEIC", imported = "Imported DNG", chart = "Synthetic scene"
    case multiple = "Multiple exposure"
    case hdr = "HDR bracket"
    case video = "Bayer video"
    var fileExtension: String {
        switch self {
        case .bayer, .proRAW, .imported: "dng"
        case .heic: "heic"
        case .chart, .multiple, .hdr: "json"
        case .video: "mov"
        }
    }
}

struct HDRBracket: Codable, Sendable {
    let exposures: [CaptureInfo]

    static func filename(_ index: Int) -> String { "Bracket-\(index + 1).dng" }
}

struct MultipleExposure: Codable, Sendable {
    struct Layer: Codable, Sendable {
        let input: Input
        let gain: Float
        var digitalZoomFactor: Double? = nil
    }
    let layers: [Layer]

    func filename(_ index: Int) -> String { "Exposure-\(index + 1).\(layers[index].input.fileExtension)" }
}

struct CaptureInfo: Codable, Sendable {
    var lens = "Test target"
    var meteringMode: String?
    var bracketID: UUID?
    var bracketEV: Float?
    var iso: Double = 100
    var seconds: Double = 1 / 60
    var aperture: Double = 2
    var focalLength: Double?
    var focus: Float?
    var whiteBalance: [Float]?
    var orientation: UInt32?
    var device: String?
    var bias: Float = 0
    var digitalZoomFactor: Double?
    var pixelWidth: Int?
    var pixelHeight: Int?
    var duration: Double?
    var megapixels: Double? {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else { return nil }
        return Double(pixelWidth) * Double(pixelHeight) / 1_000_000
    }
}

enum FilmError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): text }
    }
}

struct DevelopmentProgress: Sendable {
    let stage: String
    let tiles, total, tileHeight: Int
    let elapsed: TimeInterval
    var estimate: TimeInterval? {
        tiles > 0 ? elapsed / Double(tiles) * Double(total - tiles) : nil
    }
}

struct Report: Codable, Sendable {
    let id: UUID
    let frame: UUID
    let stock: Stock
    let seed: UInt32
    let input: Input
    let capture: CaptureInfo
    let settings: Settings
    let engine: Int
    let appVersion, os: String
    var width = 0
    var height = 0
    var stages: [String: Double] = [:]
    var thermals: [String] = []
    var clippingProxyPixels = 0
    var outOfGamutPixels: Int?
    var nonFinitePixels: Int?
    var automaticBalanceEV: Float?
    var spectralBands: Int?
    var emulsionPopulationCount: Int?
    var gpuWorkingBytes: Int?
    var crystalEvaluations: UInt64?
    var reciprocityGains: [Float]?
    var error: String?
}

enum Thermal {
    static var label: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "Nominal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unknown"
        }
    }
}

struct Recipe: Codable, Sendable {
    let seed: UInt32
    let stock: Stock
    let settings: Settings
    let capture: CaptureInfo
    let input: Input
    let engine: Int
}

/// Calibrates the print curve against the modeled standard bath, independent
/// of frame content, capture ISO and any push/pull applied to this run.
struct ScanCalibration {
    let fog, shadow, lowerMid, middle, highlight, white: [Float]
    let colorCorrection: simd_float3x3
    let printSlopes: [SIMD4<Float>]

    init(stock: Stock, spectrum: SpectralFilm? = nil) {
        let rendering = stock.rendering ?? .standard
        let sampleCount = 256
        let sites = (0..<sampleCount).flatMap { sample in
            [false, true].map { fast in
                let area = EmulsionPopulation.area(unit: (Float(sample) + 0.5) / Float(sampleCount),
                                                   spread: rendering.grainSpread, fast: fast)
                let fraction = fast ? EmulsionPopulation.fastFraction : 1 - EmulsionPopulation.fastFraction
                return (area: area, weight: area * fraction, fast: fast)
            }
        }
        let areaSum = sites.reduce(0) { $0 + $1.weight }
        let spectrum = spectrum ?? SpectralFilm(stock: stock)
        func density(scene: SIMD3<Float>) -> [Float] {
            let exposure = spectrum.flatOptics * scene
            let silver = exposure * SpectralFilm.silverWeights
            let sensitivities = stock.silver ? [Float](repeating: silver.x + silver.y + silver.z, count: 3)
                : [exposure.x, exposure.y, exposure.z]
            let raw = sensitivities.map { sensitivity in
                let coverage = sites.reduce(Float(0)) { sum, site in
                    let p = EmulsionPopulation.probabilities(exposure: sensitivity, area: site.area,
                                                             fog: stock.fog, rate: 2.3, fast: site.fast)
                    return sum + site.weight * p.latent * p.activation
                } / areaSum
                return 2.25 * (1 - exp(-1.55 * coverage / (1 + 0.12 * coverage)))
            }
            let developed = raw.indices.map { index in
                let inhibition = 0.03 * raw[index] + 0.015 * raw[(index + 1) % 3] + 0.005 * raw[(index + 2) % 3]
                return max(0, raw[index] - inhibition)
            }
            let rgb = SIMD3(developed[0], developed[1], developed[2])
            let density = spectrum.scannerDensity(rgb, crossover: rendering.dyeCrossover, silver: stock.silver)
            return [density.x, density.y, density.z]
        }

        let anchors: [Float] = [0, 0.02, 0.075, 0.18, 0.5, 10]
        let reference = anchors.map { density(scene: SIMD3(repeating: $0)) }
        fog = reference[0]
        shadow = reference[1]
        lowerMid = reference[2]
        middle = reference[3]
        highlight = reference[4]
        white = reference[5]

        let levels = [Float(0)] + rendering.printLevels + [1]
        let smooth = rendering.smoothPrintCurve == true
        let slopes: [[Float]] = (0..<3).map { channel in
            guard smooth else { return Array(repeating: 0, count: reference.count) }
            let widths = (0..<5).map { max(0.0001, reference[$0 + 1][channel] - reference[$0][channel]) }
            let secants = widths.indices.map { (levels[$0 + 1] - levels[$0]) / widths[$0] }
            // Weighted harmonic slopes give a monotone cubic with continuous
            // derivatives, so the color response does not jump at an anchor.
            let interior = (1..<5).map { i -> Float in
                guard secants[i - 1] > 0, secants[i] > 0 else { return 0 }
                let left = 2 * widths[i] + widths[i - 1]
                let right = widths[i] + 2 * widths[i - 1]
                return (left + right) / (left / secants[i - 1] + right / secants[i])
            }
            return [secants[0]] + interior + [secants[4]]
        }
        printSlopes = reference.indices.map { [slopes[0][$0], slopes[1][$0], slopes[2][$0], 0] }

        if stock.silver {
            colorCorrection = matrix_identity_float3x3
            return
        }

        func printResponse(_ source: SIMD3<Float>) -> SIMD3<Float> {
            let output = density(scene: stock.reverse ? SIMD3(source.z, source.y, source.x) : source)
            let channels = (0..<3).map { channel in
                (0..<5).reduce(Float(0)) { sum, segment in
                    let low = reference[segment][channel]
                    let high = reference[segment + 1][channel]
                    let blend = min(1, max(0, (output[channel] - low) / max(0.0001, high - low)))
                    let span = levels[segment + 1] - levels[segment]
                    guard smooth else { return sum + blend * span }
                    let t = blend, u = 1 - t
                    let width = max(0.0001, high - low)
                    let tangent = u * slopes[channel][segment] - t * slopes[channel][segment + 1]
                    return sum + t * t * (3 - 2 * t) * span + width * t * u * tangent
                }
            }
            return [channels[0], channels[1], channels[2]]
        }

        // Calibrate the positive scan using color perturbations around neutral
        // gray. This corrects combined emulsion and scanner crossover while
        // retaining the physical response of the simulated negative.
        let center = SIMD3<Float>(repeating: 0.18)
        let delta: Float = 0.01
        let axes: [SIMD3<Float>] = [[delta, 0, 0], [0, delta, 0], [0, 0, delta]]
        let columns = axes.map { axis in (printResponse(center + axis) - printResponse(center - axis)) / (2 * delta) }
        let response = simd_float3x3(columns[0], columns[1], columns[2])
        if abs(response.determinant) > 0.05 {
            let inverse = response.inverse
            let neutral = inverse * SIMD3<Float>(repeating: 1)
            if min(neutral.x, neutral.y, neutral.z) > 0.1 {
                let normalized = simd_float3x3(inverse.columns.0 / neutral, inverse.columns.1 / neutral,
                                               inverse.columns.2 / neutral)
                if let strength = rendering.scannerCrossoverCorrection {
                    // Regularize the near-gray inverse toward identity. The response
                    // of strongly colored patches can differ from the local slope.
                    colorCorrection = normalized * strength + matrix_identity_float3x3 * (1 - strength)
                } else {
                    colorCorrection = normalized * 0.85 + matrix_identity_float3x3 * 0.15
                }
                return
            }
        }
        colorCorrection = matrix_identity_float3x3
    }
}

/// Estimate a subject exposure from the central portion of the scene.
enum SceneBalance {
    static func correction(for values: [Float], maximumBrightening: Float = 1.65) -> Float {
        let sorted = values.filter { $0.isFinite && $0 >= 0 }.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted[sorted.count / 2]
        let upper = sorted[(sorted.count - 1) * 85 / 100]
        // Preserve the intent of a broadly bright or dark scene. A sparse
        // bright light should not prevent a modest correction of dim midtones.
        if middle < 0.085 && upper < 0.32 {
            return min(maximumBrightening, log2(0.085 / max(0.012, middle))) * 0.9
        }
        if middle > 0.33 {
            return max(-1, log2(0.33 / middle))
        }
        return 0
    }
}

/// Discrete optical model over 380–720 nm. RGB coefficients define a positive
/// spectral surrogate. Three channels cannot identify the actual illuminant.
struct SpectralFilm {
    struct Band {
        let source, response, optics, scanner, dyes, taps0, taps4, taps8: SIMD4<Float>
    }

    // Adapted from CIE 1931 2° observer data, DOI 10.25039/CIE.DS.xvudnb9b.
    // Observer and fitted tables are CC BY-SA 4.0. See the README for attribution.
    static let linearSRGBBasis: [SIMD3<Float>] = [
        [0.00523933, 0.00000000, 0.02533798],
        [0.00794487, 0.00000000, 0.11821886],
        [0.00897776, 0.00000000, 0.20329835],
        [0.00498516, 0.00000000, 0.24150942],
        [0.00000000, 0.03661702, 0.20035218],
        [0.00000000, 0.11729494, 0.10463830],
        [0.00000000, 0.20572411, 0.02187979],
        [0.00000000, 0.24743247, 0.00000000],
        [0.00000000, 0.20901933, 0.00000000],
        [0.06299174, 0.11540957, 0.00000000],
        [0.15707778, 0.03211465, 0.00269429],
        [0.20101918, 0.00000000, 0.00758901],
        [0.17560737, 0.00000000, 0.00893653],
        [0.11565692, 0.00000000, 0.00697842],
        [0.05424815, 0.00000000, 0.00380827],
        [0.00000000, 0.00000000, 0.00052437]
    ]

    static let observer: [SIMD3<Float>] = [
        [0.00136800, 0.00003900, 0.00645000],
        [0.01823663, 0.00050293, 0.08655628],
        [0.21990893, 0.00756217, 1.06448917],
        [0.34180880, 0.03452112, 1.77919820],
        [0.18792907, 0.09360503, 1.25416153],
        [0.01963813, 0.24039847, 0.38690343],
        [0.03481485, 0.62934560, 0.10390480],
        [0.27273187, 0.94479100, 0.02258855],
        [0.61680587, 0.99164787, 0.00353900],
        [0.96721790, 0.82758130, 0.00145853],
        [1.03391950, 0.54541183, 0.00051036],
        [0.65667360, 0.27208300, 0.00005462],
        [0.25611840, 0.09618864, 0.00000000],
        [0.06496221, 0.02370268, 0.00000000],
        [0.01353711, 0.00488933, 0.00000000],
        [0.00289933, 0.00104700, 0.00000000]
    ]

    static func tristimulus(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        zip(linearSRGBBasis, observer).reduce(.zero) { total, band in
            total + band.1 * (band.0 * rgb).sum
        }
    }

    static let silverWeights = SIMD3<Float>(0.26, 0.56, 0.18)
    let bands: [Band]
    let flatOptics: simd_float3x3
    let dyeDensityPower: Float

    init(stock: Stock) {
        let wavelengths = (0..<16).map { 380 + Float($0) * (340 / 15) }
        func gaussian(_ lambda: Float, _ center: Float, _ width: Float) -> Float {
            let z = (lambda - center) / width
            return exp(-0.5 * z * z)
        }
        let basis = Self.linearSRGBBasis
        let genericSamples = wavelengths.map { lambda -> SIMD3<Float> in
            let red = gaussian(lambda, 620, 44)
            let green = gaussian(lambda, 540, 33)
            // Short-wave light is absorbed by the yellow filter in front of green/red.
            let yellow = 0.05 + 0.95 / (1 + exp(-(lambda - 505) / 12))
            return SIMD3(red * yellow, green * yellow, gaussian(lambda, 455, 34))
        }
        func triples(_ values: [[Float]]?) -> [SIMD3<Float>]? {
            guard let values, values.count == wavelengths.count,
                  values.allSatisfy({ $0.count == 3 && $0.allSatisfy { $0.isFinite && $0 >= 0 } }) else { return nil }
            return values.map { SIMD3($0[0], $0[1], $0[2]) }
        }
        let profileSamples = triples(stock.spectralProfile?.sensitivity)
        let samples = profileSamples ?? genericSamples
        let measuredDyes = triples(stock.spectralProfile?.dyeAbsorption)
        let measuredBase = stock.spectralProfile?.baseDensity.flatMap { values in
            values.count == wavelengths.count && values.allSatisfy { $0.isFinite && $0 >= 0 } ? values : nil
        }
        let scanner = wavelengths.map { lambda in
            SIMD3(gaussian(lambda, 620, 30), gaussian(lambda, 540, 25), gaussian(lambda, 457, 22))
        }
        let scannerSum = scanner.reduce(.zero, +)
        let normalizer = zip(basis, samples).reduce(SIMD3<Float>.zero) { sum, pair in
            sum + SIMD3(repeating: pair.0.sum) * pair.1
        }
        func interpolate(_ values: [Float], _ lambda: Float) -> Float {
            let blueToGreen = min(1, max(0, (lambda - 455) / 85))
            let greenToRed = min(1, max(0, (lambda - 540) / 80))
            let lower = values[2] + (values[1] - values[2]) * blueToGreen
            return lower + (values[0] - values[1]) * greenToRed
        }
        // Share the calibrated spectral absorption between the GPU scan and
        // the CPU neutral ramp and crossover calibration.
        let dyeScale = stock.dyeDensityScale
        dyeDensityPower = stock.dyeDensityPower
        let angle = (stock.index - 1) / (stock.index + 1)
        let fresnel = angle * angle
        var redField = SIMD3<Float>.zero, greenField = SIMD3<Float>.zero, blueField = SIMD3<Float>.zero
        bands = wavelengths.indices.map { index in
            let input = stock.reverse ? basis[15 - index] : basis[index]
            let wavelength = wavelengths[index]
            let response = samples[index] / simd_max(normalizer, SIMD3(repeating: 0.000001))
            let transmission = interpolate(stock.attenuation, wavelength)
            let coupling = fresnel * transmission * transmission * (1 - stock.backing)
                * interpolate(stock.returnGain, wavelength)
            let sensitivity = SIMD3(stock.sensitivity[0], stock.sensitivity[1], stock.sensitivity[2])
            let flatResponse = (1 + coupling) * response * sensitivity
            redField += input.x * flatResponse
            greenField += input.y * flatResponse
            blueField += input.z * flatResponse
            let sensor = scanner[index] / scannerSum
            let dyes = measuredDyes?[index] ?? SIMD3(gaussian(wavelength, 633, 51),
                                                        gaussian(wavelength, 545, 35), gaussian(wavelength, 449, 43))
            let mask = measuredBase?[index] ?? (0.055 + 0.34 * gaussian(wavelength, 446, 65) + 0.07 * gaussian(wavelength, 550, 55))
            let spread = interpolate(stock.sigma, wavelength)
            let taps = (0...8).map { i -> Float in
                let distance = Float(i) / (3.4 * spread)
                return exp(-0.5 * distance * distance)
            }
            let weights = taps[0] + 2 * taps.dropFirst().reduce(0, +)
            return Band(source: [input.x, input.y, input.z, 0],
                        response: [response.x, response.y, response.z, 0],
                        optics: [coupling, spread, wavelength, 0],
                        scanner: [sensor.x, sensor.y, sensor.z, 0], dyes: [dyes.x * dyeScale.x, dyes.y * dyeScale.y, dyes.z * dyeScale.z, pow(10, -mask)],
                        taps0: SIMD4(taps[0], taps[1], taps[2], taps[3]) / weights,
                        taps4: SIMD4(taps[4], taps[5], taps[6], taps[7]) / weights,
                        taps8: [taps[8] / weights, 0, 0, 0])
        }
        flatOptics = simd_float3x3(redField, greenField, blueField)
    }

    /// Numerically integrates scanner response to density after the stock's
    /// clear-base measurement is divided out. This is also the CPU reference.
    func scannerDensity(_ developed: SIMD3<Float>, crossover: Float, silver: Bool) -> SIMD3<Float> {
        if silver { return developed }
        var dyes = developed * (0.975 - crossover)
            + SIMD3(developed.y, developed.z, developed.x) * crossover
        if dyeDensityPower != 1 {
            dyes = SIMD3(pow(dyes.x, dyeDensityPower), pow(dyes.y, dyeDensityPower), pow(dyes.z, dyeDensityPower))
        }
        var light = SIMD3<Float>.zero
        var base = SIMD3<Float>.zero
        for band in bands {
            let sensor = SIMD3(band.scanner.x, band.scanner.y, band.scanner.z)
            let absorption = (dyes * SIMD3(band.dyes.x, band.dyes.y, band.dyes.z)).sum
            let clear = band.dyes.w
            base += sensor * clear
            light += sensor * (clear * pow(10, -absorption))
        }
        let ratio = light / base
        return SIMD3(-log10(max(0.00001, ratio.x)), -log10(max(0.00001, ratio.y)), -log10(max(0.00001, ratio.z)))
    }

}

private extension SIMD3 where Scalar == Float {
    var sum: Float { x + y + z }
}

/// Two original crystal populations. Fast grains are larger and need less
/// exposure. Their latent response is integrated separately in the flat-field reference.
enum EmulsionPopulation {
    static let fastFraction: Float = 0.34

    static let firstLogExposure: Float = -16
    static let lastLogExposure: Float = 10
    static let lookupCount = 512

    static func expectedCoverage(stock: Stock, settings: Settings) -> [Float] {
        let spread = (stock.rendering ?? .standard).grainSpread
        let rate = 2.3 * settings.time * exp((settings.temperature - 38) * 0.085) * pow(settings.agitation, 0.3)
        let sites = (0..<64).flatMap { index in
            [false, true].map { fast in
                let area = area(unit: (Float(index) + 0.5) / 64, spread: spread, fast: fast)
                return (area, area * (fast ? fastFraction : 1 - fastFraction), fast)
            }
        }
        let total = sites.reduce(0) { $0 + $1.1 }
        return (0..<lookupCount).map { index in
            let logExposure = firstLogExposure + (lastLogExposure - firstLogExposure) * Float(index) / Float(lookupCount - 1)
            let exposure = index == 0 ? 0 : exp2(logExposure)
            return sites.reduce(0) { sum, site in
                let p = probabilities(exposure: exposure, area: site.0, fog: stock.fog, rate: rate, fast: site.2)
                return sum + site.1 * p.latent * p.activation
            } / total
        }
    }

    static func area(unit: Float, spread: Float, fast: Bool) -> Float {
        exp2(spread * (unit - 0.5)) * (fast ? 1.36 : 0.82)
    }

    static func probabilities(exposure: Float, area: Float, fog: Float, rate: Float,
                              fast: Bool) -> (latent: Float, activation: Float) {
        let photons = min(30, (fast ? 8.25 : 3.35) * exposure * area)
        return (fog + (1 - fog) * (1 - (1 + photons) * exp(-photons)),
                1 - exp(-rate * sqrt(area)))
    }
}
