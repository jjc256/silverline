import Foundation

/// Carries large uploads to Google Drive. In the app these run in a background URL
/// session, so iOS continues them while Silverline is suspended or has been closed by the
/// system. Each upload's Drive session is saved, so an interrupted file continues from the
/// last byte Drive received instead of starting over.
final class DriveTransfers: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let sessionIdentifier = "app.silverline.drive-uploads"

    /// The app's transfers. A background session must exist only once per process.
    static let shared: DriveTransfers = {
        let configuration = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.httpMaximumConnectionsPerHost = 4
        return DriveTransfers(configuration: configuration, directory: URL.applicationSupportDirectory.appending(path: "DriveTransfers"))
    }()

    /// An upload Drive has agreed to receive. `target` authorizes the upload by itself.
    struct Record: Codable, Sendable {
        let account: String
        let bytes: Int64
        let parent: String
        let target: URL
        let opened: Date
        /// Set when the upload ended while nothing in the app was waiting for it.
        var finished: DriveFile?
    }

    typealias Reply = (data: Data, response: HTTPURLResponse)

    /// Drive keeps an upload session for a week.
    private static let lifetime: TimeInterval = 6 * 86_400

    private let lock = NSLock()
    private let historyLock = NSLock()
    private let directory: URL
    private var records: [String: Record] = [:]
    private var bodies: [Int: Data] = [:]
    private var waiters: [Int: CheckedContinuation<Reply, Error>] = [:]
    /// Results that arrived before anything waited for them.
    private var ended: [Int: Result<Reply, Error>] = [:]
    private var session: URLSession!

    init(configuration: URLSessionConfiguration, directory: URL) {
        self.directory = directory
        super.init()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: index), let saved = try? JSONDecoder().decode([String: Record].self, from: data) {
            records = saved.filter { Date().timeIntervalSince($0.value.opened) < Self.lifetime }
        }
        note("Opened with \(records.count) unfinished uploads")
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    // MARK: History

    /// A short record of what happened while nobody was watching: wakes, finished files and
    /// errors. It names files by the start of their checksum and stays on the iPhone.
    func note(_ event: String) {
        let url = directory.appending(path: "history.txt")
        historyLock.withLock {
            var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            if text.utf8.count > 100_000 { text = String(text.suffix(50_000)) }
            text += "\(Date().ISO8601Format()) \(event)\n"
            try? Data(text.utf8).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    // MARK: Saved uploads

    private var index: URL { directory.appending(path: "uploads.json") }

    /// Call with the lock held.
    private func save() {
        try? JSONEncoder().encode(records).write(to: index, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func record(_ sha: String, account: String, bytes: Int64, parent: String) -> Record? {
        lock.withLock {
            guard let record = records[sha], record.account == account, record.bytes == bytes, record.parent == parent,
                  Date().timeIntervalSince(record.opened) < Self.lifetime else { return nil }
            return record
        }
    }

    func remember(_ sha: String, _ record: Record) {
        lock.withLock { records[sha] = record; save() }
    }

    func forget(_ sha: String) {
        lock.withLock { if records.removeValue(forKey: sha) != nil { save() } }
        removeTail(sha)
    }

    /// Stops every upload and forgets its progress, such as when signing out.
    func reset() {
        lock.withLock { records = [:]; save() }
        session.getAllTasks { $0.forEach { $0.cancel() } }
    }

    /// Restarts transfers whose cellular permission no longer matches, keeping their
    /// progress. Whatever is waiting for one sends the rest under the current setting.
    func applyCellular(_ allowed: Bool) {
        session.getAllTasks { tasks in
            for task in tasks where task.originalRequest?.allowsExpensiveNetworkAccess != allowed { task.cancel() }
        }
    }

    /// Stops the transfers left by a version that queued more than `limit`. Their progress is
    /// kept, so each file continues from what Drive has when its turn comes.
    func restart(above limit: Int) async {
        let tasks = await session.allTasks
        guard tasks.count > limit else { return }
        note("Restarting \(tasks.count) queued uploads in smaller groups")
        tasks.forEach { $0.cancel() }
    }

    // MARK: Transfers

    /// The transfer already carrying this file, possibly started before the app relaunched.
    func running(_ sha: String) async -> URLSessionTask? {
        await session.allTasks.first { $0.taskDescription == sha && ($0.state == .running || $0.state == .suspended) }
    }

    func send(_ sha: String, file: URL, request: URLRequest) async throws -> Reply {
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = sha
        return try await wait(for: task, start: true)
    }

    func wait(for task: URLSessionTask, start: Bool = false) async throws -> Reply {
        try await withCheckedThrowingContinuation { continuation in
            let early = lock.withLock { () -> Result<Reply, Error>? in
                // A result under a new task's number belongs to an older task.
                if let result = ended.removeValue(forKey: task.taskIdentifier), !start { return result }
                waiters[task.taskIdentifier] = continuation
                return nil
            }
            if let early { continuation.resume(with: early) } else if start { task.resume() }
        }
    }

    /// Background uploads read from a file, so the unsent end of a partly sent file is
    /// copied out first. Returns nil when there is not enough free space for the copy.
    func tail(of file: URL, sha: String, from offset: Int64, bytes: Int64) throws -> URL? {
        removeTail(sha)
        let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? 0
        guard free > (bytes - offset) + 500_000_000 else { return nil }
        let copy = tailURL(sha)
        try Data().write(to: copy, options: .completeFileProtectionUntilFirstUserAuthentication)
        let input = try FileHandle(forReadingFrom: file), output = try FileHandle(forWritingTo: copy)
        defer { try? input.close(); try? output.close() }
        try input.seek(toOffset: UInt64(offset))
        var remaining = bytes - offset
        while remaining > 0 {
            let copied = try autoreleasepool { () -> Int in
                guard let chunk = try input.read(upToCount: Int(min(remaining, 4 * 1024 * 1024))), !chunk.isEmpty else {
                    throw FilmError.message("A file changed during backup. Retry it.")
                }
                try output.write(contentsOf: chunk)
                return chunk.count
            }
            remaining -= Int64(copied)
        }
        return copy
    }

    private func tailURL(_ sha: String) -> URL { directory.appending(path: sha + ".tail") }
    func removeTail(_ sha: String) { try? FileManager.default.removeItem(at: tailURL(sha)) }

    // MARK: URLSession

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { bodies[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        lock.lock()
        let body = bodies.removeValue(forKey: id) ?? Data()
        let result: Result<Reply, Error>
        if let error { result = .failure(error) }
        else if let response = task.response as? HTTPURLResponse { result = .success((body, response)) }
        else { result = .failure(URLError(.badServerResponse)) }
        let waiter = waiters.removeValue(forKey: id)
        if waiter == nil {
            ended[id] = result
            if let sha = task.taskDescription, records[sha] != nil, case .success(let reply) = result,
               (200...201).contains(reply.response.statusCode), let file = try? DriveFile.decoder.decode(DriveFile.self, from: reply.data) {
                records[sha]?.finished = file
                save()
            }
        }
        lock.unlock()
        let name = task.taskDescription.map { String($0.prefix(8)) } ?? "?"
        switch result {
        case .success(let reply): note("\(name) HTTP \(reply.response.statusCode), sent \(task.countOfBytesSent)\(waiter == nil ? ", app not waiting" : "")")
        case .failure(let error): note("\(name) stopped after \(task.countOfBytesSent): \((error as NSError).domain) \((error as NSError).code)")
        }
        waiter?.resume(with: result)
    }
}
