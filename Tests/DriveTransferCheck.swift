import Foundation

/// Runs the real upload client against Tests/drive_server.py: large and small uploads,
/// dropped connections, busy replies, expired sessions, and an app relaunch mid-upload.
@main struct DriveTransferCheck {
    struct Stats: Decodable { let received: Int, opened: Int, resumed: Int, tokens_on_session: Int, files: Int, sent: Int, links: Int, names: [String] }

    static func main() async throws {
        let host = URL(string: "http://127.0.0.1:\(CommandLine.arguments[1])")!
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "transfers")

        func stats() async throws -> Stats {
            try JSONDecoder().decode(Stats.self, from: try await URLSession.shared.data(from: host.appending(path: "stats")).0)
        }
        func client(_ transfers: DriveTransfers, token: String? = "test", retryDelay: Duration = .milliseconds(20)) -> GoogleDriveAPI {
            GoogleDriveAPI(account: "a", transfers: transfers, host: host, retryDelay: retryDelay,
                           token: { if let token { return token }; throw FilmError.message("Signed out.") })
        }
        func make(_ name: String, _ bytes: Int) throws -> (url: URL, bytes: Int64, sha: String) {
            var data = Data(count: bytes)
            data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, bytes) }
            let url = root.appending(path: name)
            try data.write(to: url)
            return (url, Int64(bytes), FrameBackup.digest(data))
        }
        func send(_ api: GoogleDriveAPI, _ name: String, _ file: (url: URL, bytes: Int64, sha: String)) async throws -> DriveFile {
            try await api.upload(file: file.url, name: name, parent: "folder", properties: [:], expectedBytes: file.bytes, expectedSHA256: file.sha)
        }

        let transfers = DriveTransfers(configuration: .ephemeral, directory: store)
        let api = client(transfers)
        let large = 24 * 1024 * 1024

        // The client checks Drive's size and SHA-256, so returning means the bytes are exact.
        _ = try await send(api, "plain", make("plain", large))
        for name in ["busy", "limited", "small"] { _ = try await send(api, name, make(name, 100_000)) }
        var before = try await stats()
        precondition(before.opened == 1 && before.files == 4 && before.tokens_on_session == 0, "Unexpected uploads: \(before)")

        // A dropped connection continues instead of starting over.
        _ = try await send(api, "drop", make("drop", large))
        var after = try await stats()
        precondition(after.opened == before.opened + 1 && after.resumed == before.resumed + 1, "The dropped upload started over.")
        precondition(after.received - before.received <= large, "Bytes Drive already had were sent again.")

        // An expired session starts a new one; a finished upload whose reply was lost is not repeated.
        before = after
        _ = try await send(api, "expire", make("expire", large))
        after = try await stats()
        precondition(after.opened == before.opened + 2, "An expired session was not replaced.")
        before = after
        _ = try await send(api, "unanswered", make("unanswered", large))
        after = try await stats()
        precondition(after.received - before.received == large && after.files == before.files + 1, "A finished upload was sent twice.")

        // After a relaunch, the upload continues from the saved session, needing no new one.
        let cut = try make("drop-relaunch", large)
        before = after
        let first = client(transfers, retryDelay: .seconds(20))
        do {
            // A long wait before the retry leaves time to cancel at the drop, with the file half sent.
            let task = Task { try await send(first, "drop-relaunch", cut) }
            while try await stats().received - before.received < large / 2 { try await Task.sleep(for: .milliseconds(1)) }
            task.cancel()
            _ = try? await task.value
        }
        let left = transfers.record(cut.sha, account: "a", bytes: cut.bytes, parent: "folder")
        if left != nil {
            _ = try await send(client(DriveTransfers(configuration: .ephemeral, directory: store), token: nil), "drop-relaunch", cut)
            after = try await stats()
            precondition(after.opened == before.opened + 1 && after.received - before.received == large, "The relaunched upload started over.")
            print("Relaunch: continued the saved upload")
        } else { preconditionFailure("The upload finished before it could be interrupted.") }

        // An oversized queue is stopped, and its files still finish without new sessions.
        before = try await stats()
        let queued = try (0..<4).map { try make("queue\($0)", large) }
        try await withThrowingTaskGroup(of: DriveFile.self) { group in
            for (index, file) in queued.enumerated() { group.addTask { try await send(api, "queue\(index)", file) } }
            while try await stats().opened < before.opened + 4 { try await Task.sleep(for: .milliseconds(1)) }
            await transfers.restart(above: 0)
            for try await _ in group {}
        }
        after = try await stats()
        precondition(after.files == before.files + 4 && after.opened == before.opened + 4, "A stopped queue started over.")

        // Progress never crosses accounts, and lasting refusals fail at once.
        precondition(transfers.record(cut.sha, account: "b", bytes: cut.bytes, parent: "folder") == nil)
        do { _ = try await send(api, "refused", make("refused", 1000)); preconditionFailure("A full Drive was accepted.") }
        catch { precondition(error.localizedDescription.contains("storage")) }

        // A file changed after hashing is rejected.
        var changed = try make("changed", large)
        changed.sha = String(repeating: "0", count: 64)
        do { _ = try await send(api, "changed", changed); preconditionFailure("A changed file was accepted.") } catch {}

        // Downloads arrive exactly, report every byte once, and a drop repeats only its own part.
        actor Counter { var bytes: Int64 = 0, first: Int64 = 0; func add(_ count: Int64) { if first == 0 { first = count }; bytes += count } }
        for (name, size) in [("whole", large + 12_345), ("cut", large), ("slow", 8 * 1024 * 1024), ("tiny", 1)] {
            let source = try make(name, size), stored = try await send(api, name, source)
            let target = root.appending(path: name + "-back"), counter = Counter()
            before = try await stats()
            try await api.download(id: stored.id, bytes: source.bytes, to: target) { await counter.add($0) }
            after = try await stats()
            let counted = await counter.bytes
            let arrived = try FrameBackup.digest(Data(contentsOf: target))
            precondition(arrived == source.sha, "\(name) did not arrive exactly.")
            precondition(counted == source.bytes, "\(name) reported \(counted) of \(source.bytes) bytes.")
            precondition(after.sent - before.sent <= size + (name == "cut" ? 1 << 20 : 0), "\(name) was downloaded again: \(after.sent - before.sent) bytes.")
            // Progress starts with the first bytes, not when the first whole part is in.
            let first = await counter.first
            // Each part gets a connection of its own; a session would open only six.
            if name == "whole" { precondition(after.links > 6, "Only \(after.links) connections carried the download.") }
            if name == "slow" { precondition(first > 0 && first < 1 << 20, "Progress waited for \(first) bytes.") }
            if name == "cut" { precondition(after.sent - before.sent == size + (1 << 20), "The connection was not dropped.") }
        }
        do { try await api.download(id: "gone", bytes: 10, to: root.appending(path: "gone")) { _ in }; preconditionFailure("A missing file was accepted.") }
        catch { precondition(error.localizedDescription.contains("missing")) }

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.path).filter { $0.hasSuffix(".tail") }
        precondition(leftovers.isEmpty, "Temporary files were left behind.")
        print("Passed: large and small uploads, retry when busy or limited, resume after a drop, expired sessions, lost replies, resume after relaunch, a restarted queue, refusals, changed files, and downloads with exact progress that survive a drop.")
    }
}
