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
    @State private var cloud: DriveLibrary?
    @State private var selected: Set<String> = []
    @State private var localSelection: Set<UUID> = []
    @State private var chooseLocal = false
    @State private var previousVersions = false
    @State private var showingFiles = false
    @State private var operation: String?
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

    var body: some View {
        NavigationStack {
            List {
                Section("Google account") {
                    if let accountName {
                        Label(accountName, systemImage: "person.crop.circle")
                        Button("Sign out") {
                            GIDSignIn.sharedInstance.signOut()
                            account = nil; self.accountName = nil; cloud = nil; selected = []
                            status = "Signed out. Backups remain in Google Drive."
                        }.disabled(busy)
                    } else {
                        Button("Sign in with Google", systemImage: "person.crop.circle.badge.plus") { signIn() }
                            .disabled(busy)
                        Text("Silverline requests permission for files it creates in your Drive.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let cloud {
                        LabeledContent("Backed up", value: "\(Set(cloud.versions.filter(\.complete).map { $0.header.frameID }).count) frames")
                        if let date = cloud.versions.filter(\.complete).map({ $0.manifest.backedUpAt }).max() {
                            LabeledContent("Latest backup", value: date.formatted(date: .abbreviated, time: .shortened))
                                .font(.subheadline)
                        }
                    }
                }
                Section("Back up") {
                    Button {
                        chooseLocal.toggle(); localSelection.removeAll()
                    } label: {
                        LabeledContent(chooseLocal ? "Choose frames" : "All frames", value: "\(localFrames.count)")
                    }.disabled(busy)
                    if chooseLocal {
                        ForEach(library.frames) { frame in
                            Button {
                                if !localSelection.insert(frame.id).inserted { localSelection.remove(frame.id) }
                            } label: {
                                HStack {
                                    Text(frame.date.formatted(date: .abbreviated, time: .shortened))
                                    Spacer()
                                    Text(frame.displayedStock.name).font(.caption).foregroundStyle(.secondary)
                                    Image(systemName: localSelection.contains(frame.id) ? "checkmark.circle.fill" : "circle")
                                }
                            }.disabled(busy)
                        }
                    }
                    let missing = localFrames.filter { !$0.originalAvailable }.count
                    if missing > 0 { Text("\(missing) selected frames lack a local original. Their available scans and records are still backed up.").font(.caption).foregroundStyle(.secondary) }
                    if localFrames.contains(where: \.scanArchived) { Text("Scans archived in Photos include their local thumbnails.").font(.caption).foregroundStyle(.secondary) }
                    Button(chooseLocal ? "Back up selected frames" : "Back up all frames", systemImage: "arrow.up.to.line") { backUp() }
                        .disabled(account == nil || busy || localFrames.isEmpty)
                    Text("Only new or changed files are uploaded. Drive checksums confirm each upload before a new backup version is committed.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Restore") {
                    Button("Refresh backups", systemImage: "arrow.clockwise") { refresh() }.disabled(account == nil || busy)
                    if cloud != nil || account != nil {
                        Toggle("Show older versions", isOn: $previousVersions)
                            .disabled(busy)
                            .onChange(of: previousVersions) { _, _ in selected.formIntersection(Set(versions.map(\.id))) }
                        if versions.isEmpty { Text("No backups found.").foregroundStyle(.secondary) }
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
                        Button("Restore \(selected.count) selected", systemImage: "arrow.down.to.line") { restoreSelected() }
                            .disabled(selected.isEmpty || busy)
                    }
                }
                if let operation {
                    Section {
                        HStack { ProgressView(); Text(operation).font(.subheadline) }
                        Button("Stop after current frame") { stop = true }.disabled(stop)
                    }
                }
                if let status { Section { Text(status).font(.subheadline).textSelection(.enabled) } }
                Section {
                    Button("Portable backups via Files", systemImage: "folder") { showingFiles = true }.disabled(busy)
                    Text("Use this to restore .slframe backups made with earlier versions of Silverline.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Google Drive backup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(busy) } }
            .interactiveDismissDisabled(busy)
            .task { await restoreSignIn() }
            .sheet(isPresented: $showingFiles) { DriveBackupView(library: library) }
        }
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

    private func restoreSignIn() async {
        guard !busy, account == nil else { return }
        operation = "Connecting to Google Drive…"
        defer { operation = nil }
        do {
            if let user = try await DriveSignIn.restore() { didSignIn(user) }
            if let account { cloud = try await service(account).library(create: false) }
        } catch { status = error.localizedDescription }
    }

    private func signIn() {
        operation = "Signing in…"
        Task {
            defer { operation = nil }
            do {
                didSignIn(try await DriveSignIn.signIn())
                if let account { cloud = try await service(account).library(create: false) }
            } catch { status = error.localizedDescription }
        }
    }

    private func refresh() {
        guard let account, !busy else { return }
        operation = "Reading Google Drive backups…"
        stop = false
        Task {
            defer { operation = nil }
            do {
                cloud = try await service(account).library(create: false)
                selected.formIntersection(Set(versions.filter(\.complete).map(\.id)))
                status = cloud == nil ? "Back up your first frame to create the Silverline folder." : "Backups refreshed."
            } catch { status = error.localizedDescription }
        }
    }

    private func start(_ text: String) -> Bool {
        do { try library.beginBackupOperation() } catch { status = error.localizedDescription; return false }
        UIApplication.shared.isIdleTimerDisabled = true
        stop = false; status = nil; operation = text
        return true
    }

    private func end() {
        operation = nil
        library.endBackupOperation()
        UIApplication.shared.isIdleTimerDisabled = library.active != nil
    }

    private func backUp() {
        guard let account, start("Checking Google Drive…") else { return }
        let frames = localFrames, directory = library.directory, service = service(account)
        Task {
            defer { end() }
            var committed = 0, unchanged = 0, filesUploaded = 0, bytes: Int64 = 0
            var failures: [String] = [], messages: [String] = []
            do {
                guard var snapshot = try await service.library(create: true) else { throw FilmError.message("Could not create Silverline's backup folder.") }
                for (index, frame) in frames.enumerated() {
                    if stop { break }
                    operation = "Backing up frame \(index + 1) of \(frames.count)…"
                    do {
                        let prepared = try await Task.detached(priority: .userInitiated) { try FrameBackup.prepare(frame: frame, library: directory) }.value
                        let result = try await service.backup(prepared, in: snapshot)
                        snapshot = result.library
                        cloud = snapshot
                        if result.skipped { unchanged += 1 } else { committed += 1 }
                        filesUploaded += result.filesUploaded; bytes += result.bytesUploaded
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Skip this frame and keep going; files it already uploaded are reused on retry.
                        let name = frame.date.formatted(date: .abbreviated, time: .shortened)
                        failures.append("\(name): \(error.localizedDescription)")
                        messages.append(error.localizedDescription)
                        // An expired sign-in fails every later frame the same way.
                        if messages.count >= 3, Set(messages.suffix(3)).count == 1 {
                            failures.append("Stopped after repeated identical errors.")
                            break
                        }
                    }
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
        guard let account, let cloud, start("Preparing restore…") else { return }
        let chosen = cloud.versions.filter { selected.contains($0.id) && $0.complete }
        let directory = library.directory, service = service(account)
        Task {
            defer { end() }
            var restored = 0, errors: [String] = []
            for (index, version) in chosen.enumerated() {
                if stop { break }
                operation = "Restoring frame \(index + 1) of \(chosen.count)…"
                let stage = directory.appending(path: ".drive-restore-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: stage) }
                do {
                    let frame = try await service.restore(version, in: cloud, to: stage)
                    _ = try library.adoptBackup(frame, staged: stage)
                    restored += 1
                } catch { errors.append(error.localizedDescription) }
            }
            selected = []
            status = "Restored \(restored) frames.\(stop ? " Stopped." : "")"
            if let error = errors.first { status? += " \(errors.count) failed: \(error)" }
        }
    }
}
