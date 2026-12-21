import Foundation
import Observation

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

    var displayedStock: Stock { finishedStock ?? stock }
    var savedToPhotos: Bool { finishedID != nil && savedRunID == finishedID }

    mutating func recordPhotosSave(_ run: UUID) {
        guard finishedID == run else { return }
        savedRunID = run
    }

    mutating func preservePhotosSave(from current: Frame) {
        savedRunID = current.savedRunID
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
    func run(_ id: UUID, in library: URL) -> URL {
        folder(in: library).appending(path: id.uuidString, directoryHint: .isDirectory)
    }
}

@MainActor @Observable final class Library {
    private(set) var frames: [Frame] = []
    private(set) var active: UUID?
    private(set) var progress: DevelopmentProgress?
    private(set) var paused = false
    var notice: String?
    var photosCheckProgress: String?
    let directory: URL
    private let developer = Developer()
    private var task: Task<Void, Never>?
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
                if name.hasPrefix(".deleted-"), UUID(uuidString: String(name.dropFirst(9))) != nil {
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
              selected.allSatisfy({ $0.input != .multiple && $0.input != .chart && $0.input != .hdr && $0.input != .video }) else {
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
            guard var frame = frames.first(where: { $0.id == id }), frame.state != .developing else { continue }
            if restart || settings != nil || stock != nil || frame.state == .developed {
                frame.runID = nil
            }
            if let settings { frame.settings = settings }
            if let stock { frame.selectStock(stock) }
            frame.state = .queued
            frame.error = nil
            do { try save(frame) } catch { notice = error.localizedDescription }
        }
        startNext()
    }

    /// Record only a successfully exported development. A concurrent redevelop
    /// may already have replaced that run while Photos was saving.
    func recordPhotosSave(frame id: UUID, run: UUID) throws {
        guard var frame = frames.first(where: { $0.id == id }), frame.finishedID == run else { return }
        frame.recordPhotosSave(run)
        try save(frame)
    }

    func delete(_ id: UUID) throws {
        guard let frame = frames.first(where: { $0.id == id }) else { return }
        guard active != id, frame.state != .developing else {
            throw FilmError.message("Cancel development before deleting this frame.")
        }
        let tombstone = directory.appending(path: ".deleted-\(id.uuidString)")
        try files.moveItem(at: frame.folder(in: directory), to: tombstone)
        frames.removeAll { $0.id == id }
        // A restart can finish cleanup if the app exits after the atomic move.
        try? files.removeItem(at: tombstone)
    }

    func toggleQueue() {
        paused.toggle()
        if paused { task?.cancel() } else { startNext() }
    }

    func cancelActive() { task?.cancel() }

    private func startNext() {
        guard !paused, active == nil, var frame = frames.reversed().first(where: { $0.state == .queued }) else { return }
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
                paused = true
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
                frame.finishDevelopment(runID)
            } catch is CancellationError {
                frame.state = .paused
            } catch is DevelopmentPause {
                frame.state = .paused
                frame.error = DevelopmentPause.hot.localizedDescription
                paused = true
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
                paused = true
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
    }

    private static func persist(_ frame: Frame, at address: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(frame).write(to: address, options: .atomic)
    }
}
