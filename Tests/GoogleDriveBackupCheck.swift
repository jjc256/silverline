import Foundation

/// Runs the Google Drive backup and restore logic against an in-memory Drive that
/// answers the same queries and reports SHA-256 checksums like the Drive v3 API.
actor FakeDrive: DriveStore {
    struct Item { var file: DriveFile; var parent: String?; var data: Data; var trashed = false }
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
        let trashed = query.contains("trashed = true")
        return items.values.filter { item in
            item.trashed == trashed && (key == nil || item.file.appProperties?[key!] == value) && (parent == nil || item.parent == parent)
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
                               sha256Checksum: FrameBackup.digest(data), appProperties: properties, createdTime: Date())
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
    var deletes = 0
    func delete(id: String) async throws { deletes += 1; items[id] = nil }
    func deleteCount() -> Int { deletes }
    /// Fails after this many more trash changes, as if the connection dropped.
    var trashChangesLeft = Int.max
    func limitTrashChanges(_ count: Int) { trashChangesLeft = count }
    func setTrashed(_ trashed: Bool, id: String, properties: [String: String?]) async throws {
        guard trashChangesLeft > 0 else { throw FilmError.message("The connection dropped.") }
        trashChangesLeft -= 1
        guard let item = items[id] else {
            if trashed { return }
            throw FilmError.message("A Google Drive backup file is missing or inaccessible.")
        }
        var merged = item.file.appProperties ?? [:]
        for (key, value) in properties { merged[key] = value }
        let old = item.file
        let file = DriveFile(id: old.id, name: old.name, mimeType: old.mimeType, size: old.size, sha256Checksum: old.sha256Checksum,
                             appProperties: merged, createdTime: old.createdTime)
        items[id] = Item(file: file, parent: item.parent, data: item.data, trashed: trashed)
    }
    func count() -> Int { items.count }
    /// Makes every stored file look a week old, as if uploaded long ago.
    func age() {
        for (id, item) in items {
            var file = item.file
            file.createdTime = Date().addingTimeInterval(-7 * 86_400)
            items[id]?.file = file
        }
    }
    func add(name: String, parent: String, properties: [String: String], data: Data) -> String {
        let file = DriveFile(id: newID(), name: name, mimeType: "application/json", size: String(data.count),
                             sha256Checksum: FrameBackup.digest(data), appProperties: properties, createdTime: Date())
        items[file.id] = Item(file: file, parent: parent, data: data)
        return file.id
    }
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
            precondition(!result.skipped && result.filesUploaded > 0 && result.filesUploaded <= item.header.entries.count)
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

        // Unchanged frames match their Drive version without being hashed.
        for item in prepared {
            guard let frame = frames.first(where: { $0.id == item.header.frameID }), reread.latest[frame.id] != nil else {
                throw FilmError.message("A backed-up frame is missing.")
            }
            precondition(FrameBackup.matches(frame, library: source, versions: reread.headers(frame.id)), "An unchanged frame did not match its backup.")
        }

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

        // The digest cache reuses hashes of unchanged files and notices changes.
        let digestFile = root.appending(path: "digest.bin")
        try Data(repeating: 7, count: 1000).write(to: digestFile)
        let digests = FrameBackup.DigestCache(url: root.appending(path: "digests.json"))
        let firstDigest = try digests.digest(digestFile)
        digests.save()
        let reloaded = FrameBackup.DigestCache(url: root.appending(path: "digests.json"))
        let cachedDigest = try reloaded.digest(digestFile)
        precondition(cachedDigest == firstDigest)
        try Data(repeating: 8, count: 1001).write(to: digestFile)
        let changed = try reloaded.digest(digestFile)
        precondition(changed.0 == 1001 && changed.1 != firstDigest.1, "A changed file kept its old digest.")

        // Removing a frame from the iPhone keeps only its record and thumbnail; downloading
        // brings back exactly the backed-up files, and a fresh Library still knows the state.
        let phone = root.appending(path: "phone")
        try manager.copyItem(at: source, to: phone)
        var device = Library(directory: phone)
        let target = prepared[0]
        guard let version = reread.current(target.header) else { throw FilmError.message("No current version found.") }
        try device.offloadToDrive(frame: target.header.frameID, version: version.id)
        let folder = phone.appending(path: target.header.frameID.uuidString)
        let left = try manager.contentsOfDirectory(atPath: folder.path).sorted()
        precondition(left == ["frame.json", "thumbnail.jpg"], "Offloaded frame kept \(left).")
        device = Library(directory: phone)
        guard let offloaded = device.frames.first(where: { $0.id == target.header.frameID }), offloaded.driveOnly,
              !offloaded.originalAvailable else { throw FilmError.message("The offloaded state was not saved.") }
        let record = try await service.record(version, in: reread)
        precondition(record.id == target.header.frameID && !record.driveOnly)
        let downloadStage = phone.appending(path: ".download-test")
        let downloaded = try await service.restore(version, in: reread, to: downloadStage)
        try device.adoptDownload(downloaded, staged: downloadStage)
        guard let back = device.frames.first(where: { $0.id == target.header.frameID }), !back.driveOnly else {
            throw FilmError.message("The download did not replace the Drive-only frame.")
        }
        let backPrint = try FrameBackup.prepare(frame: back, library: phone).header.fingerprint
        precondition(backPrint == target.header.fingerprint, "Downloaded frame differs from its backup.")

        // Free up space changes nothing in Drive: removed files stay in the backup, and
        // a backup made without them is repaired while an older version still has them.
        let freedPhone = root.appending(path: "freed")
        try manager.copyItem(at: source, to: freedPhone)
        let tidy = Library(directory: freedPhone)
        let space = DriveFrameBackup(store: FakeDrive(), cache: nil)
        guard var spaceLibrary = try await space.library(create: true) else { throw FilmError.message("No library.") }
        for id in tidy.frames.map(\.id) {
            func current() -> Frame { tidy.frames.first { $0.id == id }! }
            guard let run = current().finishedID else { continue }
            let full = try FrameBackup.prepare(frame: current(), library: freedPhone)
            spaceLibrary = try await space.backup(full, in: spaceLibrary).library
            try tidy.archiveDevelopment(frame: id)
            if current().originalCanBeArchived { try tidy.archiveOriginal(frame: id) }
            precondition(current().scanArchived && !manager.fileExists(atPath: current().run(run, in: freedPhone).appending(path: "scan.heic").path))
            let after = try FrameBackup.prepare(frame: current(), library: freedPhone, previous: spaceLibrary.headers(id))
            precondition(after.header.fingerprint == full.header.fingerprint, "Freeing space changed the backup.")
            precondition(FrameBackup.matches(current(), library: freedPhone, versions: spaceLibrary.headers(id)), "A freed frame did not match its backup.")
            let damaged = try FrameBackup.prepare(frame: current(), library: freedPhone)
            precondition(damaged.header.fingerprint != full.header.fingerprint)
            try await Task.sleep(for: .milliseconds(20))
            spaceLibrary = try await space.backup(damaged, in: spaceLibrary).library
            precondition(!FrameBackup.matches(current(), library: freedPhone, versions: spaceLibrary.headers(id)), "An incomplete backup was accepted.")
            let repaired = try FrameBackup.prepare(frame: current(), library: freedPhone, previous: spaceLibrary.headers(id))
            precondition(repaired.header.fingerprint == full.header.fingerprint, "An incomplete backup was not repaired.")
        }
        for id in tidy.frames.map(\.id) where spaceLibrary.latest[id] != nil {
            // With the incomplete version newest, an original's only backup must survive cleanup.
            let hadOriginal = spaceLibrary.headers(id).contains(where: \.originalIncluded)
            let (safe, _) = try await space.prune(spaceLibrary)
            precondition(safe.headers(id).contains(where: \.originalIncluded) == hadOriginal, "Pruning deleted the only backup of an original.")
            // Downloading a freed frame brings back its full files.
            guard let full = spaceLibrary.versions.first(where: { $0.header.frameID == id && $0.header.scanIncluded && $0.header.originalIncluded }),
                  let run = tidy.frames.first(where: { $0.id == id })?.finishedID else { throw FilmError.message("The full backup is gone.") }
            let stage = freedPhone.appending(path: ".download-test")
            try tidy.adoptDownload(try await space.restore(full, in: spaceLibrary, to: stage), staged: stage)
            let whole = tidy.frames.first { $0.id == id }!
            precondition(!whole.freed && whole.originalAvailable && manager.fileExists(atPath: whole.run(run, in: freedPhone).appending(path: "scan.heic").path)
                         && manager.fileExists(atPath: whole.original(in: freedPhone).path), "Downloading a freed frame did not restore its files.")
        }

        // Frames that exist only in Drive appear as placeholders.
        let other = root.appending(path: "other-phone")
        try manager.createDirectory(at: other, withIntermediateDirectories: true)
        let second = Library(directory: other)
        for (id, latest) in reread.latest {
            try second.addDrivePlaceholder(try await service.record(latest, in: reread), version: latest.id, thumbnail: latest.header.thumbnail)
            precondition(second.frames.first { $0.id == id }?.driveOnly == true)
        }
        precondition(Library(directory: other).frames.count == frames.count, "Placeholders were not persisted.")

        // Cleanup removes old unreferenced files, keeps recent ones, and stops when any record is unreadable.
        let orphanFile = root.appending(path: "orphan.bin")
        try Data("orphan".utf8).write(to: orphanFile)
        let orphanSHA = FrameBackup.digest(Data("orphan".utf8))
        _ = try await drive.upload(file: orphanFile, name: "\(orphanSHA)-orphan.bin", parent: reread.dataFolder,
                                   properties: ["silverlineBackup": "blob-v1", "sha256": orphanSHA], expectedBytes: 6, expectedSHA256: orphanSHA)
        guard let withOrphan = try await service.library(create: false) else { throw FilmError.message("Backups vanished.") }
        let (kept, keptBytes) = try await service.collectGarbage(in: withOrphan, before: Date().addingTimeInterval(-86_400))
        precondition(keptBytes == 0 && kept.blobs[orphanSHA] != nil, "A recent upload was collected.")
        await drive.age()
        let junk = await drive.add(name: "broken.slframe.json", parent: reread.root, properties: ["silverlineBackup": "frame-v1"], data: Data("{}".utf8))
        guard let guarded = try await service.library(create: false) else { throw FilmError.message("Backups vanished.") }
        precondition(guarded.unreadable == 1)
        let blocked = try await service.collectGarbage(in: guarded, before: Date().addingTimeInterval(-86_400))
        precondition(blocked.1 == 0, "Cleanup ran while a version record was unreadable.")
        await drive.remove(id: junk)
        guard let aged = try await service.library(create: false) else { throw FilmError.message("Backups vanished.") }
        let (cleaned, freed) = try await service.collectGarbage(in: aged, before: Date().addingTimeInterval(-86_400))
        precondition(freed == 6 && cleaned.blobs[orphanSHA] == nil && cleaned.versions.allSatisfy(\.complete), "Cleanup removed the wrong files.")
        // Without a cutoff, as the app runs it after a pass, a fresh orphan goes right away.
        let freshOrphan = root.appending(path: "fresh-orphan.bin")
        try Data("fresh".utf8).write(to: freshOrphan)
        let freshSHA = FrameBackup.digest(Data("fresh".utf8))
        _ = try await drive.upload(file: freshOrphan, name: "\(freshSHA)-fresh.bin", parent: reread.dataFolder,
                                   properties: ["silverlineBackup": "blob-v1", "sha256": freshSHA], expectedBytes: 5, expectedSHA256: freshSHA)
        guard let withFresh = try await service.library(create: false) else { throw FilmError.message("Backups vanished.") }
        let (immediate, immediateBytes) = try await service.collectGarbage(in: withFresh)
        precondition(immediateBytes == 5 && immediate.blobs[freshSHA] == nil && immediate.versions.allSatisfy(\.complete),
                     "Immediate cleanup removed the wrong files.")

        // A redeveloped frame keeps only its current version; the old version's own files
        // are collected once old enough, and other frames are untouched.
        let redeveloped = root.appending(path: "redeveloped")
        try manager.copyItem(at: source, to: redeveloped)
        let changedFrame = prepared[0].header.frameID
        let changedFolder = redeveloped.appending(path: changedFrame.uuidString)
        guard let changedRecord = frames.first(where: { $0.id == changedFrame }), let run = changedRecord.finishedID else {
            throw FilmError.message("The fixture frame has no development.")
        }
        let newScan = changedFolder.appending(path: run.uuidString).appending(path: "scan.heic")
        var scanBytes = try Data(contentsOf: newScan)
        scanBytes.append(contentsOf: [1, 2, 3])
        try scanBytes.write(to: newScan)
        let oldScanSHA = prepared[0].header.entries.first { $0.path.hasSuffix("scan.heic") }!.sha256
        precondition(!FrameBackup.matches(changedRecord, library: redeveloped, versions: [prepared[0].header]), "A changed scan matched its old backup.")
        let newer = try FrameBackup.prepare(frame: changedRecord, library: redeveloped)
        try await Task.sleep(for: .milliseconds(20))
        let redevelop = try await service.backup(newer, in: cleaned)
        precondition(redevelop.filesUploaded == 1, "Redevelop uploaded \(redevelop.filesUploaded) files instead of only the new scan.")
        let both: [DriveFrameVersion] = redevelop.library.versions.filter { $0.header.frameID == changedFrame }
        precondition(both.count == 2)
        let (pruned, prunedCount) = try await service.prune(redevelop.library)
        let survivors: [String] = pruned.versions.filter { $0.header.frameID == changedFrame }.map { $0.header.fingerprint }
        precondition(prunedCount == 1 && survivors == [newer.header.fingerprint], "Pruning kept the wrong version.")
        precondition(pruned.versions.count == frames.count && pruned.versions.allSatisfy(\.complete), "Pruning touched another frame.")
        let (_, alreadyPruned) = try await service.prune(pruned)
        precondition(alreadyPruned == 0)
        await drive.age()
        guard let afterPrune = try await service.library(create: false) else { throw FilmError.message("Backups vanished.") }
        precondition(afterPrune.versions.count == frames.count)
        let (collected, _) = try await service.collectGarbage(in: afterPrune, before: Date().addingTimeInterval(-86_400))
        let stillUsed = collected.versions.contains { $0.header.entries.contains { $0.sha256 == oldScanSHA } }
        precondition((collected.blobs[oldScanSHA] == nil) == !stillUsed && collected.versions.allSatisfy(\.complete),
                     "The old scan was collected wrongly (still used by another frame: \(stillUsed)).")

        // Deleting a frame everywhere trashes its versions and files no other frame uses.
        if frames.count > 1 {
            let doomed = prepared[1].header.frameID
            let deletesBefore = await drive.deleteCount()
            _ = try await service.deleteFrame(doomed, in: collected)
            guard let remaining = try await service.library(create: false) else { throw FilmError.message("Backups vanished.") }
            precondition(!remaining.versions.contains { $0.header.frameID == doomed } && remaining.versions.allSatisfy(\.complete),
                         "Deleting one frame damaged another.")
            let shared = Set(remaining.versions.flatMap { $0.header.entries.map(\.sha256) })
            precondition(remaining.blobs.keys.allSatisfy(shared.contains), "Deleting a frame left its files behind.")
            let deletesAfter = await drive.deleteCount()
            precondition(deletesAfter == deletesBefore, "Deleting a frame skipped the trash.")

            // The trash lists it with its date. Recovery that stops partway loses nothing, even
            // when cleanup runs before it is repeated, and then restores every byte.
            let trash = try await service.trash(in: remaining)
            guard let gone = trash.library.latest[doomed] else { throw FilmError.message("The deleted frame is not in the trash.") }
            precondition(trash.library.versions.count == 1 && trash.deletedAt[gone.id] != nil, "The trash listing is wrong.")
            await drive.limitTrashChanges(1)
            do {
                _ = try await service.recover(gone, from: trash, in: remaining)
                preconditionFailure("A dropped connection went unnoticed.")
            } catch {}
            await drive.limitTrashChanges(.max)
            guard let partial = try await service.library(create: false) else { throw FilmError.message("Backups vanished.") }
            let (tidied, _) = try await service.collectGarbage(in: partial)
            let trashAgain = try await service.trash(in: tidied)
            guard let still = trashAgain.library.latest[doomed] else { throw FilmError.message("Cleanup destroyed a frame in the trash.") }
            _ = try await service.recover(still, from: trashAgain, in: tidied)
            guard let recovered = try await service.library(create: false), let returned = recovered.latest[doomed] else {
                throw FilmError.message("The recovered frame is missing.")
            }
            precondition(returned.header.fingerprint == prepared[1].header.fingerprint, "Recovery changed the backup.")
            let emptied = try await service.trash(in: recovered)
            precondition(emptied.library.latest[doomed] == nil, "A recovered frame is still listed as deleted.")
            let recoveredStage = local.appending(path: ".drive-restore-\(UUID().uuidString)")
            _ = try await service.restore(returned, in: recovered, to: recoveredStage)
            try manager.removeItem(at: recoveredStage)
            // An interrupted delete leaves the record in place, so it can be repeated.
            await drive.limitTrashChanges(1)
            do {
                _ = try await service.deleteFrame(doomed, in: recovered)
                preconditionFailure("A dropped connection went unnoticed.")
            } catch {}
            await drive.limitTrashChanges(.max)
            guard let halfDeleted = try await service.library(create: false) else { throw FilmError.message("Backups vanished.") }
            precondition(halfDeleted.versions.contains { $0.header.frameID == doomed }, "An interrupted delete hid the frame.")
            _ = try await service.deleteFrame(doomed, in: recovered)
        }

        // A frame whose content object goes missing is reported incomplete and cannot restore.
        guard let reread = try await service.library(create: false) else { throw FilmError.message("Backups vanished.") }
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
        print("Passed: Drive backup of \(frames.count) frame(s), no Microscope buffers, parallel uploads, incremental skip, fresh listing, version cache, byte-exact restore, digest cache, remove from iPhone and download, Drive-only placeholders, guarded cleanup, delete everywhere, recovery from the trash, missing-object detection, and corrupt-upload rejection.")
    }
}
