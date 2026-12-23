import CryptoKit
@preconcurrency import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Uses the Photos library (and any cloud backup of it, such as Google Photos)
/// as storage for originals and developments, so they can leave the iPhone's
/// Silverline library. Nothing is removed until its copy in Photos is confirmed.
@MainActor enum PhotosArchive {
    // MARK: Saving

    /// Saves single-file originals to Photos and records their asset identifiers.
    static func saveOriginals(_ frames: [Frame], library: Library) async {
        let pending = frames.filter { $0.originalCanBeArchived && $0.originalAvailable && !$0.originalSavedToPhotos }
        guard !pending.isEmpty else { return }
        guard await access(.addOnly) else {
            library.notice = "Allow Silverline to add photos in iPhone Settings."
            return
        }
        var saved = 0, failed: [String] = []
        for (index, frame) in pending.enumerated() {
            library.photosCheckProgress = "Saving originals to Photos · \(index + 1) of \(pending.count)"
            let url = frame.original(in: library.directory)
            let date = Developer.captureDate(for: frame, source: url)
            let name = "Silverline-\(frame.id.uuidString.prefix(8)).\(frame.input.fileExtension)"
            do {
                let id = try await createAsset(url, date: date, filename: name)
                try library.recordOriginalSave(frame: frame.id, assetID: id)
                saved += 1
            } catch { failed.append(error.localizedDescription) }
        }
        library.photosCheckProgress = nil
        library.notice = failed.isEmpty
            ? (pending.count == 1 ? nil : "Saved \(saved) originals to Photos.")
            : "Saved \(saved) of \(pending.count) originals to Photos. \(failed[0])"
    }

    /// Saves finished developments that are not in Photos yet.
    static func saveDevelopments(_ frames: [Frame], library: Library) async {
        let pending = frames.filter { $0.finishedID != nil && !$0.savedToPhotos && !$0.scanArchived && !$0.driveOnly }
        guard !pending.isEmpty else { return }
        var saved = 0, failed: [String] = []
        for (index, frame) in pending.enumerated() {
            guard let run = frame.finishedID else { continue }
            library.photosCheckProgress = "Saving developments to Photos · \(index + 1) of \(pending.count)"
            let video = frame.input == .video
            let url = frame.run(run, in: library.directory).appending(path: video ? "film.mov" : "scan.heic")
            let date = video ? frame.date : Developer.captureDate(for: frame, source: frame.original(in: library.directory))
            do {
                try await library.withRetainedDevelopment(frame: frame.id, run: run) {
                    try await PhotosExport.save(url, captureDate: date, video: video)
                }
                try library.recordPhotosSave(frame: frame.id, run: run)
                saved += 1
            } catch { failed.append(error.localizedDescription) }
        }
        library.photosCheckProgress = nil
        library.notice = failed.isEmpty ? "Saved \(saved) developments to Photos."
            : "Saved \(saved) of \(pending.count) developments to Photos. \(failed[0])"
    }

    // MARK: Freeing space

    /// Removes local originals whose copy in Photos matches byte for byte.
    static func removeOriginals(_ frames: [Frame], library: Library) async {
        let candidates = frames.filter { $0.originalCanBeArchived && $0.originalAvailable && $0.originalSavedToPhotos }
        guard !candidates.isEmpty else { return }
        guard await access(.readWrite) else {
            library.notice = "Allow Silverline to read your Photos library in iPhone Settings so it can confirm each original before removing it."
            return
        }
        var removed = 0, freed: Int64 = 0, unverified = 0
        for (index, frame) in candidates.enumerated() {
            library.photosCheckProgress = "Checking originals in Photos · \(index + 1) of \(candidates.count)"
            let url = frame.original(in: library.directory)
            guard let id = frame.originalAssetID, let resource = resource(assetID: id, for: frame.input) else {
                unverified += 1
                continue
            }
            do {
                let local = try digestFile(url)
                let remote = try await digestResource(resource)
                guard local == remote else {
                    unverified += 1
                    continue
                }
                let bytes = library.originalBytes(frame)
                try library.archiveOriginal(frame: frame.id)
                removed += 1
                freed += bytes
            } catch { unverified += 1 }
        }
        library.photosCheckProgress = nil
        var message = "Removed \(removed) originals from this iPhone, freeing \(format(freed)). They stay in Photos."
        if unverified > 0 {
            message += " \(unverified) couldn't be confirmed in Photos and were kept."
        }
        library.notice = message
    }

    /// Replaces developments already saved to Photos with thumbnails.
    static func removeDevelopments(_ frames: [Frame], library: Library) {
        var removed = 0, freed: Int64 = 0, failed = 0
        for frame in frames where frame.savedToPhotos && !frame.scanArchived {
            let bytes = library.developmentBytes(frame)
            do {
                try library.archiveDevelopment(frame: frame.id)
                removed += 1
                freed += bytes
            } catch { failed += 1 }
        }
        var message = "Removed \(removed) developments from this iPhone, freeing \(format(freed)). The scans stay in Photos."
        if failed > 0 { message += " \(failed) are developing and were kept." }
        library.notice = message
    }

    // MARK: Restoring and importing

    /// Restores an archived original from the asset it was saved as.
    /// Returns false if that asset is no longer in Photos.
    static func restoreOriginal(_ frame: Frame, library: Library) async throws -> Bool {
        guard await access(.readWrite) else {
            throw FilmError.message("Allow Silverline to read your Photos library in iPhone Settings to restore originals.")
        }
        guard let id = frame.originalAssetID, let resource = resource(assetID: id, for: frame.input) else { return false }
        library.photosCheckProgress = "Restoring original from Photos…"
        defer { library.photosCheckProgress = nil }
        let file = try await write(resource)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try library.restoreOriginal(frame: frame.id, from: file, assetID: id)
        return true
    }

    /// Restores an archived original from a photo the person picked, such as
    /// a copy downloaded again from a cloud backup.
    static func restoreOriginal(_ frame: Frame, fromAsset id: String, library: Library) async throws {
        guard await access(.readWrite) else {
            throw FilmError.message("Allow Silverline to read your Photos library in iPhone Settings to restore originals.")
        }
        guard let resource = resource(assetID: id, for: frame.input) else {
            throw FilmError.message(frame.input == .heic ? "That photo has no HEIC original." : "That photo has no RAW original.")
        }
        library.photosCheckProgress = "Restoring original from Photos…"
        defer { library.photosCheckProgress = nil }
        let file = try await write(resource)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try library.restoreOriginal(frame: frame.id, from: file, assetID: id)
    }

    /// Imports picked RAW photos. A photo that is an archived Silverline
    /// original goes back into its own frame; others become new frames.
    static func importAssets(_ ids: [String], library: Library, stock: Stock) async {
        guard !ids.isEmpty else { return }
        guard await access(.readWrite) else {
            library.notice = "Allow Silverline to read your Photos library in iPhone Settings to import RAW photos."
            return
        }
        var imported = 0, restored = 0, skipped = 0
        var lastError: String?
        for (index, id) in ids.enumerated() {
            library.photosCheckProgress = "Importing from Photos · \(index + 1) of \(ids.count)"
            if let frame = library.frames.first(where: { $0.originalAssetID == id }) {
                if !frame.originalAvailable && !frame.driveOnly {
                    do {
                        try await restoreOriginal(frame, fromAsset: id, library: library)
                        restored += 1
                    } catch { lastError = error.localizedDescription }
                } else { skipped += 1 }
                continue
            }
            guard let resource = resource(assetID: id, for: .imported) else {
                skipped += 1
                continue
            }
            do {
                let file = try await write(resource)
                defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                try library.importDNG(file, stock: stock)
                imported += 1
            } catch { lastError = error.localizedDescription }
        }
        library.photosCheckProgress = nil
        var parts: [String] = []
        if imported > 0 { parts.append("Imported \(imported) RAW photos.") }
        if restored > 0 { parts.append("Restored \(restored) originals to their frames.") }
        if skipped > 0 { parts.append("Skipped \(skipped) that have no RAW original or are already in the library.") }
        if let lastError { parts.append(lastError) }
        library.notice = parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: PhotoKit

    private static func access(_ level: PHAccessLevel) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: level)
        return status == .authorized || status == .limited
    }

    nonisolated private static func createAsset(_ url: URL, date: Date?, filename: String) async throws -> String {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw FilmError.message("This original is unavailable.")
        }
        let identifier = AssetIdentifier()
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            let request = PHAssetCreationRequest.forAsset()
            if let date { request.creationDate = date }
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = filename
            request.addResource(with: .photo, fileURL: url, options: options)
            identifier.value = request.placeholderForCreatedAsset?.localIdentifier
        }
        guard let id = identifier.value else { throw FilmError.message("Photos did not return the saved original.") }
        return id
    }

    /// The asset's original file of the kind the frame needs, never an edited render.
    private static func resource(assetID: String, for input: Input) -> PHAssetResource? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else { return nil }
        let wanted: UTType = input == .heic ? .heic : .rawImage
        return PHAssetResource.assetResources(for: asset).first { resource in
            (resource.type == .photo || resource.type == .alternatePhoto)
                && UTType(resource.uniformTypeIdentifier)?.conforms(to: wanted) == true
        }
    }

    nonisolated private static func write(_ resource: PHAssetResource) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ext = UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension ?? "dng"
        let file = folder.appending(path: "original.\(ext)")
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await PHAssetResourceManager.default().writeData(for: resource, toFile: file, options: options)
        return file
    }

    nonisolated private static func digestFile(_ url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty { digest.update(data: chunk) }
        return Data(digest.finalize())
    }

    nonisolated private static func digestResource(_ resource: PHAssetResource) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            let digest = Digest()
            PHAssetResourceManager.default().requestData(for: resource, options: options) { data in
                digest.update(data)
            } completionHandler: { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: digest.finish()) }
            }
        }
    }

    private final class AssetIdentifier: @unchecked Sendable {
        var value: String?
    }

    private final class Digest: @unchecked Sendable {
        private let lock = NSLock()
        private var digest = SHA256()
        func update(_ data: Data) { lock.lock(); digest.update(data: data); lock.unlock() }
        func finish() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return Data(digest.finalize())
        }
    }
}

/// Summarizes what can move to Photos and frees space in two steps:
/// save copies to Photos, then remove the local files.
struct FreeSpaceView: View {
    let library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var summary = Summary()
    @State private var confirming: Removal?

    private enum Removal: Identifiable {
        case originals, developments
        var id: Self { self }
    }

    private struct Summary {
        var unsavedOriginals: [Frame] = []
        var savedOriginals: [Frame] = []
        var savedOriginalBytes: Int64 = 0
        var unsavedOriginalBytes: Int64 = 0
        var unsavedDevelopments: [Frame] = []
        var savedDevelopments: [Frame] = []
        var savedDevelopmentBytes: Int64 = 0
        var unsavedDevelopmentBytes: Int64 = 0
        var unsupported = 0
    }

    private var busy: Bool { library.photosCheckProgress != nil }

    var body: some View {
        NavigationStack {
            List {
                if let progress = library.photosCheckProgress {
                    HStack {
                        ProgressView()
                        Text(progress)
                    }
                }
                Section {
                    row("Developments saved to Photos", summary.savedDevelopments.count, summary.savedDevelopmentBytes)
                    Button("Remove from iPhone (\(PhotosArchive.format(summary.savedDevelopmentBytes)))", role: .destructive) {
                        confirming = .developments
                    }
                    .disabled(busy || summary.savedDevelopments.isEmpty)
                    row("Not saved yet", summary.unsavedDevelopments.count, summary.unsavedDevelopmentBytes)
                    Button("Save \(summary.unsavedDevelopments.count) to Photos") {
                        Task {
                            await PhotosArchive.saveDevelopments(summary.unsavedDevelopments, library: library)
                            refresh()
                        }
                    }
                    .disabled(busy || summary.unsavedDevelopments.isEmpty)
                } header: {
                    Text("Developed scans and films")
                } footer: {
                    Text("A removed development keeps a thumbnail, its stock and settings. Redevelop to bring back the full files.")
                }
                Section {
                    row("Originals saved to Photos", summary.savedOriginals.count, summary.savedOriginalBytes)
                    Button("Remove from iPhone (\(PhotosArchive.format(summary.savedOriginalBytes)))", role: .destructive) {
                        confirming = .originals
                    }
                    .disabled(busy || summary.savedOriginals.isEmpty)
                    row("Not saved yet", summary.unsavedOriginals.count, summary.unsavedOriginalBytes)
                    Button("Save \(summary.unsavedOriginals.count) to Photos") {
                        Task {
                            await PhotosArchive.saveOriginals(summary.unsavedOriginals, library: library)
                            refresh()
                        }
                    }
                    .disabled(busy || summary.unsavedOriginals.isEmpty)
                } header: {
                    Text("RAW and HEIC originals")
                } footer: {
                    Text("Each original is compared byte for byte with its copy in Photos before it is removed. Restore it from the frame to develop again."
                         + (summary.unsupported > 0 ? " \(summary.unsupported) HDR brackets, multiple exposures and videos need files Photos can't keep, so they stay here." : ""))
                }
            }
            .navigationTitle("Free up space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(busy) }
            }
        }
        .onAppear(perform: refresh)
        .interactiveDismissDisabled(busy)
        .confirmationDialog(confirming == .originals ? "Remove originals from this iPhone?" : "Remove developments from this iPhone?",
                            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible, presenting: confirming) { removal in
            Button("Remove", role: .destructive) {
                switch removal {
                case .developments:
                    PhotosArchive.removeDevelopments(summary.savedDevelopments, library: library)
                    refresh()
                case .originals:
                    Task {
                        await PhotosArchive.removeOriginals(summary.savedOriginals, library: library)
                        refresh()
                    }
                }
            }
        } message: { removal in
            Text(removal == .originals
                 ? "Silverline checks each copy in Photos first. Keep these photos in Photos (or your cloud backup) to develop them again."
                 : "The full scans stay in Photos. Silverline keeps thumbnails and can redevelop from the originals.")
        }
    }

    private func row(_ title: String, _ count: Int, _ bytes: Int64) -> some View {
        LabeledContent(title, value: "\(count) · \(PhotosArchive.format(bytes))")
    }

    private func refresh() {
        var next = Summary()
        for frame in library.frames where library.active != frame.id && frame.state != .developing && frame.state != .queued && !frame.driveOnly {
            if frame.finishedID != nil && !frame.scanArchived {
                let bytes = library.developmentBytes(frame)
                if frame.savedToPhotos {
                    next.savedDevelopments.append(frame)
                    next.savedDevelopmentBytes += bytes
                } else {
                    next.unsavedDevelopments.append(frame)
                    next.unsavedDevelopmentBytes += bytes
                }
            }
            guard frame.originalAvailable else { continue }
            guard frame.originalCanBeArchived else {
                if frame.input != .chart { next.unsupported += 1 }
                continue
            }
            let bytes = library.originalBytes(frame)
            if frame.originalSavedToPhotos {
                next.savedOriginals.append(frame)
                next.savedOriginalBytes += bytes
            } else {
                next.unsavedOriginals.append(frame)
                next.unsavedOriginalBytes += bytes
            }
        }
        summary = next
    }
}
