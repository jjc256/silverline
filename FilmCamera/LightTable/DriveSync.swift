@preconcurrency import BackgroundTasks
import Foundation
import Network
import Observation
import UIKit
@preconcurrency import GoogleSignIn

@MainActor enum DriveSignIn {
    static let scope = "https://www.googleapis.com/auth/drive.file"

    static var configured: Bool {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String else { return false }
        return id.hasSuffix(".apps.googleusercontent.com")
    }

    static var current: GIDGoogleUser? { GIDSignIn.sharedInstance.currentUser }

    static func restore() async throws -> GIDGoogleUser? {
        guard configured, GIDSignIn.sharedInstance.hasPreviousSignIn() else { return nil }
        return try await GIDSignIn.sharedInstance.restorePreviousSignIn()
    }

    static func signIn() async throws -> GIDGoogleUser {
        guard configured else { throw FilmError.message("The Google OAuth client has not been configured for this build.") }
        guard var controller = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else {
            throw FilmError.message("Could not present Google sign-in.")
        }
        while let presented = controller.presentedViewController { controller = presented }
        let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: controller, hint: nil, additionalScopes: [scope])
        guard result.user.grantedScopes?.contains(scope) == true else { throw FilmError.message("Allow access to Silverline-created Drive files to use backup.") }
        return result.user
    }

    static func token(account: String) async throws -> String {
        guard let user = current, user.userID == account, user.grantedScopes?.contains(scope) == true else {
            throw FilmError.message("Sign in to the same Google account again.")
        }
        let refreshed = try await user.refreshTokensIfNeeded()
        guard refreshed.userID == account else { throw FilmError.message("Google account changed. Restart this operation.") }
        return refreshed.accessToken.tokenString
    }
}

/// Where a frame stands relative to Google Drive.
enum FrameSync: Equatable, Sendable {
    case synced, pending, uploading, failed(String), driveOnly, downloading
}

/// Keeps the Light Table backed up to Google Drive. Changed frames upload on their own,
/// downloads can be removed to free space and brought back, and frames that exist
/// only in Drive appear in the Light Table. Deleting from Drive is always explicit.
@MainActor @Observable final class DriveSync {
    nonisolated static let taskIdentifier = "local.silverline.drive-sync"
    nonisolated(unsafe) static weak var shared: DriveSync?

    let library: Library
    private(set) var account: String?
    private(set) var accountName: String?
    private(set) var connecting = false
    private(set) var cloud: DriveLibrary?
    private(set) var reading: (done: Int, total: Int)?
    private(set) var states: [UUID: FrameSync] = [:]
    private(set) var running = false
    private(set) var current: UUID?
    private(set) var message: String?
    private(set) var lastSynced: Date?
    private(set) var online = true
    private(set) var expensive = false
    var automatic: Bool {
        didSet { UserDefaults.standard.set(automatic, forKey: Keys.automatic); if automatic { kick(after: .zero) } }
    }
    var useCellular: Bool {
        didSet { UserDefaults.standard.set(useCellular, forKey: Keys.cellular); kick(after: .zero) }
    }
    /// Removes downloads of long-unopened backed-up frames when the iPhone is low on space.
    var optimize: Bool {
        didSet { UserDefaults.standard.set(optimize, forKey: Keys.optimize); if optimize { kick(after: .zero) } }
    }
    /// Frames on screen now; never optimized away.
    var viewing: Set<UUID> = []
    private var keep: Set<UUID>
    private var lastOpened: [String: Date]

    /// Free space Optimize iPhone Storage keeps available.
    static let reserve: Int64 = 5_000_000_000
    /// Frames opened this recently keep their downloads.
    static let recentDays = 3
    var reserveText: String { ByteCountFormatter.string(fromByteCount: Self.reserve, countStyle: .file) }

    private enum Keys {
        static let automatic = "driveAutomaticBackup", cellular = "driveUseCellular"
        static let deleted = "driveDeletedFrames"
        static let confirmed = "driveConfirmedFrames"
        static let optimize = "driveOptimizeStorage", keep = "driveKeepOnIPhone", opened = "frameLastOpened"
    }
    private var again = false
    /// The next pass rereads the Drive listing instead of reusing the one in memory.
    private var refresh = true
    private var lastRefresh: Date?
    /// Each frame's record as of its last confirmed backup, and that version's id. A frame
    /// whose record is unchanged keeps the same files, so a pass skips reading them.
    private var confirmed: [String: Confirmed]
    private struct Confirmed: Codable { let record: String; let version: String }
    private(set) var cleaning: (done: Int, total: Int)?
    private(set) var checking: (done: Int, total: Int)?
    /// A manual backup in progress, and whether it may use cellular data.
    private var manualCellular: Bool?
    private var debounce: Task<Void, Never>?
    private var deleted: Set<UUID>
    private let monitor = NWPathMonitor()
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var service: (account: String, backup: DriveFrameBackup)?

    init(library: Library) {
        self.library = library
        let defaults = UserDefaults.standard
        automatic = defaults.object(forKey: Keys.automatic) as? Bool ?? true
        useCellular = defaults.bool(forKey: Keys.cellular)
        deleted = Set((defaults.stringArray(forKey: Keys.deleted) ?? []).compactMap(UUID.init))
        optimize = defaults.bool(forKey: Keys.optimize)
        keep = Set((defaults.stringArray(forKey: Keys.keep) ?? []).compactMap(UUID.init))
        lastOpened = (defaults.dictionary(forKey: Keys.opened) as? [String: Date]) ?? [:]
        confirmed = (defaults.data(forKey: Keys.confirmed).flatMap { try? JSONDecoder().decode([String: Confirmed].self, from: $0) }) ?? [:]
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied, expensive = path.isExpensive
            Task { @MainActor in
                guard let self, self.online != online || self.expensive != expensive else { return }
                self.online = online
                self.expensive = expensive
                self.kick()
            }
        }
        monitor.start(queue: DispatchQueue(label: "Silverline.DriveSync.network"))
        Self.shared = self
    }

    // MARK: Status

    var signedIn: Bool { account != nil }
    var uploadsAllowed: Bool {
        online && (automatic || manualCellular != nil) && (useCellular || !expensive || manualCellular == true)
    }
    var waitingForWiFi: Bool { automatic && online && expensive && !useCellular && remaining > 0 }
    var remaining: Int { states.values.filter { $0 == .pending || $0 == .uploading }.count }
    var failures: Int { states.values.filter { if case .failed = $0 { return true } else { return false } }.count }
    var backedUp: Int { states.values.filter { $0 == .synced || $0 == .driveOnly }.count }

    func state(_ id: UUID) -> FrameSync? {
        if let frame = library.frames.first(where: { $0.id == id }), frame.driveOnly, states[id] != .downloading { return .driveOnly }
        return states[id]
    }

    /// The frame has at least one complete version in Drive.
    func inDrive(_ id: UUID) -> Bool { cloud?.latest[id] != nil || library.frames.first { $0.id == id }?.driveOnly == true }

    /// A value that changes whenever frames are added, removed, developed or offloaded.
    static func signature(_ frames: [Frame]) -> Int {
        var hasher = Hasher()
        for frame in frames {
            hasher.combine(frame.id); hasher.combine(frame.state.rawValue); hasher.combine(frame.finishedID)
            hasher.combine(frame.driveVersion); hasher.combine(frame.runID)
        }
        return hasher.finalize()
    }

    // MARK: Account

    func restoreSignIn() async {
        guard account == nil, !connecting else { return }
        connecting = true
        do { if let user = try await DriveSignIn.restore() { adopt(user) } } catch { message = error.localizedDescription }
        connecting = false
        kick(after: .zero, refresh: true)
    }

    func signIn() async {
        connecting = true
        do { adopt(try await DriveSignIn.signIn()) } catch { message = error.localizedDescription }
        connecting = false
        kick(after: .zero, refresh: true)
    }

    func signOut() {
        GIDSignIn.sharedInstance.signOut()
        account = nil; accountName = nil; cloud = nil; states = [:]; service = nil; refresh = true
        message = "Signed out. Backups remain in Google Drive."
    }

    private func adopt(_ user: GIDGoogleUser) {
        guard user.grantedScopes?.contains(DriveSignIn.scope) == true, let id = user.userID else {
            message = "Sign in again to grant private file access for Silverline."
            return
        }
        account = id
        accountName = user.profile?.email ?? "Signed in to Google"
        message = nil
    }

    func backup() -> DriveFrameBackup? {
        guard let account else { return nil }
        if let service, service.account == account { return service.backup }
        let backup = DriveFrameBackup(store: GoogleDriveAPI(token: { try await DriveSignIn.token(account: account) }))
        service = (account, backup)
        return backup
    }

    // MARK: Sync

    /// Schedules a pass. Library changes arrive in bursts, so wait briefly first.
    func kick(after delay: Duration = .seconds(2), refresh: Bool = false) {
        guard account != nil else { return }
        if refresh { self.refresh = true }
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            // A separate task, so a later kick cannot cancel uploads in progress.
            Task { await self?.run() }
        }
    }

    /// Backs up every changed frame now, even when automatic backup is off.
    func backUpNow(cellular: Bool) {
        manualCellular = cellular || useCellular
        refresh = true
        debounce?.cancel()
        if running { again = true } else { Task { await run() } }
    }

    func run() async {
        if running { again = true; return }
        running = true
        defer { running = false; current = nil; manualCellular = nil; endBackgroundTime() }
        repeat {
            again = false
            await pass()
        } while again && account != nil
    }

    /// Returning to the app rereads Drive at most this often, to pick up other devices.
    static let refreshInterval: TimeInterval = 300

    func becameActive() {
        let stale = lastRefresh.map { Date().timeIntervalSince($0) > Self.refreshInterval } ?? true
        kick(after: .zero, refresh: stale)
    }

    /// The fingerprint of a frame record; any change to the frame's files goes through it.
    nonisolated static func record(_ frame: Frame) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(frame)).map(FrameBackup.digest) ?? UUID().uuidString
    }

    private func confirm(_ id: UUID, record: String, version: String) {
        confirmed[id.uuidString] = Confirmed(record: record, version: version)
    }

    private func saveConfirmed() {
        UserDefaults.standard.set(try? JSONEncoder().encode(confirmed), forKey: Keys.confirmed)
    }

    /// One sync pass. File reads, hashing and network work scale with the frames that
    /// changed, not the library: an unchanged frame whose confirmed version is still in
    /// Drive is settled from memory. The Drive listing is reread only at launch, sign-in,
    /// Back up now, and when returning to the app after a while.
    private func pass() async {
        guard let backup = backup() else { return }
        do {
            var snapshot: DriveLibrary
            let refreshed = refresh || cloud == nil
            if refreshed {
                refresh = false
                reading = (0, 0)
                let loaded = try await backup.library(create: true) { done, total in
                    await MainActor.run { self.reading = (done, total) }
                }
                reading = nil
                guard let loaded else { return }
                snapshot = loaded
                lastRefresh = Date()
                cloud = snapshot
                await addPlaceholders(snapshot, backup: backup)
            } else if let cloud {
                snapshot = cloud
            } else { return }
            var changedDrive = refreshed
            let present = Set(snapshot.versions.lazy.filter(\.complete).map(\.id))
            let directory = library.directory
            var messages: [String] = []
            var work: [(Frame, String)] = []
            for frame in library.frames {
                if frame.driveOnly { states[frame.id] = .driveOnly; continue }
                if deleted.contains(frame.id) { states[frame.id] = nil; continue }
                if frame.state == .developing || frame.state == .queued || library.active == frame.id {
                    states[frame.id] = .pending
                    continue
                }
                let record = Self.record(frame)
                if let known = confirmed[frame.id.uuidString], known.record == record, present.contains(known.version) {
                    states[frame.id] = .synced
                    continue
                }
                work.append((frame, record))
                if states[frame.id] != .uploading { states[frame.id] = .pending }
            }
            for (index, (frame, record)) in work.enumerated() {
                guard account != nil else { return }
                checking = (index, work.count)
                let prepared: FrameBackup.Prepared
                do {
                    prepared = try await Task.detached(priority: .utility) { try FrameBackup.prepare(frame: frame, library: directory) }.value
                } catch {
                    states[frame.id] = .failed(error.localizedDescription)
                    continue
                }
                if let version = snapshot.current(prepared.header) {
                    states[frame.id] = .synced
                    confirm(frame.id, record: record, version: version.id)
                    continue
                }
                states[frame.id] = .pending
                guard uploadsAllowed else { continue }
                // The frame may have been removed, offloaded or changed while files were hashed.
                guard let latest = library.frames.first(where: { $0.id == frame.id }), !latest.driveOnly,
                      Self.record(latest) == record else { continue }
                current = frame.id
                states[frame.id] = .uploading
                do {
                    let result = try await backup.backup(prepared, in: snapshot)
                    snapshot = result.library
                    cloud = snapshot
                    changedDrive = true
                    states[frame.id] = .synced
                    if let version = snapshot.current(prepared.header) { confirm(frame.id, record: record, version: version.id) }
                } catch is CancellationError {
                    states[frame.id] = .pending
                    break
                } catch {
                    states[frame.id] = .failed(error.localizedDescription)
                    messages.append(error.localizedDescription)
                    // An expired sign-in or full Drive fails every frame the same way.
                    if messages.count >= 3, Set(messages.suffix(3)).count == 1 { break }
                }
                current = nil
            }
            checking = nil
            let ids = Set(library.frames.map(\.id))
            for id in states.keys where !ids.contains(id) { states[id] = nil }
            for key in confirmed.keys where UUID(uuidString: key).map({ !ids.contains($0) }) ?? true { confirmed[key] = nil }
            saveConfirmed()
            FrameBackup.digests.save()
            await optimizeStorage(snapshot)
            // Replaced versions and their files only appear after uploads or a fresh listing.
            if changedDrive && online {
                if let (kept, _) = try? await backup.prune(snapshot) { snapshot = kept }
                snapshot = await cleanUp(snapshot, backup: backup)
            }
            cloud = snapshot
            lastSynced = Date()
            message = messages.last.map { "\(failures) frames could not be backed up and will retry. \($0)" }
        } catch {
            reading = nil
            checking = nil
            cleaning = nil
            refresh = true
            message = error.localizedDescription
        }
    }

    /// Frames in Drive that are not on the iPhone appear in the Light Table as Drive-only frames.
    private func addPlaceholders(_ snapshot: DriveLibrary, backup: DriveFrameBackup) async {
        for (id, version) in snapshot.latest where !deleted.contains(id) {
            if let frame = library.frames.first(where: { $0.id == id }) {
                if frame.driveOnly, frame.driveVersion != version.id { try? library.updateDriveVersion(frame: id, version: version.id) }
                continue
            }
            do {
                let record = try await backup.record(version, in: snapshot)
                guard !deleted.contains(id), !library.frames.contains(where: { $0.id == id }) else { continue }
                try library.addDrivePlaceholder(record, version: version.id, thumbnail: version.header.thumbnail)
            } catch { continue }
        }
    }

    /// Deletes stored files no backup version refers to any more.
    /// Runs after this pass's uploads have finished, so every file a backup is using is
    /// already recorded in a version and nothing in use can be collected.
    private func cleanUp(_ snapshot: DriveLibrary, backup: DriveFrameBackup) async -> DriveLibrary {
        defer { cleaning = nil }
        return (try? await backup.collectGarbage(in: snapshot) { done, total in
            await MainActor.run { self.cleaning = (done, total) }
        })?.0 ?? snapshot
    }

    // MARK: Storage

    func keeps(_ id: UUID) -> Bool { keep.contains(id) }

    func setKeep(_ id: UUID, _ value: Bool) {
        if value { keep.insert(id) } else { keep.remove(id) }
        UserDefaults.standard.set(keep.map(\.uuidString), forKey: Keys.keep)
    }

    func opened(_ id: UUID) {
        lastOpened[id.uuidString] = Date()
        UserDefaults.standard.set(lastOpened, forKey: Keys.opened)
    }

    nonisolated static func freeSpace(at url: URL) -> Int64? {
        try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }

    /// Removes downloads of the least recently opened frames whose current files are
    /// verified in Drive until free space is back above the reserve. Only downloads are
    /// removed: every frame stays in the Light Table and in Drive.
    private func optimizeStorage(_ snapshot: DriveLibrary) async {
        guard optimize, let free = Self.freeSpace(at: library.directory), free < Self.reserve else { return }
        let recent = Date().addingTimeInterval(-Double(Self.recentDays) * 86_400)
        let candidates = library.frames.filter { frame in
            !frame.driveOnly && !keep.contains(frame.id) && !viewing.contains(frame.id) && states[frame.id] == .synced
                && library.active != frame.id && frame.state != .developing && frame.state != .queued
                && (lastOpened[frame.id.uuidString] ?? frame.date) < recent
        }.sorted { (lastOpened[$0.id.uuidString] ?? $0.date) < (lastOpened[$1.id.uuidString] ?? $1.date) }
        let directory = library.directory
        var removed = 0
        for frame in candidates {
            guard let free = Self.freeSpace(at: directory), free < Self.reserve, optimize else { break }
            // Confirm again that exactly these files are in Drive; the frame may have changed.
            guard let prepared = try? await Task.detached(priority: .utility, operation: { try FrameBackup.prepare(frame: frame, library: directory) }).value,
                  let version = snapshot.current(prepared.header), !viewing.contains(frame.id),
                  library.frames.first(where: { $0.id == frame.id })?.state == frame.state else { continue }
            do {
                try library.offloadToDrive(frame: frame.id, version: version.id)
                states[frame.id] = .driveOnly
                removed += 1
            } catch { continue }
        }
        if removed > 0 { lastOptimized = (removed, Date()) }
    }

    private(set) var lastOptimized: (count: Int, date: Date)?

    // MARK: Frame actions

    /// Frees the iPhone copy of frames whose current files are verified in Drive.
    func removeDownloads(_ ids: [UUID]) async {
        guard let backup = backup() else { library.notice = "Sign in to Google Drive first."; return }
        do {
            guard let snapshot = try await currentLibrary(backup) else { throw FilmError.message("Nothing is backed up to Google Drive yet.") }
            var skipped = 0
            for id in ids {
                guard current != id, let frame = library.frames.first(where: { $0.id == id }), !frame.driveOnly else { continue }
                let directory = library.directory
                guard let prepared = try? await Task.detached(priority: .userInitiated, operation: { try FrameBackup.prepare(frame: frame, library: directory) }).value,
                      let version = snapshot.current(prepared.header) else { skipped += 1; continue }
                do {
                    try library.offloadToDrive(frame: id, version: version.id)
                    states[id] = .driveOnly
                } catch { library.notice = error.localizedDescription; skipped += 1 }
            }
            if skipped > 0 { library.notice = "\(skipped) frames kept their downloads because their latest changes are not in Google Drive yet." }
        } catch { library.notice = error.localizedDescription }
    }

    /// Restores a Drive-only frame's files to the iPhone.
    func download(_ id: UUID) async {
        guard let backup = backup() else { library.notice = "Sign in to Google Drive first."; return }
        guard let frame = library.frames.first(where: { $0.id == id }), frame.driveOnly, states[id] != .downloading else { return }
        states[id] = .downloading
        let stage = library.directory.appending(path: ".download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: stage) }
        do {
            var snapshot = cloud
            if snapshot?.versions.contains(where: { $0.id == frame.driveVersion && $0.complete }) != true {
                snapshot = try await backup.library(create: false)
                cloud = snapshot
            }
            guard let snapshot, let version = snapshot.versions.first(where: { $0.id == frame.driveVersion && $0.complete }) ?? snapshot.latest[id] else {
                throw FilmError.message("This frame's backup is incomplete in Google Drive.")
            }
            let record = try await backup.restore(version, in: snapshot, to: stage)
            try library.adoptDownload(record, staged: stage)
            states[id] = .synced
        } catch {
            states[id] = .driveOnly
            library.notice = error.localizedDescription
        }
        kick()
    }

    /// Deletes frames from the iPhone and every backed-up version from Drive.
    func deleteEverywhere(_ ids: [UUID]) async {
        guard let backup = backup() else { library.notice = "Sign in to Google Drive first."; return }
        for id in ids {
            guard current != id else { library.notice = "Wait for this frame to finish uploading, then delete it."; continue }
            remember(deleted: id)
            do {
                if let snapshot = try await currentLibrary(backup) {
                    cloud = try await backup.deleteFrame(id, in: snapshot)
                }
                if library.frames.contains(where: { $0.id == id }) { try library.delete(id) }
                states[id] = nil
            } catch { library.notice = error.localizedDescription }
        }
    }

    /// The Drive listing in memory, read once if there is none yet.
    private func currentLibrary(_ backup: DriveFrameBackup) async throws -> DriveLibrary? {
        if let cloud { return cloud }
        let loaded = try await backup.library(create: false)
        cloud = loaded
        lastRefresh = Date()
        return loaded
    }

    private func remember(deleted id: UUID) {
        deleted.insert(id)
        UserDefaults.standard.set(deleted.map(\.uuidString), forKey: Keys.deleted)
    }

    // MARK: Background

    /// Lets an upload in progress finish after the app leaves the screen, and asks iOS
    /// for time later (on Wi-Fi and power) when frames are still waiting.
    func enteredBackground() {
        if running, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Google Drive backup") { [weak self] in
                Task { @MainActor in self?.endBackgroundTime() }
            }
        }
        guard account != nil, automatic, remaining > 0 || running else { return }
        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = true
        try? BGTaskScheduler.shared.submit(request)
    }

    private func endBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            nonisolated(unsafe) let task = task
            let work = Task { @MainActor in
                guard let sync = DriveSync.shared else { task.setTaskCompleted(success: false); return }
                await sync.restoreSignIn()
                await sync.run()
                task.setTaskCompleted(success: sync.message == nil)
            }
            task.expirationHandler = { work.cancel() }
        }
    }
}
