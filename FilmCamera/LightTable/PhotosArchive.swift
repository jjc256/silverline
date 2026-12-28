@preconcurrency import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Saves copies of originals and developments to Photos, and imports from it. These
/// copies are for the person using the app; backups and freeing space never rely on them.
@MainActor enum PhotosArchive {
    // MARK: Saving

    /// Saves single-file originals to Photos and records their asset identifiers.
    static func saveOriginals(_ frames: [Frame], library: Library) async {
        let pending = frames.filter { $0.originalCanBeArchived && $0.originalAvailable && !$0.originalSavedToPhotos }
        guard !pending.isEmpty else { return }
        guard await access(.addOnly) else {
            library.notice = "Allow Silverline to add photos in \(Device.isMac ? "System" : "iPhone") Settings."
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
                    try await PhotosExport.save(url, as: ExportIdentity(frame: frame.id, run: run), turns: frame.turns, captureDate: date, video: video)
                }
                try library.recordPhotosSave(frame: frame.id, run: run)
                saved += 1
            } catch { failed.append(error.localizedDescription) }
        }
        library.photosCheckProgress = nil
        library.notice = failed.isEmpty ? "Saved \(saved) developments to Photos."
            : "Saved \(saved) of \(pending.count) developments to Photos. \(failed[0])"
    }

    // MARK: Restoring and importing

    /// Restores an archived original from the asset it was saved as.
    /// Returns false if that asset is no longer in Photos.
    static func restoreOriginal(_ frame: Frame, library: Library) async throws -> Bool {
        guard await access(.readWrite) else {
            throw FilmError.message("Allow Silverline to read your Photos library in \(Device.isMac ? "System" : "iPhone") Settings to restore originals.")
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
            throw FilmError.message("Allow Silverline to read your Photos library in \(Device.isMac ? "System" : "iPhone") Settings to restore originals.")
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
            library.notice = "Allow Silverline to read your Photos library in \(Device.isMac ? "System" : "iPhone") Settings to import RAW photos."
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

    private final class AssetIdentifier: @unchecked Sendable {
        var value: String?
    }
}

/// Removes files from the iPhone that Google Drive has a verified copy of. Copies saved
/// to Photos are a personal extra and never decide what can be removed.
struct FreeSpaceView: View {
    let library: Library
    @Environment(DriveSync.self) private var sync
    @Environment(\.dismiss) private var dismiss
    @State private var summary = Summary()
    @State private var confirming: DriveSync.Freeable?
    @State private var confirmingCaptures = false
    @State private var working = false

    private struct Group {
        var frames: [UUID] = []
        var bytes: Int64 = 0
        mutating func add(_ frame: Frame, _ size: Int64) { frames.append(frame.id); bytes += size }
    }

    private struct Summary {
        var developments = Group(), waitingDevelopments = Group()
        var originals = Group(), waitingOriginals = Group()
        var unsavedDevelopments: [Frame] = [], unsavedOriginals: [Frame] = []
        var captures = Group(), waitingCaptures = Group()
        /// Backed-up captures not marked Keep on iPhone, counted with their developments.
        var removableCaptures = Group()
        var leftovers: [URL] = [], leftoverBytes: Int64 = 0
    }

    private var busy: Bool { working || library.photosCheckProgress != nil }

    var body: some View {
        NavigationStack {
            List {
                if working || library.photosCheckProgress != nil {
                    HStack {
                        ProgressView()
                        Text(library.photosCheckProgress ?? "Checking Google Drive backups…")
                    }
                }
                if !sync.signedIn {
                    Text("Sign in to Google Drive from the Light Table menu first. Silverline only removes files that are backed up there.")
                }
                Section {
                    row("Backed up to Google Drive", summary.developments)
                    Button("Remove from \(Device.name) (\(PhotosArchive.format(summary.developments.bytes)))", role: .destructive) { confirming = .developments }
                        .disabled(busy || summary.developments.frames.isEmpty)
                    row("Not backed up yet", summary.waitingDevelopments)
                } header: {
                    Text("Developed scans and films")
                } footer: {
                    Text("A removed development keeps a thumbnail, its stock and settings. The full files stay in Google Drive and can be downloaded from the frame.")
                }
                Section {
                    row("Backed up to Google Drive", summary.originals)
                    Button("Remove from \(Device.name) (\(PhotosArchive.format(summary.originals.bytes)))", role: .destructive) { confirming = .originals }
                        .disabled(busy || summary.originals.frames.isEmpty)
                    row("Not backed up yet", summary.waitingOriginals)
                } header: {
                    Text("RAW and HEIC originals")
                } footer: {
                    Text("Each original is compared with its Google Drive checksum before it is removed. Download it from the frame to develop again.")
                }
                if !summary.captures.frames.isEmpty || !summary.waitingCaptures.frames.isEmpty {
                    Section {
                        row("Backed up to Google Drive", summary.captures)
                        Button("Remove from \(Device.name) (\(PhotosArchive.format(summary.removableCaptures.bytes)))", role: .destructive) { confirmingCaptures = true }
                            .disabled(busy || summary.removableCaptures.frames.isEmpty)
                            .confirmationDialog("Remove \(summary.removableCaptures.frames.count) recordings and their developments from this \(Device.name)?",
                                                isPresented: $confirmingCaptures, titleVisibility: .visible) {
                                Button("Remove", role: .destructive) { removeCaptures() }
                            } message: {
                                Text("Silverline checks each copy in Google Drive first. Nothing is deleted from Google Drive. Open a frame to download it again.")
                            }
                        row("Not backed up yet", summary.waitingCaptures)
                    } header: {
                        Text("Videos, HDR brackets and multiple exposures")
                    } footer: {
                        Text("What the camera recorded, before development. Removing one also removes its developed film or scan, so the button can free more than the size above. A thumbnail and the settings stay. Frames marked Keep on \(Device.name) are left alone.")
                    }
                }
                if !summary.leftovers.isEmpty {
                    Section {
                        Button("Remove leftover files (\(PhotosArchive.format(summary.leftoverBytes)))", role: .destructive) { removeLeftovers() }
                            .disabled(busy)
                    } footer: {
                        Text("Backup files prepared for the Files app that were never cleaned up, because Silverline closed first. They are copies. Your frames stay where they are.")
                    }
                }
                Section {
                    Button("Save \(summary.unsavedDevelopments.count) developments to Photos") {
                        Task {
                            await PhotosArchive.saveDevelopments(summary.unsavedDevelopments, library: library)
                            refresh()
                        }
                    }
                    .disabled(busy || summary.unsavedDevelopments.isEmpty)
                    Button("Save \(summary.unsavedOriginals.count) originals to Photos") {
                        Task {
                            await PhotosArchive.saveOriginals(summary.unsavedOriginals, library: library)
                            refresh()
                        }
                    }
                    .disabled(busy || summary.unsavedOriginals.isEmpty)
                } header: {
                    Text("Your copies in Photos")
                } footer: {
                    Text("Optional. Saving to Photos doesn't affect backups or what can be removed.")
                }
            }
            .navigationTitle("Free up space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(busy) }
            }
        }
        .onAppear(perform: refresh)
        .onChange(of: sync.states) { refresh() }
        .interactiveDismissDisabled(busy)
        .confirmationDialog(confirming == .originals ? "Remove originals from this \(Device.name)?" : "Remove developments from this \(Device.name)?",
                            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible, presenting: confirming) { kind in
            Button("Remove", role: .destructive) {
                let ids = kind == .originals ? summary.originals.frames : summary.developments.frames
                working = true
                Task {
                    await sync.free(kind, frames: ids)
                    working = false
                    refresh()
                }
            }
        } message: { _ in
            Text("Silverline checks each copy in Google Drive first. Nothing is deleted from Google Drive.")
        }
    }

    private func row(_ title: String, _ group: Group) -> some View {
        LabeledContent(title, value: "\(group.frames.count) · \(PhotosArchive.format(group.bytes))")
    }

    private func refresh() {
        var next = Summary()
        let backups = sync.cloud?.latest ?? [:]
        for frame in library.frames where library.active != frame.id && frame.state != .developing && frame.state != .queued && !frame.driveOnly {
            let header = sync.state(frame.id) == .synced ? backups[frame.id]?.header : nil
            if frame.finishedID != nil && !frame.scanArchived {
                let bytes = library.developmentBytes(frame)
                if header?.scanIncluded == true { next.developments.add(frame, bytes) } else { next.waitingDevelopments.add(frame, bytes) }
                if !frame.savedToPhotos { next.unsavedDevelopments.append(frame) }
            }
            guard frame.originalAvailable else { continue }
            guard frame.originalCanBeArchived else {
                if frame.input != .chart {
                    let bytes = library.captureBytes(frame)
                    if header?.originalIncluded == true {
                        next.captures.add(frame, bytes)
                        if !sync.keeps(frame.id) { next.removableCaptures.add(frame, bytes + library.developmentBytes(frame)) }
                    } else { next.waitingCaptures.add(frame, bytes) }
                }
                continue
            }
            let bytes = library.originalBytes(frame)
            if header?.originalIncluded == true { next.originals.add(frame, bytes) } else { next.waitingOriginals.add(frame, bytes) }
            if !frame.originalSavedToPhotos { next.unsavedOriginals.append(frame) }
        }
        next.leftovers = DriveBackupView.leftovers()
        next.leftoverBytes = next.leftovers.reduce(0) { total, folder in
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            return total + files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
        summary = next
    }

    private func removeCaptures() {
        let ids = summary.removableCaptures.frames
        working = true
        Task {
            let removed = await sync.removeDownloads(ids)
            if removed == ids.count { library.notice = "Removed \(removed) frames from this \(Device.name). They stay in Google Drive." }
            working = false
            refresh()
        }
    }

    private func removeLeftovers() {
        for folder in summary.leftovers { try? FileManager.default.removeItem(at: folder) }
        refresh()
    }
}
