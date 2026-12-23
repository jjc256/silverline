import SwiftUI
import UIKit
@preconcurrency import GoogleSignIn

@MainActor private enum DriveSignIn {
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

struct GoogleDriveView: View {
    let library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var account: String?
    @State private var accountName: String?
    @State private var connecting = false
    @State private var cloud: DriveLibrary?
    @State private var reading: (done: Int, total: Int)?
    @State private var selected: Set<String> = []
    @State private var localSelection: Set<UUID> = []
    @State private var chooseLocal = false
    @State private var previousVersions = false
    @State private var showingFiles = false
    @State private var operation: String?
    @State private var progress: (done: Int, total: Int)?
    @State private var uploadedBytes: Int64 = 0
    @State private var status: String?
    @State private var stop = false

    private var busy: Bool { operation != nil }
    private var localFrames: [Frame] { chooseLocal ? library.frames.filter { localSelection.contains($0.id) } : library.frames }
    private var versions: [DriveFrameVersion] {
        let sorted = (cloud?.versions ?? []).sorted { $0.header.date == $1.header.date ? $0.manifest.backedUpAt > $1.manifest.backedUpAt : $0.header.date > $1.header.date }
        if previousVersions { return sorted }
        var seen = Set<UUID>()
        return sorted.filter { seen.insert($0.header.frameID).inserted }
    }
    private var backedUpFrames: Int { Set((cloud?.versions ?? []).filter(\.complete).map { $0.header.frameID }).count }

    var body: some View {
        NavigationStack {
            List {
                accountSection
                Section("Back up") {
                    Picker("Frames", selection: $chooseLocal) {
                        Text("All \(library.frames.count) frames").tag(false)
                        Text("Choose frames").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .disabled(busy)
                    if chooseLocal {
                        NavigationLink {
                            framePicker
                        } label: {
                            LabeledContent("Frames to back up", value: "\(localSelection.count) selected")
                        }.disabled(busy)
                    }
                    Button(chooseLocal ? "Back up \(localFrames.count) frames" : "Back up all frames", systemImage: "arrow.up.to.line") { backUp() }
                        .disabled(account == nil || busy || localFrames.isEmpty)
                    Text("Only new or changed files upload. A frame counts as backed up only after Drive confirms every file's checksum.")
                        .font(.caption).foregroundStyle(.secondary)
                    let missing = localFrames.filter { !$0.originalAvailable }.count
                    if missing > 0 { Text("\(missing) frames have their original in Photos. Their scans and records are still backed up.").font(.caption).foregroundStyle(.secondary) }
                }
                Section("Restore") {
                    NavigationLink {
                        backupBrowser
                    } label: {
                        LabeledContent("Browse backups") {
                            if let reading { Text(reading.total == 0 ? "Reading…" : "Reading \(reading.done) of \(reading.total)…") }
                            else if cloud != nil { Text("\(versions.count)") }
                        }
                    }.disabled(account == nil)
                }
                Section {
                    Button("Portable backups via Files", systemImage: "folder") { showingFiles = true }.disabled(busy)
                    Text("Restores .slframe backups made with earlier versions of Silverline.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .safeAreaInset(edge: .bottom) { activityPanel }
            .navigationTitle("Google Drive backup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(busy) } }
            .interactiveDismissDisabled(busy)
            .task { await restoreSignIn() }
            .sheet(isPresented: $showingFiles) { DriveBackupView(library: library) }
        }
    }

    @ViewBuilder private var accountSection: some View {
        Section("Google account") {
            if let accountName {
                HStack {
                    Label(accountName, systemImage: "person.crop.circle")
                    Spacer()
                    Button("Sign out") {
                        GIDSignIn.sharedInstance.signOut()
                        account = nil; self.accountName = nil; cloud = nil; selected = []
                        status = "Signed out. Backups remain in Google Drive."
                    }
                    .buttonStyle(.borderless)
                    .disabled(busy)
                }
                if let reading {
                    ProgressView(value: Double(reading.done), total: Double(max(1, reading.total))) {
                        Text(readingText(reading)).font(.caption)
                    }
                } else if cloud != nil {
                    LabeledContent("Backed up", value: "\(backedUpFrames) of \(library.frames.count) frames")
                    if let date = cloud?.versions.filter(\.complete).map({ $0.manifest.backedUpAt }).max() {
                        LabeledContent("Latest backup", value: date.formatted(date: .abbreviated, time: .shortened))
                    }
                }
            } else if connecting {
                HStack { ProgressView(); Text("Connecting to Google…").foregroundStyle(.secondary) }
            } else {
                Button("Sign in with Google", systemImage: "person.crop.circle.badge.plus") { signIn() }
                    .disabled(busy)
                Text("Silverline can only see files it creates in your Drive.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Pinned above the bottom edge so progress is visible from anywhere in the list.
    @ViewBuilder private var activityPanel: some View {
        if operation != nil || status != nil {
            VStack(alignment: .leading, spacing: 8) {
                if let operation {
                    HStack {
                        Text(operation).font(.subheadline.weight(.semibold))
                        Spacer()
                        Button(stop ? "Stopping…" : "Stop") { stop = true }
                            .buttonStyle(.bordered).controlSize(.small).disabled(stop)
                    }
                    if let progress {
                        ProgressView(value: Double(progress.done), total: Double(max(1, progress.total)))
                        Text("\(progress.done) of \(progress.total) frames · \(ByteCountFormatter.string(fromByteCount: uploadedBytes, countStyle: .file)) uploaded")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        ProgressView().frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if let status {
                    HStack(alignment: .top) {
                        ScrollView { Text(status).font(.subheadline).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                            .frame(maxHeight: 120)
                            .fixedSize(horizontal: false, vertical: true)
                        Button { self.status = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain).accessibilityLabel("Dismiss")
                    }
                }
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal)
            .padding(.bottom, 4)
        }
    }

    private var framePicker: some View {
        List {
            Section {
                HStack {
                    Button("Select all") { localSelection = Set(library.frames.map(\.id)) }
                    Spacer()
                    Button("Clear") { localSelection.removeAll() }
                }.buttonStyle(.borderless)
            }
            ForEach(library.frames) { frame in
                Button {
                    if !localSelection.insert(frame.id).inserted { localSelection.remove(frame.id) }
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(frame.date.formatted(date: .abbreviated, time: .shortened))
                            Text(frame.displayedStock.name).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: localSelection.contains(frame.id) ? "checkmark.circle.fill" : "circle")
                    }.foregroundStyle(.primary)
                }
            }
        }
        .navigationTitle("\(localSelection.count) selected")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var backupBrowser: some View {
        List {
            Section {
                Toggle("Show older versions", isOn: $previousVersions)
                    .onChange(of: previousVersions) { _, _ in selected.formIntersection(Set(versions.map(\.id))) }
                Button("Refresh", systemImage: "arrow.clockwise") { refresh() }.disabled(busy || reading != nil)
            }
            if let reading {
                Section { ProgressView(value: Double(reading.done), total: Double(max(1, reading.total))) { Text(readingText(reading)) } }
            } else if versions.isEmpty {
                Text("No backups found.").foregroundStyle(.secondary)
            }
            ForEach(versions) { version in
                Button {
                    if !selected.insert(version.id).inserted { selected.remove(version.id) }
                } label: {
                    HStack(spacing: 10) {
                        if let data = version.header.thumbnail, let preview = UIImage(data: data) {
                            Image(uiImage: preview).resizable().scaledToFill().frame(width: 58, height: 58).clipped().cornerRadius(5)
                        } else { Image(systemName: "film").frame(width: 58, height: 58) }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(version.header.stock)
                            Text(version.header.date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                            Text(version.header.originalIncluded ? "Original included" : "Scan / metadata only").font(.caption2)
                            if previousVersions { Text("Backup \(version.manifest.backedUpAt.formatted(date: .abbreviated, time: .shortened))").font(.caption2) }
                            if !version.complete { Text("Missing backup files").font(.caption2).foregroundStyle(.orange) }
                            if library.frames.contains(where: { $0.id == version.header.frameID }) { Text("Already on iPhone · restores a copy").font(.caption2) }
                        }.foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: selected.contains(version.id) ? "checkmark.circle.fill" : "circle")
                    }
                }.disabled(busy || !version.complete)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                activityPanel
                if !selected.isEmpty && !busy {
                    Button { restoreSelected() } label: {
                        Label("Restore \(selected.count) selected", systemImage: "arrow.down.to.line").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding()
                }
            }
        }
        .navigationTitle("Backups")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func readingText(_ reading: (done: Int, total: Int)) -> String {
        reading.total == 0 ? "Reading backups…" : "Reading backups \(reading.done) of \(reading.total)"
    }

    private func service(_ account: String) -> DriveFrameBackup {
        DriveFrameBackup(store: GoogleDriveAPI(token: { try await DriveSignIn.token(account: account) }))
    }

    private func didSignIn(_ user: GIDGoogleUser) {
        guard user.grantedScopes?.contains(DriveSignIn.scope) == true, let id = user.userID else {
            status = "Sign in again to grant private file access for Silverline."
            return
        }
        account = id
        accountName = user.profile?.email ?? "Signed in to Google"
    }

    /// Reads the backup list in the background; backing up does not wait for it.
    private func loadBackups(_ account: String) async {
        reading = (0, 0)
        defer { reading = nil }
        do {
            let loaded = try await service(account).library(create: false) { done, total in
                await MainActor.run { reading = (done, total) }
            }
            if operation == nil || cloud == nil { cloud = loaded }
            selected.formIntersection(Set(versions.filter(\.complete).map(\.id)))
        } catch { status = error.localizedDescription }
    }

    private func restoreSignIn() async {
        guard account == nil else { return }
        connecting = true
        do {
            if let user = try await DriveSignIn.restore() { didSignIn(user) }
        } catch { status = error.localizedDescription }
        connecting = false
        if let account { await loadBackups(account) }
    }

    private func signIn() {
        connecting = true
        Task {
            do { didSignIn(try await DriveSignIn.signIn()) } catch { status = error.localizedDescription }
            connecting = false
            if let account { await loadBackups(account) }
        }
    }

    private func refresh() {
        guard let account, reading == nil else { return }
        Task { await loadBackups(account) }
    }

    private func start(_ text: String) -> Bool {
        do { try library.beginBackupOperation() } catch { status = error.localizedDescription; return false }
        UIApplication.shared.isIdleTimerDisabled = true
        stop = false; status = nil; operation = text; progress = nil; uploadedBytes = 0
        return true
    }

    private func end() {
        operation = nil
        progress = nil
        library.endBackupOperation()
        UIApplication.shared.isIdleTimerDisabled = library.active != nil
    }

    private func backUp() {
        guard let account, start("Connecting to Google Drive…") else { return }
        let frames = localFrames, directory = library.directory, service = service(account)
        Task {
            defer { end() }
            var committed = 0, unchanged = 0, filesUploaded = 0, bytes: Int64 = 0
            var failures: [String] = [], messages: [String] = []
            do {
                guard var snapshot = try await service.library(create: true) else { throw FilmError.message("Could not create Silverline's backup folder.") }
                cloud = snapshot
                operation = "Backing up"
                progress = (0, frames.count)
                for (index, frame) in frames.enumerated() {
                    if stop { break }
                    do {
                        let prepared = try await Task.detached(priority: .userInitiated) { try FrameBackup.prepare(frame: frame, library: directory) }.value
                        let result = try await service.backup(prepared, in: snapshot)
                        snapshot = result.library
                        cloud = snapshot
                        if result.skipped { unchanged += 1 } else { committed += 1 }
                        filesUploaded += result.filesUploaded; bytes += result.bytesUploaded
                        uploadedBytes = bytes
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Skip this frame and keep going; files it already uploaded are reused on retry.
                        failures.append("\(frame.date.formatted(date: .abbreviated, time: .shortened)): \(error.localizedDescription)")
                        messages.append(error.localizedDescription)
                        // An expired sign-in fails every later frame the same way.
                        if messages.count >= 3, Set(messages.suffix(3)).count == 1 {
                            failures.append("Stopped after repeated identical errors.")
                            break
                        }
                    }
                    progress = (index + 1, frames.count)
                }
                let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                var summary = "\(committed) new versions, \(unchanged) unchanged. \(filesUploaded) files uploaded (\(size))."
                if failures.isEmpty { summary += stop ? " Stopped." : " Verified on Google Drive." }
                else { summary += "\(stop ? " Stopped." : "") \(failures.count) failed. Back up again to retry them:\n" + failures.joined(separator: "\n") }
                status = summary
            } catch { status = "\(committed) versions committed. \(error.localizedDescription)" }
        }
    }

    private func restoreSelected() {
        guard let account, let cloud, start("Restoring") else { return }
        let chosen = cloud.versions.filter { selected.contains($0.id) && $0.complete }
        let directory = library.directory, service = service(account)
        progress = (0, chosen.count)
        Task {
            defer { end() }
            var restored = 0, errors: [String] = []
            for (index, version) in chosen.enumerated() {
                if stop { break }
                let stage = directory.appending(path: ".drive-restore-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: stage) }
                do {
                    let frame = try await service.restore(version, in: cloud, to: stage)
                    _ = try library.adoptBackup(frame, staged: stage)
                    restored += 1
                } catch { errors.append(error.localizedDescription) }
                progress = (index + 1, chosen.count)
            }
            selected = []
            status = "Restored \(restored) frames.\(stop ? " Stopped." : "")"
            if let error = errors.first { status? += " \(errors.count) failed: \(error)" }
        }
    }
}
