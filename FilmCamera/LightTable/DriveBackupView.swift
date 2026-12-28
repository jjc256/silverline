import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct DriveBackupView: View {
    let library: Library
    @Environment(\.dismiss) private var dismiss
    @AppStorage("silverline.driveFolderBookmark") private var bookmark = Data()
    @AppStorage("silverline.driveFolderName") private var folderName = ""
    @AppStorage("silverline.driveLastBackup") private var lastBackup = 0.0
    @State private var folder: URL?
    @State private var records: [FrameBackup.Catalog] = []
    @State private var selected: Set<String> = []
    @State private var selectedLocal: Set<UUID> = []
    @State private var selectingLocal = false
    @State private var operation: String?
    @State private var message: String?
    @State private var stopRequested = false
    @State private var picker: PickerMode?
    @State private var exportURLs: [URL] = []
    @State private var exportScratch: URL?

    private enum PickerMode: String, Identifiable { case folder, files, export; var id: String { rawValue } }
    private var busy: Bool { operation != nil }
    private var localFrames: [Frame] { selectingLocal ? library.frames.filter { selectedLocal.contains($0.id) } : library.frames }
    private var missingCount: Int { localFrames.filter { !$0.originalAvailable }.count }

    var body: some View {
        NavigationStack {
            List {
                Section("Google Drive folder") {
                    Button {
                        picker = .folder
                    } label: {
                        Label(folderName.isEmpty ? "Choose Google Drive folder" : folderName, systemImage: "folder")
                    }.disabled(busy)
                    Text("Choose a folder in Google Drive using Files. Sign in to the Drive app first and enable its Files location.")
                        .font(.caption).foregroundStyle(.secondary)
                    if lastBackup > 0 {
                        LabeledContent("Last verified copy", value: Date(timeIntervalSince1970: lastBackup).formatted(date: .abbreviated, time: .shortened))
                            .font(.subheadline)
                    }
                }
                Section("Back up") {
                    Button { selectingLocal.toggle(); selectedLocal.removeAll() } label: {
                        LabeledContent(selectingLocal ? "Choose frames" : "All frames", value: "\(localFrames.count)")
                    }.disabled(busy)
                    if selectingLocal {
                        ForEach(library.frames) { frame in
                            Button {
                                if !selectedLocal.insert(frame.id).inserted { selectedLocal.remove(frame.id) }
                            } label: {
                                HStack {
                                    Text(frame.date.formatted(date: .abbreviated, time: .shortened))
                                    Spacer()
                                    Text(frame.displayedStock.name).font(.caption).foregroundStyle(.secondary)
                                    Image(systemName: selectedLocal.contains(frame.id) ? "checkmark.circle.fill" : "circle")
                                }
                            }.disabled(busy)
                        }
                    }
                    if missingCount > 0 {
                        Text("\(missingCount) selected frames have no local original. Their available scan and metadata can still be backed up.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if localFrames.contains(where: \.scanArchived) {
                        Text("Developments removed with Free up space include only their thumbnails in this backup.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button(selectingLocal ? "Back up selected frames" : "Back up all frames", systemImage: "arrow.up.to.line") { backUp() }
                        .disabled(folder == nil || busy || localFrames.isEmpty)
                    Button("Export backup files via Files", systemImage: "square.and.arrow.up") { prepareExport() }
                        .disabled(busy || localFrames.isEmpty)
                    Text("The Files provider handles cloud syncing. Completed copies are checksum-verified on the device. Previous versions remain in the folder.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Restore") {
                    Button("Refresh backups", systemImage: "arrow.clockwise") { refresh() }
                        .disabled(folder == nil || busy)
                    if records.isEmpty && folder != nil { Text("No complete indexed backups found. You can also choose individual backup files below.").foregroundStyle(.secondary) }
                    ForEach(records) { record in
                        Button {
                            if !selected.insert(record.id).inserted { selected.remove(record.id) }
                        } label: {
                            HStack(spacing: 10) {
                                if let data = record.header.thumbnail, let image = UIImage(data: data) {
                                    Image(uiImage: image).resizable().scaledToFill().frame(width: 58, height: 58).clipped().cornerRadius(5)
                                } else {
                                    Image(systemName: "film").frame(width: 58, height: 58).foregroundStyle(.secondary)
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(record.header.stock)
                                    Text(record.header.date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                                    Text(record.header.originalIncluded ? "Original included" : "Scan / metadata only").font(.caption2)
                                    Text("Version \(record.backedUpAt.formatted(date: .abbreviated, time: .shortened))").font(.caption2)
                                    if library.frames.contains(where: { $0.id == record.header.frameID }) { Text("Already on \(Device.name) · restores a copy").font(.caption2) }
                                }.foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: selected.contains(record.id) ? "checkmark.circle.fill" : "circle")
                            }
                        }.disabled(busy)
                    }
                    if !records.isEmpty {
                        Button("Restore \(selected.count) selected", systemImage: "arrow.down.to.line") { restoreCatalog() }
                            .disabled(selected.isEmpty || busy)
                    }
                    Button("Choose individual backup files", systemImage: "folder.badge.plus") { picker = .files }
                        .disabled(busy)
                    Text("Restoring an existing frame creates a separate copy. Other frames stay in the library.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let operation {
                    Section {
                        HStack { ProgressView(); Text(operation).font(.subheadline) }
                        Button("Stop after current frame") { stopRequested = true }.disabled(stopRequested)
                    }
                }
                if let message { Section { Text(message).font(.subheadline) } }
            }
            .navigationTitle("Drive backup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(busy) } }
            .interactiveDismissDisabled(busy)
            .task { connectSavedFolder() }
            .sheet(item: $picker) { mode in
                BackupDocumentPicker(mode: mode.rawValue, exportURLs: exportURLs) { urls in
                    picker = nil
                    switch mode {
                    case .folder: if let url = urls.first { connect(url) }
                    case .files: if !urls.isEmpty { restoreFiles(urls) }
                    case .export:
                        if let scratch = exportScratch { try? FileManager.default.removeItem(at: scratch) }
                        exportURLs = []; exportScratch = nil
                        message = urls.isEmpty ? "Export cancelled." : "Backup files passed to Files. Check Google Drive for sync completion."
                    }
                }
            }
        }
    }

    private func connectSavedFolder() {
        guard folder == nil, !bookmark.isEmpty else { return }
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
            folder = url
            if stale { connect(url) } else { refresh() }
        } catch { message = "Choose your Google Drive folder again to renew access." }
    }

    private func connect(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            bookmark = try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
            if folder != url { lastBackup = 0 }
            folderName = url.lastPathComponent
            folder = url
            records = []; selected = []
            refresh()
        } catch { message = error.localizedDescription; folder = nil }
    }

    private func refresh() {
        guard let folder, !busy else { return }
        operation = "Reading backups…"
        Task {
            defer { operation = nil }
            do {
                records = try await Task.detached(priority: .userInitiated) {
                    let accessed = folder.startAccessingSecurityScopedResource()
                    defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
                    return try FrameBackup.list(folder)
                }.value
                selected.formIntersection(Set(records.map(\.id)))
                message = "\(Set(records.map { $0.header.frameID }).count) backed-up frames · \(records.count) versions."
            } catch { message = error.localizedDescription }
        }
    }

    private func start(_ label: String) -> Bool {
        do { try library.beginBackupOperation() } catch { message = error.localizedDescription; return false }
        operation = label; stopRequested = false; message = nil
        UIApplication.shared.isIdleTimerDisabled = true
        return true
    }

    private func end() {
        operation = nil
        library.endBackupOperation()
        UIApplication.shared.isIdleTimerDisabled = library.active != nil
    }

    /// Folders of prepared backup files left by an app that closed before removing them.
    /// Only for use while this screen is closed, when none of them is in use.
    static func leftovers() -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.lastPathComponent.hasPrefix("SilverlineBackup-") }
    }

    private func scratchFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "SilverlineBackup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func backUp() {
        guard let folder, start("Preparing backup…") else { return }
        let frames = localFrames, directory = library.directory
        Task {
            defer { end() }
            let accessed = folder.startAccessingSecurityScopedResource()
            defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
            var added = 0, unchanged = 0
            do {
                let scratch = try scratchFolder()
                defer { try? FileManager.default.removeItem(at: scratch) }
                var catalog = try await Task.detached { try FrameBackup.list(folder) }.value
                for (index, frame) in frames.enumerated() {
                    if stopRequested { break }
                    operation = "Backing up frame \(index + 1) of \(frames.count)…"
                    let existing = catalog
                    let result = try await Task.detached(priority: .userInitiated) {
                        let prepared = try FrameBackup.prepare(frame: frame, library: directory)
                        return try FrameBackup.backUp(prepared, to: folder, existing: existing, scratch: scratch)
                    }.value
                    if result.1 { catalog.append(result.0); added += 1; lastBackup = Date().timeIntervalSince1970 }
                    else { unchanged += 1 }
                    records = catalog.sorted { $0.header.date == $1.header.date ? $0.backedUpAt > $1.backedUpAt : $0.header.date > $1.header.date }
                }
                message = "\(added) new verified copies, \(unchanged) unchanged.\(stopRequested ? " Stopped." : " Check Drive for upload completion.")"
            } catch { message = "\(added) new copies completed. \(error.localizedDescription)" }
        }
    }

    private func prepareExport() {
        guard start("Preparing backup files…") else { return }
        let frames = localFrames, directory = library.directory
        Task {
            defer { end() }
            do {
                let scratch = try scratchFolder()
                exportScratch = scratch
                for (index, frame) in frames.enumerated() {
                    if stopRequested { break }
                    operation = "Preparing file \(index + 1) of \(frames.count)…"
                    let url = try await Task.detached(priority: .userInitiated) {
                        let prepared = try FrameBackup.prepare(frame: frame, library: directory)
                        let output = scratch.appending(path: FrameBackup.archiveName(prepared.header, token: String(prepared.header.fingerprint.prefix(12))))
                        _ = try FrameBackup.write(prepared, to: output)
                        return output
                    }.value
                    exportURLs.append(url)
                }
                if !exportURLs.isEmpty { picker = .export }
                else { try? FileManager.default.removeItem(at: scratch); exportScratch = nil }
            } catch {
                if let scratch = exportScratch { try? FileManager.default.removeItem(at: scratch) }
                exportScratch = nil; exportURLs = []; message = error.localizedDescription
            }
        }
    }

    private func restoreCatalog() {
        guard let folder else { return }
        let items = records.filter { selected.contains($0.id) }.map { (folder.appending(path: $0.archive), Optional($0)) }
        restore(items, scopedFolder: folder)
    }

    private func restoreFiles(_ urls: [URL]) { restore(urls.map { ($0, nil) }, scopedFolder: nil) }

    private func restore(_ items: [(URL, FrameBackup.Catalog?)], scopedFolder: URL?) {
        guard start("Preparing restore…") else { return }
        let directory = library.directory
        Task {
            defer { end() }
            let folderAccess = scopedFolder?.startAccessingSecurityScopedResource() ?? false
            defer { if folderAccess { scopedFolder?.stopAccessingSecurityScopedResource() } }
            var restored = 0, failures: [String] = []
            for (index, item) in items.enumerated() {
                if stopRequested { break }
                operation = "Restoring frame \(index + 1) of \(items.count)…"
                let stage = directory.appending(path: ".backup-restore-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: stage) }
                do {
                    let record = try await Task.detached(priority: .userInitiated) {
                        let accessed = scopedFolder == nil && item.0.startAccessingSecurityScopedResource()
                        defer { if accessed { item.0.stopAccessingSecurityScopedResource() } }
                        return try FrameBackup.coordinated(item.0) { try FrameBackup.unpack($0, to: stage, expected: item.1) }
                    }.value
                    _ = try library.adoptBackup(record, staged: stage)
                    restored += 1
                } catch { failures.append(error.localizedDescription) }
            }
            selected = []
            message = "Restored \(restored) frames.\(stopRequested ? " Stopped." : "")"
            if let first = failures.first { message? += " \(failures.count) failed: \(first)" }
        }
    }
}

private struct BackupDocumentPicker: UIViewControllerRepresentable {
    let mode: String
    let exportURLs: [URL]
    let completion: ([URL]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker: UIDocumentPickerViewController
        if mode == "export" { picker = UIDocumentPickerViewController(forExporting: exportURLs, asCopy: true) }
        else { picker = UIDocumentPickerViewController(forOpeningContentTypes: mode == "folder" ? [.folder] : [FrameBackup.type, .data], asCopy: false) }
        picker.allowsMultipleSelection = mode == "files" || mode == "export"
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let completion: ([URL]) -> Void
        init(completion: @escaping ([URL]) -> Void) { self.completion = completion }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { completion(urls) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completion([]) }
    }
}
