import SwiftUI
import UIKit

/// Google Drive settings and status. Backup itself runs automatically through `DriveSync`.
struct GoogleDriveView: View {
    let library: Library
    @Environment(DriveSync.self) private var sync
    @Environment(\.dismiss) private var dismiss
    @State private var showingFiles = false
    @State private var confirmingCellular = false

    var body: some View {
        @Bindable var sync = sync
        NavigationStack {
            List {
                Section("Google account") {
                    if let name = sync.accountName {
                        HStack {
                            Label(name, systemImage: "person.crop.circle")
                            Spacer()
                            Button("Sign out") { sync.signOut() }.buttonStyle(.borderless)
                        }
                    } else if sync.connecting {
                        HStack { ProgressView(); Text("Connecting to Google…").foregroundStyle(.secondary) }
                    } else {
                        Button("Sign in with Google", systemImage: "person.crop.circle.badge.plus") { Task { await sync.signIn() } }
                        Text("Silverline can only see files it creates in your Drive.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if sync.signedIn {
                    Section {
                        DriveSyncSummary()
                        Toggle("Back up automatically", isOn: $sync.automatic)
                        Toggle("Use cellular data", isOn: $sync.useCellular)
                        Button("Back up now", systemImage: "icloud.and.arrow.up") {
                            if sync.expensive && !sync.useCellular { confirmingCellular = true } else { sync.backUpNow(cellular: false) }
                        }
                        .disabled(sync.current != nil || !sync.online)
                    } header: { Text("Backup") } footer: {
                        Text("With automatic backup on, new and changed frames upload on their own, while Silverline is open and overnight while charging on Wi-Fi. Each frame is recorded only after Drive confirms every file's checksum, and only its current version is kept. To free space, long-press a backed-up frame and choose Remove download: only its thumbnail and settings stay on the iPhone, and it downloads again when you open it.")
                    }
                    Section {
                        Toggle("Optimize iPhone Storage", isOn: $sync.optimize)
                        if let last = sync.lastOptimized {
                            Text("Removed \(last.count) downloads \(last.date.formatted(.relative(presentation: .named))) to free space.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text("When free space drops below \(sync.reserveText), Silverline removes downloads of the backed-up frames you have not opened for the longest, until there is room again. Nothing is deleted from Google Drive. Frames opened in the last \(DriveSync.recentDays) days and frames marked Keep on iPhone keep their downloads.")
                    }
                    Section("Restore") {
                        NavigationLink("Browse backups") { DriveBackupBrowser(library: library) }
                        NavigationLink("Recently deleted") { RecentlyDeletedView() }
                    }
                }
                Section {
                    Button("Portable backups via Files", systemImage: "folder") { showingFiles = true }
                } footer: { Text("Restores .slframe backups made with earlier versions of Silverline.") }
            }
            .navigationTitle("Google Drive")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $showingFiles) { DriveBackupView(library: library) }
            .confirmationDialog("Back up over cellular?", isPresented: $confirmingCellular, titleVisibility: .visible) {
                Button("Back up over cellular") { sync.backUpNow(cellular: true) }
            } message: {
                Text("Frames can be hundreds of megabytes. This applies to this backup only.")
            }
        }
    }
}

/// One-line sync status, shared by the Light Table and the Drive settings.
struct DriveSyncSummary: View {
    @Environment(DriveSync.self) private var sync

    var body: some View {
        HStack(spacing: 8) {
            if sync.running || sync.reading != nil { ProgressView().controlSize(.small) }
            else { Image(systemName: symbol).foregroundStyle(sync.failures > 0 ? .orange : .secondary) }
            Text(text).lineLimit(2)
        }
        .font(.subheadline)
    }

    private var symbol: String {
        if !sync.signedIn { return "icloud.slash" }
        if sync.failures > 0 { return "exclamationmark.icloud" }
        if sync.waitingForWiFi || !sync.automatic { return "pause.circle" }
        return sync.remaining == 0 ? "checkmark.icloud" : "icloud"
    }

    private var text: String {
        if !sync.signedIn { return sync.connecting ? "Connecting to Google Drive…" : "Not backed up · sign in to Google Drive" }
        if let reading = sync.reading { return reading.total == 0 ? "Checking Google Drive…" : "Checking Google Drive · \(reading.done) of \(reading.total)" }
        if !sync.online { return "Offline · \(sync.remaining) waiting to back up" }
        if sync.current != nil { return "Backing up · \(sync.remaining) left" }
        if sync.waitingForWiFi { return "Waiting for Wi-Fi · \(sync.remaining) to back up" }
        if !sync.automatic, sync.remaining > 0 { return "Automatic backup off · \(sync.remaining) not backed up" }
        if sync.failures > 0 { return sync.message ?? "\(sync.failures) frames could not be backed up" }
        if let cleaning = sync.cleaning { return "Removing old backup files · \(cleaning.done) of \(cleaning.total)" }
        if let checking = sync.checking { return "Checking \(checking.total) changed frames · \(checking.done) of \(checking.total)" }
        if sync.running { return "Checking frames…" }
        if sync.remaining > 0 { return "\(sync.remaining) waiting to back up" }
        return "All \(sync.backedUp) frames backed up to Google Drive"
    }
}

/// Every version in Drive, for restoring older developments as separate frames.
struct DriveBackupBrowser: View {
    let library: Library
    @Environment(DriveSync.self) private var sync
    @State private var selected: Set<String> = []
    @State private var restoring: (done: Int, total: Int)?
    @State private var status: String?

    private var versions: [DriveFrameVersion] {
        let sorted = (sync.cloud?.versions ?? []).sorted { $0.header.date == $1.header.date ? $0.manifest.backedUpAt > $1.manifest.backedUpAt : $0.header.date > $1.header.date }
        var seen = Set<UUID>()
        return sorted.filter { seen.insert($0.header.frameID).inserted }
    }

    var body: some View {
        List {
            Section {} footer: { Text("Google Drive keeps the current version of each frame. Restoring makes a separate copy in the Light Table. To bring back a frame whose download you removed, open it in the Light Table instead.") }
            if versions.isEmpty { Text(sync.reading != nil ? "Reading backups…" : "No backups found.").foregroundStyle(.secondary) }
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
                            Text("Backed up \(version.manifest.backedUpAt.formatted(date: .abbreviated, time: .shortened))").font(.caption2)
                            if !version.complete { Text("Missing backup files").font(.caption2).foregroundStyle(.orange) }
                        }.foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: selected.contains(version.id) ? "checkmark.circle.fill" : "circle")
                    }
                }.disabled(restoring != nil || !version.complete)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if let restoring {
                    ProgressView(value: Double(restoring.done), total: Double(max(1, restoring.total))) { Text("Restoring \(restoring.done) of \(restoring.total)") }
                } else if let status {
                    Text(status).font(.subheadline)
                } else if !selected.isEmpty {
                    Button { restore() } label: { Label("Restore \(selected.count) as copies", systemImage: "arrow.down.to.line").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding()
            .background(.bar)
            .opacity(restoring != nil || status != nil || !selected.isEmpty ? 1 : 0)
        }
        .navigationTitle("Backups")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func restore() {
        guard let backup = sync.backup(), let cloud = sync.cloud else { return }
        let chosen = cloud.versions.filter { selected.contains($0.id) && $0.complete }
        restoring = (0, chosen.count)
        Task {
            var restored = 0, errors: [String] = []
            for (index, version) in chosen.enumerated() {
                let stage = library.directory.appending(path: ".drive-restore-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: stage) }
                do {
                    let frame = try await backup.restore(version, in: cloud, to: stage)
                    _ = try library.adoptBackup(frame, staged: stage)
                    restored += 1
                } catch { errors.append(error.localizedDescription) }
                restoring = (index + 1, chosen.count)
            }
            restoring = nil
            selected = []
            status = "Restored \(restored) frames." + (errors.first.map { " \(errors.count) failed: \($0)" } ?? "")
        }
    }
}

/// Frames deleted everywhere that are still in Google Drive's trash.
struct RecentlyDeletedView: View {
    @Environment(DriveSync.self) private var sync
    @State private var frames: [DriveSync.DeletedFrame]?
    @State private var selected: Set<UUID> = []
    @State private var recovering = false
    @State private var status: String?

    var body: some View {
        List {
            Section {} footer: {
                Text("Google Drive keeps deleted frames in its trash for \(DriveFrameBackup.trashDays) days, unless you empty it. They count toward your Drive storage until then. Recovered frames return to the Light Table and download when you open them.")
            }
            if let frames {
                if frames.isEmpty { Text("No deleted frames.").foregroundStyle(.secondary) }
                ForEach(frames) { row($0) }
            } else if status == nil {
                HStack { ProgressView(); Text("Reading the trash…").foregroundStyle(.secondary) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if recovering {
                    HStack { ProgressView(); Text("Recovering…") }
                } else {
                    if let status { Text(status).font(.subheadline) }
                    if !selected.isEmpty {
                        Button { recover() } label: {
                            Label("Recover \(selected.count)", systemImage: "arrow.uturn.backward").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding()
            .background(.bar)
            .opacity(recovering || status != nil || !selected.isEmpty ? 1 : 0)
        }
        .navigationTitle("Recently Deleted")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { if !recovering { status = nil; await load() } }
    }

    private func row(_ frame: DriveSync.DeletedFrame) -> some View {
        let header = frame.version.header
        return Button {
            status = nil
            if !selected.insert(frame.id).inserted { selected.remove(frame.id) }
        } label: {
            HStack(spacing: 10) {
                if let data = header.thumbnail, let preview = UIImage(data: data) {
                    Image(uiImage: preview).resizable().scaledToFill().frame(width: 58, height: 58).clipped().cornerRadius(5)
                } else { Image(systemName: header.input == .video ? "video" : "film").frame(width: 58, height: 58) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(header.stock)
                    Text(header.date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                    if let days = frame.daysLeft {
                        Text(days == 1 ? "About 1 day left" : "About \(days) days left").font(.caption2)
                    }
                }.foregroundStyle(.primary)
                Spacer()
                Image(systemName: selected.contains(frame.id) ? "checkmark.circle.fill" : "circle")
            }
        }
        .disabled(recovering)
    }

    private func load() async {
        do {
            let found = try await sync.recentlyDeleted()
            frames = found
            selected.formIntersection(found.map(\.id))
        } catch is CancellationError {
        } catch { status = error.localizedDescription }
    }

    private func recover() {
        let ids = Array(selected)
        recovering = true
        status = nil
        Task {
            let result = await sync.recover(ids)
            frames?.removeAll { result.recovered.contains($0.id) }
            selected = []
            recovering = false
            let count = result.recovered.count
            let summary = "Recovered \(count) \(count == 1 ? "frame" : "frames")."
            status = result.errors.first.map { "\(summary) \(result.errors.count) failed: \($0)" } ?? summary
        }
    }
}
