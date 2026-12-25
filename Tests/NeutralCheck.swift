import CoreImage
import Foundation
import ImageIO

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
        try await checkIdentities(neutral: neutral, developer: developer, root: root)
        print("Passed: neutral rendering matches direct sRGB conversion within \(error) level(s); no grain, negative, or emulsion checkpoints.")
    }

    /// Two developments of one photo must differ in every ID and name, and still share its date and source.
    static func checkIdentities(neutral: Stock, developer: Developer, root: URL) async throws {
        var info = CaptureInfo()
        info.lens = "Test lens"
        let frame = Frame(id: UUID(), date: Date(timeIntervalSince1970: 1_798_000_000), stock: neutral, seed: 1, input: .heic, capture: info)
        try FileManager.default.createDirectory(at: frame.folder(in: root), withIntermediateDirectories: true)
        try CIContext().writeHEIFRepresentation(of: SceneDecoder.chart(), to: frame.original(in: root), format: .RGBA8, colorSpace: SceneDecoder.display)
        let files = ["scan.heic", "scan.jpg", "scan.tiff"]
        var images = Set<String>(), documents = Set<String>(), names = Set<String>(), sources = Set<String>(), dates = Set<String>()
        for _ in 0..<2 {
            let runID = UUID(), run = frame.run(runID, in: root), identity = ExportIdentity(frame: frame.id, run: runID)
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
            let report = Report(id: runID, frame: frame.id, stock: neutral, seed: 1, input: .heic, capture: info, settings: Settings(),
                                engine: Developer.revision, appVersion: "test", os: "test")
            _ = try await developer.render(frame: frame, directory: root, run: run, settings: Settings(), report: report) { _ in }
            for file in files {
                guard let source = CGImageSourceCreateWithURL(run.appending(path: file) as CFURL, nil),
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                      let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any],
                      let image = exif[kCGImagePropertyExifImageUniqueID as String] as? String,
                      let date = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String,
                      exif[kCGImagePropertyExifLensModel as String] as? String == "Test lens",
                      let xmp = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
                      let document = CGImageMetadataCopyStringValueWithPath(xmp, nil, "xmpMM:DocumentID" as CFString) as String?,
                      let original = CGImageMetadataCopyStringValueWithPath(xmp, nil, "xmpMM:OriginalDocumentID" as CFString) as String? else {
                    throw FilmError.message("\(file) is missing its identity or capture metadata.")
                }
                precondition(image.count == 32 && image == identity.imageID(for: file))
                images.insert(image); documents.insert(document); sources.insert(original); dates.insert(date)
                names.insert(identity.filename(for: file))
            }
        }
        // Turning edits the files in place and keeps their pixels and IDs.
        let turnRun = UUID(), folder = frame.run(turnRun, in: root), turnIdentity = ExportIdentity(frame: frame.id, run: turnRun)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try await developer.render(frame: frame, directory: root, run: folder, settings: Settings(),
            report: Report(id: turnRun, frame: frame.id, stock: neutral, seed: 1, input: .heic, capture: info, settings: Settings(),
                           engine: Developer.revision, appVersion: "test", os: "test")) { _ in }
        for file in files {
            func load(_ url: URL) throws -> CIImage {
                guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { throw FilmError.message("Unreadable \(file).") }
                return image
            }
            let upright = try load(folder.appending(path: file)), w = upright.extent.width, h = upright.extent.height
            let context = CIContext()
            let flat = upright.transformed(by: .identity)
            var whole = [UInt8](repeating: 0, count: Int(w * h) * 4)
            context.render(flat, toBitmap: &whole, rowBytes: Int(w) * 4, bounds: flat.extent, format: .RGBA8, colorSpace: SceneDecoder.display)
            let still = CIImage(bitmapData: Data(whole), bytesPerRow: Int(w) * 4, size: flat.extent.size, format: .RGBA8, colorSpace: SceneDecoder.display)
            func color(_ image: CIImage, _ x: CGFloat, _ y: CGFloat) -> [Int] {
                var pixel = [UInt8](repeating: 0, count: 4)
                context.render(image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: floor(x), y: floor(y), width: 1, height: 1), format: .RGBA8, colorSpace: SceneDecoder.display)
                return pixel.prefix(3).map(Int.init)
            }
            for turns in 1...3 {
                // One more turn each time, so this also checks that turns add up.
                let turned = folder.appending(path: file)
                try FileRotation.turn([turned], by: 1, stage: root.appending(path: "stage"))
                let image = try load(turned)
                precondition(image.extent.width == (turns == 2 ? w : h) && image.extent.height == (turns == 2 ? h : w), "Turned size is wrong.")
                // CIImage counts y from the bottom. A clockwise turn moves (x, y) to (y, width - x).
                for (x, y) in [(w * 0.2, h * 0.12), (w * 0.6, h * 0.12), (w * 0.85, h * 0.9)] {
                    let place = turns == 1 ? (y, w - 1 - x) : turns == 2 ? (w - 1 - x, h - 1 - y) : (h - 1 - y, x)
                    let error = zip(color(still, x, y), color(image, place.0, place.1)).map { abs($0 - $1) }.max()!
                    precondition(error <= 12, "\(file) turned \(turns) shows the wrong picture: \(error).")
                }
                let source = CGImageSourceCreateWithURL(turned as CFURL, nil)!
                let exif = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])?[kCGImagePropertyExifDictionary as String] as? [String: Any]
                precondition(exif?[kCGImagePropertyExifImageUniqueID as String] as? String == turnIdentity.imageID(for: file), "Turning lost the image ID.")
            }
        }
        precondition(images.count == 6 && documents.count == 6 && names.count == 6, "Developments share an identity.")
        precondition(sources.count == 1 && dates.count == 1, "Developments lost their shared source or capture date.")
        print("Passed: two developments of one photo have distinct IDs and names, with the same source and capture date.", names.sorted()[0])
    }
}
