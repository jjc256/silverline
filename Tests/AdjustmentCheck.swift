import CoreImage
import Foundation

/// Checks the black point on the neutral and film paths, and the folding of
/// retired push/temperature/agitation values into exposure and development time.
@main struct AdjustmentCheck {
    static func main() async throws {
        // Older recipes fold into the controls the editor shows.
        var old = Settings()
        old.push = 1
        old.brightnessEV = 0.5
        old.temperature = 45
        old.agitation = 2
        let folded = old.editable
        precondition(folded.push == 0 && folded.brightnessEV == 1.5, "Push did not fold into exposure.")
        let rate = 1 * exp(Float(45 - 38) * 0.085) * pow(2, 0.3)
        precondition(folded.temperature == 38 && folded.agitation == 1 && abs(folded.time - min(2, rate)) < 1e-5,
                     "Temperature and agitation did not fold into development time.")
        let plain = Settings().editable
        precondition(plain.push == 0 && plain.brightnessEV == nil && plain.time == 1, "Default settings changed.")

        // Full travel is 30% in sRGB, signed.
        var level = Settings()
        precondition(level.blackLevel == 0)
        level.blackPoint = 1
        let full = level.blackLevel
        precondition(abs(full - 0.073239) < 0.0001, "Unexpected black level \(full).")
        level.blackPoint = -1
        precondition(level.blackLevel == -full)

        let resources = URL(fileURLWithPath: CommandLine.arguments[1])
        let stocks = try Stock.load(resources: resources)
        guard let neutral = stocks.first(where: \.isNeutral),
              let film = stocks.first(where: { !$0.isNeutral && !$0.silver }) else {
            throw FilmError.message("Stocks are missing.")
        }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let developer = Developer(resources: resources)
        let context = CIContext(options: [.workingColorSpace: SceneDecoder.linear])

        func render(_ stock: Stock, blackPoint: Float) async throws -> [UInt8] {
            var settings = Settings()
            settings.quality = .equivalent
            settings.blackPoint = blackPoint
            let frame = Frame(id: UUID(), date: Date(), stock: stock, seed: 7, input: .chart, capture: CaptureInfo())
            let runID = UUID()
            let run = frame.run(runID, in: root)
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
            let report = Report(id: runID, frame: frame.id, stock: stock, seed: 7, input: .chart,
                                capture: frame.capture, settings: settings, engine: Developer.revision,
                                appVersion: "test", os: ProcessInfo.processInfo.operatingSystemVersionString)
            _ = try await developer.render(frame: frame, directory: root, run: run, settings: settings, report: report) { _ in }
            guard let scan = CIImage(contentsOf: run.appending(path: "scan.tiff")) else {
                throw FilmError.message("Scan could not be decoded.")
            }
            let width = Int(scan.extent.width), height = Int(scan.extent.height)
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            context.render(scan, toBitmap: &pixels, rowBytes: width * 4,
                           bounds: scan.extent, format: .RGBA8, colorSpace: SceneDecoder.display)
            return pixels
        }
        func darkest(_ pixels: [UInt8]) -> Int {
            var result = 255
            for index in stride(from: 0, to: pixels.count, by: 4) {
                result = min(result, Int(min(pixels[index], pixels[index + 1], pixels[index + 2])))
            }
            return result
        }
        func mean(_ pixels: [UInt8]) -> Double {
            var total = 0
            for index in stride(from: 0, to: pixels.count, by: 4) { total += Int(pixels[index + 1]) }
            return Double(total) / Double(pixels.count / 4)
        }

        for stock in [neutral, film] {
            let base = try await render(stock, blackPoint: 0)
            let faded = try await render(stock, blackPoint: -1)
            let deep = try await render(stock, blackPoint: 1)
            precondition(darkest(faded) >= 74, "\(stock.name): faded black is \(darkest(faded)), expected about 77.")
            precondition(darkest(deep) <= darkest(base), "\(stock.name): deeper black point raised the darkest value.")
            precondition(mean(faded) > mean(base) && mean(deep) < mean(base),
                         "\(stock.name): black point moved the image the wrong way.")
            // Highlights stay put: full white maps to full white either way.
            let whiteBase = base.max() ?? 0, whiteDeep = deep.max() ?? 0, whiteFaded = faded.max() ?? 0
            precondition(abs(Int(whiteBase) - Int(whiteDeep)) <= 1 && abs(Int(whiteBase) - Int(whiteFaded)) <= 2,
                         "\(stock.name): black point changed the white level.")
            print("\(stock.name): darkest \(darkest(faded)) / \(darkest(base)) / \(darkest(deep)), mean green \(Int(mean(faded))) / \(Int(mean(base))) / \(Int(mean(deep)))")
        }
        print("Passed: black point lifts and deepens blacks on neutral and film scans; older recipes fold into exposure and development time.")
    }
}
