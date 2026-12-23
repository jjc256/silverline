import CoreImage
import Foundation

/// Library rules for keeping originals and developments in Photos instead of on the iPhone.
@main struct PhotosArchiveCheck {
    @MainActor static func main() throws {
        let resources = URL(fileURLWithPath: CommandLine.arguments[1])
        let stock = try Stock.load(resources: resources)[0]
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = FileManager.default
        let library = Library(directory: directory)
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let image = CIImage(color: CIColor(red: 0.3, green: 0.2, blue: 0.1)).cropped(to: CGRect(x: 0, y: 0, width: 96, height: 64))
        guard let heic = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: SceneDecoder.display) else {
            throw FilmError.message("Could not encode the test original.")
        }
        var frame = try library.capture(data: heic, preview: nil, input: .heic, info: CaptureInfo(), stock: stock)
        let original = frame.original(in: directory)
        precondition(frame.originalCanBeArchived && frame.originalAvailable && !frame.originalSavedToPhotos)

        // An original can't be removed before it is saved to Photos.
        do { try library.archiveOriginal(frame: frame.id); preconditionFailure("Archived an unsaved original.") } catch {}
        precondition(files.fileExists(atPath: original.path))

        // Fake a finished development with a full scan and heavy working files.
        let run = UUID()
        let runFolder = frame.run(run, in: directory)
        try files.createDirectory(at: runFolder, withIntermediateDirectories: true)
        try heic.write(to: runFolder.appending(path: "scan.heic"))
        for name in ["scan.jpg", "scan.tiff", "negative.jpg", "linear.jpg", "exposure.bin"] {
            try Data(repeating: 7, count: 50_000).write(to: runFolder.appending(path: name))
        }
        try Data("{}".utf8).write(to: runFolder.appending(path: "report.json"))
        frame.runID = run
        frame.finishDevelopment(run)
        try JSONEncoder().encode(frame).write(to: frame.folder(in: directory).appending(path: "frame.json"))
        var reopened = Library(directory: directory)
        precondition(reopened.developmentBytes(reopened.frames[0]) > 250_000)

        // A development can't be removed until it is saved to Photos.
        do { try reopened.archiveDevelopment(frame: frame.id); preconditionFailure("Archived an unsaved development.") } catch {}
        try reopened.recordPhotosSave(frame: frame.id, run: run)
        try reopened.archiveDevelopment(frame: frame.id)
        var current = reopened.frames[0]
        precondition(current.scanArchived && current.savedToPhotos && current.state == .developed)
        let left = try files.contentsOfDirectory(atPath: runFolder.path).sorted()
        precondition(left == ["report.json", "thumbnail.jpg"], "Unexpected files after archiving: \(left)")
        precondition(reopened.developmentBytes(current) == 0)

        // Archiving the original keeps the frame, its thumbnail and stock, and blocks development.
        try reopened.recordOriginalSave(frame: frame.id, assetID: "asset-1")
        try reopened.archiveOriginal(frame: frame.id)
        current = reopened.frames[0]
        precondition(!current.originalAvailable && current.originalAssetID == "asset-1")
        precondition(!files.fileExists(atPath: original.path))
        reopened = Library(directory: directory)
        current = reopened.frames[0]
        precondition(!current.originalAvailable && current.scanArchived, "Archive state must survive a relaunch.")
        precondition(files.fileExists(atPath: runFolder.appending(path: "thumbnail.jpg").path),
                     "Cleanup must keep the archived development while the original is in Photos.")
        reopened.enqueue([frame.id])
        precondition(reopened.frames[0].state == .developed && reopened.notice != nil, "A frame without its original must not develop.")
        reopened.notice = nil

        // Restoring puts the same bytes back and allows development again.
        let fetched = directory.appending(path: "from-photos.heic")
        try heic.write(to: fetched)
        try reopened.restoreOriginal(frame: frame.id, from: fetched, assetID: nil)
        precondition(reopened.frames[0].originalAvailable && reopened.frames[0].originalAssetID == "asset-1")
        let restored = try Data(contentsOf: original)
        precondition(restored == heic)
        reopened.toggleQueue() // pause so the enqueued frame stays queued
        reopened.enqueue([frame.id])
        precondition(reopened.frames[0].state == .queued && reopened.notice == nil)

        // A recovered scan with a lost original must never develop from absent data.
        let missing = try reopened.capture(data: heic, preview: nil, input: .heic, info: CaptureInfo(), stock: stock)
        let missingManifest = missing.folder(in: directory).appending(path: "frame.json")
        var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: missingManifest)) as! [String: Any]
        manifest["originalMissing"] = true
        try JSONSerialization.data(withJSONObject: manifest).write(to: missingManifest, options: .atomic)
        try files.removeItem(at: missing.original(in: directory))
        reopened = Library(directory: directory)
        precondition(reopened.frames.first(where: { $0.id == missing.id })?.originalAvailable == false)
        reopened.enqueue([missing.id])
        precondition(reopened.frames.first(where: { $0.id == missing.id })?.state == .captured)
        try reopened.restoreOriginal(frame: missing.id, from: fetched, assetID: nil)
        precondition(reopened.frames.first(where: { $0.id == missing.id })?.originalAvailable == true)
        // Brackets, composites and video can't be archived as single files.
        precondition(![Input.hdr, .multiple, .video, .chart].contains { input in
            Frame(id: UUID(), date: Date(), stock: stock, seed: 1, input: input, capture: CaptureInfo()).originalCanBeArchived
        })
        print("Passed: originals and developments move to Photos only after saving, survive relaunch, block development, and restore.")
    }
}
