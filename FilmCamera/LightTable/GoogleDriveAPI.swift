import Foundation
import CryptoKit

/// Direct Google Drive storage. Every content object is immutable and addressed by its
/// SHA-256. A frame is committed only after every referenced object has been verified.
struct DriveFile: Codable, Sendable {
    let id: String
    let name: String
    let mimeType: String?
    let size: String?
    let sha256Checksum: String?
    let appProperties: [String: String]?
    var createdTime: Date? = nil

    func matches(_ entry: FrameBackup.Entry) -> Bool {
        size.flatMap(Int64.init) == entry.bytes && sha256Checksum?.lowercased() == entry.sha256
    }
}

struct DriveFrameManifest: Codable, Sendable {
    let format: Int
    let header: FrameBackup.Header
    let backedUpAt: Date
    let blobs: [String: String]
}

struct DriveFrameVersion: Identifiable, Sendable {
    let id: String
    let manifest: DriveFrameManifest
    let complete: Bool
    var header: FrameBackup.Header { manifest.header }
}

struct DriveLibrary: Sendable {
    let root: String
    let dataFolder: String
    var blobs: [String: [DriveFile]]
    var versions: [DriveFrameVersion]
    /// Version files that could not be read. Their stored files are never deleted.
    var unreadable = 0

    func blob(for entry: FrameBackup.Entry, preferred: String? = nil) -> DriveFile? {
        let matches = blobs[entry.sha256, default: []].filter { $0.matches(entry) }
        return matches.first { $0.id == preferred } ?? matches.first
    }
}

/// Deleted frames whose files are still in Drive's trash.
struct DriveTrash: Sendable {
    /// Trashed versions and files. A version is complete if every file is in the trash or still in use.
    let library: DriveLibrary
    /// When Silverline trashed each version, by its Drive file ID.
    let deletedAt: [String: Date]
}

/// The token is supplied by Google Sign-In. This protocol also permits a local
/// deterministic test of the complete backup/restore flow without an account.
protocol DriveStore: Sendable {
    func list(query: String) async throws -> [DriveFile]
    func createFolder(name: String, parent: String?, properties: [String: String]) async throws -> DriveFile
    func upload(file: URL, name: String, parent: String, properties: [String: String], expectedBytes: Int64, expectedSHA256: String) async throws -> DriveFile
    func download(id: String, to destination: URL) async throws
    /// Removes a file for good, skipping the trash.
    func delete(id: String) async throws
    /// Moves a file into or out of Drive's trash and updates its properties; nil removes one.
    func setTrashed(_ trashed: Bool, id: String, properties: [String: String?]) async throws
}

extension DriveLibrary {
    /// A complete version with exactly these files is already in Drive.
    func current(_ header: FrameBackup.Header) -> DriveFrameVersion? {
        versions.first { $0.complete && $0.header.frameID == header.frameID && $0.header.fingerprint == header.fingerprint }
    }

    /// A frame's complete versions, newest first.
    func headers(_ id: UUID) -> [FrameBackup.Header] {
        versions.filter { $0.complete && $0.header.frameID == id }
            .sorted { $0.manifest.backedUpAt > $1.manifest.backedUpAt }.map(\.header)
    }

    /// The newest complete version of each frame.
    var latest: [UUID: DriveFrameVersion] {
        var result: [UUID: DriveFrameVersion] = [:]
        for version in versions where version.complete {
            if let known = result[version.header.frameID], known.manifest.backedUpAt >= version.manifest.backedUpAt { continue }
            result[version.header.frameID] = version
        }
        return result
    }
}

actor GoogleDriveAPI: DriveStore {
    private let token: @Sendable () async throws -> String
    private let session: URLSession
    private let baseURL = URL(string: "https://www.googleapis.com/drive/v3/")!
    private let uploadURL = URL(string: "https://www.googleapis.com/upload/drive/v3/files")!
    private let fields = "id,name,mimeType,size,sha256Checksum,appProperties,createdTime"
    private let chunkBytes = 8 * 1024 * 1024
    private let singleRequestBytes = 5 * 1024 * 1024

    init(token: @escaping @Sendable () async throws -> String, session: URLSession = .shared) {
        self.token = token
        self.session = session
    }

    private func url(_ base: URL, query: [String: String]) -> URL {
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return parts.url!
    }

    private func request(_ url: URL, method: String = "GET") async throws -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.httpMethod = method
        request.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
        return request
    }

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { value in
            let text = try value.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: value.codingPath, debugDescription: "Invalid date"))
            }
            return date
        }
        return decoder
    }()

    private func checked(_ response: URLResponse, data: Data, allowed: Set<Int> = [200, 201, 204]) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw FilmError.message("Google Drive returned an invalid response.") }
        guard allowed.contains(http.statusCode) else {
            // Do not surface response bodies containing account identifiers or secrets.
            switch http.statusCode {
            case 401: throw FilmError.message("Google sign-in expired. Sign in again and retry.")
            case 403: throw FilmError.message("Google Drive refused the request. Check app access and available Drive storage.")
            case 404: throw FilmError.message("A Google Drive backup file is missing or inaccessible.")
            case 429: throw FilmError.message("Google Drive is temporarily limiting requests. Retry the backup later.")
            default: throw FilmError.message("Google Drive returned HTTP \(http.statusCode). Retry the operation.")
            }
        }
        return http
    }

    func list(query: String) async throws -> [DriveFile] {
        struct Page: Decodable { let files: [DriveFile]; let nextPageToken: String? }
        var result: [DriveFile] = [], pageToken: String?
        repeat {
            var parameters = ["q": query, "spaces": "drive", "pageSize": "1000", "fields": "nextPageToken,files(\(fields))"]
            if let pageToken { parameters["pageToken"] = pageToken }
            let req = try await request(url(baseURL.appendingPathComponent("files"), query: parameters))
            let (data, response) = try await session.data(for: req)
            _ = try checked(response, data: data)
            let page = try decoder.decode(Page.self, from: data)
            result.append(contentsOf: page.files)
            pageToken = page.nextPageToken
            try Task.checkCancellation()
        } while pageToken != nil
        return result
    }

    private struct Metadata: Encodable {
        let name: String
        let mimeType: String
        let parents: [String]?
        let appProperties: [String: String]
    }

    func createFolder(name: String, parent: String?, properties: [String: String]) async throws -> DriveFile {
        var req = try await request(url(baseURL.appendingPathComponent("files"), query: ["fields": fields]), method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Metadata(name: name, mimeType: "application/vnd.google-apps.folder", parents: parent.map { [$0] }, appProperties: properties))
        let (data, response) = try await session.data(for: req)
        _ = try checked(response, data: data)
        return try decoder.decode(DriveFile.self, from: data)
    }

    private func verified(_ data: Data, expectedBytes: Int64, expectedSHA256: String) throws -> DriveFile {
        let uploaded = try decoder.decode(DriveFile.self, from: data)
        guard uploaded.size.flatMap(Int64.init) == expectedBytes, uploaded.sha256Checksum?.lowercased() == expectedSHA256 else {
            throw FilmError.message("Drive's checksum did not match the original file. The frame was not committed.")
        }
        return uploaded
    }

    func upload(file: URL, name: String, parent: String, properties: [String: String], expectedBytes: Int64, expectedSHA256: String) async throws -> DriveFile {
        // Small files go up in one request instead of opening a resumable session first.
        if expectedBytes <= Int64(singleRequestBytes) {
            let content = try Data(contentsOf: file)
            guard content.count == Int(expectedBytes) else { throw FilmError.message("A file changed during backup. Retry it.") }
            let boundary = "silverline-\(UUID().uuidString)"
            var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
            body += try JSONEncoder().encode(Metadata(name: name, mimeType: "application/octet-stream", parents: [parent], appProperties: properties))
            body += Data("\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
            body += content
            body += Data("\r\n--\(boundary)--\r\n".utf8)
            var req = try await request(url(uploadURL, query: ["uploadType": "multipart", "fields": fields]), method: "POST")
            req.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await session.upload(for: req, from: body)
            _ = try checked(response, data: data)
            return try verified(data, expectedBytes: expectedBytes, expectedSHA256: expectedSHA256)
        }
        var opening = try await request(url(uploadURL, query: ["uploadType": "resumable", "fields": fields]), method: "POST")
        opening.setValue("application/json", forHTTPHeaderField: "Content-Type")
        opening.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
        opening.setValue(String(expectedBytes), forHTTPHeaderField: "X-Upload-Content-Length")
        opening.httpBody = try JSONEncoder().encode(Metadata(name: name, mimeType: "application/octet-stream", parents: [parent], appProperties: properties))
        let (openingData, openingResponse) = try await session.data(for: opening)
        let http = try checked(openingResponse, data: openingData)
        guard let raw = http.value(forHTTPHeaderField: "Location"), let target = URL(string: raw), target.scheme == "https",
              let host = target.host, host == "www.googleapis.com" || host == "upload.googleapis.com" else { throw FilmError.message("Google Drive did not provide a valid upload session.") }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var offset: Int64 = 0
        // An empty file still needs a final PUT.
        repeat {
            try Task.checkCancellation()
            let bytes = Int(min(Int64(chunkBytes), expectedBytes - offset))
            try input.seek(toOffset: UInt64(offset))
            let chunk = try input.read(upToCount: bytes) ?? Data()
            guard chunk.count == bytes else { throw FilmError.message("A file changed during backup. Retry it.") }
            var req = try await request(target, method: "PUT")
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.setValue(String(bytes), forHTTPHeaderField: "Content-Length")
            if expectedBytes > 0 { req.setValue("bytes \(offset)-\(offset + Int64(bytes) - 1)/\(expectedBytes)", forHTTPHeaderField: "Content-Range") }
            let (data, response) = try await session.upload(for: req, from: chunk)
            let received = try checked(response, data: data, allowed: [200, 201, 308])
            if received.statusCode != 308 {
                return try verified(data, expectedBytes: expectedBytes, expectedSHA256: expectedSHA256)
            }
            let range = received.value(forHTTPHeaderField: "Range")
            let last = range?.split(separator: "-").last.flatMap { Int64($0) } ?? -1
            let next = last + 1
            guard next > offset, next <= expectedBytes else { throw FilmError.message("Upload stopped before Drive acknowledged the file. Retry to continue the backup.") }
            offset = next
        } while offset < expectedBytes
        throw FilmError.message("Drive did not confirm that the upload finished.")
    }

    func delete(id: String) async throws {
        let req = try await request(url(baseURL.appendingPathComponent("files").appendingPathComponent(id), query: [:]), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        _ = try checked(response, data: data, allowed: [200, 204, 404])
    }

    func setTrashed(_ trashed: Bool, id: String, properties: [String: String?]) async throws {
        struct Change: Encodable { let trashed: Bool; let appProperties: [String: String?] }
        var req = try await request(url(baseURL.appendingPathComponent("files").appendingPathComponent(id), query: ["fields": "id"]), method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Change(trashed: trashed, appProperties: properties))
        let (data, response) = try await session.data(for: req)
        // A file already gone counts as trashed, but can't be brought back.
        _ = try checked(response, data: data, allowed: trashed ? [200, 404] : [200])
    }

    func download(id: String, to destination: URL) async throws {
        let req = try await request(url(baseURL.appendingPathComponent("files").appendingPathComponent(id), query: ["alt": "media"]))
        let (temporary, response) = try await session.download(for: req)
        defer { try? FileManager.default.removeItem(at: temporary) }
        _ = try checked(response, data: Data())
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}

actor DriveFrameBackup {
    private let store: any DriveStore
    private let cache: URL?
    /// Version records are immutable, so they are cached by Drive file ID and
    /// reused only while their bytes still match Drive's SHA-256.
    init(store: any DriveStore, cache: URL? = DriveFrameBackup.defaultCache) {
        self.store = store
        self.cache = cache
    }

    static var defaultCache: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: "DriveVersions", directoryHint: .isDirectory)
    }

    private static func manifest(_ data: Data, for file: DriveFile) -> DriveFrameManifest? {
        guard file.size.flatMap({ Int($0) }) == data.count, file.sha256Checksum?.lowercased() == FrameBackup.digest(data),
              let manifest = try? JSONDecoder().decode(DriveFrameManifest.self, from: data), manifest.format == 1,
              (try? FrameBackup.validateHeader(manifest.header)) != nil else { return nil }
        return manifest
    }

    private func cached(_ file: DriveFile) -> DriveFrameManifest? {
        guard let cache, let data = try? Data(contentsOf: cache.appending(path: file.id + ".json")) else { return nil }
        return Self.manifest(data, for: file)
    }

    private func remember(_ data: Data, for file: DriveFile) {
        guard let cache else { return }
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try? data.write(to: cache.appending(path: file.id + ".json"), options: .atomic)
    }

    static let parallelReads = 8

    static let parallelUploads = 3
    private let tag = "silverlineBackup"
    private let rootKind = "root-v1", dataKind = "data-v1", blobKind = "blob-v1", frameKind = "frame-v1"

    private func property(_ kind: String) -> String { "appProperties has { key='\(tag)' and value='\(kind)' }" }
    private func children(_ id: String, kind: String, trashed: Bool = false) -> String {
        "trashed = \(trashed) and '\(id)' in parents and \(property(kind))"
    }
    private func ordered(_ files: [DriveFile]) -> [DriveFile] { files.sorted { $0.id < $1.id } }

    /// A read-only browse does not create anything in the user's Drive. The first
    /// explicit backup creates the app's own private file-scoped folder.
    func library(create: Bool, progress: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> DriveLibrary? {
        let rootCandidates = try await store.list(query: "trashed = false and \(property(rootKind))")
        let root: DriveFile
        if let existing = ordered(rootCandidates).first { root = existing }
        else if create { root = try await store.createFolder(name: "Silverline Backups", parent: nil, properties: [tag: rootKind]) }
        else { return nil }
        let dataCandidates = try await store.list(query: children(root.id, kind: dataKind))
        let dataFolder: DriveFile
        if let existing = ordered(dataCandidates).first { dataFolder = existing }
        else if create { dataFolder = try await store.createFolder(name: "Frame Data", parent: root.id, properties: [tag: dataKind]) }
        else { return nil }
        async let objectList = store.list(query: children(dataFolder.id, kind: blobKind))
        let listed = try await store.list(query: children(root.id, kind: frameKind))
        let manifests = try await self.manifests(listed, progress: progress)
        let objects = try await objectList
        let blobs = Self.blobs(objects)
        var library = DriveLibrary(root: root.id, dataFolder: dataFolder.id, blobs: blobs, versions: [])
        library.unreadable = listed.count - manifests.count
        for (file, manifest) in manifests {
            let complete = manifest.header.entries.allSatisfy { library.blob(for: $0, preferred: manifest.blobs[$0.sha256]) != nil }
            library.versions.append(DriveFrameVersion(id: file.id, manifest: manifest, complete: complete))
        }
        library.versions.sort { $0.header.date == $1.header.date ? $0.manifest.backedUpAt > $1.manifest.backedUpAt : $0.header.date > $1.header.date }
        return library
    }

    private static func blobs(_ objects: [DriveFile]) -> [String: [DriveFile]] {
        Dictionary(grouping: objects.filter { $0.appProperties?["sha256"] != nil }) { $0.appProperties!["sha256"]! }
    }

    /// Reads version records, from the cache where possible. Unreadable ones are left out.
    private func manifests(_ listed: [DriveFile], progress: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> [(DriveFile, DriveFrameManifest)] {
        let files = listed.filter { $0.size.flatMap(Int64.init).map { $0 > 0 && $0 <= 4 * 1024 * 1024 } ?? false }
        var manifests: [(DriveFile, DriveFrameManifest)] = []
        var fetch: [DriveFile] = []
        for file in files {
            if let manifest = cached(file) { manifests.append((file, manifest)) } else { fetch.append(file) }
        }
        await progress?(manifests.count, files.count)
        let store = self.store
        try await withThrowingTaskGroup(of: (DriveFile, Data?).self) { group in
            var pending = fetch[...]
            func launch() {
                guard let file = pending.popFirst() else { return }
                group.addTask {
                    let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: scratch) }
                    try await store.download(id: file.id, to: scratch)
                    return (file, try? Data(contentsOf: scratch))
                }
            }
            for _ in 0..<Self.parallelReads { launch() }
            var done = manifests.count
            while let (file, data) = try await group.next() {
                if let data, let manifest = Self.manifest(data, for: file) {
                    manifests.append((file, manifest))
                    remember(data, for: file)
                }
                done += 1
                await progress?(done, files.count)
                launch()
            }
        }
        return manifests
    }

    struct BackupResult: Sendable { let library: DriveLibrary; let filesUploaded: Int; let bytesUploaded: Int64; let skipped: Bool }

    func backup(_ prepared: FrameBackup.Prepared, in current: DriveLibrary) async throws -> BackupResult {
        var library = current
        if library.versions.contains(where: { $0.complete && $0.header.frameID == prepared.header.frameID && $0.header.fingerprint == prepared.header.fingerprint }) {
            return BackupResult(library: library, filesUploaded: 0, bytesUploaded: 0, skipped: true)
        }
        var references: [String: String] = [:], uploaded = 0, total: Int64 = 0
        var missing: [FrameBackup.Entry] = []
        for entry in prepared.header.entries {
            if let existing = library.blob(for: entry) { references[entry.sha256] = existing.id }
            else if !missing.contains(where: { $0.sha256 == entry.sha256 }) { missing.append(entry) }
        }
        // Upload a few objects at once; each is verified independently, and the
        // version below is written only after all of them succeed.
        let store = self.store, folder = prepared.folder, dataFolder = library.dataFolder, tag = self.tag, kind = blobKind
        let record = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: record) }
        try prepared.record.write(to: record, options: .atomic)
        try await withThrowingTaskGroup(of: (FrameBackup.Entry, DriveFile).self) { group in
            var pending = missing[...]
            func launch() {
                guard let entry = pending.popFirst() else { return }
                group.addTask {
                    let name = (entry.path as NSString).lastPathComponent
                    let source = entry.path == "frame.json" ? record : folder.appending(path: entry.path)
                    let object = try await store.upload(file: source, name: "\(entry.sha256)-\(name)", parent: dataFolder,
                        properties: [tag: kind, "sha256": entry.sha256], expectedBytes: entry.bytes, expectedSHA256: entry.sha256)
                    guard object.matches(entry) else { throw FilmError.message("A Drive object could not be verified.") }
                    return (entry, object)
                }
            }
            for _ in 0..<Self.parallelUploads { launch() }
            while let (entry, object) = try await group.next() {
                library.blobs[entry.sha256, default: []].append(object)
                references[entry.sha256] = object.id
                uploaded += 1; total += entry.bytes
                launch()
            }
        }
        for entry in prepared.header.entries where references[entry.sha256] == nil {
            throw FilmError.message("A Drive object could not be verified.")
        }
        let manifest = DriveFrameManifest(format: 1, header: prepared.header, backedUpAt: Date(), blobs: references)
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FrameBackup.encode(manifest).write(to: temporary, options: .atomic)
        let (bytes, sha) = try FrameBackup.digestFile(temporary)
        let name = FrameBackup.archiveName(prepared.header, token: String(prepared.header.fingerprint.prefix(12))) + ".json"
        let version = try await store.upload(file: temporary, name: name, parent: library.root,
            properties: [tag: frameKind, "frameID": prepared.header.frameID.uuidString, "fingerprint": prepared.header.fingerprint], expectedBytes: bytes, expectedSHA256: sha)
        if let written = try? Data(contentsOf: temporary) { remember(written, for: version) }
        library.versions.insert(DriveFrameVersion(id: version.id, manifest: manifest, complete: true), at: 0)
        return BackupResult(library: library, filesUploaded: uploaded, bytesUploaded: total, skipped: false)
    }

    /// The backed-up frame record of a version, without downloading its other files.
    func record(_ version: DriveFrameVersion, in library: DriveLibrary) async throws -> Frame {
        guard let entry = version.header.entries.first(where: { $0.path == "frame.json" }),
              let object = library.blob(for: entry, preferred: version.manifest.blobs[entry.sha256]) else {
            throw FilmError.message("The frame record is missing from Google Drive.")
        }
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try await store.download(id: object.id, to: scratch)
        let data = try Data(contentsOf: scratch)
        guard Int64(data.count) == entry.bytes, FrameBackup.digest(data) == entry.sha256 else {
            throw FilmError.message("Downloaded backup file failed checksum verification.")
        }
        let frame = try JSONDecoder().decode(Frame.self, from: data)
        guard frame.id == version.header.frameID else { throw FilmError.message("The frame record does not match the Drive backup.") }
        return frame
    }

    /// Keeps only each frame's newest complete version. Files the deleted versions used
    /// alone are removed by `collectGarbage`. Versions are only superseded by a complete,
    /// checksum-verified newer one, so a frame never loses its last good backup.
    func prune(_ current: DriveLibrary) async throws -> (DriveLibrary, Int) {
        var library = current
        let latest = library.latest
        let stale = library.versions.filter { version in
            guard let newest = latest[version.header.frameID], newest.id != version.id else { return false }
            // Never drop the only backup of an original.
            guard newest.header.originalIncluded || !version.header.originalIncluded else { return false }
            return version.manifest.backedUpAt <= newest.manifest.backedUpAt
        }
        try await deleteAll(stale.map(\.id))
        for version in stale { remove(version.id) }
        let gone = Set(stale.map(\.id))
        library.versions.removeAll { gone.contains($0.id) }
        return (library, stale.count)
    }

    static let parallelDeletes = 8

    /// Deletes Drive files for good, several at a time; a file already gone counts as deleted.
    private func deleteAll(_ ids: [String], progress: (@Sendable (Int, Int) async -> Void)? = nil) async throws {
        let store = self.store
        try await each(ids, progress: progress) { try await store.delete(id: $0) }
    }

    private func setAllTrashed(_ trashed: Bool, _ ids: [String]) async throws {
        let store = self.store
        try await each(ids) { try await store.setTrashed(trashed, id: $0, properties: [:]) }
    }

    private func each(_ ids: [String], progress: (@Sendable (Int, Int) async -> Void)? = nil,
                      _ work: @escaping @Sendable (String) async throws -> Void) async throws {
        guard !ids.isEmpty else { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var pending = ids[...], done = 0
            func launch() {
                guard let id = pending.popFirst() else { return }
                group.addTask { try await work(id) }
            }
            for _ in 0..<Self.parallelDeletes { launch() }
            while try await group.next() != nil {
                done += 1
                await progress?(done, ids.count)
                launch()
            }
        }
    }

    /// Records when a version was trashed; Drive only reports that for shared drives.
    private static let deletedKey = "deletedAt"
    /// Drive removes trashed files for good after this many days.
    static let trashDays = 30

    /// Moves every version of a frame to Drive's trash, with the stored files no other version
    /// uses. The records go last, so an interrupted delete never leaves files that
    /// `collectGarbage` would see as unused.
    func deleteFrame(_ id: UUID, in current: DriveLibrary) async throws -> DriveLibrary {
        var library = current
        let doomed = library.versions.filter { $0.header.frameID == id }
        let kept = library.versions.filter { $0.header.frameID != id }
        // An unreadable version might use any file, so leave them all for a later cleanup.
        if library.unreadable == 0 {
            let used = Set(kept.flatMap { $0.header.entries.map(\.sha256) })
            let unused = Set(doomed.flatMap { $0.header.entries.map(\.sha256) }).subtracting(used)
            let files = unused.flatMap { library.blobs[$0] ?? [] }.map(\.id)
            try await setAllTrashed(true, files)
            for sha in unused { library.blobs[sha] = nil }
        }
        let now = Date().ISO8601Format()
        for version in doomed {
            try await store.setTrashed(true, id: version.id, properties: [Self.deletedKey: now])
        }
        library.versions = kept
        return library
    }

    /// Deleted frames that can still be recovered. Frames that are also in `current` are left out.
    func trash(in current: DriveLibrary) async throws -> DriveTrash {
        async let objectList = store.list(query: children(current.dataFolder, kind: blobKind, trashed: true))
        let listed = try await store.list(query: children(current.root, kind: frameKind, trashed: true))
        let manifests = try await self.manifests(listed)
        let objects = try await objectList
        var library = DriveLibrary(root: current.root, dataFolder: current.dataFolder, blobs: Self.blobs(objects), versions: [])
        library.unreadable = listed.count - manifests.count
        let live = Set(current.latest.keys)
        var deletedAt: [String: Date] = [:]
        for (file, manifest) in manifests where !live.contains(manifest.header.frameID) {
            let complete = manifest.header.entries.allSatisfy { current.blob(for: $0) != nil || library.blob(for: $0) != nil }
            library.versions.append(DriveFrameVersion(id: file.id, manifest: manifest, complete: complete))
            if let text = file.appProperties?[Self.deletedKey], let date = try? Date(text, strategy: .iso8601) { deletedAt[file.id] = date }
        }
        return DriveTrash(library: library, deletedAt: deletedAt)
    }

    /// Takes a deleted version and its files out of the trash. The record comes last, so a
    /// recovery that stops partway can simply be repeated.
    func recover(_ version: DriveFrameVersion, from trash: DriveTrash, in current: DriveLibrary) async throws -> DriveLibrary {
        var library = current
        var returning: [String: DriveFile] = [:]
        for entry in version.header.entries where library.blob(for: entry) == nil {
            guard let object = trash.library.blob(for: entry, preferred: version.manifest.blobs[entry.sha256]) else {
                throw FilmError.message("Some of this frame's files are no longer in Google Drive's trash.")
            }
            returning[entry.sha256] = object
        }
        try await setAllTrashed(false, returning.values.map(\.id))
        for (sha, object) in returning { library.blobs[sha, default: []].append(object) }
        try await store.setTrashed(false, id: version.id, properties: [Self.deletedKey: nil])
        library.versions.insert(DriveFrameVersion(id: version.id, manifest: version.manifest, complete: true), at: 0)
        return library
    }

    /// Deletes stored files no version refers to, such as files of replaced versions or
    /// uploads abandoned mid-frame. With a cutoff, only files created before it are deleted.
    /// Files that a frame in the trash still needs go to the trash instead.
    func collectGarbage(in current: DriveLibrary, before cutoff: Date? = nil,
                        progress: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> (DriveLibrary, Int64) {
        var library = current
        guard library.unreadable == 0 else { return (library, 0) }
        let used = Set(library.versions.flatMap { $0.header.entries.map(\.sha256) })
        var doomed: [(sha: String, file: DriveFile)] = []
        for (sha, objects) in library.blobs where !used.contains(sha) {
            var remaining: [DriveFile] = []
            for object in objects {
                if cutoff == nil || object.createdTime.map({ $0 < cutoff! }) == true { doomed.append((sha, object)) }
                else { remaining.append(object) }
            }
            library.blobs[sha] = remaining.isEmpty ? nil : remaining
        }
        guard !doomed.isEmpty else { return (library, 0) }
        let trashed = try await store.list(query: children(library.root, kind: frameKind, trashed: true))
        let records = try await manifests(trashed)
        let recoverable = Set(records.flatMap { $0.1.header.entries.map(\.sha256) })
        // A trashed record that can't be read might need any of them.
        let unsure = records.count != trashed.count
        let spared = doomed.filter { unsure || recoverable.contains($0.sha) }.map(\.file.id)
        let unneeded = doomed.filter { !unsure && !recoverable.contains($0.sha) }.map(\.file.id)
        try await setAllTrashed(true, spared)
        try await deleteAll(unneeded, progress: progress)
        return (library, doomed.reduce(0) { $0 + ($1.file.size.flatMap(Int64.init) ?? 0) })
    }

    private func remove(_ versionID: String) {
        guard let cache else { return }
        try? FileManager.default.removeItem(at: cache.appending(path: versionID + ".json"))
    }

    func restore(_ version: DriveFrameVersion, in library: DriveLibrary, to stage: URL) async throws -> Frame {
        let header = version.header
        try FrameBackup.validateHeader(header)
        let manager = FileManager.default
        if let capacity = try stage.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
            capacity < header.payloadBytes { throw FilmError.message("Free up space before restoring this frame.") }
        try manager.createDirectory(at: stage, withIntermediateDirectories: false)
        for entry in header.entries {
            try Task.checkCancellation()
            guard let object = library.blob(for: entry, preferred: version.manifest.blobs[entry.sha256]) else { throw FilmError.message("A required backup file is missing from Google Drive.") }
            let target = stage.appending(path: entry.path)
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await store.download(id: object.id, to: target)
            let (size, hash) = try FrameBackup.digestFile(target)
            guard size == entry.bytes, hash == entry.sha256 else { throw FilmError.message("Downloaded backup file failed checksum verification.") }
        }
        let frame = try JSONDecoder().decode(Frame.self, from: Data(contentsOf: stage.appending(path: "frame.json")))
        guard frame.id == header.frameID, frame.originalAvailable == header.originalIncluded else { throw FilmError.message("The frame record does not match the Drive backup.") }
        try FrameBackup.validateFiles(frame, paths: Set(header.entries.map(\.path)))
        return frame
    }
}
