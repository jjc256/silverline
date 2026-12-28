import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import ImageIO
import Metal
@preconcurrency import AVFoundation
import UniformTypeIdentifiers

struct CrystalGrid {
    let width, height: Int
    let stock: Stock
    let seed: UInt32
    let settings: Settings
    let revision: Int

    static func hash(_ input: UInt32) -> UInt32 {
        var value = input
        value ^= value >> 16
        value = value &* 0x7feb352d
        value ^= value >> 15
        value = value &* 0x846ca68b
        return value ^ (value >> 16)
    }

    static func uniform(_ input: UInt32) -> Float { Float(hash(input) >> 8) / 16_777_216 }

    struct Site {
        let x, y, area: Float
        let latent, developed, fast: Bool
    }

    func sites(x: Int, y: Int, layer: Int, exposure: Float) -> [Site] {
        let layers = stock.silver ? 1 : 3
        let cells = width * height * layers
        let cell = (y * width + x) * layers + layer
        let total = Int(stock.crystals)
        let count = total / cells + (cell < total % cells ? 1 : 0)
        let countToDraw = settings.quality == .literal ? count : min(64, count)
        let key = Self.hash(seed ^ UInt32(cell))
        let grainSpread = (stock.rendering ?? .standard).grainSpread
        let rate = 2.3 * settings.time * exp((settings.temperature - 38) * 0.085) * pow(settings.agitation, 0.3)
        return (0..<countToDraw).map { index in
            let crystal = key &+ (UInt32(index) &* 0x9e3779b9)
            let fast = revision >= 5 && Self.uniform(crystal ^ 0xcd51ab17) < EmulsionPopulation.fastFraction
            let unit = Self.uniform(crystal)
            let area = revision >= 5 ? EmulsionPopulation.area(unit: unit, spread: grainSpread, fast: fast)
                : exp2(grainSpread * (unit - 0.5))
            let p: (latent: Float, activation: Float)
            if revision >= 5 {
                p = EmulsionPopulation.probabilities(exposure: exposure, area: area, fog: stock.fog, rate: rate, fast: fast)
            } else {
                let lambda = min(30, 5 * exposure * area)
                p = (stock.fog + (1 - stock.fog) * (1 - (1 + lambda) * exp(-lambda)), 1 - exp(-rate * sqrt(area)))
            }
            let latent = Self.uniform(crystal ^ 0xa511e9b3) < p.latent
            let developed = latent && Self.uniform(crystal ^ 0x63d83595) < p.activation
            return Site(x: Self.uniform(crystal ^ 0x26af39b1), y: Self.uniform(crystal ^ 0xb61d830e),
                        area: area, latent: latent, developed: developed, fast: fast)
        }
    }
}

actor Developer {
    static let revision = 21

    private struct Uniforms {
        var geometry, flags, population: SIMD4<UInt32>
        var transport, bath, attenuation, sensitivity, returnGain, spread: SIMD4<Float>
        var scanFog, scanShadow, scanLowerMid, scanMiddle, scanHighlight, scanWhite: SIMD4<Float>
        var emulsion, printLevels, printBalance, scanAdjustment: SIMD4<Float>
        var colorRed, colorGreen, colorBlue, scanChroma: SIMD4<Float>
        var printSlope0, printSlope1, printSlope2, printSlope3, printSlope4, printSlope5: SIMD4<Float>
    }

    private let resources: URL?

    init(resources: URL? = nil) { self.resources = resources }

    private var gpu: (any MTLDevice)?
    private var queue: (any MTLCommandQueue)?
    private var pipelines: [String: any MTLComputePipelineState] = [:]

    private func initialize() throws -> (any MTLDevice, any MTLCommandQueue) {
        if let gpu, let queue { return (gpu, queue) }
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue(),
              let source = resources?.appending(path: "Emulsion.metal.txt")
                ?? Bundle.main.url(forResource: "Emulsion.metal", withExtension: "txt") else {
            throw FilmError.message("Metal compute is unavailable on this device.")
        }
        let options = MTLCompileOptions()
        options.mathMode = .safe
        let library = try device.makeLibrary(source: String(contentsOf: source, encoding: .utf8), options: options)
        for name in ["spreadAcross", "expose", "develop", "fixAndScan"] {
            guard let function = library.makeFunction(name: name) else {
                throw FilmError.message("Missing Metal kernel: \(name).")
            }
            pipelines[name] = try device.makeComputePipelineState(function: function)
        }
        gpu = device
        queue = commands
        return (device, commands)
    }

    func render(frame: Frame, directory: URL, run: URL, settings: Settings,
                report: Report, sourceOverride: URL? = nil, progress: @Sendable (DevelopmentProgress) async -> Void) async throws -> Report {
        if frame.input == .video {
            var limit: Int?
            #if DEBUG
            limit = ProcessInfo.processInfo.environment["SILVERLINE_VIDEO_MAX_FRAMES"].flatMap(Int.init)
            #endif
            return try await renderVideo(frame: frame, directory: directory, run: run, settings: settings, report: report,
                                         sourceOverride: sourceOverride, maxFrames: limit, progress: progress)
        }
        var report = report
        let start = Date()
        let reportURL = run.appending(path: "report.json")
        let context = CIContext(options: [.workingColorSpace: SceneDecoder.linear, .cacheIntermediates: false])
        do {
            if !frame.stock.isNeutral { _ = try initialize() }
            await progress(.init(stage: "Decoding sensor", tiles: 0, total: 1, tileHeight: 0, elapsed: 0))
            try Task.checkCancellation()
            let original = sourceOverride ?? frame.original(in: directory)
            let size = settings.scanSize ?? ScanSize.defaultSize(for: frame.input)
            guard size.supported else { throw FilmError.message("Choose a smaller scan size for this device.") }
            let scene = try SceneDecoder.frame(SceneDecoder.image(url: original, input: frame.input, maxLongSide: CGFloat(size.rawValue),
                                                                 rawColor: settings.rawColor ?? SceneDecoder.defaultRawColor,
                                                                 noiseReduction: settings.rawNoiseReduction),
                                               maxLongSide: CGFloat(size.rawValue), zoom: frame.capture.digitalZoomFactor ?? 1)
            let developed = try await develop(scene: scene, frame: frame, seed: frame.seed, settings: settings,
                                              tables: frame.stock.isNeutral ? nil : FilmTables(stock: frame.stock, settings: settings),
                                              balanceOverride: nil, run: run, report: &report, checkpoints: true,
                                              context: context, start: start, progress: progress)
            let scan = developed.scan, negative = developed.negative
            let width = developed.width, height = developed.height
            let dyeURL = run.appending(path: "dye.bin")
            try Task.checkCancellation()
            let metadata = Self.exportMetadata(for: frame, source: original)
            let identity = ExportIdentity(frame: frame.id, run: report.id)
            try Self.encode(scan, width: width, height: height, type: .heic, to: run.appending(path: "scan.heic"), metadata: metadata, identity: identity)
            if let negative {
                try Self.encode(negative, width: width, height: height, type: .jpeg, to: run.appending(path: "negative.jpg"), metadata: metadata, identity: identity)
            }
            try Self.encode(scan, width: width, height: height, type: .jpeg, to: run.appending(path: "scan.jpg"), metadata: metadata, identity: identity)
            try Self.encode(scan, width: width, height: height, type: .tiff, to: run.appending(path: "scan.tiff"), metadata: metadata, identity: identity)
            try Self.writeJSON(Recipe(seed: frame.seed, stock: frame.stock, settings: settings,
                                      capture: frame.capture, input: frame.input, engine: Self.revision),
                               to: run.appending(path: "recipe.json"))
            try Self.writeReport(report, to: reportURL)
            try? FileManager.default.removeItem(at: dyeURL)
            return report
        } catch {
            report.error = error.localizedDescription
            try? Self.writeReport(report, to: reportURL)
            throw error
        }
    }

    // The GPU has completed its last command before these buffers are returned.
    // Consumers only read them, including the ordered movie writer.
    struct Developed: @unchecked Sendable {
        let scan: any MTLBuffer
        let negative: (any MTLBuffer)?
        let width, height: Int
    }

    /// Convert the decoded scene to a standard display image without exposing a film emulsion.
    private func renderNeutral(scene: CIImage, frame: Frame, settings: Settings, balanceOverride: Float?,
                               run: URL, report: inout Report, checkpoints: Bool, context: CIContext,
                               start: Date, progress: @Sendable (DevelopmentProgress) async -> Void) async throws -> Developed {
        let width = Int(scene.extent.width), height = Int(scene.extent.height)
        guard width > 1, height > 1, let device = gpu ?? MTLCreateSystemDefaultDevice(),
              width * height * 4 <= device.maxBufferLength,
              let scan = device.makeBuffer(length: width * height * 4, options: .storageModeShared) else {
            throw FilmError.message("There is insufficient memory to render this frame.")
        }
        try Task.checkCancellation()
        let balance: Float
        if let balanceOverride { balance = balanceOverride }
        else if frame.input != .chart, settings.autoBalance ?? true {
            let scale = min(1, 64 / max(scene.extent.width, scene.extent.height))
            let proxy = scene.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let area = proxy.extent.integral
            let w = Int(area.width), h = Int(area.height)
            var pixels = [SIMD4<Float>](repeating: .zero, count: w * h)
            context.render(proxy, toBitmap: &pixels, rowBytes: w * 16, bounds: area,
                           format: .RGBAf, colorSpace: SceneDecoder.linear)
            var luminance: [Float] = []
            for y in h / 8..<h - h / 8 {
                for x in w / 8..<w - w / 8 {
                    let rgb = pixels[y * w + x]
                    luminance.append(0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z)
                }
            }
            balance = SceneBalance.correction(for: luminance, maximumBrightening: frame.input == .proRAW ? 4 : 1.65)
        } else { balance = 0 }
        var image = scene
        let ev = balance + (settings.brightnessEV ?? 0)
        if ev != 0 { image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev]) }
        if let contrast = settings.scanContrast, contrast != 0 {
            image = image.applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1 + contrast])
        }
        let black = CGFloat(settings.blackLevel)
        if black != 0 {
            // Same linear levels as the film print: lift black, or map the level to black.
            let gain = black > 0 ? 1 / (1 - black) : 1 + black
            let bias = black > 0 ? -black / (1 - black) : -black
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
                "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0)
            ])
        }
        await progress(.init(stage: "Rendering neutral scan", tiles: 0, total: 1, tileHeight: 0,
                             elapsed: Date().timeIntervalSince(start)))
        context.render(image, toBitmap: scan.contents(), rowBytes: width * 4, bounds: scene.extent,
                       format: .RGBA8, colorSpace: SceneDecoder.display)
        try Task.checkCancellation()
        report.width = width
        report.height = height
        report.automaticBalanceEV = balance
        report.spectralBands = 0
        report.emulsionPopulationCount = 0
        report.crystalEvaluations = 0
        report.gpuWorkingBytes = width * height * 4
        report.stages["Neutral scan"] = Date().timeIntervalSince(start)
        if checkpoints, let jpeg = context.jpegRepresentation(of: SceneDecoder.frame(scene, maxLongSide: 960),
                                                               colorSpace: SceneDecoder.display) {
            try jpeg.write(to: run.appending(path: "linear.jpg"), options: .atomic)
        }
        return Developed(scan: scan, negative: nil, width: width, height: height)
    }

    /// Precomputed stock tables shared by every frame developed with one stock and bath.
    struct FilmTables {
        let spectrum: SpectralFilm
        let calibration: ScanCalibration
        let coverage: [Float]

        init(stock: Stock, settings: Settings) {
            spectrum = SpectralFilm(stock: stock)
            calibration = ScanCalibration(stock: stock, spectrum: spectrum)
            coverage = EmulsionPopulation.expectedCoverage(stock: stock, settings: settings)
        }
    }

    /// Runs the emulsion, development and scan kernels on one scene-linear image.
    /// Stills keep checkpoints and per-stage report writes; video frames skip them.
    func develop(scene: CIImage, frame: Frame, seed: UInt32, settings: Settings, tables: FilmTables?,
                 balanceOverride: Float?, run: URL, report: inout Report, checkpoints: Bool,
                 context: CIContext, start: Date,
                 progress: @Sendable (DevelopmentProgress) async -> Void) async throws -> Developed {
        if frame.stock.isNeutral {
            return try await renderNeutral(scene: scene, frame: frame, settings: settings,
                                           balanceOverride: balanceOverride, run: run, report: &report,
                                           checkpoints: checkpoints, context: context, start: start, progress: progress)
        }
        guard let tables else { throw FilmError.message("The film stock tables are unavailable.") }
        let (device, commands) = try initialize()
        let reportURL = run.appending(path: "report.json")
        do {
            let width = Int(scene.extent.width)
            let height = Int(scene.extent.height)
            guard width > 1, height > 1 else { throw FilmError.message("The frame is too small.") }
            report.width = width
            report.height = height
            let pixels = width * height
            let tiled = pixels > 12_000_000
            let stripeRows = 384
            // The vertical scatter reaches eight taps at the physical footprint.
            // The dye diffusion adds a one-pixel border beyond that.
            let footprint = 2 * Double(frame.stock.baseMicrons) * Double(max(width, height)) / 36_000
            let halo = Int(ceil(8 * max(0.5, footprint / 4))) + 2
            let stripeCapacity = min(height, stripeRows + 2 * halo) * width
            report.gpuWorkingBytes = tiled ? pixels * 24 + stripeCapacity * 56 : pixels * 56
            func buffer(_ bytes: Int) throws -> any MTLBuffer {
                guard bytes <= device.maxBufferLength, let result = device.makeBuffer(length: bytes, options: .storageModeShared) else {
                    throw FilmError.message("There is insufficient memory to develop this frame.")
                }
                return result
            }
            let input = try buffer(pixels * 8)
            // The 16-band horizontal pass and four cloud subcells have the
            // same stride and do not overlap in lifetime.
            let scratch = try buffer((tiled ? stripeCapacity : pixels) * 32)
            let exposed = try buffer(pixels * 8)
            let negative = try buffer(pixels * 4)
            let scan = try buffer(pixels * 4)
            context.render(scene, toBitmap: input.contents(), rowBytes: width * 8,
                           bounds: scene.extent, format: .RGBAh, colorSpace: SceneDecoder.linear)
            let samples = input.contents().bindMemory(to: SIMD4<UInt16>.self, capacity: pixels)
            var outside = 0, nonFinite = 0, bright = 0
            for index in 0..<pixels {
                let p = samples[index]
                let r = Float(Float16(bitPattern: p.x))
                let g = Float(Float16(bitPattern: p.y))
                let b = Float(Float16(bitPattern: p.z))
                if !(r.isFinite && g.isFinite && b.isFinite) {
                    nonFinite += 1
                    samples[index] = [0, 0, 0, p.w]
                } else {
                    if min(r, g, b) < 0 { outside += 1 }
                    if max(r, g, b) >= 1 { bright += 1 }
                }
            }
            report.clippingProxyPixels = bright
            report.outOfGamutPixels = outside
            report.nonFinitePixels = nonFinite
            var balance: Float = 0
            if let balanceOverride {
                balance = balanceOverride
            } else if frame.input != .chart, settings.autoBalance ?? true {
                var luminance: [Float] = []
                let strideSize = max(1, min(width, height) / 55)
                for y in stride(from: height / 8, to: height - height / 8, by: strideSize) {
                    for x in stride(from: width / 8, to: width - width / 8, by: strideSize) {
                        let p = samples[y * width + x]
                        luminance.append(0.2126 * Float(Float16(bitPattern: p.x))
                                         + 0.7152 * Float(Float16(bitPattern: p.y))
                                         + 0.0722 * Float(Float16(bitPattern: p.z)))
                    }
                }
                // ProRAW's HDR scene values can contain more highlight headroom;
                // meter the same central midtone target with a wider compensation range.
                balance = SceneBalance.correction(for: luminance, maximumBrightening: frame.input == .proRAW ? 4 : 1.65)
            }
            report.automaticBalanceEV = balance
            if checkpoints {
                report.stages["Decoding sensor"] = Date().timeIntervalSince(start)
                let preview = SceneDecoder.frame(scene, maxLongSide: 960)
                if let jpeg = context.jpegRepresentation(of: preview, colorSpace: SceneDecoder.display) {
                    try jpeg.write(to: run.appending(path: "linear.jpg"), options: .atomic)
                }
            }
            let stock = frame.stock
            func vector(_ values: [Float]) -> SIMD4<Float> { [values[0], values[1], values[2], 0] }
            // Sensor ISO is recorded in the recipe. Its gain is already reflected in decoded scene values.
            let scale = exp2(settings.push)
            let spectrum = tables.spectrum
            let calibration = tables.calibration
            let correction = calibration.colorCorrection
            let scanChroma = stock.scanChroma ?? []
            func column(_ value: SIMD3<Float>) -> SIMD4<Float> { [value.x, value.y, value.z, 0] }
            func table<T>(_ values: [T]) throws -> any MTLBuffer {
                try values.withUnsafeBytes { bytes in
                    let storage = try buffer(bytes.count)
                    guard let address = bytes.baseAddress else { throw FilmError.message("Empty film calibration table.") }
                    storage.contents().copyMemory(from: address, byteCount: bytes.count)
                    return storage
                }
            }
            let bandBuffer = try table(spectrum.bands)
            let coverageBuffer = try table(tables.coverage)
            report.spectralBands = spectrum.bands.count
            report.emulsionPopulationCount = stock.silver ? 2 : 6
            let rendering = stock.rendering ?? .standard
            let reciprocity = stock.reciprocityGains(seconds: frame.capture.seconds)
            report.reciprocityGains = [reciprocity.x, reciprocity.y, reciprocity.z]
            let sensitivity = vector(stock.sensitivity) * SIMD4(reciprocity.x, reciprocity.y, reciprocity.z, 0)
            let cells = UInt64(pixels) * (stock.silver ? 1 : 3)
            report.crystalEvaluations = settings.quality == .literal ? stock.crystals : min(stock.crystals, cells * 64)
            var uniforms = Uniforms(
                geometry: [UInt32(width), UInt32(height), seed, 0],
                flags: [0, stock.reverse ? 1 : 0, stock.silver ? 1 : 0, settings.quality == .literal ? 1 : 0],
                population: [UInt32(stock.crystals / cells), UInt32(stock.crystals % cells), UInt32(max(width, height)), 0],
                transport: [stock.baseMicrons, stock.index, stock.backing, scale],
                bath: [stock.fog, settings.time, settings.temperature, settings.agitation],
                attenuation: vector(stock.attenuation), sensitivity: sensitivity,
                returnGain: vector(stock.returnGain), spread: vector(stock.sigma),
                scanFog: vector(calibration.fog), scanShadow: vector(calibration.shadow),
                scanLowerMid: vector(calibration.lowerMid), scanMiddle: vector(calibration.middle),
                scanHighlight: vector(calibration.highlight), scanWhite: vector(calibration.white),
                emulsion: [rendering.cloudMix, rendering.dyeCrossover, rendering.grainSpread,
                           stock.cloudRadiusMicrons * Float(max(width, height)) / 36_000],
                printLevels: [rendering.printLevels[0], rendering.printLevels[1],
                              rendering.printLevels[2], rendering.printLevels[3]],
                printBalance: SIMD4(rendering.printBalance[0], rendering.printBalance[1],
                                    rendering.printBalance[2], settings.blackLevel),
                scanAdjustment: [balance + (settings.brightnessEV ?? 0), settings.scanContrast ?? 0,
                                 spectrum.dyeDensityPower, rendering.smoothPrintCurve == true ? 1 : 0],
                colorRed: SIMD4(correction.columns.0.x, correction.columns.0.y, correction.columns.0.z,
                                rendering.printChroma ?? 1), colorGreen: column(correction.columns.1),
                colorBlue: column(correction.columns.2),
                scanChroma: scanChroma.count == 4 ? [scanChroma[0], scanChroma[1], scanChroma[2], scanChroma[3]] : .zero,
                printSlope0: calibration.printSlopes[0], printSlope1: calibration.printSlopes[1],
                printSlope2: calibration.printSlopes[2], printSlope3: calibration.printSlopes[3],
                printSlope4: calibration.printSlopes[4], printSlope5: calibration.printSlopes[5])
            let dyeURL = run.appending(path: "dye.bin")
            let exposureURL = run.appending(path: "exposure.bin")
            if tiled {
                let stripeInput = try buffer(stripeCapacity * 8)
                let stripeExposure = try buffer(stripeCapacity * 8)
                let stripeNegative = try buffer(stripeCapacity * 4)
                let stripeScan = try buffer(stripeCapacity * 4)
                let stages: [(String, String, [any MTLBuffer])] = [
                    ("spreadAcross", "Spreading 16 wavelength bands", [stripeInput, scratch, bandBuffer]),
                    ("expose", "Exposing emulsion", [stripeInput, scratch, stripeExposure, bandBuffer]),
                    ("develop", "Developing fast and slow grains", [stripeExposure, scratch, coverageBuffer]),
                    ("fixAndScan", "Diffusing dye and scanning", [scratch, stripeNegative, stripeScan, bandBuffer])
                ]
                let rowTile = 16
                let stripes = (height + stripeRows - 1) / stripeRows
                var total = 0
                for startRow in stride(from: 0, to: height, by: stripeRows) {
                    let localHeight = min(height, startRow + stripeRows + halo) - max(0, startRow - halo)
                    total += stages.count * ((localHeight + rowTile - 1) / rowTile)
                }
                var done = 0
                for (stripe, startRow) in stride(from: 0, to: height, by: stripeRows).enumerated() {
                    let first = max(0, startRow - halo)
                    let end = min(height, startRow + stripeRows + halo)
                    let localHeight = end - first
                    let rows = min(stripeRows, height - startRow)
                    let firstPixel = first * width
                    let cropPixel = (startRow - first) * width
                    let outputPixel = startRow * width
                    stripeInput.contents().copyMemory(from: input.contents().advanced(by: firstPixel * 8),
                                                       byteCount: localHeight * width * 8)
                    uniforms.geometry.y = UInt32(localHeight)
                    uniforms.geometry.w = UInt32(first)
                    for (name, title, bindings) in stages {
                        guard let pipeline = pipelines[name] else { throw FilmError.message("Kernel unavailable.") }
                        let began = Date()
                        for row in stride(from: 0, to: localHeight, by: rowTile) {
                            try Task.checkCancellation()
                            let thermal = ProcessInfo.processInfo.thermalState
                            if report.thermals.last != Thermal.label { report.thermals.append(Thermal.label) }
                            if thermal == .critical || (thermal == .serious && !settings.overrideThermal) { throw DevelopmentPause.hot }
                            await progress(.init(stage: "\(title) · strip \(stripe + 1)/\(stripes)",
                                                 tiles: done, total: total, tileHeight: rowTile,
                                                 elapsed: Date().timeIntervalSince(start)))
                            guard let command = commands.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
                                throw FilmError.message("Could not start a compute tile.")
                            }
                            encoder.setComputePipelineState(pipeline)
                            for (binding, value) in bindings.enumerated() { encoder.setBuffer(value, offset: 0, index: binding) }
                            uniforms.flags.x = UInt32(row)
                            encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: bindings.count)
                            encoder.dispatchThreads(MTLSize(width: width, height: min(rowTile, localHeight - row), depth: 1),
                                                    threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
                            encoder.endEncoding()
                            command.commit()
                            await command.completed()
                            if let error = command.error { throw error }
                            done += 1
                        }
                        report.stages[title, default: 0] += Date().timeIntervalSince(began)
                    }
                    for (source, destination, bytes) in [(stripeExposure, exposed, 8), (stripeNegative, negative, 4), (stripeScan, scan, 4)] {
                        destination.contents().advanced(by: outputPixel * bytes)
                            .copyMemory(from: source.contents().advanced(by: cropPixel * bytes), byteCount: rows * width * bytes)
                    }
                    if checkpoints { try Self.writeReport(report, to: reportURL) }
                }
                // Store the full exposure for the microscope; stripe-local intermediates
                // are discarded and a paused full-resolution run restarts safely.
                if checkpoints {
                    try Data(bytesNoCopy: exposed.contents(), count: exposed.length, deallocator: .none)
                        .write(to: exposureURL, options: .atomic)
                }
            } else {
                let stages: [(kernel: String, title: String, buffers: [any MTLBuffer],
                              checkpoint: (URL, any MTLBuffer)?)] = [
                    ("spreadAcross", "Spreading 16 wavelength bands", [input, scratch, bandBuffer], nil),
                    ("expose", "Exposing emulsion", [input, scratch, exposed, bandBuffer], (exposureURL, exposed)),
                    ("develop", "Developing fast and slow grains", [exposed, scratch, coverageBuffer], (dyeURL, scratch)),
                    ("fixAndScan", "Diffusing dye and scanning", [scratch, negative, scan, bandBuffer], nil)
                ]
                let tileRows = ProcessInfo.processInfo.thermalState == .nominal ? 32 : 12
                let tilesPerStage = (height + tileRows - 1) / tileRows
                let total = 1 + stages.count * tilesPerStage
                var done = 1
                func restore(_ url: URL, into buffer: any MTLBuffer) -> Bool {
                    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                          data.count == buffer.length else { return false }
                    data.copyBytes(to: buffer.contents().assumingMemoryBound(to: UInt8.self), count: data.count)
                    return true
                }
                let hasExposure = checkpoints && restore(exposureURL, into: exposed)
                let hasDye = hasExposure && restore(dyeURL, into: scratch)

                for (index, stage) in stages.enumerated() {
                    if (index < 2 && hasExposure) || (index == 2 && hasDye) {
                        done += tilesPerStage
                        continue
                    }
                    let stageStart = Date()
                    guard let pipeline = pipelines[stage.kernel] else { throw FilmError.message("Kernel unavailable.") }
                    for row in stride(from: 0, to: height, by: tileRows) {
                        try Task.checkCancellation()
                        let thermal = ProcessInfo.processInfo.thermalState
                        if report.thermals.last != Thermal.label { report.thermals.append(Thermal.label) }
                        if thermal == .critical || (thermal == .serious && !settings.overrideThermal) {
                            throw DevelopmentPause.hot
                        }
                        await progress(.init(stage: stage.title, tiles: done, total: total, tileHeight: tileRows,
                                             elapsed: Date().timeIntervalSince(start)))
                        guard let command = commands.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
                            throw FilmError.message("Could not start a compute tile.")
                        }
                        encoder.setComputePipelineState(pipeline)
                        for (binding, value) in stage.buffers.enumerated() { encoder.setBuffer(value, offset: 0, index: binding) }
                        uniforms.flags.x = UInt32(row)
                        encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: stage.buffers.count)
                        encoder.dispatchThreads(MTLSize(width: width, height: min(tileRows, height - row), depth: 1),
                                                threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth,
                                                                              height: 1, depth: 1))
                        encoder.endEncoding()
                        command.commit()
                        await command.completed()
                        if let error = command.error { throw error }
                        done += 1
                    }
                    if checkpoints, let (checkpoint, output) = stage.checkpoint {
                        try Data(bytesNoCopy: output.contents(), count: output.length, deallocator: .none)
                            .write(to: checkpoint, options: .atomic)
                    }
                    if checkpoints {
                        report.stages[stage.title] = Date().timeIntervalSince(stageStart)
                        try Self.writeReport(report, to: reportURL)
                    } else {
                        report.stages[stage.title, default: 0] += Date().timeIntervalSince(stageStart)
                    }
                }
            }
            return Developed(scan: scan, negative: negative, width: width, height: height)
        }
    }

    static func writeReport(_ report: Report, to url: URL) throws {
        try writeJSON(report, to: url)
    }

    private static func writeJSON(_ value: some Encodable, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private static func sourceProperties(_ url: URL) -> [String: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return [:] }
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
    }

    private static let originalDateKey = kCGImagePropertyExifDateTimeOriginal as String
    private static let originalOffsetKey = "OffsetTimeOriginal"

    private static func exifDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }

    nonisolated static func captureDate(for frame: Frame, source: URL) -> Date? {
        let properties = sourceProperties(frame.input == .hdr ? source.deletingLastPathComponent().appending(path: HDRBracket.filename(1)) : source)
        let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        if let original = exif[originalDateKey] as? String {
            let formatter = exifDateFormatter()
            if let offset = exif[originalOffsetKey] as? String {
                formatter.dateFormat += "XXXXX"
                if let date = formatter.date(from: original + offset) { return date }
                formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
            }
            if let date = formatter.date(from: original) { return date }
        }
        return frame.input == .imported ? nil : frame.date
    }

    private static func exportMetadata(for frame: Frame, source: URL) -> [String: Any] {
        var tiff: [String: Any] = [kCGImagePropertyTIFFSoftware as String: "Silverline"]
        var result: [String: Any] = [
            kCGImagePropertyOrientation as String: CGImagePropertyOrientation.up.rawValue,
            kCGImagePropertyTIFFDictionary as String: tiff
        ]
        guard frame.input != .chart, frame.input != .multiple else { return result }
        let properties = sourceProperties(frame.input == .hdr ? source.deletingLastPathComponent().appending(path: HDRBracket.filename(1)) : source)
        let sourceTIFF = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        let sourceEXIF = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        for field in [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFArtist,
                      kCGImagePropertyTIFFCopyright] {
            tiff[field as String] = sourceTIFF[field as String]
        }
        let fields = [kCGImagePropertyExifExposureTime, kCGImagePropertyExifFNumber,
                      kCGImagePropertyExifISOSpeedRatings, kCGImagePropertyExifExposureBiasValue,
                      kCGImagePropertyExifFocalLength, kCGImagePropertyExifFocalLenIn35mmFilm,
                      kCGImagePropertyExifLensMake, kCGImagePropertyExifLensModel,
                      kCGImagePropertyExifLensSpecification, kCGImagePropertyExifDateTimeOriginal,
                      kCGImagePropertyExifDigitalZoomRatio]
        var exif: [String: Any] = [:]
        for field in fields { exif[field as String] = sourceEXIF[field as String] }
        if exif[originalDateKey] != nil {
            exif[originalOffsetKey] = sourceEXIF[originalOffsetKey]
            exif[kCGImagePropertyExifSubsecTimeOriginal as String] = sourceEXIF[kCGImagePropertyExifSubsecTimeOriginal as String]
        } else if frame.input != .imported {
            let formatter = exifDateFormatter()
            exif[originalDateKey] = formatter.string(from: frame.date)
            formatter.dateFormat = "xxx"
            exif[originalOffsetKey] = formatter.string(from: frame.date)
        }
        if frame.input != .imported {
            let capture = frame.capture
            exif[kCGImagePropertyExifExposureTime as String] = exif[kCGImagePropertyExifExposureTime as String] ?? capture.seconds
            exif[kCGImagePropertyExifFNumber as String] = exif[kCGImagePropertyExifFNumber as String] ?? capture.aperture
            exif[kCGImagePropertyExifISOSpeedRatings as String] = exif[kCGImagePropertyExifISOSpeedRatings as String] ?? [Int(capture.iso.rounded())]
            exif[kCGImagePropertyExifFocalLength as String] = exif[kCGImagePropertyExifFocalLength as String] ?? capture.focalLength
            exif[kCGImagePropertyExifLensModel as String] = exif[kCGImagePropertyExifLensModel as String] ?? capture.lens
        }
        if let zoom = frame.capture.digitalZoomFactor {
            exif[kCGImagePropertyExifDigitalZoomRatio as String] = zoom
        }
        result[kCGImagePropertyTIFFDictionary as String] = tiff
        result[kCGImagePropertyExifDictionary as String] = exif
        if let gps = properties[kCGImagePropertyGPSDictionary as String] {
            result[kCGImagePropertyGPSDictionary as String] = gps
        }
        return result
    }

    private static func encode(_ buffer: any MTLBuffer, width: Int, height: Int, type: UTType, to url: URL, metadata: [String: Any],
                               identity: ExportIdentity) throws {
        let graphics = CGContext(data: buffer.contents(), width: width, height: height, bitsPerComponent: 8,
                                 bytesPerRow: width * 4, space: SceneDecoder.display,
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        let temporary = url.deletingLastPathComponent().appending(path: "." + url.lastPathComponent + ".tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let image = graphics?.makeImage(),
              let destination = CGImageDestinationCreateWithURL(temporary as CFURL, type.identifier as CFString, 1, nil) else {
            throw FilmError.message("Could not create a \(type.identifier) export.")
        }
        var metadata = metadata
        var exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        exif[kCGImagePropertyExifImageUniqueID as String] = identity.imageID(for: url.lastPathComponent)
        metadata[kCGImagePropertyExifDictionary as String] = exif
        CGImageDestinationAddImageAndMetadata(destination, image, identity.xmp(for: url.lastPathComponent), metadata as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw FilmError.message("Image export failed.") }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }
}

/// Tells apart the files of different developments, which share a capture date and camera
/// settings, so photo services don't take one for a copy of another. XMP's original document
/// ID still names the frame they all came from.
struct ExportIdentity: Sendable {
    let frame, run: UUID
    static let movieKey = AVMetadataIdentifier(rawValue: "mdta/app.silverline.development")

    /// 32 hexadecimal digits, as EXIF requires. Each file of a development has its own.
    func imageID(for file: String) -> String {
        SHA256.hash(data: Data("\(run.uuidString)/\(file)".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func xmp(for file: String) -> CGImageMetadata {
        let metadata = CGImageMetadataCreateMutable()
        CGImageMetadataRegisterNamespaceForPrefix(metadata, "http://ns.adobe.com/xap/1.0/mm/" as CFString, "xmpMM" as CFString, nil)
        for (name, value) in [("DocumentID", "xmp.did:" + imageID(for: file)), ("InstanceID", "xmp.iid:" + imageID(for: file)),
                              ("OriginalDocumentID", "xmp.did:" + frame.uuidString.lowercased())] {
            CGImageMetadataSetValueWithPath(metadata, nil, "xmpMM:\(name)" as CFString, value as CFString)
        }
        return metadata
    }

    var movie: [AVMetadataItem] {
        let item = AVMutableMetadataItem()
        item.identifier = Self.movieKey
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        item.value = run.uuidString as NSString
        return [item]
    }

    /// The name a development's file is shared or saved under, such as Silverline-1A2B3C4D-5E6F7A8B.heic.
    /// A turned copy has a name of its own too.
    func filename(for file: String, turns: Int = 0) -> String {
        let name = file as NSString
        // A film and its first frame need different names, or they could be paired as a Live Photo.
        let kind = name.deletingPathExtension == "scan" ? "" : "-" + name.deletingPathExtension
        return "Silverline-\(frame.uuidString.prefix(8))-\(run.uuidString.prefix(8))\(kind)\(turns == 0 ? "" : "-r\(turns * 90)").\(name.pathExtension)"
    }
}

/// Turns pictures and films clockwise in 90° steps by editing their orientation, which leaves
/// the picture itself as it was encoded.
enum FileRotation {
    /// Turns a frame's files together. `stage` is an empty folder on the same volume. Every new
    /// file is finished there first, and if one can't take its place the old ones come back.
    /// Returns whether the originals were turned. An original without an editable orientation
    /// is left alone, and doesn't stop the developed files from turning.
    @discardableResult
    static func turn(_ urls: [URL], by turns: Int, originals: [URL] = [], originalsBy originalTurns: Int = 0, stage: URL) throws -> Bool {
        let files = FileManager.default
        try files.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: stage) }
        func staged(_ urls: [URL], by turns: Int, _ name: String) throws -> [(new: URL, old: URL)] {
            guard turns & 3 != 0 else { return [] }
            return try urls.enumerated().map { index, url in
                let new = stage.appending(path: "\(name)\(index)-\(url.lastPathComponent)")
                try write(url, turnedBy: turns, to: new)
                return (new, url)
            }
        }
        var changes = try staged(urls, by: turns, "a")
        let turnedOriginals = originals.isEmpty ? nil : try? staged(originals, by: originalTurns, "b")
        changes += turnedOriginals ?? []
        // Links keep the old files until every new one is in place.
        for (index, change) in changes.enumerated() { try files.linkItem(at: change.old, to: stage.appending(path: "old\(index)")) }
        for (index, change) in changes.enumerated() where rename(change.new.path, change.old.path) != 0 {
            for done in 0..<index { rename(stage.appending(path: "old\(done)").path, changes[done].old.path) }
            throw FilmError.message("The rotated files could not be saved.")
        }
        return turnedOriginals != nil
    }

    /// The pictures and films of a finished development.
    static func files(in run: URL) -> [URL] {
        ["scan.heic", "scan.jpg", "scan.tiff", "negative.jpg", "linear.jpg", "thumbnail.jpg", "film.mov"].map { run.appending(path: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Clockwise turns an unmirrored image file asks for when shown.
    static func turns(of source: CGImageSource) -> Int { [6: 1, 3: 2, 8: 3][orientation(of: source)] ?? 0 }

    static func orientation(of source: CGImageSource) -> UInt32 {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        return (properties?[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
    }

    /// The orientation tag after more clockwise turns. Selfies start from a mirrored one.
    static func tag(_ tag: UInt32, turnedBy turns: Int) -> UInt32 {
        let next: [UInt32: UInt32] = [1: 6, 6: 3, 3: 8, 8: 1, 2: 7, 7: 4, 4: 5, 5: 2]
        return (0..<(turns & 3)).reduce(tag) { tag, _ in next[tag] ?? tag }
    }

    private static func write(_ source: URL, turnedBy turns: Int, to destination: URL) throws {
        let files = FileManager.default
        let failure = FilmError.message("\(source.lastPathComponent) could not be rotated.")
        // Copies are APFS clones, so even a long film copies at once and takes no extra space.
        switch source.pathExtension.lowercased() {
        case "mov":
            try files.copyItem(at: source, to: destination)
            if source.lastPathComponent == "Original.mov" {
                // The log recording is stored as the sensor saw it. Show it the way it develops.
                let recipe = try VideoRecipe.load(beside: source).turned(by: turns)
                try turnMovie(destination, to: Int((recipe.rotation / 90).rounded()))
            } else {
                try turnMovie(destination, by: turns)
            }
        case "json":
            // A video's calibration, which holds the angle it develops at.
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(VideoRecipe.load(beside: source).turned(by: turns)).write(to: destination)
        case "dng":
            try files.copyItem(at: source, to: destination)
            try turnDNG(destination, by: turns)
        default:
            guard let image = CGImageSourceCreateWithURL(source as CFURL, nil), let type = CGImageSourceGetType(image),
                  let output = CGImageDestinationCreateWithURL(destination as CFURL, type, 1, nil) else { throw failure }
            let tag = tag(orientation(of: image), turnedBy: turns)
            guard CGImageDestinationCopyImageSource(output, image, [kCGImageDestinationOrientation: tag] as CFDictionary, nil),
                  let result = CGImageSourceCreateWithURL(destination as CFURL, nil), orientation(of: result) == tag else { throw failure }
            // An HDR photo's gain map must come along.
            for kind in [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap]
            where CGImageSourceCopyAuxiliaryDataInfoAtIndex(image, 0, kind) != nil {
                guard CGImageSourceCopyAuxiliaryDataInfoAtIndex(result, 0, kind) != nil else { throw failure }
            }
        }
    }

    /// Changes the two bytes of a DNG that hold its orientation. Everything else stays as captured.
    private static func turnDNG(_ url: URL, by turns: Int) throws {
        let failure = FilmError.message("This DNG's orientation can't be edited.")
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        func read(_ at: UInt64, _ count: Int) throws -> [UInt8] {
            try file.seek(toOffset: at)
            guard let data = try file.read(upToCount: count), data.count == count else { throw failure }
            return [UInt8](data)
        }
        let head = try read(0, 8)
        guard head[0] == head[1], head[0] == 0x49 || head[0] == 0x4D else { throw failure }
        let little = head[0] == 0x49
        func number(_ bytes: ArraySlice<UInt8>) -> UInt64 { (little ? Array(bytes.reversed()) : Array(bytes)).reduce(0) { $0 << 8 | UInt64($1) } }
        guard number(head[2..<4]) == 42 else { throw failure }
        let directory = number(head[4..<8]), count = Int(number(try read(directory, 2)[...]))
        let entries = try read(directory + 2, count * 12)
        for index in 0..<count {
            let entry = entries[(index * 12)..<(index * 12 + 12)], start = entry.startIndex
            guard number(entry[start..<start + 2]) == 274 else { continue }
            let old = UInt32(number(entry[start + 8..<start + 10]))
            guard number(entry[start + 2..<start + 4]) == 3, number(entry[start + 4..<start + 8]) == 1, (1...8).contains(old) else { throw failure }
            let new = UInt8(tag(old, turnedBy: turns))
            try file.seek(toOffset: directory + 2 + UInt64(index * 12 + 8))
            try file.write(contentsOf: Data(little ? [new, 0] : [0, new]))
            try file.synchronize()
            guard let result = CGImageSourceCreateWithURL(url as CFURL, nil), orientation(of: result) == UInt32(new) else { throw failure }
            return
        }
        throw failure
    }

    /// Sets the display matrix in the QuickTime header of the movie's picture track.
    /// Turns it `by` more steps, or `to` an exact number of them.
    private static func turnMovie(_ url: URL, by turns: Int = 0, to exact: Int? = nil) throws {
        let failure = FilmError.message("This film could not be rotated.")
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        func number(_ data: Data, _ at: Int, _ bytes: Int) -> UInt64 {
            data[(data.startIndex + at)..<(data.startIndex + at + bytes)].reduce(0) { $0 << 8 | UInt64($1) }
        }
        /// The boxes directly inside a range of the file: type, first byte of content, and end.
        func boxes(from start: UInt64, to end: UInt64) throws -> [(type: String, body: UInt64, end: UInt64)] {
            var result: [(type: String, body: UInt64, end: UInt64)] = [], at = start
            while at + 8 <= end {
                try file.seek(toOffset: at)
                guard let head = try file.read(upToCount: 16), head.count >= 8 else { throw failure }
                var size = number(head, 0, 4), header: UInt64 = 8
                if size == 1, head.count == 16 { size = number(head, 8, 8); header = 16 }
                if size == 0 { size = end - at }
                guard size >= header, size <= end - at else { throw failure }
                result.append((String(decoding: head[head.startIndex + 4..<head.startIndex + 8], as: UTF8.self), at + header, at + size))
                at += size
            }
            return result
        }
        guard let movie = try boxes(from: 0, to: length).first(where: { $0.type == "moov" }) else { throw failure }
        for track in try boxes(from: movie.body, to: movie.end) where track.type == "trak" {
            guard let header = try boxes(from: track.body, to: track.end).first(where: { $0.type == "tkhd" }) else { continue }
            try file.seek(toOffset: header.body)
            guard let data = try file.read(upToCount: Int(header.end - header.body)), data.count >= 84 else { throw failure }
            let matrix = data[data.startIndex] == 1 ? 52 : 40
            guard data.count >= matrix + 44 else { throw failure }
            // Sizes are 16.16 fixed point. Sound tracks have none.
            let width = Int32(truncatingIfNeeded: number(data, matrix + 36, 4)), height = Int32(truncatingIfNeeded: number(data, matrix + 40, 4))
            guard width > 0, height > 0 else { continue }
            let one: Int32 = 0x10000
            func value(_ index: Int) -> Int32 { Int32(truncatingIfNeeded: number(data, matrix + index * 4, 4)) }
            let current = value(0) == one ? 0 : value(1) == one ? 1 : value(0) == -one ? 2 : value(1) == -one ? 3 : -1
            guard current >= 0 else { throw failure }
            let values: [Int32] = switch (exact ?? current + turns) & 3 {
            case 1: [0, one, 0, -one, 0, 0, height, 0, 0x4000_0000]
            case 2: [-one, 0, 0, 0, -one, 0, width, height, 0x4000_0000]
            case 3: [0, -one, 0, one, 0, 0, 0, width, 0x4000_0000]
            default: [one, 0, 0, 0, one, 0, 0, 0, 0x4000_0000]
            }
            try file.seek(toOffset: header.body + UInt64(matrix))
            try file.write(contentsOf: values.reduce(into: Data()) { data, value in withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } })
            return
        }
        throw failure
    }
}

enum DevelopmentPause: LocalizedError {
    case hot
    var errorDescription: String? { "Development paused because the device is too warm." }
}

// MARK: - Video

extension Developer {
    private struct VideoInput: Sendable {
        let index: Int
        let time, duration: CMTime
        let scene: CIImage
    }

    private struct VideoOutput: Sendable {
        let input: VideoInput
        let developed: Developed
        let report: Report
    }

    static var defaultVideoConcurrency: Int {
        let memory = ProcessInfo.processInfo.physicalMemory
        if memory >= 10_000_000_000 { return 3 }
        if memory >= 6_000_000_000 { return 2 }
        return 1
    }

    /// Develops Bayer log frames through the emulsion model and writes ordered HEVC
    /// with original audio. Exposure balance is fixed by the first frame.
    func renderVideo(frame: Frame, directory: URL, run: URL, settings: Settings, report: Report,
                     sourceOverride: URL? = nil, maxFrames: Int? = nil,
                     concurrency: Int = Developer.defaultVideoConcurrency, verifyPixels: Bool = false,
                     progress: @Sendable (DevelopmentProgress) async -> Void) async throws -> Report {
        var report = report
        let start = Date()
        let reportURL = run.appending(path: "report.json")
        let movieURL = run.appending(path: "film.mov")
        let pictureURL = run.appending(path: "film-picture.mov")
        let context = CIContext(options: [.workingColorSpace: SceneDecoder.linear, .cacheIntermediates: false])
        var film: FilmMovieWriter?
        var decoding: Task<VideoInput, Error>?
        var developing: [Task<VideoOutput, Error>] = []
        var writing: Task<Void, Error>?
        do {
            if !frame.stock.isNeutral { _ = try initialize() }
            let original = sourceOverride ?? frame.original(in: directory)
            let recipe = try VideoRecipe.load(beside: original)
            let asset = AVURLAsset(url: original)
            guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                throw FilmError.message("The original video has no picture track.")
            }
            let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
            let reader = try AVAssetReader(asset: asset)
            let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: VideoLog.pixelFormat
            ])
            videoOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(videoOutput) else { throw FilmError.message("The original video cannot be read.") }
            reader.add(videoOutput)
            let total = max(1, min(maxFrames ?? Int.max, recipe.frames > 0 ? recipe.frames : Int.max))
            var stabilization: VideoStabilization?
            if settings.videoStabilizationEnabled {
                await progress(.init(stage: "Analyzing camera motion", tiles: 0, total: total,
                                     tileHeight: 0, elapsed: Date().timeIntervalSince(start)))
                stabilization = try await VideoStabilization.analyze(movie: original, recipe: recipe,
                    digitalZoom: recipe.widestZoom(initial: frame.capture.digitalZoomFactor ?? 1), shutter: frame.capture.seconds, frameLimit: total) { analyzed in
                    await progress(.init(stage: "Analyzing camera motion", tiles: analyzed, total: total,
                                         tileHeight: 0, elapsed: Date().timeIntervalSince(start)))
                }
                if let stabilization {
                    report.stages["Stabilization crop"] = stabilization.zoom
                    report.stages["Gyroscope motion frames"] = Double(stabilization.gyroFrames)
                    report.stages["Image registration frames"] = Double(stabilization.imageFrames)
                    if let lead = stabilization.lead { report.stages["Gyroscope lead milliseconds"] = lead * 1000 }
                    if let readout = stabilization.readout { report.stages["Sensor readout milliseconds"] = readout * 1000 }
                }
            }
            guard reader.startReading() else {
                throw reader.error ?? FilmError.message("The original video cannot be read.")
            }
            let tables = frame.stock.isNeutral ? nil : FilmTables(stock: frame.stock, settings: settings)
            var balance: Float? = settings.autoBalance == false ? 0 : nil
            var firstTime: CMTime?
            var lastTime = CMTime.zero
            var frameDuration = CMTime(value: 1, timescale: CMTimeScale(VideoLog.frameRate))
            try? FileManager.default.removeItem(at: movieURL)
            try? FileManager.default.removeItem(at: pictureURL)

            // Bound in-flight work: a decoded lookahead frame, at most `depth` emulsion
            // renders, and one ordered encoder append. The first frame establishes balance.
            let depth = max(1, min(3, concurrency))
            let pipelined = concurrency > 0
            var index = 0, readIndex = 0
            var pixelDigests: [String] = []
            var template = report
            template.stages = [:]
            template.thermals = []
            let frameTemplate = template
            let initialZoom = frame.capture.digitalZoomFactor ?? 1
            let zoom = recipe.widestZoom(initial: initialZoom)
            let zooming = recipe.zooms?.isEmpty == false
            var clipStart: CMTime?
            let stabilizationPlan = stabilization
            func readNext() -> Task<VideoInput, Error>? {
                guard readIndex < total else { return nil }
                while let sample = videoOutput.copyNextSampleBuffer() {
                    guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
                    let position = readIndex
                    let time = CMSampleBufferGetPresentationTimeStamp(sample)
                    let duration = CMSampleBufferGetDuration(sample)
                    readIndex += 1
                    if clipStart == nil { clipStart = time }
                    let closer = zooming ? recipe.zoom(at: CMTimeSubtract(time, clipStart ?? time).seconds, initial: initialZoom) / zoom : nil
                    // The decoder owns a retained pixel buffer until it has copied the
                    // scene into independent linear storage. It never writes the buffer.
                    nonisolated(unsafe) let retained = pixels
                    return Task.detached {
                        try Task.checkCancellation()
                        let scene = try LogVideoDecoder.filmScene(retained, recipe: recipe, zoom: zoom, closer: closer,
                                                                  stabilization: stabilizationPlan, at: position, settings: settings)
                        return VideoInput(index: position, time: time, duration: duration, scene: scene)
                    }
                }
                return nil
            }

            func waitForWriter(_ pending: Task<Void, Error>?) async throws {
                guard let pending else { return }
                try await withTaskCancellationHandler { try await pending.value } onCancel: { pending.cancel() }
            }

            let processingStart = Date()
            decoding = readNext()
            while decoding != nil || !developing.isEmpty {
                try Task.checkCancellation()
                while developing.count < depth, let next = decoding {
                    let input = try await withTaskCancellationHandler { try await next.value } onCancel: { next.cancel() }
                    decoding = pipelined ? readNext() : nil
                    let fixedBalance = balance
                    let seed = input.index == 0 ? frame.seed : CrystalGrid.hash(frame.seed ^ (UInt32(truncatingIfNeeded: input.index) &* 0x9e37_79b9))
                    developing.append(Task {
                        var frameReport = frameTemplate
                        let developed = try await develop(scene: input.scene, frame: frame, seed: seed, settings: settings,
                            tables: tables, balanceOverride: fixedBalance, run: run, report: &frameReport, checkpoints: false,
                            context: context, start: Date(), progress: { _ in })
                        return VideoOutput(input: input, developed: developed, report: frameReport)
                    })
                    if index == 0 || !pipelined { break }
                }
                guard let next = developing.first else { break }
                await progress(.init(stage: "Developing frame \(index + 1) of \(total)", tiles: index, total: total,
                                     tileHeight: 0, elapsed: Date().timeIntervalSince(start)))
                let item = try await withTaskCancellationHandler { try await next.value } onCancel: { next.cancel() }
                developing.removeFirst()
                let input = item.input, developed = item.developed
                if balance == nil { balance = item.report.automaticBalanceEV ?? 0 }
                let accumulated = report.stages.merging(item.report.stages, uniquingKeysWith: +)
                let thermals = report.thermals + item.report.thermals.filter { !report.thermals.contains($0) }
                report = item.report
                report.stages = accumulated
                report.thermals = thermals
                let time = input.time
                if input.duration.isNumeric, input.duration.seconds > 0 { frameDuration = input.duration }
                lastTime = time
                if index == 0 {
                    firstTime = time
                    let metadata = Self.exportMetadata(for: frame, source: original)
                    let identity = ExportIdentity(frame: frame.id, run: report.id)
                    try Self.encode(developed.scan, width: developed.width, height: developed.height, type: .heic,
                                    to: run.appending(path: "scan.heic"), metadata: metadata, identity: identity)
                    try Self.encode(developed.scan, width: developed.width, height: developed.height, type: .jpeg,
                                    to: run.appending(path: "scan.jpg"), metadata: metadata, identity: identity)
                    if let negative = developed.negative {
                        try Self.encode(negative, width: developed.width, height: developed.height, type: .jpeg,
                                        to: run.appending(path: "negative.jpg"), metadata: metadata, identity: identity)
                    }
                    if let jpeg = context.jpegRepresentation(of: SceneDecoder.frame(input.scene, maxLongSide: 960), colorSpace: SceneDecoder.display) {
                        try jpeg.write(to: run.appending(path: "linear.jpg"), options: .atomic)
                    }
                    film = try FilmMovieWriter(url: audioTrack == nil ? movieURL : pictureURL,
                                               width: developed.width, height: developed.height,
                                               frameRate: recipe.frameRate, start: time, metadata: identity.movie)
                }
                if verifyPixels {
                    let bytes = Data(bytesNoCopy: developed.scan.contents(), count: developed.width * developed.height * 4, deallocator: .none)
                    pixelDigests.append(SHA256.hash(data: bytes).description)
                }
                guard let film else { throw FilmError.message("The developed film could not be written.") }
                // Wait for the previous append so encoding order and timestamps remain exact.
                try await waitForWriter(writing)
                writing = Task {
                    try await film.append(developed.scan, width: developed.width, height: developed.height, at: time)
                }
                if !pipelined {
                    try await waitForWriter(writing)
                    writing = nil
                    decoding = readNext()
                }
                index += 1
            }
            try await waitForWriter(writing)
            writing = nil
            if verifyPixels { try Self.writeJSON(pixelDigests, to: run.appending(path: "video-pixel-digests.json")) }
            report.stages["Video frame processing seconds"] = Date().timeIntervalSince(processingStart)
            report.stages["Concurrent development frames"] = Double(depth)
            try Task.checkCancellation()
            guard reader.status != .failed else {
                throw reader.error ?? FilmError.message("The original video stopped decoding.")
            }
            guard index > 0, let film else { throw FilmError.message("The original video contains no frames.") }
            if recipe.frames > 0, index != total {
                throw FilmError.message("The original video ended early (\(index) of \(total) frames).")
            }
            let end = CMTimeAdd(lastTime, frameDuration)
            try await film.finish(at: end)
            reader.cancelReading()
            if let audioTrack, let firstTime {
                await progress(.init(stage: "Adding original audio", tiles: index, total: total,
                                     tileHeight: 0, elapsed: Date().timeIntervalSince(start)))
                try await Self.muxAudio(audioTrack, from: firstTime, through: end,
                                        picture: pictureURL, destination: movieURL,
                                        metadata: ExportIdentity(frame: frame.id, run: report.id).movie)
                try? FileManager.default.removeItem(at: pictureURL)
            }
            report.stages["Frames developed"] = Double(index)
            report.stages["Total seconds"] = Date().timeIntervalSince(start)
            try Self.writeJSON(Recipe(seed: frame.seed, stock: frame.stock, settings: settings,
                                      capture: frame.capture, input: frame.input, engine: Self.revision),
                               to: run.appending(path: "recipe.json"))
            try Self.writeReport(report, to: reportURL)
            return report
        } catch {
            decoding?.cancel()
            developing.forEach { $0.cancel() }
            writing?.cancel()
            _ = await decoding?.result
            for pending in developing { _ = await pending.result }
            _ = await writing?.result
            film?.cancel()
            try? FileManager.default.removeItem(at: pictureURL)
            try? FileManager.default.removeItem(at: movieURL)
            report.error = error.localizedDescription
            try? Self.writeReport(report, to: reportURL)
            throw error
        }
    }

    /// Develops only a video's first frame, to judge the stock and settings before committing to the
    /// whole clip. It matches the film's first frame except for stabilization, which needs every frame.
    func previewVideo(frame: Frame, directory: URL, settings: Settings, to url: URL, sourceOverride: URL? = nil) async throws {
        let original = sourceOverride ?? frame.original(in: directory)
        let recipe = try VideoRecipe.load(beside: original).turned(by: frame.developmentTurns)
        let initialZoom = frame.capture.digitalZoomFactor ?? 1
        let zoom = recipe.widestZoom(initial: initialZoom)
        let closer = recipe.zooms?.isEmpty == false ? recipe.zoom(at: 0, initial: initialZoom) / zoom : nil
        let scene = try await LogVideoDecoder.firstFrame(of: original) {
            try LogVideoDecoder.filmScene($0, recipe: recipe, zoom: zoom, closer: closer, stabilization: nil, at: 0, settings: settings)
        }
        try Task.checkCancellation()
        var report = Report(id: UUID(), frame: frame.id, stock: frame.stock, seed: frame.seed, input: frame.input,
                            capture: frame.capture, settings: settings, engine: Self.revision, appVersion: "", os: "")
        let developed = try await develop(scene: scene, frame: frame, seed: frame.seed, settings: settings,
                                          tables: frame.stock.isNeutral ? nil : FilmTables(stock: frame.stock, settings: settings),
                                          balanceOverride: settings.autoBalance == false ? 0 : nil,
                                          run: url.deletingLastPathComponent(), report: &report, checkpoints: false,
                                          context: CIContext(options: [.workingColorSpace: SceneDecoder.linear, .cacheIntermediates: false]),
                                          start: Date(), progress: { _ in })
        try Task.checkCancellation()
        try Self.encode(developed.scan, width: developed.width, height: developed.height, type: .jpeg, to: url,
                        metadata: [:], identity: ExportIdentity(frame: frame.id, run: report.id))
    }

    /// A separate passthrough mux avoids relying on the encoder and audio reader
    /// to make progress in lockstep. Source timestamps preserve A/V sync.
    private static func muxAudio(_ audio: AVAssetTrack, from start: CMTime, through end: CMTime,
                                 picture: URL, destination: URL, metadata: [AVMetadataItem]) async throws {
        let source = AVURLAsset(url: picture)
        guard let video = try await source.loadTracks(withMediaType: .video).first else {
            throw FilmError.message("The developed film has no picture track.")
        }
        let composition = AVMutableComposition()
        guard let pictureTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw FilmError.message("The developed film could not be assembled.")
        }
        let videoRange = try await video.load(.timeRange)
        try pictureTrack.insertTimeRange(videoRange, of: video, at: .zero)
        let requested = CMTimeRange(start: start, end: end)
        let audioRange = CMTimeRangeGetIntersection(try await audio.load(.timeRange), otherRange: requested)
        if audioRange.isValid, !audioRange.isEmpty {
            guard let soundTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw FilmError.message("The original audio could not be assembled.")
            }
            try soundTrack.insertTimeRange(audioRange, of: audio, at: CMTimeSubtract(audioRange.start, start))
        }
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw FilmError.message("The developed film could not be exported.")
        }
        try Task.checkCancellation()
        exporter.metadata = metadata
        try await exporter.export(to: destination, as: .mov)
        try Task.checkCancellation()
    }
}

/// Writes developed picture frames to HEVC.
final class FilmMovieWriter: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    init(url: URL, width: Int, height: Int, frameRate: Double, start: CMTime, metadata: [AVMetadataItem]) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.metadata = metadata
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 40_000_000,
                                              AVVideoExpectedSourceFrameRateKey: frameRate],
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        ])
        video.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(video) else { throw FilmError.message("The film encoder is unavailable.") }
        writer.add(video)
        guard writer.startWriting() else { throw writer.error ?? FilmError.message("The developed film could not be started.") }
        writer.startSession(atSourceTime: start)
    }

    private func waitUntilReady() async throws {
        let deadline = Date().addingTimeInterval(30)
        while !video.isReadyForMoreMediaData {
            guard writer.status == .writing else {
                throw writer.error ?? FilmError.message("The developed film stopped writing.")
            }
            guard Date() < deadline else {
                throw FilmError.message("The video encoder stopped accepting frames.")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func append(_ scan: any MTLBuffer, width: Int, height: Int, at time: CMTime) async throws {
        try Task.checkCancellation()
        try await waitUntilReady()
        try Task.checkCancellation()
        guard let pool = adaptor.pixelBufferPool else {
            throw writer.error ?? FilmError.message("The video encoder pixel buffer pool is unavailable (writer status \(writer.status.rawValue)).")
        }
        var target: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target) == kCVReturnSuccess, let target else {
            throw FilmError.message("There is insufficient memory to write the developed film.")
        }
        Self.copyBGRA(from: scan, width: width, height: height, to: target)
        guard adaptor.append(target, withPresentationTime: time) else {
            throw writer.error ?? FilmError.message("A developed frame could not be written.")
        }
    }

    func finish(at end: CMTime) async throws {
        video.markAsFinished()
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? FilmError.message("The developed film could not be finished.")
        }
    }

    func cancel() { if writer.status == .writing { writer.cancelWriting() } }

    /// The scan buffer is RGBX bytes in sRGB; the encoder takes BGRA.
    private static func copyBGRA(from scan: any MTLBuffer, width: Int, height: Int, to target: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(target, [])
        defer { CVPixelBufferUnlockBaseAddress(target, []) }
        guard let base = CVPixelBufferGetBaseAddress(target) else { return }
        let row = CVPixelBufferGetBytesPerRow(target)
        let source = scan.contents().assumingMemoryBound(to: UInt32.self)
        for y in 0..<height {
            let line = (base + y * row).assumingMemoryBound(to: UInt32.self)
            for x in 0..<width {
                let rgba = source[y * width + x]
                line[x] = ((rgba & 0xff) << 16) | (rgba & 0xff00) | ((rgba >> 16) & 0xff) | 0xff00_0000
            }
        }
    }
}
