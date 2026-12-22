import CoreImage
import Foundation

@main struct NeutralCheck {
    static func main() async throws {
        let resources = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let neutral = try Stock.load(resources: resources).first(where: \.isNeutral) else {
            throw FilmError.message("Neutral stock is missing.")
        }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let developer = Developer(resources: resources)
        let context = CIContext(options: [.workingColorSpace: SceneDecoder.linear])
        let chart = SceneDecoder.chart()
        let width = Int(chart.extent.width), height = Int(chart.extent.height)
        var reference = [UInt8](repeating: 0, count: width * height * 4)
        context.render(chart, toBitmap: &reference, rowBytes: width * 4,
                       bounds: chart.extent, format: .RGBA8, colorSpace: SceneDecoder.display)

        func render(seed: UInt32, settings: Settings) async throws -> [UInt8] {
            let frame = Frame(id: UUID(), date: Date(), stock: neutral, seed: seed, input: .chart, capture: CaptureInfo())
            let runID = UUID()
            let run = frame.run(runID, in: root)
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
            let report = Report(id: runID, frame: frame.id, stock: neutral, seed: seed, input: .chart,
                                capture: frame.capture, settings: settings, engine: Developer.revision,
                                appVersion: "test", os: ProcessInfo.processInfo.operatingSystemVersionString)
            let result = try await developer.render(frame: frame, directory: root, run: run, settings: settings, report: report) { _ in }
            precondition(result.crystalEvaluations == 0 && result.spectralBands == 0)
            precondition(!FileManager.default.fileExists(atPath: run.appending(path: "negative.jpg").path))
            precondition(!FileManager.default.fileExists(atPath: run.appending(path: "exposure.bin").path))
            guard let scan = CIImage(contentsOf: run.appending(path: "scan.tiff")) else {
                throw FilmError.message("Neutral scan could not be decoded.")
            }
            precondition(Int(scan.extent.width) == width && Int(scan.extent.height) == height)
            var pixels = [UInt8](repeating: 0, count: reference.count)
            context.render(scan, toBitmap: &pixels, rowBytes: width * 4,
                           bounds: scan.extent, format: .RGBA8, colorSpace: SceneDecoder.display)
            return pixels
        }
        let first = try await render(seed: 1, settings: Settings())
        var alternate = Settings()
        alternate.quality = .equivalent
        alternate.push = 2
        alternate.time = 0.5
        alternate.temperature = 45
        alternate.agitation = 2
        let second = try await render(seed: 98765, settings: alternate)
        precondition(first == second, "Neutral scan depends on the film settings or random seed.")
        let error = zip(first, reference).map { abs(Int($0) - Int($1)) }.max() ?? 0
        precondition(error <= 1, "Neutral scan deviates from direct scene rendering by \(error) levels.")
        print("Passed: neutral rendering matches direct sRGB conversion within \(error) level(s); no grain, negative, or emulsion checkpoints.")
    }
}
