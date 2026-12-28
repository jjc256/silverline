import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A single, independently restorable frame. The payload is streamed rather than
/// loaded into memory, including large RAW files and recordings.
enum FrameBackup {
    static let fileExtension = "slframe"
    static let type = UTType(exportedAs: "app.silverline.frame-backup", conformingTo: .data)
    private static let magic = Data("SLFRAME1".utf8)
    private static let maximumHeader = 4 * 1024 * 1024
    private static let chunkSize = 1024 * 1024

    struct Entry: Codable, Sendable, Equatable {
        let path: String
        let bytes: Int64
        let sha256: String
    }

    struct Header: Codable, Sendable {
        let frameID: UUID
        let date: Date
        let stock: String
        let input: Input
        let originalIncluded: Bool
        let scanIncluded: Bool
        let thumbnail: Data?
        let entries: [Entry]
        var fingerprint: String { (try? FrameBackup.digest(FrameBackup.encode(entries))) ?? "" }
        var payloadBytes: Int64 { entries.reduce(0) { $0 + $1.bytes } }
    }

    struct Catalog: Codable, Identifiable, Sendable {
        let archive: String
        let header: Header
        let backedUpAt: Date
        let archiveSHA256: String
        var id: String { archive }
    }

    struct Prepared: Sendable {
        let folder: URL
        let header: Header
        /// The frame record to store, which can differ from the one on this iPhone.
        let record: Data
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func digestFile(_ url: URL) throws -> (Int64, String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var sha = SHA256(), count: Int64 = 0
        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
            try Task.checkCancellation()
            sha.update(data: chunk)
            count += Int64(chunk.count)
        }
        return (count, sha.finalize().map { String(format: "%02x", $0) }.joined())
    }

    static func safePath(_ path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return !path.contains("\\") && components.count <= 3 && components.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix(".") && !$0.contains("\0")
        }
    }

    private static func thumbnail(_ frame: Frame, folder: URL) -> Data? {
        let sources = [frame.finishedID.map { folder.appending(path: $0.uuidString).appending(path: frame.scanArchived ? Library.thumbnailName : "scan.heic") }, folder.appending(path: "preview.jpg")].compactMap { $0 }
        for url in sources {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 180
                  ] as CFDictionary) else { continue }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
            if CGImageDestinationFinalize(destination) { return data as Data }
        }
        return nil
    }

    /// Digests of library files keyed by path, size and modification time, so a sync
    /// pass hashes only files that changed since the previous pass.
    final class DigestCache: @unchecked Sendable {
        private struct Record: Codable { let bytes: Int64; let modified: Double; let sha256: String }
        private let lock = NSLock()
        private var records: [String: Record]
        private var dirty = false
        private let url: URL?
        private static let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path

        init(url: URL?) {
            self.url = url
            records = url.flatMap { try? JSONDecoder().decode([String: Record].self, from: Data(contentsOf: $0)) } ?? [:]
        }

        func digest(_ url: URL) throws -> (Int64, String) {
            // URLs cache resource values; read the file system each time.
            var file = url
            file.removeAllCachedResourceValues()
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let bytes = Int64(values.fileSize ?? -1), modified = values.contentModificationDate?.timeIntervalSince1970 ?? -1
            // Relative to the app's home: iOS can move the container between installs.
            let key = file.standardizedFileURL.path.replacingOccurrences(of: Self.home, with: "~")
            lock.lock()
            // Entries written before keys were relative use the absolute path.
            let known = records[key] ?? records[file.standardizedFileURL.path]
            lock.unlock()
            if let known, known.bytes == bytes, known.modified == modified { return (bytes, known.sha256) }
            let (count, hash) = try FrameBackup.digestFile(file)
            // Re-check: a file written while it was hashed is not remembered.
            file.removeAllCachedResourceValues()
            let after = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970
            if count == bytes, after == modified {
                lock.lock(); records[key] = Record(bytes: count, modified: modified, sha256: hash); dirty = true; lock.unlock()
            }
            return (count, hash)
        }

        func save() {
            lock.lock(); defer { lock.unlock() }
            guard dirty, let url else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? JSONEncoder().encode(records).write(to: url, options: .atomic)) != nil { dirty = false }
        }
    }

    static let digests = DigestCache(url: kept("FileDigests.json", cached: "Silverline/FileDigests.json"))

    /// Where the backup keeps what it can rebuild but needs quickly. iOS empties Caches when
    /// it likes, and rebuilding this used up the short time a background wake allows, so on
    /// the iPhone it lives in Application Support, left out of device backups. `cached` is
    /// its earlier place in Caches.
    static func kept(_ name: String, cached: String) -> URL? {
        let manager = FileManager.default
        let old = manager.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: cached)
        #if os(iOS)
        var folder = URL.applicationSupportDirectory.appending(path: "DriveIndex", directoryHint: .isDirectory)
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        let url = folder.appending(path: name)
        if let old, !manager.fileExists(atPath: url.path) { try? manager.moveItem(at: old, to: url) }
        return url
        #else
        return old
        #endif
    }

    /// Working buffers a development leaves for the Microscope. Redeveloping recreates
    /// them exactly, and the app hides the Microscope when they are absent.
    static let regenerated: Set<String> = ["exposure.bin", "dye.bin"]

    /// The files of a frame that belong in its backup, with their paths in the backup.
    private static func sources(_ manifest: Frame, folder: URL) throws -> [(URL, String)] {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        let keep = Set([manifest.finishedID, manifest.runID].compactMap { $0?.uuidString })
        let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        var sources: [(URL, String)] = []
        for url in files {
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { throw FilmError.message("A backup cannot include a symbolic link.") }
            if values.isRegularFile == true { sources.append((url, url.lastPathComponent)) }
            else if values.isDirectory == true, keep.contains(url.lastPathComponent) {
                let children = try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
                for child in children where !regenerated.contains(child.lastPathComponent) {
                    let properties = try child.resourceValues(forKeys: keys)
                    guard properties.isRegularFile == true, properties.isSymbolicLink != true else { throw FilmError.message("Unexpected development file in backup.") }
                    sources.append((child, url.lastPathComponent + "/" + child.lastPathComponent))
                }
            }
        }
        return sources
    }

    /// What a frame's backup should contain.
    private struct Plan {
        let folder: URL
        /// The frame's record on this iPhone, and the one the backup keeps.
        let local, manifest: Frame
        let record: Data
        /// Files to read here, other than the record.
        let files: [(URL, String)]
        /// Files removed only from this iPhone, kept from an earlier backup.
        let carried: [Entry]
    }

    /// Free up space removes files from the iPhone, never from a backup. If an earlier
    /// version still has a removed original or development, the plan carries those files
    /// over and keeps the record as it was before the removal.
    private static func plan(_ frame: Frame, library: URL, previous: [Header]) throws -> Plan {
        let folder = frame.folder(in: library)
        var record = try Data(contentsOf: folder.appending(path: "frame.json"))
        let local = try JSONDecoder().decode(Frame.self, from: record)
        guard local.id == frame.id, local.state != .developing else { throw FilmError.message("Wait for the frame to finish developing.") }
        var files = try sources(local, folder: folder).filter { $0.1 != "frame.json" }
        let versions = previous.filter { $0.frameID == local.id }
        var development: [Entry] = [], original: [Entry] = []
        if local.scanArchived, let run = local.finishedID {
            let prefix = run.uuidString + "/"
            let scan = prefix + (local.input == .video ? "film.mov" : "scan.heic")
            if let version = versions.first(where: { $0.entries.contains { $0.path == scan } }) {
                development = version.entries.filter { $0.path.hasPrefix(prefix) }
                files.removeAll { $0.1.hasPrefix(prefix) }
            }
        }
        if local.originalArchived == true {
            let path = "Original.\(local.input.fileExtension)"
            if let entry = versions.lazy.compactMap({ $0.entries.first { $0.path == path } }).first {
                original = [entry]
                files.removeAll { $0.1 == path }
            }
        }
        var manifest = local
        if !development.isEmpty || !original.isEmpty {
            manifest = local.asBackedUp(development: !development.isEmpty, original: !original.isEmpty)
            record = try encode(manifest)
        }
        return Plan(folder: folder, local: local, manifest: manifest, record: record, files: files, carried: development + original)
    }

    /// Whether a frame still has the files of its newest backup, without reading its photos.
    /// Every change to a frame's files goes through its record, so an identical record with
    /// the same files at the same sizes means the backup is current. Anything that removes
    /// local files must still compare full hashes with `prepare`.
    static func matches(_ frame: Frame, library: URL, versions: [Header]) -> Bool {
        guard let header = versions.first, let plan = try? plan(frame, library: library, previous: versions),
              plan.files.count + plan.carried.count + 1 == header.entries.count else { return false }
        let known = Dictionary(header.entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        guard known["frame.json"]?.sha256 == digest(plan.record), plan.carried.allSatisfy({ known[$0.path] == $0 }) else { return false }
        return plan.files.allSatisfy { url, path in
            var file = url
            file.removeAllCachedResourceValues()
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
            return known[path]?.bytes == Int64(size)
        }
    }

    /// `previous` lists the frame's existing backups, newest first.
    static func prepare(frame: Frame, library: URL, previous: [Header] = []) throws -> Prepared {
        let plan = try plan(frame, library: library, previous: previous)
        let manifest = plan.manifest
        let read = try plan.files.map { url, path -> Entry in
            guard safePath(path) else { throw FilmError.message("Invalid backup file path.") }
            let (size, hash) = try digests.digest(url)
            return Entry(path: path, bytes: size, sha256: hash)
        }
        let record = Entry(path: "frame.json", bytes: Int64(plan.record.count), sha256: digest(plan.record))
        let entries = (read + plan.carried + [record]).sorted { $0.path < $1.path }
        try validateFiles(manifest, paths: Set(entries.map(\.path)))
        let header = Header(frameID: manifest.id, date: manifest.date, stock: manifest.displayedStock.name,
                            input: manifest.input, originalIncluded: manifest.originalAvailable,
                            scanIncluded: manifest.finishedID.map { id in entries.contains { $0.path == "\(id.uuidString)/scan.heic" || $0.path == "\(id.uuidString)/film.mov" } } ?? false,
                            thumbnail: thumbnail(plan.local, folder: plan.folder), entries: entries)
        return Prepared(folder: plan.folder, header: header, record: plan.record)
    }

    static func validateFiles(_ frame: Frame, paths: Set<String>) throws {
        guard paths.contains("frame.json") else { throw FilmError.message("The frame record is missing.") }
        if frame.originalAvailable {
            guard paths.contains("Original.\(frame.input.fileExtension)") else { throw FilmError.message("The frame's original is missing.") }
            if frame.input == .video, !paths.contains(VideoRecipe.filename) { throw FilmError.message("The video calibration is missing.") }
            if frame.input == .hdr, !(0..<3).allSatisfy({ paths.contains(HDRBracket.filename($0)) }) { throw FilmError.message("An HDR bracket original is missing.") }
            if frame.input == .multiple, !paths.contains(where: { $0.hasPrefix("Exposure-1.") }) || !paths.contains(where: { $0.hasPrefix("Exposure-2.") }) { throw FilmError.message("A multiple exposure original is missing.") }
        }
        if let run = frame.finishedID {
            let file = frame.scanArchived ? Library.thumbnailName : frame.input == .video ? "film.mov" : "scan.heic"
            guard paths.contains("\(run.uuidString)/\(file)") else { throw FilmError.message("The latest development is missing.") }
        }
    }

    static func write(_ prepared: Prepared, to archive: URL) throws -> Catalog {
        let headerData = try encode(prepared.header)
        guard headerData.count <= maximumHeader else { throw FilmError.message("Backup header is too large.") }
        guard FileManager.default.createFile(atPath: archive.path, contents: nil) else { throw FilmError.message("Could not create backup file.") }
        let output = try FileHandle(forWritingTo: archive)
        defer { try? output.close() }
        var length = UInt64(headerData.count).bigEndian
        try output.write(contentsOf: magic)
        try output.write(contentsOf: Data(bytes: &length, count: 8))
        try output.write(contentsOf: headerData)
        for entry in prepared.header.entries {
            try Task.checkCancellation()
            let source = try FileHandle(forReadingFrom: prepared.folder.appending(path: entry.path))
            defer { try? source.close() }
            try transfer(entry, from: source, to: output)
            guard (try source.read(upToCount: 1) ?? Data()).isEmpty else { throw FilmError.message("The frame changed during backup. Retry it.") }
        }
        try output.synchronize()
        let (_, hash) = try digestFile(archive)
        return Catalog(archive: archive.lastPathComponent, header: prepared.header, backedUpAt: Date(), archiveSHA256: hash)
    }

    private static func transfer(_ entry: Entry, from input: FileHandle, to output: FileHandle) throws {
        var remaining = entry.bytes, sha = SHA256()
        while remaining > 0 {
            try Task.checkCancellation()
            guard let data = try input.read(upToCount: Int(min(Int64(chunkSize), remaining))), !data.isEmpty else { throw FilmError.message("Backup file is incomplete.") }
            try output.write(contentsOf: data)
            sha.update(data: data)
            remaining -= Int64(data.count)
        }
        guard sha.finalize().map({ String(format: "%02x", $0) }).joined() == entry.sha256 else { throw FilmError.message("Checksum mismatch for \(entry.path).") }
    }

    private static func readHeader(_ input: FileHandle) throws -> Header {
        guard try input.read(upToCount: 8) == magic, let length = try input.read(upToCount: 8), length.count == 8 else { throw FilmError.message("This is not a Silverline frame backup.") }
        let count = length.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard count > 0, count <= maximumHeader, let data = try input.read(upToCount: Int(count)), data.count == Int(count) else { throw FilmError.message("Invalid backup header.") }
        let header = try JSONDecoder().decode(Header.self, from: data)
        try validateHeader(header)
        return header
    }

    static func validateHeader(_ header: Header) throws {
        var total: Int64 = 0
        let paths = Set(header.entries.map(\.path))
        guard paths.count == header.entries.count, paths.contains("frame.json") else { throw FilmError.message("Invalid or duplicate backup paths.") }
        for entry in header.entries {
            guard safePath(entry.path), entry.bytes >= 0, entry.bytes <= Int64.max - total,
                  entry.sha256.count == 64 else { throw FilmError.message("Invalid backup entry.") }
            total += entry.bytes
        }
    }

    static func inspect(_ archive: URL) throws -> Header {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        return try readHeader(handle)
    }

    static func unpack(_ archive: URL, to stage: URL, expected: Catalog? = nil) throws -> Frame {
        let input = try FileHandle(forReadingFrom: archive)
        defer { try? input.close() }
        let header = try readHeader(input)
        if let expected, expected.header.frameID != header.frameID || expected.header.fingerprint != header.fingerprint { throw FilmError.message("The selected backup doesn't match its index.") }
        let manager = FileManager.default
        if let capacity = try stage.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, capacity < header.payloadBytes {
            throw FilmError.message("Free up space on this \(Device.name) before restoring this frame.")
        }
        try manager.createDirectory(at: stage, withIntermediateDirectories: false)
        for entry in header.entries {
            let target = stage.appending(path: entry.path)
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard manager.createFile(atPath: target.path, contents: nil) else { throw FilmError.message("Could not restore \(entry.path).") }
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            try transfer(entry, from: input, to: output)
        }
        guard (try input.read(upToCount: 1) ?? Data()).isEmpty else { throw FilmError.message("Unexpected trailing data in backup.") }
        let record = try JSONDecoder().decode(Frame.self, from: Data(contentsOf: stage.appending(path: "frame.json")))
        guard record.id == header.frameID, record.originalAvailable == header.originalIncluded else { throw FilmError.message("Backup frame record does not match its header.") }
        try validateFiles(record, paths: Set(header.entries.map(\.path)))
        return record
    }

    // Coordination is used at every boundary with the external file provider.
    static func coordinated<T>(_ url: URL, write: Bool = false, body: (URL) throws -> T) throws -> T {
        var err: NSError?, result: Result<T, Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        if write {
            coordinator.coordinate(writingItemAt: url, options: [], error: &err) { coordinatedURL in result = Result { try body(coordinatedURL) } }
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &err) { coordinatedURL in result = Result { try body(coordinatedURL) } }
        }
        if let err { throw err }
        guard let result else { throw FilmError.message("The selected folder is unavailable.") }
        return try result.get()
    }

    static func list(_ folder: URL) throws -> [Catalog] {
        let urls = try coordinated(folder) { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) }
        let names = Set(urls.map(\.lastPathComponent))
        var catalog: [Catalog] = []
        var indexed = Set<String>()
        for url in urls where url.pathExtension == "slindex" {
            try Task.checkCancellation()
            guard let record = try? coordinated(url, body: { try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: $0)) }),
                  safePath(record.archive), !record.archive.contains("/"), record.archive.hasSuffix(".slframe"),
                  names.contains(record.archive), indexed.insert(record.archive).inserted else { continue }
            catalog.append(record)
        }
        return catalog.sorted { $0.header.date == $1.header.date ? $0.backedUpAt > $1.backedUpAt : $0.header.date > $1.header.date }
    }

    static func archiveName(_ header: Header, token: String) -> String {
        let date = header.date.ISO8601Format().replacingOccurrences(of: ":", with: "-")
        let stock = String(header.stock.map { $0.isLetter || $0.isNumber ? $0 : "-" }.prefix(35))
        return "\(date)-\(stock)-\(header.frameID.uuidString)-\(token).slframe"
    }

    /// Every successful version has an immutable archive and a small index for thumbnails.
    /// Existing cloud backups are never replaced or removed.
    static func backUp(_ prepared: Prepared, to folder: URL, existing: [Catalog], scratch: URL) throws -> (Catalog, Bool) {
        if let record = existing.first(where: { $0.header.frameID == prepared.header.frameID && $0.header.fingerprint == prepared.header.fingerprint }) {
            return (record, false)
        }
        let name = archiveName(prepared.header, token: UUID().uuidString)
        let local = scratch.appending(path: name)
        defer { try? FileManager.default.removeItem(at: local) }
        let record = try write(prepared, to: local)
        let target = folder.appending(path: name)
        try coordinated(target, write: true) { try FileManager.default.copyItem(at: local, to: $0) }
        let (_, digest) = try coordinated(target) { try digestFile($0) }
        guard digest == record.archiveSHA256 else { throw FilmError.message("The copied backup failed verification.") }
        let index = folder.appending(path: name + ".slindex")
        try coordinated(index, write: true) { try encode(record).write(to: $0, options: [.withoutOverwriting]) }
        return (record, true)
    }
}
