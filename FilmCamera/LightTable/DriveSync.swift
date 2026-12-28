@preconcurrency import BackgroundTasks
import Foundation
import Network
import Observation
import OSLog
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
    /// Frames uploading now.
    private(set) var uploading: Set<UUID> = []
    private(set) var message: String?
    private(set) var lastSynced: Date?
    private(set) var online = true
    private(set) var expensive = false
    var automatic: Bool {
        didSet { UserDefaults.standard.set(automatic, forKey: Keys.automatic); if automatic { kick(after: .zero) } }
    }
    var useCellular: Bool {
        didSet { UserDefaults.standard.set(useCellular, forKey: Keys.cellular); applyCellular(); kick(after: .zero) }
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
        /// Version 2: earlier confirmations could accept a backup that lost files to Free up space.
        static let confirmed = "driveConfirmedFrames2"
        static let device = "driveDevice"
        static let optimize = "driveOptimizeStorage", keep = "driveKeepOnIPhone", opened = "frameLastOpened"
    }
    private static let log = Logger(subsystem: "app.silverline", category: "DriveSync")
    /// Frames uploading at once. iOS sends queued large files without the app but rarely
    /// wakes it to add more, so the queue is deep. It is not the whole library: the files
    /// share one connection, and a drop sets back every file partly sent.
    private static let parallelFrames = 40
    private var again = false
    /// The latest upload errors in a row, reset by a success.
    private var errors: [String] = []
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
    /// Names this installation in the versions it makes, so another device's can be told apart.
    private let device: String
    /// Frames being downloaded and how much has arrived. Kept apart from `states`, which
    /// every pass rewrites.
    private(set) var downloads: [UUID: Download] = [:]
    struct Download { var received: Int64 = 0, total: Int64 = 0 }
    @ObservationIgnored private var downloading: [UUID: Task<Void, Never>] = [:]
    /// When a frame confirmed in Drive was first missing from it.
    private var missing: [UUID: Date] = [:]
    private let monitor = NWPathMonitor()
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var service: (account: String, backup: DriveFrameBackup)?

    init(library: Library) {
        self.library = library
        let defaults = UserDefaults.standard
        automatic = defaults.object(forKey: Keys.automatic) as? Bool ?? true
        useCellular = defaults.bool(forKey: Keys.cellular)
        deleted = Set((defaults.stringArray(forKey: Keys.deleted) ?? []).compactMap(UUID.init))
        device = defaults.string(forKey: Keys.device) ?? UUID().uuidString
        defaults.set(device, forKey: Keys.device)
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
    private var cellularAllowed: Bool { useCellular || manualCellular == true }
    var waitingForWiFi: Bool { (automatic || !uploading.isEmpty) && online && expensive && !cellularAllowed && remaining > 0 }
    var remaining: Int { states.values.filter { $0 == .pending || $0 == .uploading }.count }
    var failures: Int { states.values.filter { if case .failed = $0 { return true } else { return false } }.count }
    var backedUp: Int { states.values.filter { $0 == .synced || $0 == .driveOnly }.count }

    func state(_ id: UUID) -> FrameSync? {
        if downloads[id] != nil { return .downloading }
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
            hasher.combine(frame.driveVersion); hasher.combine(frame.runID); hasher.combine(frame.turns)
        }
        return hasher.finalize()
    }

    // MARK: Account

    func restoreSignIn() async {
        #if DEBUG
        // Test launches use a library of their own and must not touch the real backups.
        if ProcessInfo.processInfo.environment["SILVERLINE_TEST_RUN"] != nil { return }
        #endif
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
        DriveTransfers.shared.reset()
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
        let backup = DriveFrameBackup(store: GoogleDriveAPI(
            account: account, transfers: .shared, cellular: { [weak self] in await self?.cellularAllowed ?? false },
            token: { try await DriveSignIn.token(account: account) }), device: device)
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
        applyCellular()
        refresh = true
        debounce?.cancel()
        if running { again = true } else { Task { await run() } }
    }

    /// Uploads in progress continue under the new setting, waiting for Wi-Fi if they must.
    private func applyCellular() {
        guard !uploading.isEmpty else { return }
        DriveTransfers.shared.applyCellular(cellularAllowed)
    }

    func run() async {
        if running { again = true; return }
        running = true
        defer { running = false; uploading = []; manualCellular = nil; endBackgroundTime() }
        // A frame has at most a few large files.
        await DriveTransfers.shared.restart(above: Self.parallelFrames * 5 / 2)
        repeat {
            again = false
            await pass()
        } while again && account != nil
    }

    /// Returning to the app rereads Drive at most this often, to pick up other devices.
    static let refreshInterval: TimeInterval = 300

    /// A Mac window can stay open for days without becoming active again, so look for
    /// changes from other devices regularly.
    func followDrive() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(Self.refreshInterval))
            if signedIn, online, !running { kick(after: .zero, refresh: true) }
        }
    }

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
            if refreshed { removeDeletedElsewhere(snapshot) }
            await takeNewer(snapshot, backup: backup)
            let present = Set(snapshot.versions.lazy.filter(\.complete).map(\.id))
            let directory = library.directory
            var work: [(Frame, String)] = []
            for frame in library.frames {
                // The download settles its frame and starts another pass.
                if downloads[frame.id] != nil { continue }
                if frame.driveOnly { states[frame.id] = .driveOnly; continue }
                if deleted.contains(frame.id) || missing[frame.id] != nil { states[frame.id] = nil; continue }
                if frame.state == .developing || frame.state == .queued || library.active == frame.id {
                    states[frame.id] = .pending
                    continue
                }
                let record = Self.record(frame)
                // An unchanged frame that another device has since changed is behind Drive, not ahead.
                if let known = confirmed[frame.id.uuidString], known.record == record,
                   present.contains(known.version) || snapshot.newer(frame, than: known.version, device: device) != nil {
                    states[frame.id] = .synced
                    continue
                }
                work.append((frame, record))
                if states[frame.id] != .uploading { states[frame.id] = .pending }
            }
            // Settle frames that match their Drive version without reading photos, such as
            // the whole library after a reinstall. Only the rest need hashing.
            let latest = snapshot.latest
            let candidates = work.compactMap { frame, _ in latest[frame.id].map { _ in (frame, snapshot.headers(frame.id)) } }
            if !candidates.isEmpty {
                let matched = await Task.detached(priority: .utility) {
                    Set(candidates.filter { FrameBackup.matches($0.0, library: directory, versions: $0.1) }.map(\.0.id))
                }.value
                for (frame, record) in work where matched.contains(frame.id) {
                    guard let version = latest[frame.id] else { continue }
                    states[frame.id] = .synced
                    confirm(frame.id, record: record, version: version.id)
                }
                work.removeAll { matched.contains($0.0.id) }
                saveConfirmed()
                Self.log.notice("Matched \(matched.count, privacy: .public) frames to Drive without reading them; \(work.count, privacy: .public) left to check")
            }
            // Hashing the next frames overlaps the uploads, so the connection stays busy.
            errors = []
            // What this pass has tried, so a failed frame waits for the next one.
            var tried: [UUID: String] = [:]
            await withTaskGroup(of: Void.self) { group in
                var round = work
                while true {
                    for (index, (frame, record)) in round.enumerated() {
                        while uploading.count >= Self.parallelFrames { checking = nil; await group.next() }
                        guard account != nil, !uploadsFailing else { break }
                        // Keep progress if iOS closes the app before the pass ends.
                        if index > 0, index.isMultiple(of: 10) { saveConfirmed(); FrameBackup.digests.save() }
                        tried[frame.id] = record
                        checking = (index, round.count)
                        let prepared: FrameBackup.Prepared
                        let previous = cloud?.headers(frame.id) ?? []
                        do {
                            prepared = try await Task.detached(priority: .utility) { try FrameBackup.prepare(frame: frame, library: directory, previous: previous) }.value
                        } catch {
                            states[frame.id] = .failed(error.localizedDescription)
                            continue
                        }
                        if let version = cloud?.current(prepared.header) {
                            states[frame.id] = .synced
                            confirm(frame.id, record: record, version: version.id)
                            continue
                        }
                        states[frame.id] = .pending
                        // The frame may have been removed, offloaded or changed while files were hashed.
                        guard uploadsAllowed, unchanged(frame.id, record: record) else { continue }
                        uploading.insert(frame.id)
                        states[frame.id] = .uploading
                        group.addTask { await self.upload(prepared, record: record, backup: backup) }
                    }
                    checking = nil
                    // Frames added or changed meanwhile join the queue instead of waiting for all of it.
                    // Checked every second, because one large film can take an hour to finish.
                    while !uploading.isEmpty, !again {
                        if Task.isCancelled { await group.next() } else { try? await Task.sleep(for: .seconds(1)) }
                    }
                    // A reread of Drive waits for the next pass. Returning to the app asks for
                    // one every few minutes, so it must not hold up new frames.
                    guard again, account != nil, !uploadsFailing else { break }
                    again = false
                    round = library.frames.compactMap { frame in
                        guard !frame.driveOnly, downloads[frame.id] == nil, !deleted.contains(frame.id), !uploading.contains(frame.id),
                              frame.state != .developing, frame.state != .queued, library.active != frame.id else { return nil }
                        let record = Self.record(frame)
                        guard tried[frame.id] != record, confirmed[frame.id.uuidString]?.record != record else { return nil }
                        states[frame.id] = .pending
                        return (frame, record)
                    }
                }
                await group.waitForAll()
            }
            guard account != nil, let merged = cloud else { return }
            snapshot = merged
            if !work.isEmpty { changedDrive = true }
            let ids = Set(library.frames.map(\.id))
            for id in states.keys where !ids.contains(id) { states[id] = nil }
            for key in confirmed.keys where UUID(uuidString: key).map({ !ids.contains($0) }) ?? true { confirmed[key] = nil }
            saveConfirmed()
            FrameBackup.digests.save()
            let backups = snapshot.latest.values.map(\.header)
            let scanless = Set(backups.filter { !$0.scanIncluded }.map(\.frameID))
            let lostScans = library.frames.filter { $0.scanArchived && scanless.contains($0.id) }.count
            let lostOriginals = backups.filter { !$0.originalIncluded }.count
            Self.log.notice("Drive holds \(backups.count, privacy: .public) frames; \(lostScans, privacy: .public) freed scans and \(lostOriginals, privacy: .public) originals are not in it")
            await optimizeStorage(snapshot)
            // Replaced versions and their files only appear after uploads or a fresh listing.
            if changedDrive && online {
                if let (kept, _) = try? await backup.prune(snapshot) { snapshot = kept }
                // A recent file no version uses may belong to a frame this or another device is
                // still uploading, which can take days.
                snapshot = await cleanUp(snapshot, backup: backup, before: Date().addingTimeInterval(-7 * 86_400))
            }
            cloud = snapshot
            lastSynced = Date()
            if refresh { again = true }
            message = errors.last.map { "\(failures) frames could not be backed up and will retry. \($0)" }
        } catch {
            reading = nil
            checking = nil
            cleaning = nil
            refresh = true
            message = error.localizedDescription
        }
    }

    /// An expired sign-in or full Drive fails every frame the same way.
    private var uploadsFailing: Bool { errors.count >= 3 && Set(errors.suffix(3)).count == 1 }

    private func unchanged(_ id: UUID, record: String) -> Bool {
        guard let latest = library.frames.first(where: { $0.id == id }) else { return false }
        return !latest.driveOnly && Self.record(latest) == record
    }

    /// Uploads one prepared frame and merges it into the listing, which other frames
    /// uploading at the same time also change.
    private func upload(_ prepared: FrameBackup.Prepared, record: String, backup: DriveFrameBackup) async {
        let id = prepared.header.frameID
        defer { uploading.remove(id) }
        guard let listing = cloud else { return }
        let stored = Dictionary((listing.latest[id]?.header.entries ?? []).map { ($0.path, $0.sha256) }, uniquingKeysWith: { first, _ in first })
        let changed = prepared.header.entries.filter { stored[$0.path] != $0.sha256 }.map(\.path)
        Self.log.notice("Backing up \(id.uuidString, privacy: .public): \(stored.isEmpty ? "no version in Drive" : "changed " + changed.joined(separator: ", "), privacy: .public)")
        do {
            let result = try await backup.backup(prepared, in: listing)
            guard account != nil else { return }
            errors = []
            guard cloud?.add(result) == true else {
                // A file it shares was deleted from Drive meanwhile; upload it again.
                states[id] = .pending
                refresh = true
                again = true
                return
            }
            if let version = cloud?.current(prepared.header) { confirm(id, record: record, version: version.id); saveConfirmed() }
            // A frame changed during its upload is backed up again by the next pass.
            if unchanged(id, record: record) { states[id] = .synced } else { states[id] = .pending; again = true }
        } catch {
            guard account != nil else { return }
            if !(error is CancellationError), unchanged(id, record: record) {
                states[id] = .failed(error.localizedDescription)
                errors.append(error.localizedDescription)
            } else {
                states[id] = .pending
            }
        }
    }

    /// Frames in Drive that are not on the iPhone appear in the Light Table as Drive-only frames.
    /// One that already does takes the record of a newer version made elsewhere.
    private func addPlaceholders(_ snapshot: DriveLibrary, backup: DriveFrameBackup) async {
        let local = Dictionary(library.frames.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var wanted = snapshot.latest.values.filter { version in
            guard !deleted.contains(version.header.frameID) else { return false }
            guard let frame = local[version.header.frameID] else { return true }
            return frame.driveOnly && frame.driveVersion != version.id
        }.sorted { $0.header.date > $1.header.date }[...]
        guard !wanted.isEmpty else { return }
        let total = wanted.count
        var done = 0
        reading = (0, total)
        defer { reading = nil }
        await withTaskGroup(of: (DriveFrameVersion, Frame?).self) { group in
            func launch() {
                guard let version = wanted.popFirst() else { return }
                group.addTask { (version, try? await backup.record(version, in: snapshot)) }
            }
            // A new device reads a record for every frame, so ask for several at once.
            for _ in 0..<8 { launch() }
            while let (version, record) = await group.next() {
                launch()
                done += 1
                reading = (done, total)
                guard let record, !deleted.contains(record.id) else { continue }
                if library.frames.contains(where: { $0.id == record.id }) {
                    try? library.updatePlaceholder(record, version: version.id, thumbnail: version.header.thumbnail)
                } else {
                    try? library.addDrivePlaceholder(record, version: version.id, thumbnail: version.header.thumbnail)
                }
            }
        }
    }

    /// Brings frames up to date that another device changed since they were last synced here.
    /// A frame also changed here is left alone, and its next backup becomes the current version.
    private func takeNewer(_ snapshot: DriveLibrary, backup: DriveFrameBackup) async {
        guard uploadsAllowed else { return }
        let directory = library.directory
        for frame in library.frames where !frame.driveOnly && downloads[frame.id] == nil && !deleted.contains(frame.id) && !viewing.contains(frame.id) && library.canReplace(frame.id) {
            let id = frame.id, record = Self.record(frame)
            guard let known = confirmed[id.uuidString], known.record == record,
                  let version = snapshot.newer(frame, than: known.version, device: device) else { continue }
            let before = states[id]
            states[id] = .downloading
            let stage = directory.appending(path: ".download-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: stage) }
            do {
                if frame.freed {
                    // Files were removed here to save space, so don't bring them all back.
                    let latest = try await backup.record(version, in: snapshot)
                    guard unchanged(id, record: record), !viewing.contains(id) else { states[id] = before; continue }
                    try library.offloadToDrive(frame: id, version: known.version)
                    try library.updatePlaceholder(latest, version: version.id, thumbnail: version.header.thumbnail)
                    states[id] = .driveOnly
                    continue
                }
                let previous = snapshot.headers(id)
                let entries = try await Task.detached(priority: .utility) {
                    try FrameBackup.prepare(frame: frame, library: directory, previous: previous).header.entries
                }.value
                let folder = frame.folder(in: directory)
                let local = Dictionary(entries.filter { $0.path != "frame.json" }.map { ($0.sha256, folder.appending(path: $0.path)) },
                                       uniquingKeysWith: { first, _ in first })
                let latest = try await backup.restore(version, in: snapshot, to: stage, local: local)
                guard unchanged(id, record: record), !viewing.contains(id) else { states[id] = before; continue }
                try library.adoptNewer(latest, staged: stage)
                if let adopted = library.frames.first(where: { $0.id == id }) {
                    confirm(id, record: Self.record(adopted), version: version.id)
                    saveConfirmed()
                }
                states[id] = .synced
                Self.log.notice("Took a newer version of \(id.uuidString, privacy: .public) made on another device")
            } catch {
                states[id] = before
                Self.log.error("Could not take a newer version of \(id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Frames deleted everywhere on another device. One kept only in Drive has nothing left
    /// behind it. On the Mac, an unchanged download goes to the Trash; the iPhone keeps its
    /// copy, which may be the only one, and backs it up again.
    private func removeDeletedElsewhere(_ snapshot: DriveLibrary) {
        // An empty or partly unreadable listing says nothing about any one frame.
        guard snapshot.unreadable == 0, !snapshot.versions.isEmpty else { missing = [:]; return }
        let stored = Set(snapshot.versions.map(\.header.frameID))
        let gone = library.frames.filter { frame in
            !stored.contains(frame.id) && (frame.driveOnly || Device.isMac && confirmed[frame.id.uuidString]?.record == Self.record(frame))
        }
        // Most of the library missing means another account or folder, not deletions.
        guard gone.count <= max(20, library.frames.count / 2) else { missing = [:]; return }
        let ids = Set(gone.map(\.id))
        missing = missing.filter { ids.contains($0.key) }
        for frame in gone {
            // Drive can take a few minutes to list a new file.
            let since = missing[frame.id] ?? Date()
            missing[frame.id] = since
            guard Date().timeIntervalSince(since) > 600, library.canReplace(frame.id) else { continue }
            if frame.driveOnly { try? library.delete(frame.id) } else { try? library.trash(frame.id) }
            if !library.frames.contains(where: { $0.id == frame.id }) { missing[frame.id] = nil; states[frame.id] = nil }
        }
    }

    /// Deletes stored files no backup version refers to any more.
    /// Runs after this pass's uploads have finished, so every file a backup is using is
    /// already recorded in a version and nothing in use can be collected.
    private func cleanUp(_ snapshot: DriveLibrary, backup: DriveFrameBackup, before cutoff: Date?) async -> DriveLibrary {
        defer { cleaning = nil }
        return (try? await backup.collectGarbage(in: snapshot, before: cutoff) { done, total in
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
            let previous = snapshot.headers(frame.id)
            guard let prepared = try? await Task.detached(priority: .utility, operation: { try FrameBackup.prepare(frame: frame, library: directory, previous: previous) }).value,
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
    /// Returns how many were freed.
    @discardableResult
    func removeDownloads(_ ids: [UUID]) async -> Int {
        guard let backup = backup() else { library.notice = "Sign in to Google Drive first."; return 0 }
        var removed = 0
        do {
            guard let snapshot = try await currentLibrary(backup) else { throw FilmError.message("Nothing is backed up to Google Drive yet.") }
            var skipped = 0
            for id in ids {
                guard !uploading.contains(id), let frame = library.frames.first(where: { $0.id == id }), !frame.driveOnly else { continue }
                let directory = library.directory
                let previous = snapshot.headers(id)
                guard let prepared = try? await Task.detached(priority: .userInitiated, operation: { try FrameBackup.prepare(frame: frame, library: directory, previous: previous) }).value,
                      let version = snapshot.current(prepared.header) else { skipped += 1; continue }
                do {
                    try library.offloadToDrive(frame: id, version: version.id)
                    states[id] = .driveOnly
                    removed += 1
                } catch { library.notice = error.localizedDescription; skipped += 1 }
            }
            if skipped > 0 { library.notice = "\(skipped) frames kept their downloads because their latest changes are not in Google Drive yet." }
        } catch { library.notice = error.localizedDescription }
        return removed
    }

    enum Freeable: Sendable { case developments, originals }

    /// Removes developments or originals from the iPhone after confirming that Drive has
    /// exactly these files. The backup itself does not change.
    func free(_ kind: Freeable, frames ids: [UUID]) async {
        guard let backup = backup() else { library.notice = "Sign in to Google Drive first."; return }
        do {
            guard let snapshot = try await currentLibrary(backup) else { throw FilmError.message("Nothing is backed up to Google Drive yet.") }
            let directory = library.directory
            var removed = 0, freed: Int64 = 0, kept = 0
            for id in ids {
                guard !uploading.contains(id), let frame = library.frames.first(where: { $0.id == id }), !frame.driveOnly else { continue }
                let previous = snapshot.headers(id)
                guard let prepared = try? await Task.detached(priority: .userInitiated, operation: { try FrameBackup.prepare(frame: frame, library: directory, previous: previous) }).value,
                      let version = snapshot.current(prepared.header),
                      kind == .developments ? version.header.scanIncluded : version.header.originalIncluded,
                      let latest = library.frames.first(where: { $0.id == id }), Self.record(latest) == Self.record(frame) else { kept += 1; continue }
                let bytes = kind == .developments ? library.developmentBytes(frame) : library.originalBytes(frame)
                do {
                    if kind == .developments { try library.archiveDevelopment(frame: id) } else { try library.archiveOriginal(frame: id) }
                    removed += 1
                    freed += bytes
                } catch { kept += 1 }
            }
            library.notice = "Removed \(removed) \(kind == .developments ? "developments" : "originals") from this \(Device.name), freeing \(PhotosArchive.format(freed)). They stay in Google Drive."
                + (kept > 0 ? " \(kept) aren't fully backed up yet and were kept." : "")
        } catch { library.notice = error.localizedDescription }
        kick()
    }

    /// Drive can bring back everything Free up space removed from this frame.
    func canDownloadFreed(_ frame: Frame) -> Bool {
        guard signedIn, frame.freed, let header = cloud?.latest[frame.id]?.header else { return false }
        return (!frame.scanArchived || header.scanIncluded) && (frame.originalArchived != true || header.originalIncluded)
    }

    /// Develops frames, downloading the originals that are only in Drive first. Each one
    /// joins the queue as it arrives, so developing overlaps the next download.
    func develop(_ ids: [UUID], stock: Stock?) async {
        let here = ids.filter { id in library.frames.first { $0.id == id }?.originalAvailable == true }
        library.enqueue(here, stock: stock)
        for id in ids where !here.contains(id) {
            if let frame = library.frames.first(where: { $0.id == id }), signedIn, frame.driveOnly || canDownloadFreed(frame) { await download(id) }
            guard let frame = library.frames.first(where: { $0.id == id }) else { continue }
            // The download reports its own failure.
            if frame.driveOnly && signedIn { continue }
            library.enqueue([id], stock: stock)
        }
    }

    /// Restores the files of a Drive-only or freed frame to this device. A frame downloads
    /// once at a time, and continues when its screen closes.
    func download(_ id: UUID) async {
        if let current = downloading[id] { return await current.value }
        guard let backup = backup() else { library.notice = "Sign in to Google Drive first."; return }
        guard let frame = library.frames.first(where: { $0.id == id }), frame.driveOnly || frame.freed, states[id] != .downloading else { return }
        downloads[id] = Download()
        let task = Task {
            await fetch(frame, backup: backup)
            downloads[id] = nil
            downloading[id] = nil
            kick()
        }
        downloading[id] = task
        await task.value
    }

    private func fetch(_ frame: Frame, backup: DriveFrameBackup) async {
        let id = frame.id, before = states[id]
        let directory = library.directory
        let stage = directory.appending(path: ".download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: stage) }
        do {
            var snapshot = cloud
            if frame.driveOnly ? snapshot?.versions.contains(where: { $0.id == frame.driveVersion && $0.complete }) != true : snapshot == nil {
                snapshot = try await backup.library(create: false)
                cloud = snapshot
            }
            let version: DriveFrameVersion?
            if frame.driveOnly {
                version = snapshot?.versions.first { $0.id == frame.driveVersion && $0.complete } ?? snapshot?.latest[id]
            } else {
                // The download replaces the local record, so Drive must have its latest changes.
                let previous = snapshot?.headers(id) ?? []
                let prepared = try await Task.detached(priority: .userInitiated) { try FrameBackup.prepare(frame: frame, library: directory, previous: previous) }.value
                version = snapshot?.current(prepared.header)
                guard version != nil else { throw FilmError.message("Wait for this frame to finish backing up, then download it.") }
            }
            guard let snapshot, let version else { throw FilmError.message("This frame's backup is incomplete in Google Drive.") }
            downloads[id]?.total = version.header.payloadBytes
            let record = try await backup.restore(version, in: snapshot, to: stage) { bytes in
                await MainActor.run { self.downloads[id]?.received += bytes }
            }
            if frame.driveOnly {
                // Another device's newer version may have arrived meanwhile.
                guard library.frames.first(where: { $0.id == id })?.driveVersion == frame.driveVersion else {
                    throw FilmError.message("This frame changed while it was downloading. Try again.")
                }
            } else {
                guard let latest = library.frames.first(where: { $0.id == id }), Self.record(latest) == Self.record(frame) else {
                    throw FilmError.message("This frame changed while it was downloading. Try again.")
                }
            }
            try library.adoptDownload(record, staged: stage)
            states[id] = .synced
        } catch {
            states[id] = frame.driveOnly ? .driveOnly : before
            library.notice = error.localizedDescription
        }
    }

    /// Turns frames clockwise in 90° steps. Files that are only in Drive are downloaded first,
    /// so the real scan or film is turned and then backed up again.
    func rotate(_ ids: [UUID], by turns: Int) async {
        for id in ids {
            guard let frame = library.frames.first(where: { $0.id == id }), library.canRotate(frame) else { continue }
            var partial = false
            if frame.driveOnly || frame.freed {
                guard signedIn else { library.notice = "Sign in to Google Drive to rotate frames whose files are stored there."; return }
                // A scan that was removed without a backup exists only as its thumbnail.
                partial = !frame.driveOnly && frame.originalArchived != true && cloud?.latest[id].map { !$0.header.scanIncluded } ?? false
                if !partial {
                    await download(id)
                    guard let latest = library.frames.first(where: { $0.id == id }), !latest.driveOnly, !latest.freed else { continue }
                }
            }
            await library.rotate(id, by: turns, partial: partial)
        }
    }

    /// Deletes frames from the iPhone and every backed-up version from Drive.
    func deleteEverywhere(_ ids: [UUID]) async {
        guard let backup = backup() else { library.notice = "Sign in to Google Drive first."; return }
        for id in ids {
            guard !uploading.contains(id) else { library.notice = "Wait for this frame to finish uploading, then delete it."; continue }
            remember(deleted: id)
            do {
                if let snapshot = try await currentLibrary(backup) {
                    let left = try await backup.deleteFrame(id, in: snapshot)
                    // Other frames may have finished uploading during the deletion.
                    cloud?.versions.removeAll { $0.header.frameID == id }
                    for sha in snapshot.blobs.keys where left.blobs[sha] == nil { cloud?.blobs[sha] = nil }
                    if !uploading.isEmpty { refresh = true; again = true }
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

    /// Large files already queued continue in iOS after the app leaves the screen. This adds
    /// a short time to queue more, and asks for longer later (on Wi-Fi and power).
    func enteredBackground() {
        if running { DriveTransfers.shared.note("Left the screen with \(remaining) frames to back up\(checking == nil ? "" : ", still queueing")") }
        if running, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Google Drive backup") { [weak self] in
                Task { @MainActor in self?.endBackgroundTime() }
            }
        }
        requestBackgroundTime()
    }

    private func requestBackgroundTime() {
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

    /// Backs up until nothing is left to do or the time iOS allows runs out. Uploads
    /// already handed to iOS continue either way.
    private func work(until deadline: Date) async {
        await restoreSignIn()
        guard account != nil else { return }
        if !running { Task { await run() } }
        repeat {
            try? await Task.sleep(for: .milliseconds(250))
        } while running && Date() < deadline && !Task.isCancelled
    }

    /// iOS finished the queued uploads and woke the app. Records those frames and queues more.
    func uploadsFinished() async {
        DriveTransfers.shared.note("Woken by iOS")
        await work(until: Date().addingTimeInterval(25))
        DriveTransfers.shared.note("Wake over: \(remaining) frames to back up, \(uploading.count) queued")
        // This may be a fresh launch, which has not asked for overnight time yet.
        requestBackgroundTime()
    }

    nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            nonisolated(unsafe) let task = task
            let work = Task { @MainActor in
                guard let sync = DriveSync.shared else { task.setTaskCompleted(success: false); return }
                DriveTransfers.shared.note("Overnight time started")
                await sync.work(until: .distantFuture)
                DriveTransfers.shared.note("Overnight time over: \(sync.remaining) frames to back up")
                // More time later for whatever this run could not finish.
                if sync.running { sync.requestBackgroundTime() }
                task.setTaskCompleted(success: !sync.running && sync.message == nil)
            }
            task.expirationHandler = { work.cancel() }
        }
    }
}
