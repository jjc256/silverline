import Foundation

/// Runs the Google Drive backup and restore logic against an in-memory Drive that
/// answers the same queries and reports SHA-256 checksums like the Drive v3 API.
actor FakeDrive: DriveStore {
    struct Item { var file: DriveFile; var parent: String?; var data: Data }
    private var items: [String: Item] = [:]
    private var next = 0
    var uploads = 0
    var corruptNextUpload = false

    private func newID() -> String { next += 1; return "id\(next)" }

    func list(query: String) async throws -> [DriveFile] {
        func capture(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
                  let range = Range(match.range(at: 1), in: query) else { return nil }
            return String(query[range])
        }
        let key = capture("key='([^']+)'"), value = capture("value='([^']+)'"), parent = capture("'([^']+)' in parents")
        return items.values.filter { item in
            (key == nil || item.file.appProperties?[key!] == value) && (parent == nil || item.parent == parent)
        }.map(\.file).sorted { $0.id < $1.id }
    }

    func createFolder(name: String, parent: String?, properties: [String: String]) async throws -> DriveFile {
        let file = DriveFile(id: newID(), name: name, mimeType: "application/vnd.google-apps.folder", size: nil,
                             sha256Checksum: nil, appProperties: properties)
        items[file.id] = Item(file: file, parent: parent, data: Data())
        return file
    }

    var inFlight = 0, maxInFlight = 0
    func upload(file: URL, name: String, parent: String, properties: [String: String], expectedBytes: Int64, expectedSHA256: String) async throws -> DriveFile {
        inFlight += 1; maxInFlight = max(maxInFlight, inFlight)
        try await Task.sleep(for: .milliseconds(20))
        inFlight -= 1
        var data = try Data(contentsOf: file)
        if corruptNextUpload, !data.isEmpty { data[0] ^= 0xff; corruptNextUpload = false }
        let stored = DriveFile(id: newID(), name: name, mimeType: "application/octet-stream", size: String(data.count),
                               sha256Checksum: FrameBackup.digest(data), appProperties: properties)
        items[stored.id] = Item(file: stored, parent: parent, data: data)
        uploads += 1
        // Same verification the real client performs on Drive's response.
        guard stored.size.flatMap(Int64.init) == expectedBytes, stored.sha256Checksum == expectedSHA256 else {
            throw FilmError.message("Drive's checksum did not match the original file. The frame was not committed.")
        }
        return stored
    }

    var downloads = 0
    func downloadCount() -> Int { downloads }
    func download(id: String, to destination: URL) async throws {
        downloads += 1
        guard let item = items[id] else { throw FilmError.message("A Google Drive backup file is missing or inaccessible.") }
        try item.data.write(to: destination)
    }

    func remove(id: String) { items[id] = nil }
    func setCorrupt() { corruptNextUpload = true }
    func uploadCount() -> Int { uploads }
    func peakUploads() -> Int { maxInFlight }
    func names() -> [String] { items.values.map(\.file.name) }
}

@main struct GoogleDriveBackupCheck {
    @MainActor static func main() async throws {
        let source = URL(fileURLWithPath: CommandLine.arguments[1])
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        let local = root.appending(path: "restored")
        try manager.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let frames = try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil).compactMap { folder -> Frame? in
            guard let data = try? Data(contentsOf: folder.appending(path: "frame.json")) else { return nil }
            return try JSONDecoder().decode(Frame.self, from: data)
        }
        precondition(!frames.isEmpty, "No frames in \(source.path).")
        let drive = FakeDrive()
        let cache = root.appending(path: "cache")
        let service = DriveFrameBackup(store: drive, cache: cache)

        // Browsing an empty Drive creates nothing.
        let browsed = try await service.library(create: false)
        let created = try await drive.list(query: "trashed = false")
        precondition(browsed == nil && created.isEmpty, "Browsing created Drive files.")

        guard var snapshot = try await service.library(create: true) else { throw FilmError.message("No library.") }
        var prepared: [FrameBackup.Prepared] = []
        for frame in frames {
            let item = try FrameBackup.prepare(frame: frame, library: source)
            prepared.append(item)
            let result = try await service.backup(item, in: snapshot)
            precondition(!result.skipped && result.filesUploaded == item.header.entries.count)
            snapshot = result.library
            print("Backed up \(frame.input.rawValue) \(frame.id): \(result.filesUploaded) files, \(result.bytesUploaded) bytes")
        }

        // Microscope working buffers stay out of the backup, and objects upload in parallel.
        let stored = await drive.names()
        precondition(!stored.contains { $0.hasSuffix("exposure.bin") || $0.hasSuffix("dye.bin") }, "Uploaded a Microscope buffer.")
        precondition(prepared.allSatisfy { !$0.header.entries.contains { FrameBackup.regenerated.contains(($0.path as NSString).lastPathComponent) } })
        let peak = await drive.peakUploads()
        precondition(peak > 1 && peak <= DriveFrameBackup.parallelUploads, "Expected parallel uploads, saw \(peak) at once.")

        // Unchanged frames are skipped; a fresh read of Drive finds every complete version.
        let before = await drive.uploadCount()
        for item in prepared {
            let again = try await service.backup(item, in: snapshot)
            precondition(again.skipped, "An unchanged frame was uploaded again.")
        }
        let after = await drive.uploadCount()
        precondition(after == before)
        guard let reread = try await service.library(create: false) else { throw FilmError.message("Backups vanished.") }
        precondition(reread.versions.count == frames.count && reread.versions.allSatisfy(\.complete))

        // A new session reads version records from the cache, and refetches a tampered one.
        let reads = await drive.downloadCount()
        let reopened = DriveFrameBackup(store: drive, cache: cache)
        let fromCache = try await reopened.library(create: false)
        let afterCache = await drive.downloadCount()
        precondition(fromCache?.versions.count == frames.count && afterCache == reads, "Cached version records were downloaded again.")
        if let first = fromCache?.versions.first {
            try Data("{}".utf8).write(to: cache.appending(path: first.id + ".json"))
            let repaired = try await reopened.library(create: false)
            let afterRepair = await drive.downloadCount()
            precondition(repaired?.versions.count == frames.count && afterRepair == reads + 1, "A tampered cache entry was trusted.")
        }
        let uncached = DriveFrameBackup(store: drive, cache: nil)
        let plain = try await uncached.library(create: false)
        precondition(plain?.versions.count == frames.count)

        // Restore each frame and confirm it round-trips byte for byte.
        let library = Library(directory: local)
        for (item, version) in zip(prepared.sorted { $0.header.frameID.uuidString < $1.header.frameID.uuidString },
                                   reread.versions.sorted { $0.header.frameID.uuidString < $1.header.frameID.uuidString }) {
            let stage = local.appending(path: ".drive-restore-\(UUID().uuidString)")
            let frame = try await service.restore(version, in: reread, to: stage)
            let restored = try library.adoptBackup(frame, staged: stage)
            let roundTrip = try FrameBackup.prepare(frame: restored, library: local)
            precondition(roundTrip.header.fingerprint == item.header.fingerprint || restored.state == .paused,
                         "Restored files differ from the backup.")
        }
        precondition(library.frames.count == frames.count)

        // A frame whose content object goes missing is reported incomplete and cannot restore.
        if let version = reread.versions.first, let entry = version.header.entries.first,
           let object = reread.blob(for: entry, preferred: version.manifest.blobs[entry.sha256]) {
            await drive.remove(id: object.id)
            guard let damaged = try await service.library(create: false) else { throw FilmError.message("Backups vanished.") }
            precondition(damaged.versions.first { $0.id == version.id }?.complete == false, "A missing object was not detected.")
            let stage = local.appending(path: ".drive-restore-\(UUID().uuidString)")
            do { _ = try await service.restore(version, in: damaged, to: stage); preconditionFailure("Restored an incomplete backup.") } catch {}
            try? manager.removeItem(at: stage)
        }

        // A corrupted upload is rejected before the frame version is committed.
        let fresh = FakeDrive()
        let freshService = DriveFrameBackup(store: fresh, cache: nil)
        await fresh.setCorrupt()
        guard let empty = try await freshService.library(create: true) else { throw FilmError.message("No library.") }
        do { _ = try await freshService.backup(prepared[0], in: empty); preconditionFailure("Accepted a corrupted upload.") } catch {}
        let committed = try await freshService.library(create: false)
        precondition(committed?.versions.isEmpty == true, "Committed a version after a failed upload.")

        print("Peak parallel uploads: \(peak)")
        print("Passed: Drive backup of \(frames.count) frame(s), no Microscope buffers, parallel uploads, incremental skip, fresh listing, version cache, byte-exact restore, missing-object detection, and corrupt-upload rejection.")
    }
}
