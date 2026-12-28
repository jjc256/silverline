import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

enum FrameState: String, Codable, Sendable {
    case captured = "Undeveloped"
    case queued = "Queued"
    case developing = "Developing"
    case developed = "Developed"
    case paused = "Paused"
    case attention = "Needs attention"
}

struct Frame: Codable, Identifiable, Sendable {
    let id: UUID
    let date: Date
    var stock: Stock
    let seed: UInt32
    let input: Input
    let capture: CaptureInfo
    var state = FrameState.captured
    var runID: UUID?
    var finishedID: UUID?
    private(set) var savedRunID: UUID?
    private(set) var finishedStock: Stock?
    var settings = Settings()
    var error: String?
    /// PhotoKit identifier of this frame's original, once saved to Photos.
    private(set) var originalAssetID: String?
    /// The original was removed from this iPhone with Free up space.
    private(set) var originalArchived: Bool?
    /// The original was lost, but the frame metadata or developed scan was recovered.
    private(set) var originalMissing: Bool?
    /// A development whose full-size files were removed with Free up space.
    private(set) var archivedRunID: UUID?
    /// The Google Drive version this frame lives in. Only its record and a thumbnail
    /// remain on the iPhone; downloading the version restores the complete frame.
    private(set) var driveVersion: String?
    /// Clockwise 90° turns made in the Light Table. The files are already turned.
    private(set) var quarterTurns: Int?
    var turns: Int { (quarterTurns ?? 0) & 3 }
    /// How many of those turns the original has, if any.
    private(set) var originalTurns: Int?
    /// What a new development still needs, for an original whose orientation can't be edited.
    var developmentTurns: Int { (turns - (originalTurns ?? 0)) & 3 }

    var displayedStock: Stock { finishedStock ?? stock }
    var savedToPhotos: Bool { finishedID != nil && savedRunID == finishedID }
    var originalAvailable: Bool { originalArchived != true && originalMissing != true && driveVersion == nil }
    /// The frame's files are in Google Drive only.
    var driveOnly: Bool { driveVersion != nil }
    var originalSavedToPhotos: Bool { originalAssetID != nil }
    /// The latest scan is kept only as a thumbnail; the full scan is in Photos.
    var scanArchived: Bool { finishedID != nil && archivedRunID == finishedID }
    /// Free up space removed some of this frame's files from the iPhone.
    var freed: Bool { scanArchived || originalArchived == true }
    /// Single-file originals, which can be removed or saved on their own.
    var originalCanBeArchived: Bool { [.bayer, .proRAW, .imported, .heic].contains(input) }

    mutating func recordPhotosSave(_ run: UUID) {
        guard finishedID == run else { return }
        savedRunID = run
    }

    mutating func recordOriginalSave(_ assetID: String) { originalAssetID = assetID }
    /// For an original recovered from an older copy, which was never turned.
    mutating func forgetOriginalTurns() { originalTurns = nil }
    mutating func markOriginalArchived(_ archived: Bool) {
        originalArchived = archived ? true : nil
        if !archived { originalMissing = nil }
    }
    mutating func markDevelopmentArchived(_ run: UUID) { archivedRunID = run }
    mutating func markDriveOnly(_ version: String?) { driveVersion = version }

    /// The record as a backup keeps it: files removed only from this iPhone still count as present.
    func asBackedUp(development: Bool, original: Bool) -> Frame {
        var frame = self
        if development { frame.archivedRunID = nil }
        if original { frame.originalArchived = nil }
        return frame
    }

    mutating func preservePhotosSave(from current: Frame) {
        savedRunID = current.savedRunID
    }

    mutating func rotate(by turns: Int, originals: Bool) {
        let next = (self.turns + turns) & 3
        quarterTurns = next == 0 ? nil : next
        if originals {
            originalTurns = quarterTurns
            originalAssetID = nil
        }
        // The copy in Photos, if any, is turned the old way.
        savedRunID = nil
    }

    mutating func selectStock(_ next: Stock) {
        // Preserve the label of an older scan while a replacement is queued or developing.
        if finishedID != nil && finishedStock == nil { finishedStock = stock }
        stock = next
    }

    mutating func finishDevelopment(_ run: UUID) {
        state = .developed
        finishedID = run
        finishedStock = stock
    }

    func folder(in library: URL) -> URL { library.appending(path: id.uuidString, directoryHint: .isDirectory) }
    func original(in library: URL) -> URL {
        folder(in: library).appending(path: "Original.\(input.fileExtension)")
    }
    /// The files that hold the orientation of what was captured.
    func orientedOriginals(in library: URL) -> [URL] {
        let folder = folder(in: library), original = original(in: library)
        switch input {
        case .chart: return []
        case .video: return [original, folder.appending(path: VideoRecipe.filename)]
        case .hdr: return (0..<3).map { folder.appending(path: HDRBracket.filename($0)) }
        case .multiple:
            guard let data = try? Data(contentsOf: original), let recipe = try? JSONDecoder().decode(MultipleExposure.self, from: data) else { return [] }
            return recipe.layers.indices.map { folder.appending(path: recipe.filename($0)) }
        case .bayer, .proRAW, .heic, .imported: return [original]
        }
    }
    func run(_ id: UUID, in library: URL) -> URL {
        folder(in: library).appending(path: id.uuidString, directoryHint: .isDirectory)
    }
}

/// What a video's first-frame preview was developed with.
struct VideoPreviewRequest: Equatable, Sendable {
    let stockID: String
    let settings: Settings
    let turns: Int
}

/// The device Silverline is running on, as named in its text.
enum Device {
    #if targetEnvironment(macCatalyst)
    static let isMac = true, name = "Mac"
    #else
    static let isMac = false, name = "iPhone"
    #endif
}

@MainActor @Observable final class Library {
    private(set) var frames: [Frame] = []
    private(set) var active: UUID?
    private(set) var progress: DevelopmentProgress?
    private(set) var paused = false
    /// First-frame previews, kept in the temporary folder until the app quits.
    private(set) var videoPreviews: [UUID: (request: VideoPreviewRequest, url: URL)] = [:]
    /// The queue stopped by itself, for heat or a failed save, rather than because someone paused it.
    @ObservationIgnored private var pausedAutomatically = false
    var notice: String?
    var photosCheckProgress: String?
    private(set) var backupInProgress = false
    let directory: URL
    private let developer = Developer()
    private var task: Task<Void, Never>?
    private var retainedRuns: [UUID: Int] = [:]
    private(set) var rotating: Set<UUID> = []
    private let files = FileManager.default

    init(directory: URL) {
        self.directory = directory
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            #if os(iOS)
            var localFolder = directory
            var properties = URLResourceValues()
            properties.isExcludedFromBackup = true
            try localFolder.setResourceValues(properties)
            #endif
            let folders = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                       options: [])
            for candidate in folders {
                let name = candidate.lastPathComponent
                if name.hasPrefix(".deleted-") || name.hasPrefix(".turning-"), UUID(uuidString: String(name.dropFirst(9))) != nil {
                    try? files.removeItem(at: candidate)
                    continue
                }
                let staged = name.hasPrefix(".")
                guard UUID(uuidString: staged ? String(name.dropFirst()) : name) != nil else { continue }
                var folder = candidate
                if staged {
                    let manifest = candidate.appending(path: "frame.json")
                    guard let data = try? Data(contentsOf: manifest),
                          let frame = try? JSONDecoder().decode(Frame.self, from: data),
                          files.fileExists(atPath: candidate.appending(path: frame.original(in: directory).lastPathComponent).path)
                    else { continue }
                    let address = frame.folder(in: directory)
                    guard (try? files.moveItem(at: candidate, to: address)) != nil else { continue }
                    folder = address
                }
                do {
                    let manifest = folder.appending(path: "frame.json")
                    var frame = try JSONDecoder().decode(Frame.self, from: Data(contentsOf: manifest))
                    if frame.state == .developing || frame.state == .queued {
                        frame.state = .paused
                        try Self.persist(frame, at: manifest)
                    }
                    frames.append(frame)
                    if UUID(uuidString: folder.lastPathComponent) == frame.id {
                        removeObsoleteDevelopments(for: frame)
                    }
                } catch {
                    notice = "A frame record could not be read. Its original remains in the library."
                }
            }
            // A finished recording is recoverable even if the app exited before adoption.
            if let pending = try? files.contentsOfDirectory(at: recordingDirectory, includingPropertiesForKeys: nil),
               let stock = (try? Stock.load())?.first {
                for folder in pending {
                    if let recording = try? Recording.recover(in: folder) {
                        do { try adoptVideo(recording, preview: nil, stock: stock) }
                        catch { notice = "A recording remains on disk and could not be recovered." }
                    } else if files.fileExists(atPath: folder.appending(path: "Original.mov").path) {
                        notice = "An interrupted recording remains on disk."
                    }
                }
            }
            frames.sort { $0.date > $1.date }
        } catch {
            notice = error.localizedDescription
        }
    }

    /// Movies are written here while recording, on the library's volume.
    var recordingDirectory: URL { directory.appending(path: ".recording", directoryHint: .isDirectory) }

    func prepareRecordingDirectory() throws -> URL {
        try files.createDirectory(at: recordingDirectory, withIntermediateDirectories: true)
        return recordingDirectory
    }

    /// Moves a finished recording into a new frame. Video develops at equivalent sampling by default.
    @discardableResult
    func adoptVideo(_ recording: Recording, preview: Data?, stock: Stock) throws -> Frame {
        var frame = Frame(id: UUID(), date: Date(), stock: stock, seed: UInt32.random(in: .min ... .max),
                          input: .video, capture: recording.info)
        frame.settings.quality = .equivalent
        let staging = recording.movie.deletingLastPathComponent()
        try recording.persist()
        try Self.persist(frame, at: staging.appending(path: "frame.json"))
        if let preview { try? preview.write(to: staging.appending(path: "preview.jpg"), options: .atomic) }
        // The movie and calibration move atomically together on the library volume.
        try files.moveItem(at: staging, to: frame.folder(in: directory))
        frames.insert(frame, at: 0)
        return frame
    }

    static func defaultDirectory() -> URL {
        URL.applicationSupportDirectory.appending(path: "SilverlineLibrary", directoryHint: .isDirectory)
    }

    func checkStorage(_ required: Int64) throws {
        let space = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = space.volumeAvailableCapacityForImportantUsage, available < required {
            throw FilmError.message("Free up storage before capturing or developing another frame.")
        }
    }

    @discardableResult
    func capture(data: Data, preview: Data?, input: Input, info: CaptureInfo, stock: Stock, seed: UInt32? = nil, layers: [(URL, String)] = [], bracketData: [Data] = []) throws -> Frame {
        let frame = Frame(id: UUID(), date: Date(), stock: stock, seed: seed ?? UInt32.random(in: .min ... .max),
                          input: input, capture: info)
        let staging = directory.appending(path: ".\(frame.id.uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        try Self.persist(frame, at: staging.appending(path: "frame.json"))
        for (index, exposure) in bracketData.enumerated() {
            try exposure.write(to: staging.appending(path: HDRBracket.filename(index)))
        }
        for (source, name) in layers { try files.copyItem(at: source, to: staging.appending(path: name)) }
        try data.write(to: staging.appending(path: frame.original(in: directory).lastPathComponent), options: .atomic)
        if let preview { try? preview.write(to: staging.appending(path: "preview.jpg"), options: .atomic) }
        try files.moveItem(at: staging, to: frame.folder(in: directory))
        frames.insert(frame, at: 0)
        return frame
    }

    @discardableResult
    func combine(_ selected: [Frame], secondEV: Float, stock: Stock) throws -> Frame {
        guard selected.count == 2, selected[0].id != selected[1].id,
              selected.allSatisfy({ $0.input != .multiple && $0.input != .chart && $0.input != .hdr && $0.input != .video && $0.originalAvailable }) else {
            throw FilmError.message("Choose two original photos for a multiple exposure.")
        }
        let recipe = MultipleExposure(layers: [
            .init(input: selected[0].input, gain: 0.5, digitalZoomFactor: selected[0].capture.digitalZoomFactor),
            .init(input: selected[1].input, gain: 0.5 * exp2(secondEV), digitalZoomFactor: selected[1].capture.digitalZoomFactor)
        ])
        let sources = selected.enumerated().map { index, frame in
            (frame.original(in: directory), recipe.filename(index))
        }
        let bytes = try sources.reduce(Int64(0)) { sum, source in
            try sum + Int64(source.0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        try checkStorage(bytes + 10_000_000)
        let preview = try SceneDecoder.multiple(sources: sources.map(\.0), recipe: recipe, maximum: 480)
        let thumbnail = SceneDecoder.thumbnail(preview)
        return try capture(data: JSONEncoder().encode(recipe), preview: thumbnail, input: .multiple,
                           info: CaptureInfo(lens: "Two exposures"), stock: stock, layers: sources)
    }

    func enqueue(_ ids: [UUID], settings: Settings? = nil, stock: Stock? = nil, restart: Bool = false) {
        for id in ids {
            guard var frame = frames.first(where: { $0.id == id }), frame.state != .developing, !rotating.contains(id) else { continue }
            guard frame.originalAvailable else {
                notice = frame.driveOnly ? "Download this frame from Google Drive before developing it again."
                    : frame.originalMissing == true ? "Recover the original RAW before developing this frame again." : "Download the original before developing this frame again."
                continue
            }
            if restart || settings != nil || stock != nil || frame.state == .developed {
                frame.runID = nil
            }
            if let settings { frame.settings = settings }
            if let stock { frame.selectStock(stock) }
            frame.state = .queued
            frame.error = nil
            do { try save(frame) } catch { notice = error.localizedDescription }
        }
        // Asking for a development restarts a queue that stopped by itself, but not one paused by hand.
        if pausedAutomatically { paused = false; pausedAutomatically = false }
        startNext()
    }

    /// Develops a video's first frame without queueing the clip or changing the frame's record.
    func previewVideo(_ id: UUID, stock: Stock, request: VideoPreviewRequest) async throws {
        guard var frame = frames.first(where: { $0.id == id }), frame.input == .video, frame.originalAvailable else { return }
        frame.selectStock(stock)
        let folder = files.temporaryDirectory.appending(path: "Previews", directoryHint: .isDirectory)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        // A new name each time, so views load the new picture.
        let url = folder.appending(path: "\(UUID().uuidString).jpg")
        try await developer.previewVideo(frame: frame, directory: directory, settings: request.settings, to: url)
        guard !Task.isCancelled, frames.contains(where: { $0.id == id }) else {
            try? files.removeItem(at: url)
            throw CancellationError()
        }
        if let old = videoPreviews[id] { try? files.removeItem(at: old.url) }
        videoPreviews[id] = (request, url)
    }

    func pauseAutomatically() {
        // Keep a pause made by hand while the frame was still winding down.
        guard !paused else { return }
        paused = true
        pausedAutomatically = true
    }

    /// Whether nothing is about to replace a frame's files.
    func canRotate(_ frame: Frame) -> Bool {
        active != frame.id && ![.developing, .queued].contains(frame.state) && !rotating.contains(frame.id)
    }

    /// Turns a frame clockwise in 90° steps by editing its developed files, preview and originals.
    /// Its files must all be on the iPhone, unless `partial` accepts that some exist nowhere else.
    func rotate(_ id: UUID, by turns: Int, partial: Bool = false) async {
        guard let frame = frames.first(where: { $0.id == id }), canRotate(frame), !frame.driveOnly, partial || !frame.freed else { return }
        rotating.insert(id)
        defer { rotating.remove(id) }
        let folder = frame.folder(in: directory), stage = directory.appending(path: ".turning-\(UUID().uuidString)")
        let preview = folder.appending(path: "preview.jpg")
        let developed = (frame.finishedID.map { FileRotation.files(in: frame.run($0, in: directory)) } ?? [])
            + (files.fileExists(atPath: preview.path) ? [preview] : [])
        let originals = frame.originalAvailable ? frame.orientedOriginals(in: directory) : []
        // An original that couldn't be turned before catches up now.
        let originalTurns = turns + frame.developmentTurns
        do {
            let turnedOriginals = try await Task.detached(priority: .userInitiated) {
                try FileRotation.turn(developed, by: turns, originals: originals, originalsBy: originalTurns, stage: stage)
            }.value
            guard var current = frames.first(where: { $0.id == id }) else { return }
            current.rotate(by: turns, originals: turnedOriginals)
            try save(current)
        } catch { notice = "This frame could not be rotated: \(error.localizedDescription)" }
    }

    /// Record only a successfully exported development. A concurrent redevelop
    /// may already have replaced that run while Photos was saving.
    func recordPhotosSave(frame id: UUID, run: UUID) throws {
        guard var frame = frames.first(where: { $0.id == id }), frame.finishedID == run else { return }
        frame.recordPhotosSave(run)
        try save(frame)
    }

    /// Keep an exported scan available until PhotoKit has finished reading it.
    func withRetainedDevelopment(frame id: UUID, run: UUID,
                                 _ operation: @MainActor () async throws -> Void) async rethrows {
        retainedRuns[run, default: 0] += 1
        defer {
            if retainedRuns[run] == 1 { retainedRuns.removeValue(forKey: run) }
            else { retainedRuns[run, default: 0] -= 1 }
            if let frame = frames.first(where: { $0.id == id }) {
                removeObsoleteDevelopments(for: frame)
            }
        }
        try await operation()
    }

    // MARK: Photos as storage

    /// Imports a RAW file as a new frame.
    @discardableResult
    func importDNG(_ url: URL, stock: Stock) throws -> Frame {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 250_000_000 else { throw FilmError.message("Choose a DNG smaller than 250 MB.") }
        try checkStorage(Int64(size) + 80_000_000)
        var info = try SceneDecoder.importInfo(url: url)
        info.lens = "Imported DNG"
        return try capture(data: Data(contentsOf: url, options: .mappedIfSafe), preview: nil,
                           input: .imported, info: info, stock: stock)
    }

    func recordOriginalSave(frame id: UUID, assetID: String) throws {
        guard var frame = frames.first(where: { $0.id == id }), frame.originalAvailable else { return }
        frame.recordOriginalSave(assetID)
        try save(frame)
    }

    /// Removes the original once the caller has verified the copy in Google Drive.
    /// The frame keeps its preview, latest scan, stock and settings.
    func archiveOriginal(frame id: UUID) throws {
        guard var frame = frames.first(where: { $0.id == id }) else { return }
        guard frame.originalCanBeArchived, frame.originalAvailable else {
            throw FilmError.message("This original can't be removed on its own.")
        }
        guard active != id, frame.state != .developing, frame.state != .queued else {
            throw FilmError.message("Wait for development to finish before removing the original.")
        }
        // Commit the manifest first so an interruption never leaves a frame
        // whose record claims a local original that is gone.
        frame.markOriginalArchived(true)
        try save(frame)
        try? files.removeItem(at: frame.original(in: directory))
    }

    /// Puts an original back from a file the caller fetched from Photos.
    func restoreOriginal(frame id: UUID, from file: URL, assetID: String?) throws {
        guard var frame = frames.first(where: { $0.id == id }), !frame.originalAvailable, !frame.driveOnly else { return }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0 else { throw FilmError.message("The original from Photos is empty.") }
        try checkStorage(Int64(size) + 20_000_000)
        let destination = frame.original(in: directory)
        let staged = frame.folder(in: directory).appending(path: ".restoring-\(destination.lastPathComponent)")
        try? files.removeItem(at: staged)
        try files.copyItem(at: file, to: staged)
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: staged)
        } else {
            try files.moveItem(at: staged, to: destination)
        }
        frame.markOriginalArchived(false)
        if let assetID {
            if assetID != frame.originalAssetID { frame.forgetOriginalTurns() }
            frame.recordOriginalSave(assetID)
        }
        try save(frame)
    }

    /// Bytes of each archivable item, for the free-space summary.
    func developmentBytes(_ frame: Frame) -> Int64 {
        guard let run = frame.finishedID, !frame.scanArchived else { return 0 }
        return Self.bytes(in: frame.run(run, in: directory))
    }

    func originalBytes(_ frame: Frame) -> Int64 {
        guard frame.originalAvailable else { return 0 }
        return Int64((try? frame.original(in: directory).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    /// Everything a frame was captured as, for videos, brackets and multiple exposures that
    /// have more than one file. Developments are in folders of their own and not counted.
    func captureBytes(_ frame: Frame) -> Int64 {
        guard frame.originalAvailable else { return 0 }
        let folder = frame.original(in: directory).deletingLastPathComponent()
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])) ?? []
        return items.reduce(0) { total, url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            return total + (values?.isRegularFile == true ? Int64(values?.fileSize ?? 0) : 0)
        }
    }

    /// Replaces a development with a thumbnail and its recipe once the caller has verified
    /// the copy in Google Drive. Downloading or redeveloping brings back the full files.
    func archiveDevelopment(frame id: UUID) throws {
        guard var frame = frames.first(where: { $0.id == id }), let runID = frame.finishedID else { return }
        guard !frame.scanArchived else { return }
        guard active != id, frame.state != .developing, frame.state != .queued, retainedRuns[runID] == nil else {
            throw FilmError.message("Wait for development to finish before removing it.")
        }
        let run = frame.run(runID, in: directory)
        let source = ["scan.heic", "scan.jpg", "linear.jpg"].map { run.appending(path: $0) }
            .first { files.fileExists(atPath: $0.path) }
        if let source, let thumbnail = Self.thumbnail(of: source, maximum: 900) {
            try thumbnail.write(to: run.appending(path: Self.thumbnailName), options: .atomic)
        }
        frame.markDevelopmentArchived(runID)
        try save(frame)
        let keep: Set<String> = [Self.thumbnailName, "report.json", "recipe.json"]
        for child in (try? files.contentsOfDirectory(at: run, includingPropertiesForKeys: nil)) ?? []
        where !keep.contains(child.lastPathComponent) {
            try? files.removeItem(at: child)
        }
    }

    nonisolated static let thumbnailName = "thumbnail.jpg"

    private static func thumbnail(of url: URL, maximum: Int) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximum
              ] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private static func bytes(in folder: URL) -> Int64 {
        guard let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in items {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    func delete(_ id: UUID) throws {
        guard let frame = frames.first(where: { $0.id == id }) else { return }
        guard active != id, frame.state != .developing, !rotating.contains(id) else {
            throw FilmError.message("Cancel development before deleting this frame.")
        }
        let tombstone = directory.appending(path: ".deleted-\(id.uuidString)")
        try files.moveItem(at: frame.folder(in: directory), to: tombstone)
        frames.removeAll { $0.id == id }
        if let preview = videoPreviews.removeValue(forKey: id) { try? files.removeItem(at: preview.url) }
        // A restart can finish cleanup if the app exits after the atomic move.
        try? files.removeItem(at: tombstone)
    }

    /// Keeps only the frame record and a thumbnail once the caller has verified that
    /// Drive `version` holds this frame's current files. Downloading restores it.
    func offloadToDrive(frame id: UUID, version: String) throws {
        guard var frame = frames.first(where: { $0.id == id }), !frame.driveOnly else { return }
        guard active != id, frame.state != .developing, frame.state != .queued, !rotating.contains(id),
              frame.finishedID.map({ retainedRuns[$0] == nil }) ?? true else {
            throw FilmError.message("Wait for development to finish before removing its download.")
        }
        let folder = frame.folder(in: directory)
        let developed = frame.finishedID.map { run in
            ["scan.heic", Self.thumbnailName, "scan.jpg", "linear.jpg"].map { frame.run(run, in: directory).appending(path: $0) }
        } ?? []
        if let source = (developed + [folder.appending(path: "preview.jpg")]).first(where: { files.fileExists(atPath: $0.path) }),
           let thumbnail = Self.thumbnail(of: source, maximum: 900) {
            try thumbnail.write(to: folder.appending(path: Self.thumbnailName), options: .atomic)
        }
        // Commit the record first so an interruption never claims files that are gone.
        frame.markDriveOnly(version)
        try save(frame)
        for child in (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where !["frame.json", Self.thumbnailName].contains(child.lastPathComponent) {
            try? files.removeItem(at: child)
        }
    }

    /// Adds a frame that exists only in Google Drive, from its backed-up record.
    func addDrivePlaceholder(_ record: Frame, version: String, thumbnail: Data?) throws {
        guard !frames.contains(where: { $0.id == record.id }) else { return }
        var frame = record
        if frame.state == .queued || frame.state == .developing { frame.state = .paused }
        frame.markDriveOnly(version)
        let folder = frame.folder(in: directory)
        guard !files.fileExists(atPath: folder.path) else { return }
        let stage = directory.appending(path: ".placeholder-\(frame.id.uuidString)")
        try? files.removeItem(at: stage)
        try files.createDirectory(at: stage, withIntermediateDirectories: false)
        if let thumbnail { try thumbnail.write(to: stage.appending(path: Self.thumbnailName)) }
        try Self.persist(frame, at: stage.appending(path: "frame.json"))
        try files.moveItem(at: stage, to: folder)
        frames.append(frame)
        frames.sort { $0.date > $1.date }
    }

    /// Points a Drive-only frame at a newer version, for example one developed on another device.
    func updatePlaceholder(_ record: Frame, version: String, thumbnail: Data?) throws {
        guard let current = frames.first(where: { $0.id == record.id }), current.driveOnly, current.driveVersion != version else { return }
        var frame = record
        if frame.state == .queued || frame.state == .developing { frame.state = .paused }
        frame.markDriveOnly(version)
        if let thumbnail { try thumbnail.write(to: frame.folder(in: directory).appending(path: Self.thumbnailName), options: .atomic) }
        try save(frame)
    }

    /// Whether another device's newer version can take this frame's place now.
    func canReplace(_ id: UUID) -> Bool {
        guard let frame = frames.first(where: { $0.id == id }) else { return false }
        return active != id && frame.state != .developing && frame.state != .queued && !rotating.contains(id)
            && (frame.finishedID.map { retainedRuns[$0] == nil } ?? true)
    }

    /// Replaces a frame with a newer version of it that another device made and Drive verified.
    func adoptNewer(_ record: Frame, staged: URL) throws {
        guard canReplace(record.id) else { throw FilmError.message("Wait for this frame to finish developing.") }
        try replace(record, staged: staged)
    }

    /// Moves a frame that was deleted everywhere from another device to the Mac's Trash.
    func trash(_ id: UUID) throws {
        guard canReplace(id), let frame = frames.first(where: { $0.id == id }) else { return }
        try files.trashItem(at: frame.folder(in: directory), resultingItemURL: nil)
        frames.removeAll { $0.id == id }
    }

    /// Replaces a frame whose files are missing here with its complete, verified download.
    func adoptDownload(_ record: Frame, staged: URL) throws {
        guard let current = frames.first(where: { $0.id == record.id }), current.driveOnly || current.freed else {
            throw FilmError.message("This frame is already on the \(Device.name).")
        }
        guard active != record.id, current.state != .developing, current.state != .queued else {
            throw FilmError.message("Wait for development to finish before downloading this frame.")
        }
        try replace(record, staged: staged)
    }

    private func replace(_ record: Frame, staged: URL) throws {
        var frame = record
        frame.markDriveOnly(nil)
        if frame.state == .queued || frame.state == .developing {
            frame.state = .paused
            try Self.persist(frame, at: staged.appending(path: "frame.json"))
        }
        let folder = frame.folder(in: directory)
        let tombstone = directory.appending(path: ".deleted-\(frame.id.uuidString)")
        try? files.removeItem(at: tombstone)
        try files.moveItem(at: folder, to: tombstone)
        do { try files.moveItem(at: staged, to: folder) } catch {
            try? files.moveItem(at: tombstone, to: folder)
            throw error
        }
        try? files.removeItem(at: tombstone)
        if let index = frames.firstIndex(where: { $0.id == frame.id }) { frames[index] = frame }
    }

    func toggleQueue() {
        paused.toggle()
        pausedAutomatically = false
        if paused { task?.cancel() } else { startNext() }
    }

    func cancelActive() { task?.cancel() }

    func beginBackupOperation() throws {
        guard active == nil, !backupInProgress, photosCheckProgress == nil else {
            throw FilmError.message("Wait for development or the Photos operation to finish.")
        }
        backupInProgress = true
    }

    func endBackupOperation() {
        backupInProgress = false
        startNext()
    }

    /// Adopt only a complete, verified staged frame. Existing captures are never replaced.
    @discardableResult
    func adoptBackup(_ record: Frame, staged: URL) throws -> Frame {
        var frame = record
        var changed = false
        let manifest = staged.appending(path: "frame.json")
        if frames.contains(where: { $0.id == frame.id }) || files.fileExists(atPath: frame.folder(in: directory).path) {
            changed = true
            let newID = UUID()
            var fields = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any] ?? [:]
            fields["id"] = newID.uuidString
            if frame.originalAvailable { fields.removeValue(forKey: "originalAssetID") }
            frame = try JSONDecoder().decode(Frame.self, from: JSONSerialization.data(withJSONObject: fields))
            for run in Set([frame.finishedID, frame.runID].compactMap { $0 }) {
                let url = staged.appending(path: run.uuidString).appending(path: "report.json")
                if let data = try? Data(contentsOf: url), var report = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    report["frame"] = newID.uuidString
                    try JSONSerialization.data(withJSONObject: report).write(to: url, options: .atomic)
                }
            }
        }
        if frame.state == .queued || frame.state == .developing { frame.state = .paused; changed = true }
        if changed { try Self.persist(frame, at: manifest) }
        try files.moveItem(at: staged, to: frame.folder(in: directory))
        frames.append(frame)
        frames.sort { $0.date > $1.date }
        return frame
    }

    private func startNext() {
        guard !paused, !backupInProgress, active == nil, var frame = frames.reversed().first(where: { $0.state == .queued }) else { return }
        let previousReport = frame.runID.flatMap { id -> Report? in
            let url = frame.run(id, in: directory).appending(path: "report.json")
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(Report.self, from: data)
        }
        let compatibleReport = previousReport.flatMap { $0.engine == Developer.revision ? $0 : nil }
        let runID = compatibleReport?.id ?? UUID()
        let run = frame.run(runID, in: directory)
        do {
            let minimum = (frame.settings.scanSize ?? ScanSize.defaultSize(for: frame.input)).minimumFreeBytes
            // Reserve room for both the developed picture and its final audio-muxed copy.
            let outputBytes = frame.input == .video ? Int64(max(0, frame.capture.duration ?? 0) * 10_000_000) : 0
            try checkStorage(minimum + outputBytes)
            try files.createDirectory(at: run, withIntermediateDirectories: true)
            frame.runID = runID
            frame.state = .developing
            try save(frame)
        } catch {
            frame.state = .attention
            frame.error = error.localizedDescription
            do {
                try save(frame)
                startNext()
            } catch {
                notice = error.localizedDescription
                pauseAutomatically()
            }
            return
        }
        active = frame.id
        var report = compatibleReport ??
            Report(id: runID, frame: frame.id, stock: frame.stock, seed: frame.seed, input: frame.input,
                   capture: frame.capture, settings: frame.settings, engine: Developer.revision,
                   appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
                   os: ProcessInfo.processInfo.operatingSystemVersionString)
        report.error = nil
        task = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await developer.render(frame: frame, directory: directory, run: run, settings: frame.settings,
                                               report: report) { [weak self] value in
                    await self?.setProgress(value)
                }
                try FileRotation.turn(FileRotation.files(in: run), by: frame.developmentTurns, stage: directory.appending(path: ".turning-\(UUID().uuidString)"))
                frame.finishDevelopment(runID)
            } catch is CancellationError {
                frame.state = .paused
            } catch is DevelopmentPause {
                frame.state = .paused
                frame.error = DevelopmentPause.hot.localizedDescription
                pauseAutomatically()
            } catch {
                frame.state = .attention
                frame.error = error.localizedDescription
            }
            if let current = frames.first(where: { $0.id == frame.id }) {
                // An export can finish while this development is running.
                frame.preservePhotosSave(from: current)
            }
            do { try save(frame) } catch {
                notice = error.localizedDescription
                pauseAutomatically()
            }
            progress = nil
            active = nil
            task = nil
            startNext()
        }
    }

    private func setProgress(_ value: DevelopmentProgress) { progress = value }

    private func save(_ frame: Frame) throws {
        try Self.persist(frame, at: frame.folder(in: directory).appending(path: "frame.json"))
        if let index = frames.firstIndex(where: { $0.id == frame.id }) { frames[index] = frame }
        removeObsoleteDevelopments(for: frame)
    }

    /// The manifest is committed before cleanup, so an interruption cannot remove the last completed scan.
    private func removeObsoleteDevelopments(for frame: Frame) {
        guard !frame.originalAvailable || files.fileExists(atPath: frame.original(in: directory).path) else { return }
        if let finished = frame.finishedID,
           !files.fileExists(atPath: frame.run(finished, in: directory).path) { return }
        let keep = Set([frame.finishedID, frame.runID].compactMap { $0 })
        do {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
            let children = try files.contentsOfDirectory(at: frame.folder(in: directory),
                                                         includingPropertiesForKeys: Array(keys))
            for child in children {
                guard let run = UUID(uuidString: child.lastPathComponent),
                      !keep.contains(run), retainedRuns[run] == nil else { continue }
                let properties = try child.resourceValues(forKeys: keys)
                guard properties.isDirectory == true, properties.isSymbolicLink != true else { continue }
                try files.removeItem(at: child)
            }
        } catch {
            notice = "Could not remove an obsolete development: \(error.localizedDescription)"
        }
    }

    private static func persist(_ frame: Frame, at address: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(frame).write(to: address, options: .atomic)
    }
}
