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

    func blob(for entry: FrameBackup.Entry, preferred: String? = nil) -> DriveFile? {
        let matches = blobs[entry.sha256, default: []].filter { $0.matches(entry) }
        return matches.first { $0.id == preferred } ?? matches.first
    }
}

/// The token is supplied by Google Sign-In. This protocol also permits a local
/// deterministic test of the complete backup/restore flow without an account.
protocol DriveStore: Sendable {
    func list(query: String) async throws -> [DriveFile]
    func createFolder(name: String, parent: String?, properties: [String: String]) async throws -> DriveFile
    func upload(file: URL, name: String, parent: String, properties: [String: String], expectedBytes: Int64, expectedSHA256: String) async throws -> DriveFile
    func download(id: String, to destination: URL) async throws
}

actor GoogleDriveAPI: DriveStore {
    private let token: @Sendable () async throws -> String
    private let session: URLSession
    private let baseURL = URL(string: "https://www.googleapis.com/drive/v3/")!
    private let uploadURL = URL(string: "https://www.googleapis.com/upload/drive/v3/files")!
    private let fields = "id,name,mimeType,size,sha256Checksum,appProperties"
    private let chunkBytes = 8 * 1024 * 1024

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
            let page = try JSONDecoder().decode(Page.self, from: data)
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
        return try JSONDecoder().decode(DriveFile.self, from: data)
    }

    func upload(file: URL, name: String, parent: String, properties: [String: String], expectedBytes: Int64, expectedSHA256: String) async throws -> DriveFile {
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
                let uploaded = try JSONDecoder().decode(DriveFile.self, from: data)
                guard uploaded.size.flatMap(Int64.init) == expectedBytes, uploaded.sha256Checksum?.lowercased() == expectedSHA256 else {
                    throw FilmError.message("Drive's checksum did not match the original file. The frame was not committed.")
                }
                return uploaded
            }
            let range = received.value(forHTTPHeaderField: "Range")
            let last = range?.split(separator: "-").last.flatMap { Int64($0) } ?? -1
            let next = last + 1
            guard next > offset, next <= expectedBytes else { throw FilmError.message("Upload stopped before Drive acknowledged the file. Retry to continue the backup.") }
            offset = next
        } while offset < expectedBytes
        throw FilmError.message("Drive did not confirm that the upload finished.")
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
    init(store: any DriveStore) { self.store = store }

    private let tag = "silverlineBackup"
    private let rootKind = "root-v1", dataKind = "data-v1", blobKind = "blob-v1", frameKind = "frame-v1"

    private func property(_ kind: String) -> String { "appProperties has { key='\(tag)' and value='\(kind)' }" }
    private func children(_ id: String, kind: String) -> String { "trashed = false and '\(id)' in parents and \(property(kind))" }
    private func ordered(_ files: [DriveFile]) -> [DriveFile] { files.sorted { $0.id < $1.id } }

    /// A read-only browse does not create anything in the user's Drive. The first
    /// explicit backup creates the app's own private file-scoped folder.
    func library(create: Bool) async throws -> DriveLibrary? {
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
        let objects = try await store.list(query: children(dataFolder.id, kind: blobKind))
        let blobs = Dictionary(grouping: objects.filter { $0.appProperties?["sha256"] != nil }) { $0.appProperties!["sha256"]! }
        let files = try await store.list(query: children(root.id, kind: frameKind))
        var library = DriveLibrary(root: root.id, dataFolder: dataFolder.id, blobs: blobs, versions: [])
        for file in files {
            try Task.checkCancellation()
            let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: scratch) }
            guard let size = file.size.flatMap(Int64.init), size > 0, size <= 4 * 1024 * 1024 else { continue }
            try await store.download(id: file.id, to: scratch)
            let (count, digest) = try FrameBackup.digestFile(scratch)
            guard count == size, file.sha256Checksum == digest else { continue }
            guard let manifest = try? JSONDecoder().decode(DriveFrameManifest.self, from: Data(contentsOf: scratch)), manifest.format == 1,
                  (try? FrameBackup.validateHeader(manifest.header)) != nil else { continue }
            let complete = manifest.header.entries.allSatisfy { library.blob(for: $0, preferred: manifest.blobs[$0.sha256]) != nil }
            library.versions.append(DriveFrameVersion(id: file.id, manifest: manifest, complete: complete))
        }
        library.versions.sort { $0.header.date == $1.header.date ? $0.manifest.backedUpAt > $1.manifest.backedUpAt : $0.header.date > $1.header.date }
        return library
    }

    struct BackupResult: Sendable { let library: DriveLibrary; let filesUploaded: Int; let bytesUploaded: Int64; let skipped: Bool }

    func backup(_ prepared: FrameBackup.Prepared, in current: DriveLibrary) async throws -> BackupResult {
        var library = current
        if library.versions.contains(where: { $0.complete && $0.header.frameID == prepared.header.frameID && $0.header.fingerprint == prepared.header.fingerprint }) {
            return BackupResult(library: library, filesUploaded: 0, bytesUploaded: 0, skipped: true)
        }
        var references: [String: String] = [:], uploaded = 0, total: Int64 = 0
        for entry in prepared.header.entries {
            try Task.checkCancellation()
            if let existing = library.blob(for: entry) { references[entry.sha256] = existing.id; continue }
            let source = prepared.folder.appending(path: entry.path)
            let name = "\(entry.sha256)-\(source.lastPathComponent)"
            let object = try await store.upload(file: source, name: name, parent: library.dataFolder,
                properties: [tag: blobKind, "sha256": entry.sha256], expectedBytes: entry.bytes, expectedSHA256: entry.sha256)
            guard object.matches(entry) else { throw FilmError.message("A Drive object could not be verified.") }
            library.blobs[entry.sha256, default: []].append(object)
            references[entry.sha256] = object.id
            uploaded += 1; total += entry.bytes
        }
        let manifest = DriveFrameManifest(format: 1, header: prepared.header, backedUpAt: Date(), blobs: references)
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FrameBackup.encode(manifest).write(to: temporary, options: .atomic)
        let (bytes, sha) = try FrameBackup.digestFile(temporary)
        let name = FrameBackup.archiveName(prepared.header, token: String(prepared.header.fingerprint.prefix(12))) + ".json"
        let version = try await store.upload(file: temporary, name: name, parent: library.root,
            properties: [tag: frameKind, "frameID": prepared.header.frameID.uuidString, "fingerprint": prepared.header.fingerprint], expectedBytes: bytes, expectedSHA256: sha)
        library.versions.insert(DriveFrameVersion(id: version.id, manifest: manifest, complete: true), at: 0)
        return BackupResult(library: library, filesUploaded: uploaded, bytesUploaded: total, skipped: false)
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
