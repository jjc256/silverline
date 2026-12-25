import CoreImage
import Foundation
import ImageIO

@main struct MultipleExposureCheck {
    @MainActor static func main() async throws {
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

            // Rotating edits the developed files and preview, persists, and leaves the original alone.
            let turning = Library(directory: directory.appending(path: "turning"))
            let picture = context.jpegRepresentation(of: CIImage(color: .gray).cropped(to: area), colorSpace: SceneDecoder.display)!
            var turned = try turning.capture(data: data, preview: picture, input: .heic, info: CaptureInfo(), stock: stock)
            let run = UUID(), original = try Data(contentsOf: turned.original(in: turning.directory))
            try FileManager.default.createDirectory(at: turned.run(run, in: turning.directory), withIntermediateDirectories: true)
            try data.write(to: turned.run(run, in: turning.directory).appending(path: "scan.heic"))
            turned.finishDevelopment(run)
            let encoder = JSONEncoder()
            try encoder.encode(turned).write(to: turned.folder(in: turning.directory).appending(path: "frame.json"))
            let shelf = Library(directory: turning.directory)
            func turns(_ url: URL) -> Int { FileRotation.turns(of: CGImageSourceCreateWithURL(url as CFURL, nil)!) }
            let scan = turned.run(run, in: shelf.directory).appending(path: "scan.heic"), preview = turned.folder(in: shelf.directory).appending(path: "preview.jpg")
            await shelf.rotate(turned.id, by: -1)
            precondition(turns(scan) == 3 && turns(preview) == 3 && turns(turned.original(in: shelf.directory)) == 3 && shelf.frames[0].developmentTurns == 0 && Library(directory: shelf.directory).frames[0].turns == 3, "Rotation was not written.")
            await shelf.rotate(turned.id, by: 1)
            precondition(turns(scan) == 0 && turns(preview) == 0 && shelf.frames[0].quarterTurns == nil, "Rotation does not wrap around.")
            // A damaged file stops the rotation before anything changes.
            try Data([1, 2, 3]).write(to: scan)
            await shelf.rotate(turned.id, by: 1)
            precondition(turns(preview) == 0 && shelf.frames[0].turns == 0 && shelf.notice != nil, "A failed rotation left the frame half turned.")
            precondition(turns(turned.original(in: shelf.directory)) == 0, "A failed rotation turned the original.")
            // An original that can't be turned doesn't stop the developed files, and the next development makes up for it.
            try data.write(to: scan)
            try Data([1, 2, 3]).write(to: turned.original(in: shelf.directory))
            await shelf.rotate(turned.id, by: 1)
            precondition(turns(scan) == 1 && turns(preview) == 1 && shelf.frames[0].developmentTurns == 1, "A stuck original blocked rotation.")
            try original.write(to: turned.original(in: shelf.directory))
            await shelf.rotate(turned.id, by: 1)
            precondition(turns(scan) == 2 && turns(turned.original(in: shelf.directory)) == 2 && shelf.frames[0].developmentTurns == 0, "The original didn't catch up.")
            let leftovers = try FileManager.default.contentsOfDirectory(atPath: shelf.directory.path).filter { $0.hasPrefix(".turning") }
            precondition(leftovers.isEmpty, "Rotation left temporary files.")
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
