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

    static let decoder: JSONDecoder = {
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
}

struct DriveFrameManifest: Codable, Sendable {
    let format: Int
    let header: FrameBackup.Header
    let backedUpAt: Date
    let blobs: [String: String]
    /// The installation that made this version. Versions from before this was recorded have none.
    var device: String?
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

    /// Adds a frame's backup to a listing that may have changed since the backup began.
    /// Returns false when a file it relies on has been deleted meanwhile.
    mutating func add(_ result: DriveFrameBackup.BackupResult) -> Bool {
        for (sha, object) in result.objects where !blobs[sha, default: []].contains(where: { $0.id == object.id }) {
            blobs[sha, default: []].append(object)
        }
        guard let version = result.version else { return true }
        let complete = version.header.entries.allSatisfy { blob(for: $0) != nil }
        if !versions.contains(where: { $0.id == version.id }) {
            versions.insert(DriveFrameVersion(id: version.id, manifest: version.manifest, complete: complete), at: 0)
        }
        return complete
    }
}

/// The token is supplied by Google Sign-In. This protocol also permits a local
/// deterministic test of the complete backup/restore flow without an account.
protocol DriveStore: Sendable {
    func list(query: String) async throws -> [DriveFile]
    func createFolder(name: String, parent: String?, properties: [String: String]) async throws -> DriveFile
    func upload(file: URL, name: String, parent: String, properties: [String: String], expectedBytes: Int64, expectedSHA256: String) async throws -> DriveFile
    func download(id: String, to destination: URL) async throws
    /// Downloads a file of a known size, reporting how many more bytes have arrived, or fewer after a retry.
    func download(id: String, bytes: Int64, to destination: URL, progress: @escaping @Sendable (Int64) async -> Void) async throws
    func delete(id: String) async throws
}

extension DriveLibrary {
    /// A complete version with exactly these files is already in Drive.
    func current(_ header: FrameBackup.Header) -> DriveFrameVersion? {
        versions.first { $0.complete && $0.header.frameID == header.frameID && $0.header.fingerprint == header.fingerprint }
    }

    /// A frame's newest version, if another device made it after this one last agreed with
    /// Drive on `known`. It must still have everything the frame has here.
    func newer(_ frame: Frame, than known: String, device: String) -> DriveFrameVersion? {
        guard let version = latest[frame.id], version.id != known, let maker = version.manifest.device, maker != device,
              version.header.originalIncluded || !frame.originalAvailable,
              version.header.scanIncluded || frame.finishedID == nil else { return nil }
        if let agreed = versions.first(where: { $0.id == known }), agreed.manifest.backedUpAt >= version.manifest.backedUpAt { return nil }
        return version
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

extension DriveStore {
    func download(id: String, bytes: Int64, to destination: URL, progress: @escaping @Sendable (Int64) async -> Void) async throws {
        try await download(id: id, to: destination)
        await progress(bytes)
    }
}

/// A failure worth retrying: the connection dropped, or Drive is busy.
private struct DriveInterruption: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Follows a request's bytes as they arrive.
private final class ArrivalWatcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    var received: Int64 { lock.withLock { task }?.countOfBytesReceived ?? 0 }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { lock.withLock { self.task = task } }
}

/// Limits how many small requests run at once.
private actor RequestGate {
    private var free: Int
    private var queue: [CheckedContinuation<Void, Never>] = []
    init(_ limit: Int) { free = limit }
    nonisolated func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await enter()
        do {
            let result = try await operation()
            await leave()
            return result
        } catch { await leave(); throw error }
    }
    private func enter() async {
        if free > 0 { free -= 1 } else { await withCheckedContinuation { queue.append($0) } }
    }
    private func leave() {
        if queue.isEmpty { free += 1 } else { queue.removeFirst().resume() }
    }
}

actor GoogleDriveAPI: DriveStore {
    private let token: @Sendable () async throws -> String
    /// Whether uploads may use cellular data right now.
    private let cellular: @Sendable () async -> Bool
    private let account: String
    private let transfers: DriveTransfers
    private let session: URLSession
    private let baseURL: URL
    private let uploadURL: URL
    private let retryDelay: Duration
    private let small = RequestGate(6)
    /// Queueing the whole library asks Drive about many large files at once.
    private let asking = RequestGate(6)
    private let fields = "id,name,mimeType,size,sha256Checksum,appProperties,createdTime"
    private let singleRequestBytes = 5 * 1024 * 1024
    /// Downloads come in parts this size, so a dropped connection loses little.
    private let partBytes: Int64 = 2 * 1024 * 1024
    /// Requests to one server normally share a connection, and over a long or lossy route each
    /// connection is slow however many requests it carries. Parts use a session each, and so a
    /// connection each: measured through a distant VPN, twelve were about nine times as fast as one.
    private static let connections = 12
    private let fetching = RequestGate(GoogleDriveAPI.connections)
    private let lanes: [URLSession]
    private var laneUse = [Int](repeating: 0, count: GoogleDriveAPI.connections)
    /// Tries in a row without any progress before a request fails.
    private static let attempts = 6

    deinit { for lane in lanes { lane.finishTasksAndInvalidate() } }

    init(account: String, transfers: DriveTransfers, session: URLSession = .shared,
         host: URL = URL(string: "https://www.googleapis.com")!, retryDelay: Duration = .seconds(1),
         cellular: @escaping @Sendable () async -> Bool = { true }, token: @escaping @Sendable () async throws -> String) {
        self.token = token
        self.cellular = cellular
        self.account = account
        self.transfers = transfers
        self.session = session
        lanes = (0..<Self.connections).map { _ in
            let configuration = session.configuration
            configuration.urlCache = nil
            return URLSession(configuration: configuration)
        }
        self.retryDelay = retryDelay
        baseURL = host.appending(path: "drive/v3/")
        uploadURL = host.appending(path: "upload/drive/v3/files")
    }

    /// Repeats an operation that failed for a passing reason, waiting longer each time.
    private func retrying<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do { return try await operation() } catch {
                guard attempt < Self.attempts, Self.passing(error) else { throw error }
                try await pause(attempt)
                attempt += 1
            }
        }
    }

    private func pause(_ attempt: Int) async throws {
        try await Task.sleep(for: retryDelay * (Double(1 << min(attempt - 1, 5)) * Double.random(in: 0.75...1.25)))
    }

    private static func passing(_ error: Error) -> Bool {
        if error is DriveInterruption { return true }
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .badServerResponse, .secureConnectionFailed, .dataNotAllowed, .backgroundSessionWasDisconnected, .unknown: return true
        // Transfers are cancelled to restart them, such as when the cellular setting changes.
        case .cancelled: return !Task.isCancelled
        default: return false
        }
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

    /// Drive reports short-term rate limits as 403, like lasting refusals.
    private static func limited(_ data: Data) -> Bool {
        struct Reply: Decodable { struct Failure: Decodable { struct Item: Decodable { let reason: String? }; let errors: [Item]? }; let error: Failure }
        let reasons = (try? JSONDecoder().decode(Reply.self, from: data))?.error.errors?.compactMap(\.reason) ?? []
        return reasons.contains { $0 == "rateLimitExceeded" || $0 == "userRateLimitExceeded" }
    }

    private func checked(_ response: URLResponse, data: Data, allowed: Set<Int> = [200, 201, 204]) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw FilmError.message("Google Drive returned an invalid response.") }
        guard allowed.contains(http.statusCode) else {
            // Do not surface response bodies containing account identifiers or secrets.
            switch http.statusCode {
            case 408, 429, 500...599: throw DriveInterruption(message: http.statusCode == 429
                ? "Google Drive is temporarily limiting requests. Retry the backup later."
                : "Google Drive returned HTTP \(http.statusCode). Retry the operation.")
            case 403 where Self.limited(data): throw DriveInterruption(message: "Google Drive is temporarily limiting requests. Retry the backup later.")
            case 401: throw FilmError.message("Google sign-in expired. Sign in again and retry.")
            case 403: throw FilmError.message("Google Drive refused the request. Check app access and available Drive storage.")
            case 404: throw FilmError.message("A Google Drive backup file is missing or inaccessible.")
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
            let address = url(baseURL.appendingPathComponent("files"), query: parameters)
            let data = try await retrying {
                let (data, response) = try await session.data(for: request(address))
                _ = try checked(response, data: data)
                return data
            }
            let page = try DriveFile.decoder.decode(Page.self, from: data)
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
        return try DriveFile.decoder.decode(DriveFile.self, from: data)
    }

    private func verified(_ data: Data, expectedBytes: Int64, expectedSHA256: String) throws -> DriveFile {
        let uploaded = try DriveFile.decoder.decode(DriveFile.self, from: data)
        guard uploaded.size.flatMap(Int64.init) == expectedBytes, uploaded.sha256Checksum?.lowercased() == expectedSHA256 else {
            throw FilmError.message("Drive's checksum did not match the original file. The frame was not committed.")
        }
        return uploaded
    }

    func upload(file: URL, name: String, parent: String, properties: [String: String], expectedBytes: Int64, expectedSHA256: String) async throws -> DriveFile {
        let metadata = try JSONEncoder().encode(Metadata(name: name, mimeType: "application/octet-stream", parents: [parent], appProperties: properties))
        // Small files go up in one request instead of opening a resumable session first.
        if expectedBytes <= Int64(singleRequestBytes) {
            return try await small.run {
                try await self.retrying { try await self.uploadSmall(file: file, metadata: metadata, expectedBytes: expectedBytes, expectedSHA256: expectedSHA256) }
            }
        }
        // Tries count only while nothing arrives, so a long upload survives many drops.
        var attempt = 1, received: Int64 = 0
        while true {
            do {
                return try await uploadLarge(file: file, metadata: metadata, parent: parent, expectedBytes: expectedBytes, expectedSHA256: expectedSHA256) { offset in
                    if offset > received { received = offset; attempt = 1 }
                }
            } catch {
                guard attempt < Self.attempts, Self.passing(error) else { throw error }
                try await pause(attempt)
                attempt += 1
            }
        }
    }

    private func uploadSmall(file: URL, metadata: Data, expectedBytes: Int64, expectedSHA256: String) async throws -> DriveFile {
        let content = try Data(contentsOf: file)
        guard content.count == Int(expectedBytes) else { throw FilmError.message("A file changed during backup. Retry it.") }
        let boundary = "silverline-\(UUID().uuidString)"
        var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        body += metadata
        body += Data("\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
        body += content
        body += Data("\r\n--\(boundary)--\r\n".utf8)
        var req = try await request(url(uploadURL, query: ["uploadType": "multipart", "fields": fields]), method: "POST")
        req.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.upload(for: req, from: body)
        _ = try checked(response, data: data)
        return try verified(data, expectedBytes: expectedBytes, expectedSHA256: expectedSHA256)
    }

    private enum Progress { case finished(Data), received(Int64), expired }

    /// Asks Drive how much of an upload it has.
    private func progress(_ record: DriveTransfers.Record) async throws -> Progress {
        // The session address authorizes the request; no sign-in token is needed.
        var req = URLRequest(url: record.target, timeoutInterval: 60)
        req.httpMethod = "PUT"
        req.setValue("bytes */\(record.bytes)", forHTTPHeaderField: "Content-Range")
        let (data, response) = try await session.upload(for: req, from: Data())
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch http.statusCode {
        case 200, 201: return .finished(data)
        case 308:
            let next = (http.value(forHTTPHeaderField: "Range")?.split(separator: "-").last.flatMap { Int64($0) } ?? -1) + 1
            return next < record.bytes ? .received(next) : .expired
        case 408, 429, 500...599: throw DriveInterruption(message: "Google Drive returned HTTP \(http.statusCode). Retry the operation.")
        default: return .expired
        }
    }

    private func open(metadata: Data, parent: String, bytes: Int64) async throws -> DriveTransfers.Record {
        var opening = try await request(url(uploadURL, query: ["uploadType": "resumable", "fields": fields]), method: "POST")
        opening.setValue("application/json", forHTTPHeaderField: "Content-Type")
        opening.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
        opening.setValue(String(bytes), forHTTPHeaderField: "X-Upload-Content-Length")
        opening.httpBody = metadata
        let (data, response) = try await session.data(for: opening)
        let http = try checked(response, data: data)
        guard let raw = http.value(forHTTPHeaderField: "Location"), let target = URL(string: raw), target.scheme == uploadURL.scheme,
              let host = target.host, host == uploadURL.host || host == "upload.googleapis.com" else { throw FilmError.message("Google Drive did not provide a valid upload session.") }
        return DriveTransfers.Record(account: account, bytes: bytes, parent: parent, target: target, opened: Date())
    }

    /// A file that finished uploading while the app was not waiting, if it is still in Drive.
    private func stored(_ id: String) async throws -> Data? {
        struct State: Decodable { let trashed: Bool? }
        let req = try await request(url(baseURL.appendingPathComponent("files").appendingPathComponent(id), query: ["fields": fields + ",trashed"]))
        let (data, response) = try await session.data(for: req)
        let http = try checked(response, data: data, allowed: [200, 404])
        guard http.statusCode == 200, try JSONDecoder().decode(State.self, from: data).trashed != true else { return nil }
        return data
    }

    /// Continues or starts one large upload. All bytes not yet in Drive go in a single
    /// request, which iOS can finish while the app is suspended.
    private func uploadLarge(file: URL, metadata: Data, parent: String, expectedBytes: Int64, expectedSHA256 sha: String,
                             received: (Int64) -> Void) async throws -> DriveFile {
        func finish(_ data: Data) throws -> DriveFile {
            transfers.forget(sha)
            return try verified(data, expectedBytes: expectedBytes, expectedSHA256: sha)
        }
        func settle(_ reply: DriveTransfers.Reply) throws -> DriveFile {
            switch reply.response.statusCode {
            case 200, 201: return try finish(reply.data)
            case 308: break
            // Drive no longer accepts this session; the next try opens another.
            case 400...499 where reply.response.statusCode != 408 && reply.response.statusCode != 429 && !Self.limited(reply.data): transfers.forget(sha)
            default: break
            }
            throw DriveInterruption(message: "Upload stopped before Drive confirmed the file (HTTP \(reply.response.statusCode)). Retry to continue the backup.")
        }
        if let running = await transfers.running(sha) { return try settle(try await transfers.wait(for: running)) }

        var record = transfers.record(sha, account: account, bytes: expectedBytes, parent: parent)
        if let done = record?.finished {
            if let data = try await asking.run({ try await self.stored(done.id) }) { return try finish(data) }
            transfers.forget(sha)
            record = nil
        }
        var offset: Int64 = 0
        if let known = record {
            switch try await asking.run({ try await self.progress(known) }) {
            case .finished(let data): return try finish(data)
            case .received(let bytes): offset = bytes; received(bytes)
            case .expired: transfers.forget(sha); record = nil
            }
        }
        var source = file
        if offset > 0 {
            if let tail = try transfers.tail(of: file, sha: sha, from: offset, bytes: expectedBytes) { source = tail }
            else { transfers.forget(sha); record = nil; offset = 0 }
        }
        defer { transfers.removeTail(sha) }
        let upload: DriveTransfers.Record
        if let record { upload = record } else {
            upload = try await asking.run { try await self.open(metadata: metadata, parent: parent, bytes: expectedBytes) }
            transfers.remember(sha, upload)
        }
        var current = file
        current.removeAllCachedResourceValues()
        guard try current.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(expectedBytes) else { throw FilmError.message("A file changed during backup. Retry it.") }
        var req = URLRequest(url: upload.target, timeoutInterval: 120)
        req.httpMethod = "PUT"
        req.allowsExpensiveNetworkAccess = await cellular()
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("bytes \(offset)-\(expectedBytes - 1)/\(expectedBytes)", forHTTPHeaderField: "Content-Range")
        return try settle(try await transfers.send(sha, file: source, request: req))
    }

    func delete(id: String) async throws {
        let address = url(baseURL.appendingPathComponent("files").appendingPathComponent(id), query: [:])
        try await retrying {
            let (data, response) = try await session.data(for: request(address, method: "DELETE"))
            _ = try checked(response, data: data, allowed: [200, 204, 404])
        }
    }

    func download(id: String, to destination: URL) async throws {
        let address = url(baseURL.appendingPathComponent("files").appendingPathComponent(id), query: ["alt": "media"])
        try await retrying {
            let (temporary, response) = try await session.download(for: request(address))
            defer { try? FileManager.default.removeItem(at: temporary) }
            _ = try checked(response, data: Data())
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    func download(id: String, bytes: Int64, to destination: URL, progress: @escaping @Sendable (Int64) async -> Void) async throws {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        guard bytes > 0 else { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for start in stride(from: 0, to: bytes, by: Int64.Stride(partBytes)) {
                group.addTask {
                    try await self.fetching.run {
                        try Task.checkCancellation()
                        let part = try await self.part(id, from: start, to: min(start + self.partBytes, bytes) - 1, progress: progress)
                        try await self.write(part, to: destination, at: start)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    /// The least busy lane, starting with those most likely to be connected already.
    private func onLane<T: Sendable>(_ operation: (URLSession) async throws -> T) async throws -> T {
        let lane = laneUse.indices.min { laneUse[$0] < laneUse[$1] } ?? 0
        laneUse[lane] += 1
        defer { laneUse[lane] -= 1 }
        return try await operation(lanes[lane])
    }

    /// Parts finish at about the same time, so `progress` follows each one as it
    /// arrives. A part that fails takes back what it reported.
    private func part(_ id: String, from first: Int64, to last: Int64, progress: @escaping @Sendable (Int64) async -> Void) async throws -> Data {
        let address = url(baseURL.appendingPathComponent("files").appendingPathComponent(id), query: ["alt": "media"])
        return try await retrying {
            var req = try await request(address)
            // Ask again soon when nothing arrives, rather than waiting out a dead connection.
            req.timeoutInterval = 45
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.setValue("bytes=\(first)-\(last)", forHTTPHeaderField: "Range")
            let size = last - first + 1, watcher = ArrivalWatcher()
            let reporting = Task {
                var reported: Int64 = 0
                while (try? await Task.sleep(for: .milliseconds(200))) != nil {
                    let arrived = min(size, watcher.received)
                    if arrived > reported { await progress(arrived - reported); reported = arrived }
                }
                return reported
            }
            do {
                let (data, response) = try await onLane { try await $0.data(for: req, delegate: watcher) }
                _ = try checked(response, data: data, allowed: [206])
                guard data.count == Int(size) else { throw URLError(.networkConnectionLost) }
                reporting.cancel()
                await progress(size - reporting.value)
                return data
            } catch {
                reporting.cancel()
                await progress(-(await reporting.value))
                throw error
            }
        }
    }

    private func write(_ part: Data, to file: URL, at offset: Int64) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: part)
    }
}

actor DriveFrameBackup {
    private let store: any DriveStore
    private let cache: URL?
    private let device: String?
    /// Version records are immutable, so they are cached by Drive file ID and
    /// reused only while their bytes still match Drive's SHA-256.
    /// `device` names this installation in the versions it writes.
    init(store: any DriveStore, cache: URL? = DriveFrameBackup.defaultCache, device: String? = nil) {
        self.store = store
        self.cache = cache
        self.device = device
    }

    static var defaultCache: URL? { FrameBackup.kept("DriveVersions", cached: "DriveVersions") }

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
    private func children(_ id: String, kind: String) -> String { "trashed = false and '\(id)' in parents and \(property(kind))" }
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
        let objects = try await objectList
        let blobs = Dictionary(grouping: objects.filter { $0.appProperties?["sha256"] != nil }) { $0.appProperties!["sha256"]! }
        var library = DriveLibrary(root: root.id, dataFolder: dataFolder.id, blobs: blobs, versions: [])
        library.unreadable = listed.count - manifests.count
        for (file, manifest) in manifests {
            let complete = manifest.header.entries.allSatisfy { library.blob(for: $0, preferred: manifest.blobs[$0.sha256]) != nil }
            library.versions.append(DriveFrameVersion(id: file.id, manifest: manifest, complete: complete))
        }
        library.versions.sort { $0.header.date == $1.header.date ? $0.manifest.backedUpAt > $1.manifest.backedUpAt : $0.header.date > $1.header.date }
        return library
    }

    struct BackupResult: Sendable {
        let library: DriveLibrary
        let filesUploaded: Int
        let bytesUploaded: Int64
        let skipped: Bool
        /// What this backup added, for merging with other frames backed up at the same time.
        var objects: [(sha: String, file: DriveFile)] = []
        var version: DriveFrameVersion?
    }

    /// Uploads in progress by SHA-256. Frames backed up at the same time can share a file,
    /// such as a restored copy's original, which goes up once.
    private var uploading: [String: (id: UUID, task: Task<DriveFile, Error>)] = [:]

    private func upload(_ entry: FrameBackup.Entry, from source: URL, to folder: String) async throws -> DriveFile {
        while let other = uploading[entry.sha256] {
            if let object = try? await other.task.value { return object }
            // The other frame's copy failed; this frame tries its own.
            if uploading[entry.sha256]?.id == other.id { uploading[entry.sha256] = nil }
        }
        let store = self.store, properties = [tag: blobKind, "sha256": entry.sha256]
        let task = Task {
            let object = try await store.upload(file: source, name: "\(entry.sha256)-\((entry.path as NSString).lastPathComponent)", parent: folder,
                                                properties: properties, expectedBytes: entry.bytes, expectedSHA256: entry.sha256)
            guard object.matches(entry) else { throw FilmError.message("A Drive object could not be verified.") }
            return object
        }
        let id = UUID()
        uploading[entry.sha256] = (id, task)
        defer { if uploading[entry.sha256]?.id == id { uploading[entry.sha256] = nil } }
        return try await task.value
    }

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
        // Largest first, so iOS has the files it can send on its own as early as possible.
        missing.sort { $0.bytes > $1.bytes }
        // Upload a few objects at once; each is verified independently, and the
        // version below is written only after all of them succeed.
        let folder = prepared.folder, dataFolder = library.dataFolder
        var objects: [(sha: String, file: DriveFile)] = []
        let record = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: record) }
        try prepared.record.write(to: record, options: .atomic)
        try await withThrowingTaskGroup(of: (FrameBackup.Entry, DriveFile).self) { group in
            var pending = missing[...]
            func launch() {
                guard let entry = pending.popFirst() else { return }
                group.addTask {
                    let source = entry.path == "frame.json" ? record : folder.appending(path: entry.path)
                    return (entry, try await self.upload(entry, from: source, to: dataFolder))
                }
            }
            for _ in 0..<Self.parallelUploads { launch() }
            while let (entry, object) = try await group.next() {
                library.blobs[entry.sha256, default: []].append(object)
                objects.append((entry.sha256, object))
                references[entry.sha256] = object.id
                uploaded += 1; total += entry.bytes
                launch()
            }
        }
        for entry in prepared.header.entries where references[entry.sha256] == nil {
            throw FilmError.message("A Drive object could not be verified.")
        }
        let manifest = DriveFrameManifest(format: 1, header: prepared.header, backedUpAt: Date(), blobs: references, device: device)
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FrameBackup.encode(manifest).write(to: temporary, options: .atomic)
        let (bytes, sha) = try FrameBackup.digestFile(temporary)
        let name = FrameBackup.archiveName(prepared.header, token: String(prepared.header.fingerprint.prefix(12))) + ".json"
        let version = try await store.upload(file: temporary, name: name, parent: library.root,
            properties: [tag: frameKind, "frameID": prepared.header.frameID.uuidString, "fingerprint": prepared.header.fingerprint], expectedBytes: bytes, expectedSHA256: sha)
        if let written = try? Data(contentsOf: temporary) { remember(written, for: version) }
        let added = DriveFrameVersion(id: version.id, manifest: manifest, complete: true)
        library.versions.insert(added, at: 0)
        return BackupResult(library: library, filesUploaded: uploaded, bytesUploaded: total, skipped: false, objects: objects, version: added)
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

    /// Deletes Drive files several at a time; a file already gone counts as deleted.
    private func deleteAll(_ ids: [String], progress: (@Sendable (Int, Int) async -> Void)? = nil) async throws {
        guard !ids.isEmpty else { return }
        let store = self.store
        try await withThrowingTaskGroup(of: Void.self) { group in
            var pending = ids[...], done = 0
            func launch() {
                guard let id = pending.popFirst() else { return }
                group.addTask { try await store.delete(id: id) }
            }
            for _ in 0..<Self.parallelDeletes { launch() }
            while try await group.next() != nil {
                done += 1
                await progress?(done, ids.count)
                launch()
            }
        }
    }

    /// Deletes every version of a frame and the stored files no other version uses.
    func deleteFrame(_ id: UUID, in current: DriveLibrary) async throws -> DriveLibrary {
        var library = current
        let doomed = library.versions.filter { $0.header.frameID == id }
        let kept = library.versions.filter { $0.header.frameID != id }
        let used = Set(kept.flatMap { $0.header.entries.map(\.sha256) })
        for version in doomed {
            try await store.delete(id: version.id)
            remove(version.id)
        }
        library.versions = kept
        guard library.unreadable == 0 else { return library }
        for sha in Set(doomed.flatMap { $0.header.entries.map(\.sha256) }) where !used.contains(sha) {
            for object in library.blobs[sha] ?? [] { try await store.delete(id: object.id) }
            library.blobs[sha] = nil
        }
        return library
    }

    /// Deletes stored files no version refers to, such as files of replaced versions or
    /// uploads abandoned mid-frame. With a cutoff, only files created before it are deleted.
    func collectGarbage(in current: DriveLibrary, before cutoff: Date? = nil,
                        progress: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> (DriveLibrary, Int64) {
        var library = current
        guard library.unreadable == 0 else { return (library, 0) }
        let used = Set(library.versions.flatMap { $0.header.entries.map(\.sha256) })
        var doomed: [DriveFile] = []
        for (sha, objects) in library.blobs where !used.contains(sha) {
            var remaining: [DriveFile] = []
            for object in objects {
                if cutoff == nil || object.createdTime.map({ $0 < cutoff! }) == true { doomed.append(object) }
                else { remaining.append(object) }
            }
            library.blobs[sha] = remaining.isEmpty ? nil : remaining
        }
        try await deleteAll(doomed.map(\.id), progress: progress)
        return (library, doomed.reduce(0) { $0 + ($1.size.flatMap(Int64.init) ?? 0) })
    }

    private func remove(_ versionID: String) {
        guard let cache else { return }
        try? FileManager.default.removeItem(at: cache.appending(path: versionID + ".json"))
    }

    /// `local` has files already on this device by SHA-256, which are copied instead of
    /// downloaded. They are verified like the rest. `progress` gets the bytes that have
    /// arrived since its last call.
    func restore(_ version: DriveFrameVersion, in library: DriveLibrary, to stage: URL, local: [String: URL] = [:],
                 progress: @escaping @Sendable (Int64) async -> Void = { _ in }) async throws -> Frame {
        let header = version.header
        try FrameBackup.validateHeader(header)
        let manager = FileManager.default
        if let capacity = try stage.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
            capacity < header.payloadBytes { throw FilmError.message("Free up space before restoring this frame.") }
        try manager.createDirectory(at: stage, withIntermediateDirectories: false)
        let store = store
        try await withThrowingTaskGroup(of: Void.self) { group in
            for entry in header.entries {
                guard let object = library.blob(for: entry, preferred: version.manifest.blobs[entry.sha256]) else { throw FilmError.message("A required backup file is missing from Google Drive.") }
                let target = stage.appending(path: entry.path)
                try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let source = local[entry.sha256]
                group.addTask {
                    if let source { try FileManager.default.copyItem(at: source, to: target); await progress(entry.bytes) }
                    else { try await store.download(id: object.id, bytes: entry.bytes, to: target, progress: progress) }
                    let (size, hash) = try FrameBackup.digestFile(target)
                    guard size == entry.bytes, hash == entry.sha256 else { throw FilmError.message("Downloaded backup file failed checksum verification.") }
                }
            }
            try await group.waitForAll()
        }
        let frame = try JSONDecoder().decode(Frame.self, from: Data(contentsOf: stage.appending(path: "frame.json")))
        guard frame.id == header.frameID, frame.originalAvailable == header.originalIncluded else { throw FilmError.message("The frame record does not match the Drive backup.") }
        try FrameBackup.validateFiles(frame, paths: Set(header.entries.map(\.path)))
        return frame
    }
}
