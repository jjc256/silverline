import CoreImage
import Foundation

@main struct MultipleExposureCheck {
    @MainActor static func main() throws {
        let resources = URL(fileURLWithPath: CommandLine.arguments[1])
        let stock = try Stock.load(resources: resources)[0]
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = Library(directory: directory)
        let context = CIContext(options: [.workingColorSpace: SceneDecoder.linear, .useSoftwareRenderer: true])
        let area = CGRect(x: 0, y: 0, width: 96, height: 64)

        func source(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) throws -> Frame {
            let color = CIColor(red: red, green: green, blue: blue, colorSpace: SceneDecoder.linear)!
            let image = CIImage(color: color).cropped(to: area)
            guard let data = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: SceneDecoder.display) else {
                throw FilmError.message("Could not encode the test exposure.")
            }
            return try library.capture(data: data, preview: nil, input: .heic, info: CaptureInfo(), stock: stock)
        }

        // Resuming a frame restarts a queue that stopped for heat, but not one paused by hand.
        do {
            let queue = Library(directory: directory.appending(path: "queue"))
            let data = context.heifRepresentation(of: CIImage(color: .gray).cropped(to: area), format: .RGBA8, colorSpace: SceneDecoder.display)!
            let frame = try queue.capture(data: data, preview: nil, input: .heic, info: CaptureInfo(), stock: stock)
            queue.toggleQueue()
            queue.pauseAutomatically()
            queue.enqueue([frame.id])
            precondition(queue.paused && queue.active == nil && queue.frames[0].state == .queued, "Queueing a frame restarted a queue paused by hand.")
            queue.toggleQueue()
            precondition(queue.active == frame.id, "Resuming the queue didn't start its frame.")
            queue.cancelActive()

            let hot = Library(directory: directory.appending(path: "hot"))
            let warm = try hot.capture(data: data, preview: nil, input: .heic, info: CaptureInfo(), stock: stock)
            hot.pauseAutomatically()
            precondition(hot.paused)
            hot.enqueue([warm.id])
            precondition(!hot.paused && hot.active == warm.id && hot.frames[0].state == .developing, "A frame resumed after a heat pause stayed queued.")
            hot.cancelActive()
        }

        func sample(_ image: CIImage) -> SIMD4<Float> {
            var pixel = SIMD4<Float>.zero
            context.render(image, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 30, y: 30, width: 1, height: 1),
                           format: .RGBAf, colorSpace: SceneDecoder.linear)
            return pixel
        }

        let target = CIImage(color: CIColor(red: 0, green: 0, blue: 0))
            .cropped(to: area)
        let centralPatch = CIImage(color: CIColor(red: 1, green: 0, blue: 0))
            .cropped(to: CGRect(x: 24, y: 16, width: 48, height: 32))
        let zoomed = SceneDecoder.frame(centralPatch.composited(over: target), maxLongSide: 96, zoom: 2)
        precondition(zoomed.extent == CGRect(x: 0, y: 0, width: 48, height: 32))
        precondition(sample(zoomed).x > 0.99, "Digital zoom must crop the center without resampling.")
        let legacyInfo = try JSONDecoder().decode(CaptureInfo.self, from: JSONEncoder().encode(CaptureInfo()))
        precondition(legacyInfo.digitalZoomFactor == nil)

        let first = try source(0.24, 0.08, 0.05)
        let second = try source(0.07, 0.16, 0.28)
        let a = try sample(SceneDecoder.image(url: first.original(in: directory), input: .heic))
        let b = try sample(SceneDecoder.image(url: second.original(in: directory), input: .heic))
        let composite = try library.combine([first, second], secondEV: 1, stock: stock)
        try library.delete(first.id)
        try library.delete(second.id)
        let decoded = try SceneDecoder.image(url: composite.original(in: directory), input: .multiple)
        let expected = a * 0.5 + b
        let actual = sample(decoded)
        for channel in 0..<3 {
            precondition(abs(actual[channel] - expected[channel]) < 0.004,
                         "Expected linear addition at channel \(channel), got \(actual) vs \(expected).")
        }
        precondition(FileManager.default.fileExists(atPath: composite.folder(in: directory).appending(path: "preview.jpg").path))
        // Save status is durable and applies to the exported development ID.
        var developed = composite
        let firstRun = UUID(), nextRun = UUID()
        let obsoleteRun = UUID(), pendingRun = UUID()
        let files = FileManager.default
        for run in [obsoleteRun, firstRun, pendingRun] {
            let folder = developed.run(run, in: directory)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: folder.appending(path: "scan.heic"))
        }
        developed.finishDevelopment(firstRun)
        developed.runID = pendingRun
        developed.state = .paused
        let manifest = developed.folder(in: directory).appending(path: "frame.json")
        try JSONEncoder().encode(developed).write(to: manifest, options: .atomic)
        let reloaded = Library(directory: directory)
        precondition(!files.fileExists(atPath: developed.run(obsoleteRun, in: directory).path))
        precondition(files.fileExists(atPath: developed.run(firstRun, in: directory).path))
        precondition(files.fileExists(atPath: developed.run(pendingRun, in: directory).path))
        precondition(files.fileExists(atPath: developed.original(in: directory).path))
        precondition(reloaded.frames.first?.savedToPhotos == false)
        try reloaded.recordPhotosSave(frame: composite.id, run: firstRun)
        let reopened = Library(directory: directory)
        precondition(reopened.frames.first?.savedToPhotos == true)
        var replacement = reopened.frames.first!
        try files.createDirectory(at: replacement.run(nextRun, in: directory), withIntermediateDirectories: true)
        replacement.runID = nextRun
        replacement.finishDevelopment(nextRun)
        precondition(!replacement.savedToPhotos)
        try JSONEncoder().encode(replacement).write(to: manifest, options: .atomic)
        let latest = Library(directory: directory)
        precondition(!files.fileExists(atPath: replacement.run(firstRun, in: directory).path))
        precondition(!files.fileExists(atPath: replacement.run(pendingRun, in: directory).path))
        precondition(files.fileExists(atPath: replacement.run(nextRun, in: directory).path))
        precondition(files.fileExists(atPath: replacement.original(in: directory).path))
        try latest.recordPhotosSave(frame: composite.id, run: firstRun)
        precondition(latest.frames.first?.savedToPhotos == false)
        try latest.recordPhotosSave(frame: composite.id, run: nextRun)
        precondition(Library(directory: directory).frames.first?.savedToPhotos == true)
        print("Passed: linear multiple exposure, adjustable weighting, thumbnail, source deletion independence, per-development Photos save status, and obsolete development cleanup.")
    }
}
