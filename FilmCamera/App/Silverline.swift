import AVFoundation
import AVKit
import PhotosUI
@preconcurrency import Photos
import CryptoKit
import SwiftUI
import UIKit
@preconcurrency import GoogleSignIn
import UniformTypeIdentifiers

private let ink = Color.black
private let panel = Color(uiColor: .secondarySystemBackground)
private let paper = Color.white
private let amber = Color(red: 0.98, green: 0.72, blue: 0.35)

@main struct Silverline: App {
    @State private var library: Library
    @State private var sync: DriveSync
    @State private var camera = Camera()
    @Environment(\.scenePhase) private var scenePhase
    private let stocks = (try? Stock.load()) ?? []

    init() {
        let library = Library(directory: Self.libraryDirectory)
        _library = State(initialValue: library)
        _sync = State(initialValue: DriveSync(library: library))
        DriveSync.registerBackgroundTask()
        PhotosExport.clearNamedFiles()
    }

    var body: some Scene {
        WindowGroup {
            Group {
            #if DEBUG
            if CommandLine.arguments.contains("--benchmark-video"),
               ProcessInfo.processInfo.environment["SILVERLINE_TEST_RUN"] != nil {
                ProgressView("Benchmarking video development")
                    .preferredColorScheme(.dark)
                    .task { await runFixture() }
            } else {
                Workbench(library: library, camera: camera, stocks: stocks)
                    .preferredColorScheme(.dark)
                    .tint(amber)
                    .task { await runFixture() }
            }
            #else
            Workbench(library: library, camera: camera, stocks: stocks)
                .preferredColorScheme(.dark)
                .tint(amber)
                .task { await runFixture() }
            #endif
            }
            .onOpenURL { GIDSignIn.sharedInstance.handle($0) }
            .environment(sync)
            .task { await sync.restoreSignIn() }
            #if targetEnvironment(macCatalyst)
            .task { await sync.followDrive() }
            .modifier(StaysAwake(working: library.active != nil || sync.running))
            #endif
            .onChange(of: DriveSync.signature(library.frames)) { _, _ in sync.kick() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { sync.becameActive() }
                if phase == .background { sync.enteredBackground() }
            }
        }
        .defaultSize(width: 1280, height: 860)
        .backgroundTask(.urlSession(DriveTransfers.sessionIdentifier)) { await sync.uploadsFinished() }
    }
    private static var libraryDirectory: URL {
        #if DEBUG
        if let fixture = ProcessInfo.processInfo.environment["SILVERLINE_TEST_RUN"],
           let id = UUID(uuidString: fixture) {
            return URL.applicationSupportDirectory.appending(path: "Fixture-\(id.uuidString)")
        }
        #endif
        return Library.defaultDirectory()
    }

    #if DEBUG
    private func benchmarkVideo() async {
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        let output = library.directory.appending(path: "benchmark.json")
        var rows: [[String: Any]] = []
        func record(_ status: String) {
            let result: [String: Any] = ["status": status, "runs": rows]
            if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: output, options: .atomic)
            }
        }
        do {
            let source = library.directory.appending(path: "benchmark-input/Original.mov")
            let recipe = try VideoRecipe.load(beside: source)
            guard let stock = stocks.first(where: { $0.id == "daybreak" }) else { throw FilmError.message("No stock.") }
            var info = CaptureInfo(lens: "Benchmark Bayer video")
            info.duration = recipe.duration
            let frame = Frame(id: UUID(), date: Date(), stock: stock, seed: 0x5eed, input: .video, capture: info)
            var settings = Settings()
            settings.quality = .equivalent
            let developer = Developer()
            let environment = ProcessInfo.processInfo.environment
            let count = min(recipe.frames, max(1, environment["SILVERLINE_BENCHMARK_FRAMES"].flatMap(Int.init) ?? 24))
            let modes = environment["SILVERLINE_BENCHMARK_MODES"]?.split(separator: ",").compactMap { Int($0) }
                ?? [1, 0, 1, 2, 3, 3, 2, 1, 0]
            var reference: [String]?
            for (index, mode) in modes.enumerated() {
                let run = library.directory.appending(path: "benchmark-\(index)")
                if FileManager.default.fileExists(atPath: run.path) { try FileManager.default.removeItem(at: run) }
                try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
                let report = Report(id: UUID(), frame: frame.id, stock: stock, seed: frame.seed, input: .video,
                    capture: info, settings: settings, engine: Developer.revision, appVersion: "benchmark", os: UIDevice.current.systemVersion)
                let thermalBefore = Thermal.label
                record("running mode \(mode) pass \(index), thermal \(thermalBefore)")
                let start = Date()
                let result = try await developer.renderVideo(frame: frame, directory: library.directory, run: run,
                    settings: settings, report: report, sourceOverride: source, maxFrames: index == 0 ? 4 : count,
                    concurrency: mode, verifyPixels: index != 0) { _ in }
                if index != 0 {
                    let digests = try JSONDecoder().decode([String].self, from: Data(contentsOf: run.appending(path: "video-pixel-digests.json")))
                    if reference == nil { reference = digests }
                    rows.append(["mode": mode, "seconds": Date().timeIntervalSince(start),
                        "processingSeconds": result.stages["Video frame processing seconds"] ?? 0,
                        "frames": digests.count, "pixelIdentical": digests == reference,
                        "width": result.width, "height": result.height, "thermalBefore": thermalBefore,
                        "thermalAfter": Thermal.label, "thermals": result.thermals])
                    record("completed pass \(index)")
                }
                try FileManager.default.removeItem(at: run)
            }
            record("finished")
        } catch {
            record("failed: \(error.localizedDescription)")
        }
    }
    #endif

    private func runFixture() async {
        #if DEBUG
        if CommandLine.arguments.contains("--check-previous-photos-saves") {
            let summary = await PhotosExport.checkPreviousSaves(library: library)
            if let data = try? JSONEncoder().encode(summary) {
                try? data.write(to: library.directory.appending(path: "photos-reconciliation.json"), options: .atomic)
            }
            return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--resume-video"),
           CommandLine.arguments.indices.contains(index + 1),
           let id = UUID(uuidString: CommandLine.arguments[index + 1]),
           let frame = library.frames.first(where: { $0.id == id && $0.input == .video }),
           frame.state == .paused || frame.state == .attention {
            library.enqueue([id])
            return
        }
        if CommandLine.arguments.contains("--benchmark-video"),
           ProcessInfo.processInfo.environment["SILVERLINE_TEST_RUN"] != nil {
            camera.hardware.stop()
            await benchmarkVideo()
            return
        }
        if CommandLine.arguments.contains("--video-selftest"),
           ProcessInfo.processInfo.environment["SILVERLINE_TEST_RUN"] != nil {
            await VideoSelfTest(library: library, camera: camera, stocks: stocks).run()
            return
        }
        let arguments = CommandLine.arguments
        guard arguments.contains("--develop-test-frame"),
              ProcessInfo.processInfo.environment["SILVERLINE_TEST_RUN"] != nil else { return }
        guard let stock = stocks.first(where: { arguments.contains($0.id) }) ?? stocks.first else { return }
        if let existing = library.frames.first {
            if arguments.contains("--save-test-frame-to-photos"), let finished = existing.finishedID {
                let url = existing.run(finished, in: library.directory).appending(path: "scan.heic")
                let result: String
                do {
                    try await PhotosExport.save(url, as: ExportIdentity(frame: existing.id, run: finished))
                    try library.recordPhotosSave(frame: existing.id, run: finished)
                    result = "saved"
                } catch {
                    result = error.localizedDescription
                }
                try? Data(result.utf8).write(to: library.directory.appending(path: "photos-result.txt"), options: .atomic)
            } else if arguments.contains("--delete-test-frame") {
                do { try library.delete(existing.id) }
                catch { library.notice = error.localizedDescription }
            } else if existing.state == .developed && arguments.contains("--change-stock") {
                library.enqueue([existing.id], stock: stock)
            } else if existing.state == .paused {
                library.enqueue([existing.id])
            }
            return
        }
        do {
            let frame = try library.capture(data: Data("{}".utf8), preview: nil, input: .chart,
                                            info: CaptureInfo(iso: Double(stock.iso)), stock: stock, seed: 0x817ca21b)
            var settings = Settings()
            if arguments.contains("--equivalent") { settings.quality = .equivalent }
            if arguments.contains("--brighten") { settings.brightnessEV = 1 }
            library.enqueue([frame.id], settings: settings)
        } catch { library.notice = error.localizedDescription }
        #endif
    }

}

#if targetEnvironment(macCatalyst)
/// Keeps the Mac from sleeping or slowing Silverline down while it develops or syncs behind
/// other windows. The display may still turn off.
private struct StaysAwake: ViewModifier {
    let working: Bool
    @State private var activity: (any NSObjectProtocol)?
    func body(content: Content) -> some View {
        content.onChange(of: working, initial: true) { _, working in
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = working ? ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Developing and syncing frames") : nil
        }
    }
}
#endif

/// Saves copies of files to a folder the person picks.
@MainActor enum CopyPanel {
    static func save(_ urls: [URL], library: Library) {
        let files = urls.filter { FileManager.default.isReadableFile(atPath: $0.path) }
        guard !files.isEmpty else { library.notice = "These frames have no developed files on this \(Device.name) yet."; return }
        guard var controller = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else { return }
        while let presented = controller.presentedViewController { controller = presented }
        controller.present(UIDocumentPickerViewController(forExporting: files, asCopy: true), animated: true)
    }
}

private struct Workbench: View {
    let library: Library
    let camera: Camera
    let stocks: [Stock]
    @Environment(\.scenePhase) private var scenePhase
    @State private var importing = false
    @State private var recordingTransition = false
    @State private var showingManual = false
    @State private var manual = false
    @State private var iso: Float = 100
    @State private var shutterPower = 7.0
    @State private var focus: Float = 0.65
    @State private var whiteBalance: Float = 3200
    /// A Mac has no sensor to capture with, so it is only a Light Table.
    @State private var table = Device.isMac

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if table {
                    LightTable(library: library, stocks: stocks, addChart: addChart, importDNG: { importing = true })
                } else {
                    cameraView
                }
                if !Device.isMac { HStack {
                    tab("Camera", icon: "camera.aperture", selected: !table) { table = false }
                    tab("Light table", icon: "square.grid.2x2", selected: table) { table = true }
                        .disabled(camera.recording || camera.busy || recordingTransition)
                }
                .padding(.vertical, 10)
                .background(panel) }
            }
            .foregroundStyle(paper)
            .background(ink.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: UUID.self) { id in
                FrameView(library: library, id: id, stocks: stocks)
            }
        }
        .onChange(of: library.active, initial: true) { _, active in
            UIApplication.shared.isIdleTimerDisabled = active != nil || library.photosCheckProgress != nil
        }
        .onChange(of: library.photosCheckProgress) { _, progress in
            UIApplication.shared.isIdleTimerDisabled = progress != nil || library.active != nil
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .sheet(isPresented: $showingManual) { manualControls }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType("com.adobe.raw-image") ?? .rawImage]) { result in
            do {
                guard let stock = stocks.first else { throw FilmError.message("The stock library could not be loaded.") }
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try library.importDNG(url, stock: stock)
            } catch { library.notice = error.localizedDescription }
        }
        .alert("Silverline", isPresented: Binding(get: { library.notice != nil },
                                                 set: { if !$0 { library.notice = nil } })) {
            Button("OK") { library.notice = nil }
        } message: {
            Text(library.notice ?? "")
        }
    }

    private func applyManual() {
        guard !camera.recording else { return }
        camera.configureMeter(manual: manual)
        camera.exposureLocked = false
        if manual {
            camera.hardware.manual(iso: iso, shutter: exp2(-shutterPower), focus: focus, kelvin: whiteBalance)
        } else {
            camera.hardware.automatic()
            camera.hardware.exposure(camera.bias)
        }
    }

    private var manualControls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Manual exposure").font(.title.weight(.semibold))
                Toggle("Manual capture", isOn: $manual)
                    .disabled(camera.input == .proRAW && camera.preferProRAW)
                if camera.input == .proRAW && camera.preferProRAW {
                    Text("48 MP ProRAW uses automatic exposure and multi-frame capture.").font(.caption).foregroundStyle(.secondary)
                }
                Group {
                    Text("ISO \(Int(iso))")
                    Slider(value: $iso, in: 25...1600, step: 25).accessibilityLabel("ISO")
                    Text("Shutter  \(exp2(-shutterPower).formatted(.number.precision(.fractionLength(4)))) s")
                    Slider(value: $shutterPower, in: 1...13, step: 1).accessibilityLabel("Shutter speed")
                    Text("Focus position  \(focus.formatted(.number.precision(.fractionLength(2))))")
                    Slider(value: $focus, in: 0...1).accessibilityLabel("Focus position")
                    Text("White balance  \(Int(whiteBalance)) K")
                    Slider(value: $whiteBalance, in: 2500...8000, step: 100).accessibilityLabel("White balance")
                }
                .disabled(!manual)
                Spacer()
            }
            .padding(22)
        }
        .foregroundStyle(paper)
        .background(ink.ignoresSafeArea())
        .onChange(of: manual) { applyManual() }
        .onChange(of: iso) { applyManual() }
        .onChange(of: shutterPower) { applyManual() }
        .onChange(of: focus) { applyManual() }
        .onChange(of: whiteBalance) { applyManual() }
    }

    private func addChart() {
        do {
            guard let stock = stocks.first else { throw FilmError.message("The stock library could not be loaded.") }
            try library.checkStorage(10_000_000)
            try library.capture(data: Data("{}".utf8), preview: nil, input: .chart,
                                info: CaptureInfo(iso: Double(stock.iso)), stock: stock)
        } catch { library.notice = error.localizedDescription }
    }

    private func tab(_ name: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(name, systemImage: icon)
                .font(.subheadline.weight(.medium))
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .foregroundStyle(selected ? amber : paper.opacity(0.58))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func toggleRecording() {
        guard !recordingTransition, !camera.busy, camera.recording || camera.canCapture else { return }
        recordingTransition = true
        Task {
            let background = camera.recording ? UIApplication.shared.beginBackgroundTask(withName: "Finish recording") : .invalid
            defer {
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
                recordingTransition = false
            }
            do {
                if camera.recording {
                    let recording = try await camera.stopRecording()
                    applyManual()
                    guard let stock = stocks.first else { throw FilmError.message("The stock library could not be loaded.") }
                    let preview = await LogVideoDecoder.poster(movie: recording.movie, recipe: recording.recipe,
                                                               zoom: recording.info.digitalZoomFactor ?? 1)
                    try library.adoptVideo(recording, preview: preview, stock: stock)
                    // Zooming while recording can end past another lens's range. Change to that lens now.
                    changeZoom(camera.zoom)
                    if let interruption = recording.recipe.interruption {
                        library.notice = "Recording preserved before interruption: \(interruption)"
                    } else if recording.recipe.droppedFrames > 0 || (recording.recipe.droppedAudioSamples ?? 0) > 0 {
                        library.notice = "Recording dropped \(recording.recipe.droppedFrames) video frames and \(recording.recipe.droppedAudioSamples ?? 0) audio samples."
                    }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                } else {
                    try library.checkStorage(Self.recordingReserve)
                    try await camera.startRecording(in: library.prepareRecordingDirectory())
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            } catch {
                if !camera.recording { applyManual() }
                library.notice = error.localizedDescription
            }
        }
    }

    /// Recording stops before the volume drops below this, and never starts without it.
    private static let recordingReserve: Int64 = 1_500_000_000
    private static let maximumRecordingSeconds: TimeInterval = 600

    private func takePhoto() {
        if camera.mode == .video {
            toggleRecording()
            return
        }
        guard camera.canCapture else { return }
        Task {
            do {
                guard camera.canCapture else { return }
                guard let stock = stocks.first else { throw FilmError.message("The stock library could not be loaded.") }
                let bracketed = !manual && camera.bracket > 0
                try library.checkStorage(bracketed || camera.input == .proRAW ? 240_000_000 : 80_000_000)
                let photos = try await camera.capture(useBracket: bracketed)
                if bracketed, photos.count == 3 {
                    let ordered = photos.sorted { ($0.info.bracketEV ?? 0) < ($1.info.bracketEV ?? 0) }
                    let recipe = HDRBracket(exposures: ordered.map(\.info))
                    var info = ordered[1].info
                    info.bracketEV = nil
                    try library.capture(data: JSONEncoder().encode(recipe), preview: ordered[1].preview,
                                        input: .hdr, info: info, stock: stock, bracketData: ordered.map(\.data))
                } else if let photo = photos.min(by: { abs($0.info.bracketEV ?? 0) < abs($1.info.bracketEV ?? 0) }) {
                    try library.capture(data: photo.data, preview: photo.preview, input: photo.input,
                                        info: photo.info, stock: stock)
                    if bracketed { library.notice = "Bracket incomplete. Saved the exposure closest to the metered exposure." }
                    if photo.input == .proRAW, camera.preferProRAW, let mp = photo.info.megapixels, mp < 40 {
                        library.notice = "The camera returned \(mp.formatted(.number.precision(.fractionLength(1)))) MP ProRAW at MAX. iOS selects the available resolution based on capture conditions."
                    }
                }
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            } catch { library.notice = error.localizedDescription }
        }
    }

    private func switchLens(to lens: Lens) {
        Task {
            await camera.select(lens.id)
            applyManual()
        }
    }

    private func changeZoom(_ value: CGFloat) {
        Task {
            let previous = camera.selected
            await camera.setZoom(value)
            if camera.selected != previous { applyManual() }
        }
    }

    private var alternateCamera: Lens? {
        let front = camera.lenses.first(where: { $0.id == camera.selected })?.front ?? false
        return camera.lenses.first { front ? $0.name == "Wide" : $0.front }
    }

    private var cameraView: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            let layout = landscape ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 15))
            layout {
                VStack(spacing: 10) {
                    if !landscape { cameraHeading }
                    viewfinder(landscape: landscape)
                }
                cameraControls(landscape: landscape)
                    .frame(width: landscape ? min(350, geometry.size.width * 0.48) : nil)
            }
        }
        .padding(.top, 9)
        .task {
            await camera.start()
            if camera.input != nil { applyManual() }
            while !Task.isCancelled {
                await camera.refreshHistogram()
                if let started = camera.recordingStarted, !camera.busy {
                    let free = (try? library.directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                        .volumeAvailableCapacityForImportantUsage ?? .max
                    if Date().timeIntervalSince(started) >= Self.maximumRecordingSeconds || free < Self.recordingReserve / 3 {
                        toggleRecording()
                    }
                }
                try? await Task.sleep(for: .milliseconds(450))
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, camera.recording { toggleRecording() }
        }
        .onDisappear {
            if camera.recording { toggleRecording() }
            else { camera.hardware.stop() }
        }
    }

    private var cameraHeading: some View {
        HStack(alignment: .center) {
            Text("Silverline").font(.headline)
            Spacer()
            if let started = camera.recordingStarted {
                TimelineView(.periodic(from: started, by: 1)) { context in
                    let seconds = Int(context.date.timeIntervalSince(started))
                    Label(String(format: "%d:%02d", seconds / 60, seconds % 60), systemImage: "record.circle")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.red)
                }
            } else if let input = camera.input {
                Text(input.rawValue).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 22)
    }

    private func viewfinder(landscape: Bool) -> some View {
        GeometryReader { geometry in
            let ratio: CGFloat = camera.mode == .video ? 16 / 9 : 1.5
            let aspect = landscape ? ratio : 1 / ratio
            let width = min(geometry.size.width, geometry.size.height * aspect)
            let height = width / aspect
            ZStack {
                Color.black
                if camera.input != nil {
                    Finder(hardware: camera.hardware, lensID: camera.selected, video: camera.mode == .video,
                           captureEnabled: (camera.canCapture || camera.recording) && !camera.busy && !recordingTransition && !showingManual,
                           zoom: camera.zoom, cropFactor: camera.cropFactor,
                           zoomMinimum: camera.minimumZoom, zoomMaximum: camera.maximumZoom,
                           zoomDetents: camera.zoomDetents, zoomEnabled: camera.canAdjustZoom && !recordingTransition,
                           changeZoom: changeZoom, shutter: takePhoto,
                           meter: { camera.aim($0, manual: manual) },
                           lockExposure: { if !manual { camera.toggleExposureLock() } })
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "camera.aperture").font(.system(size: 40, weight: .ultraLight))
                        Text(camera.status).font(.footnote).multilineTextAlignment(.center)
                        Button("Add test frame") { addChart(); table = true }
                            .buttonStyle(.bordered)
                    }
                    .padding()
                }
            }
            .frame(width: width, height: height)
            .clipped()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func cameraControls(landscape: Bool) -> some View {
        VStack(spacing: landscape ? 5 : 12) {
            if camera.input != nil {
                HStack(alignment: .center) {
                    if camera.mode == .video {
                        Text(camera.recording ? "Exposure and white balance locked" : camera.preparingVideo ? "Preparing video…" : "1080p class · 24 fps · 10-bit log")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Histogram(values: camera.histogram).frame(width: 86, height: 23)
                        Text("Histogram").font(.caption2).foregroundStyle(.secondary)
                        if !manual && camera.metering == .spot, let reading = camera.meterReading {
                            Text("Spot · \(reading)% luma").font(.caption2.monospacedDigit())
                        }
                    }
                    }
                    Spacer()
                    if camera.exposureLocked {
                        Image(systemName: "lock.fill").foregroundStyle(amber)
                    }
                }
                .padding(.horizontal, 22)
                HStack {
                    Button(manual ? "M" : "Auto") {
                        showingManual = true
                    }
                    .disabled(camera.recording || camera.busy || recordingTransition)
                    .font(.caption)
                    .accessibilityLabel("Manual camera controls")
                    Text("EV").font(.caption)
                    Slider(value: Binding(get: { camera.bias }, set: {
                        camera.bias = $0
                        camera.hardware.exposure($0)
                    }), in: -2...2, step: 1 / 3).accessibilityLabel("Exposure compensation").disabled(manual || camera.exposureLocked || camera.recording || camera.busy || recordingTransition)
                    Text(camera.bias.formatted(.number.precision(.fractionLength(1))))
                        .font(.caption.monospacedDigit()).frame(width: 38)
                }
                .padding(.horizontal, 22)
                if !manual {
                    HStack(spacing: 12) {
                        Menu {
                            Picker("Metering", selection: Binding(get: { camera.metering }, set: { camera.metering = $0 })) {
                                ForEach(MeteringMode.allCases) { mode in Label(mode.rawValue, systemImage: mode.icon).tag(mode) }
                            }
                        } label: {
                            Label(camera.metering.rawValue, systemImage: camera.metering.icon)
                        }
                        .disabled(camera.busy || camera.recording || recordingTransition)
                        .accessibilityLabel("Metering")
                        .accessibilityValue(camera.metering.rawValue)
                        Button {
                            camera.toggleExposureLock()
                        } label: {
                            Image(systemName: camera.exposureLocked ? "lock.fill" : "lock.open")
                        }
                        .disabled(camera.busy || camera.recording || recordingTransition)
                        .accessibilityLabel(camera.exposureLocked ? "Unlock exposure" : "Lock exposure")
                        .foregroundStyle(camera.exposureLocked ? amber : paper)
                        Spacer(minLength: 0)
                        if camera.supportsBracket && camera.mode == .photo {
                            Menu {
                                Picker("Exposure bracketing", selection: Binding(get: { camera.bracket }, set: { camera.bracket = $0 })) {
                                    Text("Off").tag(Float(0))
                                    Text("HDR · ±⅔ EV").tag(Float(2.0 / 3.0))
                                    Text("HDR · ±1 EV").tag(Float(1))
                                    Text("HDR · ±2 EV").tag(Float(2))
                                }
                            } label: {
                                Label(camera.bracket == 0 ? "HDR" : "HDR ±\(camera.bracket.formatted(.number.precision(.fractionLength(0...1))))",
                                      systemImage: "square.stack")
                            }
                            .accessibilityLabel("Exposure bracketing")
                        }
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 22)
                    .disabled(camera.busy)
                    .onChange(of: camera.metering) { camera.configureMeter(manual: manual) }
                }
            }
            if camera.mode == .photo, let input = camera.input, input != .bayer, !(input == .proRAW && camera.preferProRAW), !camera.fallbackAllowed {
                Button("Use \(input.rawValue)") { camera.fallbackAllowed = true }
                    .buttonStyle(.bordered)
                Text(camera.status).font(.caption).multilineTextAlignment(.center)
            }
            if camera.supportsVideo || camera.mode == .video {
                Picker("Capture mode", selection: Binding(get: { camera.mode }, set: { next in
                    Task {
                        await camera.chooseMode(next)
                        applyManual()
                    }
                })) {
                    ForEach(CaptureMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 22)
                .disabled(camera.busy || camera.recording)
            }
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    if camera.mode == .video {
                        Text("Bayer video")
                    } else if camera.supportsProRAW {
                        Menu {
                            Button("Bayer RAW · 12 MP") {
                                Task { await camera.chooseProRAW(false); applyManual() }
                            }
                            Button("ProRAW · up to 48 MP") {
                                manual = false
                                Task { await camera.chooseProRAW(true); applyManual() }
                            }
                        } label: {
                            Label(camera.input == .proRAW ? "ProRAW MAX" : "Bayer RAW", systemImage: "chevron.down")
                                .font(.caption.weight(.medium))
                        }
                        .disabled(camera.busy)
                        .accessibilityLabel("Capture format")
                    } else {
                        Text(camera.input?.rawValue ?? "Camera offline")
                    }
                    TimelineView(.periodic(from: .now, by: 10)) { _ in
                        let value = try? library.directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                        if let bytes = value?.volumeAvailableCapacityForImportantUsage {
                            if camera.mode == .video {
                                // About 60 Mb/s of 10-bit log plus audio.
                                Text("≈\(max(0, (bytes - Self.recordingReserve) / 460_000_000)) min").foregroundStyle(.secondary)
                            } else {
                                Text("≈\(max(0, bytes / (camera.input == .proRAW ? 90_000_000 : 35_000_000))) frames").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: takePhoto) {
                    ZStack {
                        Circle().strokeBorder(paper, lineWidth: 2).frame(width: 66, height: 66)
                        if camera.mode == .video {
                            RoundedRectangle(cornerRadius: camera.recording ? 6 : 27)
                                .fill(camera.recording || camera.videoAvailableNow ? Color.red : Color.gray.opacity(0.5))
                                .frame(width: camera.recording ? 28 : 54, height: camera.recording ? 28 : 54)
                                .animation(.easeInOut(duration: 0.18), value: camera.recording)
                        } else {
                            Circle().fill(paper).frame(width: 54, height: 54)
                        }
                        if camera.busy || camera.preparingVideo { ProgressView().tint(camera.mode == .video ? paper : ink) }
                    }
                }
                .buttonStyle(.plain)
                .disabled(!(camera.canCapture || camera.recording) || camera.busy || recordingTransition)
                .accessibilityLabel(camera.mode == .video ? (camera.recording ? "Stop recording" : camera.preparingVideo ? "Preparing video" : "Start recording")
                                    : !manual && camera.bracket > 0 ? "Take one HDR photo" : "Take photo")
                Group {
                    if let lens = alternateCamera {
                        Button { switchLens(to: lens) } label: {
                            Image(systemName: "camera.rotate").font(.title2)
                        }
                        .accessibilityLabel(lens.front ? "Switch to selfie camera" : "Switch to rear camera")
                        .disabled(camera.busy || camera.recording || recordingTransition)
                    } else {
                        Text("\(library.frames.count) saved").font(.caption)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 10)
        }

    }
}

private struct ThermalReadout: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            Label(Thermal.label, systemImage: "thermometer.medium")
                .font(.caption)
                .foregroundStyle(Thermal.label == "Critical" ? .red : amber)
                .accessibilityLabel("Thermal state: \(Thermal.label)")
        }
    }
}

private struct Histogram: View {
    let values: [Double]
    var body: some View {
        Canvas { context, size in
            let step = size.width / Double(max(1, values.count))
            for (i, value) in values.enumerated() {
                let height = max(1, value * size.height)
                context.fill(Path(CGRect(x: Double(i) * step, y: size.height - height,
                                         width: max(1, step - 1), height: height)), with: .color(amber))
            }
        }
    }
}

/// UIKit owns the zoom controls and their gestures alongside the camera preview.
private final class ZoomOverlay: UIView {
    private let stack = UIStackView()
    private let dial = ZoomDial()
    private let feedback = UISelectionFeedbackGenerator()
    private var stops: [CGFloat] = []
    private var zoom: CGFloat = 1
    private var minimum: CGFloat = 1
    private var maximum: CGFloat = 3
    private var enabled = false
    private var dragStart: CGFloat?
    private var dragOrigin: CGPoint = .zero
    private var didDrag = false
    private var heldDetent: CGFloat?
    private var lastRequested: CGFloat?
    var change: ((CGFloat) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        stack.axis = .horizontal
        stack.spacing = 8
        stack.alignment = .center
        addSubview(stack)
        dial.isUserInteractionEnabled = false
        dial.isHidden = true
        addSubview(dial)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(zoom: CGFloat, minimum: CGFloat, maximum: CGFloat, stops: [CGFloat], enabled: Bool) {
        let needsButtonUpdate = self.zoom != zoom || self.enabled != enabled || self.stops != stops
        self.zoom = zoom
        self.minimum = minimum
        self.maximum = maximum
        self.enabled = enabled
        if self.stops != stops {
            dismiss()
            self.stops = stops
            for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
            for (index, stop) in stops.enumerated() {
                let button = UIButton(type: .system)
                button.tag = index
                button.accessibilityIdentifier = "zoom-\(index)"
                button.accessibilityLabel = "Zoom to \(label(stop))"
                button.addTarget(self, action: #selector(touchDown(_:event:)), for: .touchDown)
                button.addTarget(self, action: #selector(touchMoved(_:event:)),
                                 for: [.touchDragInside, .touchDragOutside, .touchDragEnter, .touchDragExit])
                button.addTarget(self, action: #selector(touchUp(_:event:)), for: [.touchUpInside, .touchUpOutside])
                button.addTarget(self, action: #selector(touchCancelled), for: .touchCancel)
                button.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
                button.heightAnchor.constraint(equalToConstant: 44).isActive = true
                stack.addArrangedSubview(button)
            }
        }
        if !enabled { dismiss() }
        if needsButtonUpdate && dial.isHidden { updateButtons() }
        dial.update(zoom: zoom, minimum: minimum, maximum: maximum, stops: stops)
    }

    private func updateButtons() {
        let active = stops.lastIndex(where: { $0 <= zoom + 0.001 }) ?? 0
        for (index, view) in stack.arrangedSubviews.enumerated() {
            guard let button = view as? UIButton else { continue }
            let selected = index == active
            var config = UIButton.Configuration.plain()
            config.title = label(selected ? zoom : stops[index], precision: selected ? 2 : 1)
            config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 9, bottom: 0, trailing: 9)
            config.baseForegroundColor = selected ? .black : .white
            config.background.backgroundColor = selected ? .white : UIColor.black.withAlphaComponent(0.65)
            config.cornerStyle = .capsule
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes
                result.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
                return result
            }
            button.configuration = config
            button.isEnabled = enabled
            button.accessibilityValue = selected ? label(zoom, precision: 2) : nil
            button.isSelected = selected
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = stack.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        stack.frame = CGRect(x: (bounds.width - size.width) / 2, y: bounds.height - 44, width: size.width, height: 44)
        dial.frame = bounds
    }

    // The same button tracks the finger from touch-down through release.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        enabled && stack.frame.contains(point)
    }

    @objc private func touchDown(_ sender: UIButton, event: UIEvent) {
        guard enabled, stops.indices.contains(sender.tag),
              let touch = event.allTouches?.first else { return }
        let active = stops.lastIndex(where: { $0 <= zoom + 0.001 }) ?? 0
        let start = sender.tag == active ? zoom : stops[sender.tag]
        dial.isHidden = false
        stack.alpha = 0.05
        beginDrag(at: touch.location(in: self), zoom: start)
        if start != zoom { change?(start) }
    }

    @objc private func touchMoved(_ sender: UIButton, event: UIEvent) {
        guard let touch = event.allTouches?.first else { return }
        drag(to: touch.location(in: self))
    }

    @objc private func touchUp(_ sender: UIButton, event: UIEvent?) {
        if let touch = event?.allTouches?.first, dragStart != nil {
            let location = touch.location(in: self)
            if !didDrag, abs(location.x - dragOrigin.x) < 3, stops.indices.contains(sender.tag), enabled {
                change?(stops[sender.tag])
            } else {
                drag(to: location)
            }
        } else if dragStart == nil, enabled, stops.indices.contains(sender.tag) {
            // Programmatic and accessibility button activation has no touch event.
            change?(stops[sender.tag])
        }
        dismiss()
    }

    @objc private func touchCancelled() { dismiss() }

    private func beginDrag(at origin: CGPoint, zoom: CGFloat) {
        dragStart = zoom
        dragOrigin = origin
        didDrag = false
        heldDetent = nearestDetent(to: zoom, within: 0.012)
        lastRequested = zoom
        feedback.prepare()
    }

    private func drag(to location: CGPoint) {
        guard let start = dragStart, enabled else { return }
        let translation = location.x - dragOrigin.x
        if abs(translation) >= 3 { didDrag = true }
        guard didDrag else { return }
        let radius = max(108, bounds.width * 0.57)
        let proposed = min(maximum, max(minimum, start * exp(-translation / (radius * ZoomDial.radiansPerLogUnit))))
        let next = snapped(proposed)
        if lastRequested != next { lastRequested = next; change?(next) }
    }

    private func finishDrag() {
        dragStart = nil
        heldDetent = nil
        lastRequested = nil
    }

    func dismiss() {
        finishDrag()
        guard !dial.isHidden else { return }
        dial.isHidden = true
        stack.alpha = 1
        updateButtons()
    }

    private func label(_ value: CGFloat, precision: Int = 1) -> String {
        Double(value).formatted(.number.precision(.fractionLength(0...precision))) + "×"
    }

    private func nearestDetent(to value: CGFloat, within tolerance: CGFloat) -> CGFloat? {
        let nearest = stops.min { abs(log(value / $0)) < abs(log(value / $1)) }
        return nearest.flatMap { abs(log(value / $0)) <= tolerance ? $0 : nil }
    }

    private func snapped(_ value: CGFloat) -> CGFloat {
        if let heldDetent, abs(log(value / heldDetent)) < 0.075 { return heldDetent }
        let next = nearestDetent(to: value, within: 0.04)
        if let next, next != heldDetent { feedback.selectionChanged(); feedback.prepare() }
        heldDetent = next
        return next ?? value
    }
}

private final class ZoomDial: UIView {
    static let radiansPerLogUnit: CGFloat = 0.84
    private var zoom: CGFloat = 1
    private var minimum: CGFloat = 1
    private var maximum: CGFloat = 3
    private var stops: [CGFloat] = []
    private let markerColor = UIColor(red: 0.98, green: 0.72, blue: 0.35, alpha: 1)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        accessibilityIdentifier = "zoom-dial"
        isAccessibilityElement = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(zoom: CGFloat, minimum: CGFloat, maximum: CGFloat, stops: [CGFloat]) {
        self.zoom = zoom; self.minimum = minimum; self.maximum = maximum; self.stops = stops
        accessibilityLabel = "Zoom wheel"
        accessibilityValue = label(zoom, precision: 2)
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let radius = max(108, bounds.width * 0.57)
        let center = CGPoint(x: bounds.midX, y: radius + 12)
        let disk = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.setFillColor(UIColor.black.withAlphaComponent(0.85).cgColor)
        context.fillEllipse(in: disk)
        context.setStrokeColor(UIColor.white.withAlphaComponent(0.22).cgColor)
        context.strokeEllipse(in: disk)
        let tickStep = log(CGFloat(2)) / 8
        let lower = Int(floor(log(minimum) / tickStep))
        let upper = Int(ceil(log(maximum) / tickStep))
        func angle(_ value: CGFloat) -> CGFloat { log(value / zoom) * Self.radiansPerLogUnit }
        func point(_ angle: CGFloat, _ distance: CGFloat) -> CGPoint {
            CGPoint(x: center.x + sin(angle) * distance, y: center.y - cos(angle) * distance)
        }
        func tick(_ a: CGFloat, major: Bool) {
            context.setStrokeColor(UIColor.white.withAlphaComponent(major ? 1 : 0.45).cgColor)
            context.setLineWidth(major ? 1.5 : 1)
            context.move(to: point(a, radius - 6))
            context.addLine(to: point(a, radius - (major ? 23 : 14)))
            context.strokePath()
        }
        for index in lower...upper {
            let value = exp(CGFloat(index) * tickStep)
            guard value >= minimum, value <= maximum,
                  !stops.contains(where: { abs(log(value / $0)) < tickStep * 0.45 }) else { continue }
            let a = angle(value)
            if abs(a) < .pi / 2 { tick(a, major: false) }
        }
        for stop in stops {
            let a = angle(stop)
            guard abs(a) < .pi / 2 else { continue }
            tick(a, major: true)
            draw(label(stop), at: point(a, radius - 39), size: 11, color: .white)
        }
        context.setStrokeColor(markerColor.cgColor)
        context.setLineWidth(2.5)
        context.setLineCap(.round)
        context.move(to: CGPoint(x: center.x, y: 5))
        context.addLine(to: CGPoint(x: center.x, y: 38))
        context.strokePath()
        draw(label(zoom, precision: 2), at: CGPoint(x: center.x, y: 84), size: 20, color: markerColor)
    }

    private func label(_ value: CGFloat, precision: Int = 1) -> String {
        Double(value).formatted(.number.precision(.fractionLength(0...precision))) + "×"
    }

    private func draw(_ text: String, at point: CGPoint, size: CGFloat, color: UIColor) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold), .foregroundColor: color
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: CGPoint(x: point.x - textSize.width / 2, y: point.y - textSize.height / 2), withAttributes: attributes)
    }
}

private struct Finder: UIViewRepresentable {
    let hardware: CameraHardware
    let lensID: String
    let video: Bool
    let captureEnabled: Bool
    let zoom: CGFloat
    let cropFactor: CGFloat
    let zoomMinimum, zoomMaximum: CGFloat
    let zoomDetents: [CGFloat]
    let zoomEnabled: Bool
    let changeZoom: (CGFloat) -> Void
    let shutter: () -> Void
    let meter: (CGPoint) -> Void
    let lockExposure: () -> Void

    func makeUIView(context: Context) -> Surface {
        let surface = Surface()
        surface.shutter = shutter
        surface.changeZoom = changeZoom
        surface.meter = meter
        surface.lockExposure = lockExposure
        surface.captureEvent.isEnabled = captureEnabled
        surface.addInteraction(surface.captureEvent)
        surface.clipsToBounds = true
        surface.layer.addSublayer(surface.preview)
        surface.preview.session = hardware.session
        surface.preview.videoGravity = .resizeAspectFill
        // Drawn over the system preview, which still converts taps to sensor points.
        surface.graded = hardware.bayerPreview.layer
        surface.layer.addSublayer(hardware.bayerPreview.layer)
        let gestures = [UITapGestureRecognizer(target: surface, action: #selector(Surface.tap(_:))),
                        UIPinchGestureRecognizer(target: surface, action: #selector(Surface.pinch(_:))),
                        UILongPressGestureRecognizer(target: surface, action: #selector(Surface.lock(_:)))] as [UIGestureRecognizer]
        for gesture in gestures {
            gesture.delegate = surface
            surface.addGestureRecognizer(gesture)
        }
        surface.addSubview(surface.zoomControls)
        return surface
    }

    func updateUIView(_ uiView: Surface, context: Context) {
        uiView.shutter = shutter
        uiView.changeZoom = changeZoom
        uiView.zoom = zoom
        uiView.cropFactor = cropFactor
        uiView.graded?.isHidden = !video
        uiView.zoomControls.change = changeZoom
        uiView.zoomControls.update(zoom: zoom, minimum: zoomMinimum, maximum: zoomMaximum,
                                   stops: zoomDetents, enabled: zoomEnabled)
        uiView.meter = meter
        uiView.lockExposure = lockExposure
        uiView.captureEvent.isEnabled = captureEnabled
        uiView.configureRotation(lensID: lensID, hardware: hardware)
        uiView.setNeedsLayout()
    }

    final class Surface: UIView, UIGestureRecognizerDelegate {
        let preview = AVCaptureVideoPreviewLayer()
        var graded: AVSampleBufferDisplayLayer?
        fileprivate let zoomControls = ZoomOverlay()

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let view = touch.view else { return true }
            return view !== zoomControls && !view.isDescendant(of: zoomControls)
        }
        var changeZoom: ((CGFloat) -> Void)?
        var zoom: CGFloat = 1
        var cropFactor: CGFloat = 1
        private var initialZoom: CGFloat = 1
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var previewObservation: NSKeyValueObservation?

        func configureRotation(lensID: String, hardware: CameraHardware) {
            guard rotation?.device?.uniqueID != lensID,
                  let device = hardware.captureDevice(id: lensID) else { return }
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
            rotation = coordinator
            previewObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.applyPreviewRotation() }
            }
            applyPreviewRotation()
        }

        private func applyPreviewRotation() {
            guard let rotation, let connection = preview.connection else { return }
            let angle = rotation.videoRotationAngleForHorizonLevelPreview
            layoutGraded(angle: angle)
            if connection.isVideoRotationAngleSupported(angle), connection.videoRotationAngle != angle {
                connection.videoRotationAngle = angle
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = rotation.device?.position == .front
            }
        }

        /// Bayer frames arrive in sensor orientation, so the layer itself turns upright.
        private func layoutGraded(angle: CGFloat) {
            guard let graded else { return }
            let frame = preview.frame
            let sideways = Int((angle / 90).rounded()) % 2 != 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            graded.setAffineTransform(.identity)
            graded.bounds = CGRect(x: 0, y: 0, width: sideways ? frame.height : frame.width, height: sideways ? frame.width : frame.height)
            graded.position = CGPoint(x: frame.midX, y: frame.midY)
            let mirrored = rotation?.device?.position == .front
            graded.setAffineTransform(CGAffineTransform(rotationAngle: angle * .pi / 180)
                .concatenating(.init(scaleX: mirrored ? -1 : 1, y: 1)))
            CATransaction.commit()
        }
        var shutter: (() -> Void)?
        var meter: ((CGPoint) -> Void)?
        var lockExposure: (() -> Void)?
        lazy var captureEvent = AVCaptureEventInteraction { [weak self] event in
            if event.phase == .ended {
                self?.zoomControls.dismiss()
                self?.shutter?()
            }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let width = bounds.width * cropFactor
            let height = bounds.height * cropFactor
            preview.frame = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                                   width: width, height: height)
            zoomControls.frame = CGRect(x: 0, y: bounds.height - 138, width: bounds.width, height: 128)
            CATransaction.commit()
            applyPreviewRotation()
        }
        @objc func tap(_ gesture: UITapGestureRecognizer) {
            zoomControls.dismiss()
            let location = gesture.location(in: self)
            meter?(preview.captureDevicePointConverted(fromLayerPoint: preview.convert(location, from: layer)))
            let marker = UIView(frame: CGRect(x: location.x - 19, y: location.y - 19, width: 38, height: 38))
            marker.layer.borderColor = UIColor.systemYellow.cgColor
            marker.layer.borderWidth = 1
            marker.layer.cornerRadius = 3
            marker.isUserInteractionEnabled = false
            addSubview(marker)
            UIView.animate(withDuration: 0.4, delay: 0.55, animations: { marker.alpha = 0 }) { _ in
                marker.removeFromSuperview()
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        @objc func pinch(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began { zoomControls.dismiss(); initialZoom = zoom }
            if gesture.state == .changed { changeZoom?(initialZoom * gesture.scale) }
        }

        @objc func lock(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began else { return }
            lockExposure?()
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        }
    }
}

private struct LightTable: View {
    let library: Library
    let stocks: [Stock]
    let addChart: () -> Void
    let importDNG: () -> Void
    @State private var selection: Set<UUID> = []
    @State private var selecting = false
    @State private var batchStockID: String?
    @State private var deletion: [UUID] = []
    @State private var confirmingDeletion = false
    @State private var showCombine = false
    @State private var secondEV: Float = 0
    @State private var pickingPhotos = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var freeingSpace = false
    @State private var showingDriveBackup = false
    @State private var offloading: [UUID] = []
    @State private var confirmingOffload = false
    @Environment(DriveSync.self) private var sync

    private func toggleSelecting() {
        selecting.toggle()
        selection.removeAll()
        batchStockID = nil
    }

    private func isDriveOnly(_ id: UUID) -> Bool { library.frames.first { $0.id == id }?.driveOnly == true }

    private var pair: [Frame] {
        library.frames.filter { selection.contains($0.id) }.sorted { $0.date < $1.date }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Light table").font(.largeTitle.weight(.semibold))
                Spacer()
                if Device.isMac && !library.frames.isEmpty {
                    Button(selecting ? "Done" : "Select") { toggleSelecting() }.buttonStyle(.bordered)
                }
                Menu {
                    Button("Add test frame", action: addChart)
                    Button("Import DNG from Files", systemImage: "folder", action: importDNG)
                    Button("Import RAW from Photos", systemImage: "photo.on.rectangle") { pickingPhotos = true }
                        .disabled(library.photosCheckProgress != nil)
                    Button("Google Drive backup", systemImage: "externaldrive.badge.icloud") { showingDriveBackup = true }
                    Button("Free up space", systemImage: "externaldrive.badge.minus") { freeingSpace = true }
                        .disabled(library.photosCheckProgress != nil)
                    Button("Check previous Photos saves", systemImage: "checkmark.photo") {
                        Task { _ = await PhotosExport.checkPreviousSaves(library: library) }
                    }
                    .disabled(library.photosCheckProgress != nil)
                    Button(selecting ? "Done selecting" : "Select frames") { toggleSelecting() }
                    if selecting { Button("Select all") { selection = Set(library.frames.map(\.id)) } }
                    Button(library.paused ? "Resume queue" : "Pause queue") { library.toggleQueue() }
                    if library.active != nil { Button("Cancel current development") { library.cancelActive() } }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title2)
                }
                .accessibilityLabel("Light table actions")
            }
            if let checking = library.photosCheckProgress {
                HStack {
                    ProgressView()
                    Text(checking).font(.caption).foregroundStyle(.secondary)
                }
            }
            if DriveSignIn.configured {
                Button { showingDriveBackup = true } label: {
                    DriveSyncSummary().font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Google Drive backup settings")
            }
            if let progress = library.progress {
                ProgressBlock(progress: progress)
            } else {
                HStack {
                    Text(library.paused ? "Queue paused" : "\(library.frames.count) frames").font(.caption)
                    Spacer()
                    ThermalReadout()
                }
            }
            if library.frames.isEmpty {
                ContentUnavailableView {
                    Label("No frames yet", systemImage: "film")
                } description: {
                    Text(Device.isMac ? "Sign in to Google Drive from the menu to bring in the frames from your iPhone, or import a DNG." : "Take a photo or develop a synthetic exposure target.")
                } actions: {
                    Button("Add test frame", action: addChart).buttonStyle(.bordered)
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: Device.isMac ? 210 : 140), spacing: 12, alignment: Device.isMac ? .top : .center)], spacing: 12) {
                        ForEach(library.frames) { frame in
                            if selecting {
                                Button {
                                    if !selection.insert(frame.id).inserted { selection.remove(frame.id) }
                                } label: {
                                    tile(frame).overlay(alignment: .topTrailing) {
                                        Image(systemName: selection.contains(frame.id) ? "checkmark.circle.fill" : "circle")
                                            .padding(8)
                                    }
                                }
                                .buttonStyle(.plain)
                            } else {
                                NavigationLink(value: frame.id) { tile(frame) }.buttonStyle(.plain)
                                    .contextMenu {
                                        if frame.driveOnly {
                                            Button("Download", systemImage: "icloud.and.arrow.down") {
                                                Task { await sync.download(frame.id) }
                                            }
                                        } else if sync.state(frame.id) == .synced {
                                            Button("Remove download", systemImage: "icloud.and.arrow.up") {
                                                offloading = [frame.id]
                                                confirmingOffload = true
                                            }
                                            .disabled(library.active == frame.id)
                                        }
                                        if !frame.driveOnly && sync.signedIn {
                                            Button(sync.keeps(frame.id) ? "Allow storage optimization" : "Keep on \(Device.name)",
                                                   systemImage: sync.keeps(frame.id) ? "pin.slash" : "pin") {
                                                sync.setKeep(frame.id, !sync.keeps(frame.id))
                                            }
                                        }
                                        if library.canRotate(frame) {
                                            Button("Rotate right", systemImage: "rotate.right") { Task { await sync.rotate([frame.id], by: 1) } }
                                            Button("Rotate left", systemImage: "rotate.left") { Task { await sync.rotate([frame.id], by: -1) } }
                                        }
                                        Button("Delete frame", systemImage: "trash", role: .destructive) {
                                            deletion = [frame.id]
                                            confirmingDeletion = true
                                        }
                                        .disabled(library.active == frame.id)
                                    }
                            }
                        }
                    }
                }
            }
            if selecting {
                let layout = Device.isMac ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                layout {
                    Picker("Batch film stock", selection: $batchStockID) {
                        Text("Keep frame stocks").tag(nil as String?)
                        ForEach(stocks) { stock in
                            Text(stock.label).tag(Optional(stock.id))
                        }
                    }
                    Button("Develop selected (\(selection.count))") {
                        let stock = stocks.first { $0.id == batchStockID }
                        let ids = library.frames.map(\.id).filter(selection.contains)
                        Task { await sync.develop(ids, stock: stock) }
                        selection.removeAll()
                        batchStockID = nil
                        selecting = false
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selection.isEmpty)
                    if pair.count == 2 && pair.allSatisfy({ $0.input != .multiple && $0.input != .chart && $0.input != .hdr && $0.input != .video && $0.originalAvailable }) {
                        Button("Multiple exposure", systemImage: "square.on.square") {
                            secondEV = 0
                            showCombine = true
                        }
                        .buttonStyle(.bordered)
                    }
                    HStack {
                        Button("Rotate left", systemImage: "rotate.left") { let ids = Array(selection); Task { await sync.rotate(ids, by: -1) } }
                        Button("Rotate right", systemImage: "rotate.right") { let ids = Array(selection); Task { await sync.rotate(ids, by: 1) } }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!library.frames.contains { selection.contains($0.id) && library.canRotate($0) })
                    if Device.isMac {
                        Button("Save copies…", systemImage: "square.and.arrow.down.on.square") {
                            CopyPanel.save(library.frames.filter { selection.contains($0.id) && !$0.driveOnly && !$0.scanArchived }.compactMap { frame in
                                frame.finishedID.map {
                                    PhotosExport.named(frame.input == .video ? "film.mov" : "scan.heic", in: frame.run($0, in: library.directory), frame: frame)
                                }
                            }, library: library)
                        }
                        .disabled(selection.isEmpty)
                    }
                    if sync.signedIn {
                        Button("Remove downloads", systemImage: "icloud.and.arrow.up") {
                            offloading = Array(selection)
                            confirmingOffload = true
                        }
                        .disabled(!selection.contains { sync.state($0) == .synced })
                    }
                    Button("Delete selected", systemImage: "trash", role: .destructive) {
                        deletion = Array(selection)
                        confirmingDeletion = true
                    }
                    .disabled(selection.isEmpty || library.active.map(selection.contains) == true)
                }
            }
        }
        .padding(18)
        .photosPicker(isPresented: $pickingPhotos, selection: $pickedPhotos, maxSelectionCount: 20,
                      matching: .images, photoLibrary: .shared())
        .onChange(of: pickedPhotos) { _, items in
            let ids = items.compactMap(\.itemIdentifier)
            guard !ids.isEmpty, let stock = stocks.first else { return }
            pickedPhotos = []
            Task { await PhotosArchive.importAssets(ids, library: library, stock: stock) }
        }
        .sheet(isPresented: $showingDriveBackup) { GoogleDriveView(library: library) }
        .sheet(isPresented: $freeingSpace) {
            FreeSpaceView(library: library)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $showCombine) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Multiple exposure").font(.system(.title, design: .serif))
                Text("Two captures expose one virtual negative. Each starts at half strength.")
                    .foregroundStyle(.secondary)
                HStack {
                    ForEach(Array(pair.enumerated()), id: \.element.id) { index, frame in
                        VStack {
                            FrameImage(url: frame.folder(in: library.directory).appending(path: "preview.jpg"), maxPixels: 300, turns: frame.turns)
                                .frame(height: 112)
                            Text(index == 0 ? "First exposure" : "Second exposure").font(.caption)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                Text("Second exposure  \(secondEV.formatted(.number.precision(.fractionLength(1)))) EV")
                    .font(.subheadline.monospacedDigit())
                Slider(value: $secondEV, in: -2...1, step: 0.25)
                    .accessibilityLabel("Second exposure adjustment")
                Button("Create frame") {
                    do {
                        guard let stock = stocks.first else { throw FilmError.message("No film stock is available.") }
                        try library.combine(pair, secondEV: secondEV, stock: stock)
                        selection.removeAll()
                        selecting = false
                        showCombine = false
                    } catch {
                        showCombine = false
                        library.notice = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                Spacer()
            }
            .padding(24)
            .foregroundStyle(paper)
            .background(ink.ignoresSafeArea())
            .presentationDetents([.medium, .large])
        }
        .confirmationDialog(deletion.count == 1 ? "Delete this frame?" : "Delete \(deletion.count) frames?",
                            isPresented: $confirmingDeletion, titleVisibility: .visible) {
            let backedUp = deletion.contains { sync.inDrive($0) }
            if sync.signedIn && backedUp {
                Button("Delete everywhere", role: .destructive) {
                    let ids = deletion
                    selection.subtract(ids)
                    deletion = []
                    Task { await sync.deleteEverywhere(ids) }
                }
                if deletion.contains(where: { sync.state($0) == .synced }) {
                    Button("Remove download only") {
                        offloading = deletion
                        deletion = []
                        confirmingOffload = true
                    }
                }
            } else if !deletion.contains(where: isDriveOnly) {
                Button("Delete from Silverline", role: .destructive) {
                    for id in deletion {
                        do {
                            try library.delete(id)
                            selection.remove(id)
                        } catch { library.notice = error.localizedDescription }
                    }
                    deletion = []
                }
            }
        } message: {
            if sync.signedIn && deletion.contains(where: { sync.inDrive($0) }) {
                Text("Delete everywhere permanently removes the frame from Silverline and its backups from Google Drive.\(Device.isMac ? " An iPhone that still has it downloaded keeps it and backs it up again." : "") Remove download frees its space but keeps it backed up and in the Light Table. Copies saved to Photos stay in Photos.")
            } else if deletion.contains(where: isDriveOnly) {
                Text("Sign in to Google Drive to delete frames that are stored there.")
            } else {
                Text("This permanently removes the original capture and its developments from Silverline. Copies saved to Photos stay in Photos.")
            }
        }
        .confirmationDialog(offloading.count == 1 ? "Remove this frame's download?" : "Remove downloads of \(offloading.count) frames?",
                            isPresented: $confirmingOffload, titleVisibility: .visible) {
            Button("Remove download") {
                let ids = offloading
                offloading = []
                selection.removeAll()
                selecting = false
                Task { await sync.removeDownloads(ids) }
            }
        } message: {
            Text("Only a thumbnail and the frame's settings stay on the \(Device.name). Frames stay in the Light Table and in Google Drive; open one to download it again. Frames with changes not yet in Google Drive keep their download.")
        }
    }

    private func tile(_ frame: Frame) -> some View {
        let preview = frame.driveOnly ? frame.folder(in: library.directory).appending(path: Library.thumbnailName)
            : frame.finishedID.map {
                frame.run($0, in: library.directory).appending(path: frame.scanArchived ? Library.thumbnailName : "scan.heic")
            } ?? frame.folder(in: library.directory).appending(path: "preview.jpg")
        return VStack(alignment: .leading, spacing: 5) {
            FrameImage(url: preview, maxPixels: 450, fallback: frame.input == .chart ? "chart.bar.xaxis" : "film", turns: frame.turns)
                .frame(height: Device.isMac ? 150 : 108)
                .frame(maxWidth: .infinity)
                .background(.black)
                .clipped()
                .overlay(alignment: .bottomTrailing) { CloudBadge(state: sync.state(frame.id)) }
            if frame.state != .captured {
                Text((stocks.first(where: { $0.id == frame.displayedStock.id }) ?? frame.displayedStock).name).font(.subheadline.weight(.medium))
            }
            Text(frame.state.rawValue).foregroundStyle(.secondary)
            if frame.savedToPhotos {
                Label("Saved to Photos", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(amber)
            }
            if !frame.originalAvailable && !frame.driveOnly {
                Label(frame.originalMissing == true ? "Original unavailable" : "Original removed from \(Device.name)", systemImage: frame.originalMissing == true ? "exclamationmark.circle" : "icloud")
            }
            if frame.input == .hdr {
                Text("HDR · 3 exposures")
            } else if frame.input == .video {
                Label("Video · \((frame.capture.duration ?? 0).formatted(.number.precision(.fractionLength(1)))) s", systemImage: "video")
            } else if let ev = frame.capture.bracketEV {
                Text("Bracket · \(ev.formatted(.number.sign(strategy: .always()).precision(.fractionLength(0...1)))) EV")
            } else if frame.input != .multiple {
                Text("ISO \(Int(frame.capture.iso)) · \(frame.capture.lens)").lineLimit(1)
            }
            Text(frame.date.formatted(date: .abbreviated, time: .shortened)).lineLimit(1)
        }
        .font(.caption2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(panel, in: RoundedRectangle(cornerRadius: 5))
    }
}

/// A frame's Google Drive status, drawn over its Light Table thumbnail.
private struct CloudBadge: View {
    let state: FrameSync?

    var body: some View {
        if let symbol {
            Group {
                if state == .uploading || state == .downloading {
                    ProgressView().controlSize(.mini).tint(.white)
                } else {
                    Image(systemName: symbol).font(.caption.weight(.semibold))
                        .foregroundStyle(isFailure ? .orange : .white)
                }
            }
            .frame(width: 24, height: 24)
            .background(.black.opacity(0.55), in: Circle())
            .padding(5)
            .accessibilityLabel(label)
        }
    }

    private var isFailure: Bool { if case .failed = state { return true } else { return false } }
    private var symbol: String? {
        switch state {
        case .synced: "checkmark.icloud"
        case .pending: "icloud.and.arrow.up"
        case .uploading, .downloading: "arrow.triangle.2.circlepath"
        case .failed: "exclamationmark.icloud"
        case .driveOnly: "icloud"
        case nil: nil
        }
    }
    private var label: String {
        switch state {
        case .synced: "Backed up to Google Drive"
        case .pending: "Waiting to back up"
        case .uploading: "Backing up"
        case .downloading: "Downloading"
        case .failed(let message): "Backup failed: \(message)"
        case .driveOnly: "In Google Drive only"
        case nil: ""
        }
    }
}

private struct ProgressBlock: View {
    let progress: DevelopmentProgress
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(progress.stage).font(.subheadline)
                Spacer()
                ThermalReadout()
            }
            ProgressView(value: Double(progress.tiles), total: Double(progress.total))
            Text("\(progress.tiles)/\(progress.total) tiles  ·  \(Int(progress.elapsed))s elapsed" +
                 (progress.estimate.map { "  ·  ~\(Int($0))s left" } ?? "") +
                 (progress.tileHeight > 0 ? "  ·  \(progress.tileHeight) rows/tile" : ""))
                .font(.caption2)
        }
        .padding(12)
        .background(panel, in: RoundedRectangle(cornerRadius: 5))
    }
}

private struct FrameImage: View {
    let url: URL
    let maxPixels: Int
    var fallback = "film"
    /// The frame's rotation. The file holds it already; passing it here reloads the picture.
    var turns = 0

    var body: some View {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
           ] as CFDictionary) {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
        } else {
            Image(systemName: fallback).font(.title).foregroundStyle(paper.opacity(0.4))
        }
    }
}

private struct PhotoViewer: View {
    @Environment(\.dismiss) private var dismiss
    let url: URL
    var inspect: ((CGPoint) -> Void)?
    @State private var inspecting = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if inspect != nil {
                    Button(inspecting ? "Tap a detail" : "Inspect", systemImage: "magnifyingglass") {
                        inspecting.toggle()
                    }
                    .foregroundStyle(inspecting ? amber : paper)
                }
                Spacer()
                Button("Done") { dismiss() }.font(.headline)
            }
            .padding()
            ZoomablePhoto(url: url, inspect: inspecting ? inspect : nil)
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(paper)
    }
}

private struct ZoomablePhoto: UIViewRepresentable {
    let url: URL
    var inspect: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> ZoomSurface {
        let view = ZoomSurface()
        view.load(url)
        return view
    }

    func updateUIView(_ view: ZoomSurface, context: Context) {
        view.inspect = inspect
    }

    final class ZoomSurface: UIScrollView, UIScrollViewDelegate {
        private let photo = UIImageView()
        private var lastSize = CGSize.zero
        private var turns = 0
        var inspect: ((CGPoint) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            delegate = self
            minimumZoomScale = 1
            maximumZoomScale = 8
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            addSubview(photo)
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
            doubleTap.numberOfTapsRequired = 2
            addGestureRecognizer(doubleTap)
            let tap = UITapGestureRecognizer(target: self, action: #selector(inspectPixel(_:)))
            tap.require(toFail: doubleTap)
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { fatalError("Use init(frame:)") }

        func load(_ url: URL) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 4242
                  ] as CFDictionary) else { return }
            turns = FileRotation.turns(of: source)
            photo.image = UIImage(cgImage: image)
            photo.contentMode = .scaleAspectFit
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let image = photo.image, bounds.size != lastSize,
                  bounds.width > 0, bounds.height > 0 else { return }
            lastSize = bounds.size
            setZoomScale(1, animated: false)
            let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
            photo.frame = CGRect(origin: .zero, size: CGSize(width: image.size.width * scale,
                                                             height: image.size.height * scale))
            contentSize = photo.frame.size
            centerPhoto()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { centerPhoto() }

        private func centerPhoto() {
            photo.center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                                   y: max(bounds.height, contentSize.height) / 2)
        }

        @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
            if zoomScale > 1.05 { setZoomScale(1, animated: true); return }
            let point = gesture.location(in: photo)
            let width = bounds.width / 2.5, height = bounds.height / 2.5
            zoom(to: CGRect(x: point.x - width / 2, y: point.y - height / 2,
                            width: width, height: height), animated: true)
        }

        @objc private func inspectPixel(_ gesture: UITapGestureRecognizer) {
            let point = gesture.location(in: photo)
            guard photo.bounds.contains(point), photo.bounds.width > 0, photo.bounds.height > 0 else { return }
            // Undo the rotation to find the place in the stored scan.
            var place = CGPoint(x: point.x / photo.bounds.width, y: point.y / photo.bounds.height)
            for _ in 0..<(turns & 3) { place = CGPoint(x: place.y, y: 1 - place.x) }
            inspect?(place)
        }
    }
}

private struct ZoomImage: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct FrameView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let library: Library
    let id: UUID
    let stocks: [Stock]
    @State private var stockID = ""
    @State private var settings = Settings()
    @State private var view = "Positive"
    @State private var inspect: CGPoint?
    @State private var zoomImage: ZoomImage?
    @State private var microscope = false
    @State private var previewing = false
    @State private var previewError: String?
    @State private var confirmingDelete = false
    @State private var savingPhoto = false
    @State private var choosingOriginal = false
    @State private var showingAdjustments = Device.isMac
    @State private var showingDevelopment = Device.isMac
    @State private var chosenOriginal: PhotosPickerItem?
    @Environment(DriveSync.self) private var sync

    var body: some View {
        ScrollView {
            if let frame = library.frames.first(where: { $0.id == id }), frame.driveOnly {
                driveOnlyResult(frame).padding(Device.isMac ? 28 : 18)
            } else if let frame = library.frames.first(where: { $0.id == id }) {
                // Side by side on the Mac: the picture and its development, then the settings.
                let layout = Device.isMac ? AnyLayout(HStackLayout(alignment: .top, spacing: 28)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                layout {
                    VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text(frame.finishedID == nil ? "Frame" : (stocks.first(where: { $0.id == frame.displayedStock.id }) ?? frame.displayedStock).name).font(.title.weight(.semibold))
                        Spacer()
                        ThermalReadout()
                    }
                    Text(frame.state.rawValue).font(.subheadline).foregroundStyle(.secondary)
                    if let error = frame.error { Text(error).foregroundStyle(.secondary) }
                    if showsPreview(frame) {
                        videoPreview(frame)
                    } else if let runID = frame.finishedID, frame.scanArchived {
                        archivedResult(frame, run: frame.run(runID, in: library.directory))
                    } else if let runID = frame.finishedID, frame.input == .video {
                        videoResult(frame, run: frame.run(runID, in: library.directory))
                    } else if let runID = frame.finishedID {
                        result(frame, run: frame.run(runID, in: library.directory))
                    } else {
                        FrameImage(url: frame.folder(in: library.directory).appending(path: "preview.jpg"),
                                   maxPixels: 960, fallback: frame.input == .chart ? "chart.bar.xaxis" : "film", turns: frame.turns)
                            .frame(minHeight: 180, maxHeight: pictureHeight)
                            .frame(maxWidth: .infinity)
                            .background(.black)
                            .onTapGesture { openPhoto(frame.folder(in: library.directory).appending(path: "preview.jpg")) }
                            .accessibilityAddTraits(.isButton)
                            .accessibilityLabel("View captured photo")
                        developmentAction(frame)
                    }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 16) {
                    resolutionDetails(frame)
                    if library.active != id && frame.state != .queued && frame.originalAvailable {
                        controls(frame)
                    }
                    Text("ISO \(Int(frame.capture.iso)) · \(frame.capture.seconds.formatted(.number.precision(.fractionLength(4)))) s · ƒ/\(frame.capture.aperture.formatted(.number.precision(.fractionLength(1))))")
                        .font(.caption)
                    Text(frame.capture.lens + " · " + frame.date.formatted())
                        .font(.caption).foregroundStyle(.secondary)
                    if let runID = frame.runID {
                        let url = frame.run(runID, in: library.directory).appending(path: "report.json")
                        if FileManager.default.fileExists(atPath: url.path) {
                            ShareLink(item: url) { Label("Export development report", systemImage: "doc.text") }
                        }
                    }
                    if frame.input == .hdr {
                        ShareLink(items: (0..<3).map { frame.folder(in: library.directory).appending(path: HDRBracket.filename($0)) }) {
                            Label("Export bracket DNGs", systemImage: "square.and.arrow.up")
                        }
                    } else if frame.input == .video {
                        ShareLink(items: [frame.original(in: library.directory),
                                          frame.folder(in: library.directory).appending(path: VideoRecipe.filename)]) {
                            Label("Export log video and calibration", systemImage: "square.and.arrow.up")
                        }
                    } else if frame.input != .chart && frame.input != .multiple && frame.originalAvailable {
                        ShareLink(item: frame.original(in: library.directory)) {
                            Label("Export original \(frame.input.fileExtension.uppercased())", systemImage: "square.and.arrow.up")
                        }
                    }
                    if frame.originalCanBeArchived { originalStorage(frame) }
                    if sync.signedIn && sync.optimize {
                        Toggle("Keep on \(Device.name)", isOn: Binding(get: { sync.keeps(id) }, set: { sync.setKeep(id, $0) }))
                        Text("Optimize \(Device.name) Storage never removes this frame's download.").font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Delete frame", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                        .disabled(library.active == id || savingPhoto)
                    }
                    .frame(maxWidth: Device.isMac ? 320 : .infinity, alignment: .leading)
                }
                .padding(Device.isMac ? 28 : 18)
                .onAppear {
                    sync.opened(id)
                    settings = frame.settings.editable
                    stockID = frame.stock.id
                }
            }
        }
        .foregroundStyle(paper)
        .background(ink.ignoresSafeArea())
        // Presenting the picture itself; a separate flag could open the cover before the picture was set.
        .fullScreenCover(item: $zoomImage) { image in
            PhotoViewer(url: image.url, inspect: image.url.lastPathComponent == "scan.heic" &&
                        FileManager.default.isReadableFile(atPath: image.url.deletingLastPathComponent().appending(path: "exposure.bin").path) &&
                        library.frames.first(where: { $0.id == id })?.displayedStock.isNeutral == false ? { point in
                inspect = point
                zoomImage = nil
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    microscope = true
                }
            } : nil)
        }
        .navigationTitle("Frame")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let frame = library.frames.first(where: { $0.id == id }) {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Rotate left", systemImage: "rotate.left") { Task { await sync.rotate([id], by: -1) } }
                        .disabled(!library.canRotate(frame) || savingPhoto || sync.state(id) == .downloading)
                    Button("Rotate right", systemImage: "rotate.right") { Task { await sync.rotate([id], by: 1) } }
                        .disabled(!library.canRotate(frame) || savingPhoto || sync.state(id) == .downloading)
                }
            }
        }
        .onAppear { sync.viewing.insert(id) }
        .onDisappear { sync.viewing.remove(id); sync.opened(id) }
        .confirmationDialog("Delete this frame?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            if sync.signedIn && sync.inDrive(id) {
                Button("Delete everywhere", role: .destructive) {
                    dismiss()
                    Task { await sync.deleteEverywhere([id]) }
                }
                if sync.state(id) == .synced {
                    Button("Remove download only") { Task { await sync.removeDownloads([id]) } }
                }
            } else if library.frames.first(where: { $0.id == id })?.driveOnly != true {
                Button("Delete from Silverline", role: .destructive) {
                    do {
                        try library.delete(id)
                        dismiss()
                    } catch { library.notice = error.localizedDescription }
                }
            }
        } message: {
            if sync.signedIn && sync.inDrive(id) {
                Text("Delete everywhere permanently removes the frame from Silverline and its backups from Google Drive.\(Device.isMac ? " An iPhone that still has it downloaded keeps it and backs it up again." : "") Remove download frees its space but keeps it backed up and in the Light Table. Copies saved to Photos stay in Photos.")
            } else {
                Text("This permanently removes the original capture and its developments from Silverline. Copies saved to Photos stay in Photos.")
            }
        }
        .photosPicker(isPresented: $choosingOriginal, selection: $chosenOriginal, matching: .images, photoLibrary: .shared())
        .onChange(of: chosenOriginal) { _, item in
            guard let assetID = item?.itemIdentifier,
                  let frame = library.frames.first(where: { $0.id == id }) else { return }
            chosenOriginal = nil
            Task {
                do { try await PhotosArchive.restoreOriginal(frame, fromAsset: assetID, library: library) }
                catch { library.notice = error.localizedDescription }
            }
        }
    }

    private var pictureHeight: CGFloat { Device.isMac ? 620 : 420 }

    @ViewBuilder private func originalStorage(_ frame: Frame) -> some View {
        if frame.originalMissing == true {
            Button("Choose recovered original", systemImage: "arrow.down.circle") { choosingOriginal = true }
                .disabled(library.photosCheckProgress != nil)
        } else if !frame.originalAvailable && sync.canDownloadFreed(frame) {
            Button("Download original from Google Drive", systemImage: "icloud.and.arrow.down") { Task { await sync.download(id) } }
                .disabled(sync.state(id) == .downloading)
        } else if !frame.originalAvailable {
            Button("Restore original from Photos", systemImage: "arrow.down.circle") { restoreOriginal(frame) }
                .disabled(library.photosCheckProgress != nil)
        } else if frame.originalSavedToPhotos {
            Label("Original saved to Photos", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        } else {
            Button("Save original \(frame.input.fileExtension.uppercased()) to Photos", systemImage: "photo.badge.arrow.down") {
                Task { await PhotosArchive.saveOriginals([frame], library: library) }
            }
            .disabled(library.photosCheckProgress != nil)
        }
    }

    private func restoreOriginal(_ frame: Frame) {
        Task {
            do {
                if try await !PhotosArchive.restoreOriginal(frame, library: library) {
                    library.notice = "The saved original is no longer in Photos. Choose it again, for example after downloading it from your cloud backup."
                    choosingOriginal = true
                }
            } catch { library.notice = error.localizedDescription }
        }
    }

    private func driveOnlyResult(_ frame: Frame) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text((stocks.first(where: { $0.id == frame.displayedStock.id }) ?? frame.displayedStock).name).font(.title.weight(.semibold))
            FrameImage(url: frame.folder(in: library.directory).appending(path: Library.thumbnailName), maxPixels: 900,
                       fallback: frame.input == .video ? "video" : "film", turns: frame.turns)
                .frame(minHeight: 180, maxHeight: pictureHeight)
                .frame(maxWidth: .infinity)
                .background(.black)
            if sync.state(id) == .downloading {
                DownloadProgress(download: sync.downloads[id])
            } else {
                Label("This frame is in Google Drive. Download it to view the full scan, develop or export it.", systemImage: "icloud")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("Download", systemImage: "icloud.and.arrow.down") { Task { await sync.download(id) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(!sync.signedIn)
                if !sync.signedIn { Text("Sign in to Google Drive from the Light Table menu first.").font(.caption).foregroundStyle(.secondary) }
            }
            Text(frame.capture.lens + " · " + frame.date.formatted()).font(.caption).foregroundStyle(.secondary)
            Button("Delete everywhere", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                .disabled(!sync.signedIn || sync.state(id) == .downloading)
        }
        .task { if sync.signedIn { await sync.download(id) } }
    }

    private func archivedResult(_ frame: Frame, run: URL) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            FrameImage(url: run.appending(path: Library.thumbnailName), maxPixels: 900,
                       fallback: frame.input == .video ? "video" : "film", turns: frame.turns)
                .frame(minHeight: 180, maxHeight: pictureHeight)
                .frame(maxWidth: .infinity)
                .background(.black)
            if sync.state(id) == .downloading {
                DownloadProgress(download: sync.downloads[id])
            } else if sync.canDownloadFreed(frame) {
                Label("The full \(frame.input == .video ? "film" : "scan") is in Google Drive.", systemImage: "icloud")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Download", systemImage: "icloud.and.arrow.down") { Task { await sync.download(id) } }
                    .buttonStyle(.bordered)
            } else {
                Label("Only a thumbnail is on this \(Device.name). Redevelop to make the full \(frame.input == .video ? "film" : "scan") again.", systemImage: "photo")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            developmentAction(frame)
        }
    }

    @ViewBuilder private func resolutionDetails(_ frame: Frame) -> some View {
        if frame.input == .video {
            Text("\(frame.input.rawValue) · \((frame.capture.duration ?? 0).formatted(.number.precision(.fractionLength(1)))) s · 24 fps")
                .font(.callout.monospaced())
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(frame.input.rawValue).font(.callout)
                if let width = frame.capture.pixelWidth, let height = frame.capture.pixelHeight,
                   width > 0, height > 0 {
                    LabeledContent("Original capture", value: resolutionLabel(width: width, height: height))
                }
                if let finished = frame.finishedID,
                   let data = try? Data(contentsOf: frame.run(finished, in: library.directory).appending(path: "report.json")),
                   let report = try? JSONDecoder().decode(Report.self, from: data),
                   report.width > 0, report.height > 0 {
                    LabeledContent("Developed scan", value: frame.turns % 2 == 0 ? resolutionLabel(width: report.width, height: report.height)
                        : resolutionLabel(width: report.height, height: report.width))
                    let zoom = report.capture.digitalZoomFactor ?? 1
                    Text(zoom > 1.01
                         ? "3:2 film crop · \(zoom.formatted(.number.precision(.fractionLength(2))))× digital zoom"
                         : "3:2 film crop")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption.monospacedDigit())
        }
    }

    private func resolutionLabel(width: Int, height: Int) -> String {
        let megapixels = Double(width) * Double(height) / 1_000_000
        return "\(width) × \(height) · \(megapixels.formatted(.number.precision(.fractionLength(1)))) MP"
    }

    private func openPhoto(_ url: URL) {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return }
        zoomImage = ZoomImage(url: url)
    }

    private func showsPreview(_ frame: Frame) -> Bool {
        previewing && frame.input == .video && frame.originalAvailable && library.active != id && frame.state != .queued
    }

    /// The first frame on the selected stock. It develops again whenever the stock or settings change.
    private func videoPreview(_ frame: Frame) -> some View {
        let stock = stocks.first(where: { $0.id == stockID }) ?? frame.stock
        // Stabilization isn't previewed, so changing it needs no new picture.
        var shown = settings
        shown.stabilizeVideo = nil
        let request = VideoPreviewRequest(stockID: stock.id, settings: shown, turns: frame.turns)
        let preview = library.videoPreviews[id]
        let current = preview?.request == request
        let url = preview?.url ?? frame.folder(in: library.directory).appending(path: "preview.jpg")
        return VStack(alignment: .leading, spacing: 10) {
            FrameImage(url: url, maxPixels: 1450, turns: frame.turns)
                .frame(minHeight: 180, maxHeight: pictureHeight)
                .frame(maxWidth: .infinity)
                .background(.black)
                .opacity(current ? 1 : 0.5)
                .overlay { if !current && previewError == nil { ProgressView().tint(.white) } }
                .contentShape(Rectangle())
                .onTapGesture { openPhoto(url) }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("First frame preview. Open to zoom.")
            Text(previewError ?? (current ? "First frame on \(stock.name)\(settings.videoStabilizationEnabled ? ", before the stabilization crop" : "")"
                                  : "Developing the first frame…"))
                .font(.caption).foregroundStyle(.secondary)
            developmentAction(frame)
        }
        .task(id: request) {
            previewError = nil
            guard library.videoPreviews[id]?.request != request else { return }
            do {
                // Let a slider settle before developing.
                try await Task.sleep(for: .milliseconds(250))
                try await library.previewVideo(id, stock: stock, request: request)
            } catch {
                if !Task.isCancelled { previewError = "The preview failed: \(error.localizedDescription)" }
            }
        }
    }

    private func videoResult(_ frame: Frame, run: URL) -> some View {
        let film = run.appending(path: "film.mov")
        return VStack(alignment: .leading, spacing: 10) {
            // Rotating edits the film in place, so load it again.
            FilmPlayer(url: film)
                .id(frame.turns)
                .frame(height: Device.isMac ? 520 : 300)
                .background(.black)
            developmentAction(frame)
            Button(frame.savedToPhotos ? "Already saved to Photos" : "Save film to Photos",
                   systemImage: frame.savedToPhotos ? "checkmark.circle" : "photo.badge.arrow.down") {
                saveToPhotos(film, frame: frame, video: true)
            }
            .buttonStyle(.bordered)
            .disabled(savingPhoto || frame.savedToPhotos)
            Menu("Export", systemImage: "square.and.arrow.up") {
                if Device.isMac { Button("Save a copy…") { CopyPanel.save([PhotosExport.named("film.mov", in: run, frame: frame)], library: library) } }
                ShareLink("Developed film (HEVC)", item: PhotosExport.named("film.mov", in: run, frame: frame))
                ShareLink("First frame scan", item: PhotosExport.named("scan.heic", in: run, frame: frame))
                if !frame.displayedStock.isNeutral {
                    ShareLink("First frame negative", item: PhotosExport.named("negative.jpg", in: run, frame: frame))
                }
                ShareLink("Recipe", item: run.appending(path: "recipe.json"))
            }
            .font(.subheadline)
        }
    }

    private func saveToPhotos(_ url: URL, frame: Frame, video: Bool = false) {
        guard !savingPhoto, !frame.savedToPhotos, let run = frame.finishedID else { return }
        savingPhoto = true
        Task {
            defer { savingPhoto = false }
            do {
                let captureDate = frame.input == .video ? frame.date
                    : Developer.captureDate(for: frame, source: frame.original(in: library.directory))
                try await library.withRetainedDevelopment(frame: frame.id, run: run) {
                    try await PhotosExport.save(url, as: ExportIdentity(frame: frame.id, run: run), turns: frame.turns, captureDate: captureDate, video: video)
                }
                do { try library.recordPhotosSave(frame: frame.id, run: run) }
                catch { library.notice = "Saved to Photos, but the saved status could not be recorded: \(error.localizedDescription)" }
            } catch { library.notice = error.localizedDescription }
        }
    }

    private func result(_ frame: Frame, run: URL) -> some View {
        let report = try? JSONDecoder().decode(Report.self, from: Data(contentsOf: run.appending(path: "report.json")))
        let neutral = frame.displayedStock.isNeutral
        let files = FileManager.default
        let hasNegative = !neutral && files.isReadableFile(atPath: run.appending(path: "negative.jpg").path)
        let hasLinear = files.isReadableFile(atPath: run.appending(path: "linear.jpg").path)
        let hasMicroscope = !neutral && files.isReadableFile(atPath: run.appending(path: "exposure.bin").path)
        let views = ["Positive"] + (hasNegative ? ["Negative"] : []) + (hasLinear ? ["Linear", "Compare"] : [])
        let currentView = views.contains(view) ? view : "Positive"
        return VStack(alignment: .leading, spacing: 10) {
            if views.count > 1 {
                Picker("Frame view", selection: Binding(get: { currentView }, set: { view = $0 })) {
                    ForEach(views, id: \.self) { Text($0) }
                }
                .pickerStyle(.segmented)
            }
            if currentView == "Compare" {
                HStack(alignment: .top) {
                    VStack {
                        FrameImage(url: run.appending(path: "linear.jpg"), maxPixels: 720, turns: frame.turns)
                            .onTapGesture { openPhoto(run.appending(path: "linear.jpg")) }
                        Text("Linear preview")
                    }
                    VStack {
                        FrameImage(url: run.appending(path: "scan.heic"), maxPixels: 720, turns: frame.turns)
                            .onTapGesture { openPhoto(run.appending(path: "scan.heic")) }
                        Text("Positive scan")
                    }
                }
                .font(.caption)
            } else {
                let name = currentView == "Negative" ? "negative.jpg" : currentView == "Linear" ? "linear.jpg" : "scan.heic"
                FrameImage(url: run.appending(path: name), maxPixels: Device.isMac ? 2400 : 1450, turns: frame.turns)
                    .frame(maxWidth: Device.isMac ? .infinity : nil, maxHeight: pictureHeight)
                    .overlay(alignment: .bottomTrailing) {
                        Button {
                            openPhoto(run.appending(path: name))
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.subheadline.weight(.semibold))
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.65), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .padding(8)
                        .accessibilityLabel("View full-screen photo")
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { openPhoto(run.appending(path: name)) }
                    .onLongPressGesture {
                        if currentView == "Positive" && hasMicroscope {
                            inspect = CGPoint(x: 0.5, y: 0.5)
                            microscope = true
                        }
                    }
                    .accessibilityLabel("Photo. Open to zoom.")

            }
            developmentAction(frame)
            Button(frame.savedToPhotos ? "Already saved to Photos" : "Save to Photos",
                   systemImage: frame.savedToPhotos ? "checkmark.circle" : "photo.badge.arrow.down") {
                saveToPhotos(run.appending(path: "scan.heic"), frame: frame)
            }
            .buttonStyle(.bordered)
            .disabled(savingPhoto || frame.savedToPhotos)
            HStack {
                if hasMicroscope {
                    Button {
                        inspect = CGPoint(x: 0.5, y: 0.5)
                        microscope = true
                    } label: {
                        Label("Microscope", systemImage: "magnifyingglass")
                    }
                }
                Spacer()
                Menu("Export", systemImage: "square.and.arrow.up") {
                    if Device.isMac {
                        Button("Save a copy…") { CopyPanel.save([PhotosExport.named("scan.heic", in: run, frame: frame)], library: library) }
                        if files.isReadableFile(atPath: run.appending(path: "scan.tiff").path) {
                            Button("Save a TIFF copy…") { CopyPanel.save([PhotosExport.named("scan.tiff", in: run, frame: frame)], library: library) }
                        }
                    }
                    ShareLink("HEIC scan", item: PhotosExport.named("scan.heic", in: run, frame: frame))
                    if files.isReadableFile(atPath: run.appending(path: "scan.jpg").path) {
                        ShareLink("JPEG scan", item: PhotosExport.named("scan.jpg", in: run, frame: frame))
                    }
                    if files.isReadableFile(atPath: run.appending(path: "scan.tiff").path) {
                        ShareLink("TIFF scan", item: PhotosExport.named("scan.tiff", in: run, frame: frame))
                    }
                    if hasNegative { ShareLink("Negative", item: PhotosExport.named("negative.jpg", in: run, frame: frame)) }
                    if files.isReadableFile(atPath: run.appending(path: "recipe.json").path) {
                        ShareLink("Recipe", item: run.appending(path: "recipe.json"))
                    }
                }
            }
            .font(.subheadline)
            .sheet(isPresented: $microscope) {
                if let report, let inspect {
                    Microscope(run: run, report: report, point: inspect)
                        .presentationDetents([.medium, .large])
                }
            }
        }
    }

    private func controls(_ frame: Frame) -> some View {
        let neutral = (stocks.first(where: { $0.id == stockID }) ?? frame.stock).isNeutral
        return VStack(alignment: .leading, spacing: 10) {
            DisclosureGroup("Adjustments", isExpanded: $showingAdjustments) {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Auto exposure", isOn: Binding(
                        get: { settings.autoBalance ?? true }, set: { settings.autoBalance = $0 }))
                    setting("Exposure", value: Binding(get: { settings.brightnessEV ?? 0 },
                            set: { settings.brightnessEV = $0 }), range: -2...2, stride: 0.25, unit: "EV")
                    setting("Contrast", value: Binding(get: { settings.scanContrast ?? 0 },
                            set: { settings.scanContrast = $0 }), range: -0.35...0.35, stride: 0.05, unit: "")
                    setting("Black point", value: Binding(get: { settings.blackPoint ?? 0 },
                            set: { settings.blackPoint = $0 }), range: -1...1, stride: 0.05, unit: "")
                    Text("Left fades blacks, right deepens them.")
                        .font(.caption2).foregroundStyle(.secondary)
                    if frame.input != .heic && frame.input != .chart {
                        setting("Saturation", value: Binding(get: { settings.rawColor ?? SceneDecoder.defaultRawColor },
                                set: { settings.rawColor = $0 }), range: 0...1, stride: 0.05, unit: "")
                    }
                    if [.bayer, .proRAW, .imported, .hdr, .multiple, .video].contains(frame.input) {
                        noiseReductionControl
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            DisclosureGroup("Development", isExpanded: $showingDevelopment) {
                VStack(alignment: .leading, spacing: 10) {
                    if !neutral {
                        Picker("Quality", selection: $settings.quality) {
                            ForEach(Quality.allCases, id: \.self) { Text($0.rawValue) }
                        }
                    }
                    if frame.input != .video {
                        Picker("Scan size", selection: Binding(get: { settings.scanSize ?? ScanSize.defaultSize(for: frame.input) },
                                                               set: { settings.scanSize = $0 })) {
                            ForEach(ScanSize.allCases.filter { $0.supported && ($0 != .full || frame.input == .proRAW || frame.input == .imported) }, id: \.self) { Text($0.name).tag($0) }
                        }
                    }
                    if !neutral {
                        setting("Development time", value: $settings.time, range: 0.5...2, stride: 0.1, unit: "×")
                        Toggle("Continue at serious thermal state", isOn: $settings.overrideThermal)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private func developmentAction(_ frame: Frame) -> some View {
        if library.active == id {
            if let progress = library.progress {
                ProgressBlock(progress: progress)
            }
            Button("Cancel development") { library.cancelActive() }.buttonStyle(.bordered)
        } else if !frame.originalAvailable {
            Text(frame.originalMissing == true ? "The saved scan was recovered from Photos. The original RAW is unavailable." : "The original isn't on this \(Device.name). Download it to develop this frame again.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else if frame.state != .queued {
            let selected = stocks.first(where: { $0.id == stockID }) ?? frame.stock
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 8))
            VStack(alignment: .leading, spacing: 8) {
                layout {
                    Menu {
                        ForEach(stocks) { stock in
                            Button {
                                stockID = stock.id
                            } label: {
                                Text(stock.label)
                                if stock.id == selected.id { Image(systemName: "checkmark") }
                            }
                        }
                    } label: {
                        Label(selected.name, systemImage: "film")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Film stock")
                    .accessibilityValue(selected.name)
                    Button {
                        previewing = false
                        library.enqueue([id], settings: settings, stock: selected)
                    } label: {
                        Text(frame.finishedID == nil ? "Develop frame" : "Redevelop")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                if frame.input == .video {
                    Button(previewing ? "Close preview" : "Preview first frame", systemImage: previewing ? "xmark" : "eye") {
                        previewing.toggle()
                    }
                    .buttonStyle(.bordered)
                    Toggle("Stabilize video", isOn: Binding(
                        get: { settings.videoStabilizationEnabled }, set: { settings.stabilizeVideo = $0 }))
                        .font(.subheadline)
                    if settings.videoStabilizationEnabled {
                        Text("Smooths camera motion with a small crop.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(selected.style)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if frame.state == .paused || (frame.state == .attention && frame.runID != nil) {
                    Button("Resume \((stocks.first(where: { $0.id == frame.stock.id }) ?? frame.stock).name)") { library.enqueue([id]) }.buttonStyle(.bordered)
                }
                if library.paused {
                    Button("Resume development queue") { library.toggleQueue() }
                }
            }
        } else if library.paused {
            Text("Queued. The development queue is paused.").font(.subheadline).foregroundStyle(.secondary)
            Button("Resume development queue") { library.toggleQueue() }.buttonStyle(.bordered)
        } else {
            Text(library.active == nil ? "Queued. Development starts when the current backup operation finishes." : "Queued. Another frame is developing.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func setting(_ name: String, value: Binding<Float>, range: ClosedRange<Float>,
                         stride: Float, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("\(name)  \(value.wrappedValue.formatted(.number.precision(.fractionLength(2)))) \(unit)")
                .font(.caption.monospacedDigit())
            Slider(value: value, in: range, step: stride).accessibilityLabel(name)
        }
    }

    private var noiseReductionControl: some View {
        let strength = settings.noiseReductionStrength ?? RAWNoiseReduction.automatic
        let value = strength == RAWNoiseReduction.automatic ? "Apple default"
            : strength == 0 ? "Off" : strength == 1 ? "Maximum" : "\(Int((strength * 100).rounded()))%"
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("RAW noise reduction")
                Spacer()
                Text(value).foregroundStyle(.secondary)
            }
            .font(.caption.monospacedDigit())
            Slider(value: Binding(get: { strength }, set: { settings.noiseReductionStrength = $0 }),
                   in: 0...1, step: 0.05)
                .accessibilityLabel("RAW noise reduction")
                .accessibilityValue(value)
            HStack {
                Text("Off")
                Spacer()
                Button("Reset to Auto") { settings.noiseReductionStrength = nil }
                    .buttonStyle(.plain)
                    .foregroundStyle(amber)
                    .disabled(strength == RAWNoiseReduction.automatic)
                Spacer()
                Text("Max")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }
}

enum PhotosExport {
    private static let sharing = FileManager.default.temporaryDirectory.appending(path: "Exports", directoryHint: .isDirectory)

    /// Removes the names given to shared files in earlier launches.
    static func clearNamedFiles() { try? FileManager.default.removeItem(at: sharing) }

    /// The same file under a name of its own. Every development is stored as "scan.heic" or
    /// "film.mov", which other apps would see as one repeated photo. This is a second link to
    /// the stored file, so it takes no extra space.
    static func named(_ file: String, in run: URL, frame: Frame) -> URL {
        let url = run.appending(path: file), files = FileManager.default
        guard let id = UUID(uuidString: run.lastPathComponent) else { return url }
        let identity = ExportIdentity(frame: frame.id, run: id)
        let link = sharing.appending(path: identity.filename(for: file, turns: frame.turns))
        func number(_ url: URL) -> Int? { (try? files.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? Int }
        guard let stored = number(url) else { return url }
        if number(link) == stored { return link }
        do {
            try files.createDirectory(at: sharing, withIntermediateDirectories: true)
            try? files.removeItem(at: link)
            try files.linkItem(at: url, to: link)
            return link
        } catch { return url }
    }

    struct CheckSummary: Codable, Sendable {
        var eligible = 0
        var matched = 0
        var checkedResources = 0
        var unreadable = 0
        var limitedAccess = false
        var error: String?
    }

    private struct Candidate: Sendable {
        let frame: UUID
        let run: UUID
        let url: URL
        let captureDate: Date?
        let isVideo: Bool
    }

    @MainActor static func checkPreviousSaves(library: Library) async -> CheckSummary {
        guard library.photosCheckProgress == nil else { return CheckSummary(error: "A Photos check is already running.") }
        library.photosCheckProgress = "Checking previous saves…"
        defer { library.photosCheckProgress = nil }
        let frames = library.frames.filter { $0.finishedID != nil && !$0.savedToPhotos && !$0.driveOnly }
        let directory = library.directory
        var summary = CheckSummary(eligible: frames.count)
        guard !frames.isEmpty else {
            library.notice = "All developed frames are already marked as saved."
            return summary
        }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            summary.error = "Allow Photos access in \(Device.isMac ? "System" : "iPhone") Settings to check previous saves."
            library.notice = summary.error
            return summary
        }
        summary.limitedAccess = status == .limited
        let (matches, checked, unreadable) = await findMatches(frames: frames, directory: directory) { progress in
            await MainActor.run { library.photosCheckProgress = progress }
        }
        summary.checkedResources = checked
        summary.unreadable = unreadable
        for candidate in matches {
            do {
                try library.recordPhotosSave(frame: candidate.frame, run: candidate.run)
                if library.frames.first(where: { $0.id == candidate.frame })?.savedToPhotos == true {
                    summary.matched += 1
                }
            } catch { summary.unreadable += 1 }
        }
        var message = "Marked \(summary.matched) of \(summary.eligible) developed frames as saved to Photos."
        if summary.limitedAccess { message += " Photos access is limited to the selected items." }
        if summary.unreadable > 0 { message += " \(summary.unreadable) files could not be checked." }
        library.notice = message
        return summary
    }

    /// Match exact original resources rather than filenames or capture dates alone.
    /// All digests are calculated on-device; no photo data is exported.
    nonisolated private static func findMatches(frames: [Frame], directory: URL,
                                                progress: @Sendable (String) async -> Void) async -> ([Candidate], Int, Int) {
        var byDigest: [Data: [Candidate]] = [:]
        var candidates: [Candidate] = []
        var unreadable = 0
        for frame in frames {
            guard let run = frame.finishedID else { continue }
            let video = frame.input == .video
            let url = frame.run(run, in: directory).appending(path: video ? "film.mov" : "scan.heic")
            let date = video ? frame.date : Developer.captureDate(for: frame, source: frame.original(in: directory))
            let candidate = Candidate(frame: frame.id, run: run, url: url, captureDate: date, isVideo: video)
            if let digest = try? digestFile(url) {
                byDigest[digest, default: []].append(candidate)
                candidates.append(candidate)
            } else { unreadable += 1 }
        }
        guard !candidates.isEmpty else { return ([], 0, unreadable) }
        // Earlier versions saved every development under the same name.
        let names = Set(["film.mov", "scan.heic"] + candidates.map {
            ExportIdentity(frame: $0.frame, run: $0.run).filename(for: $0.url.lastPathComponent).lowercased()
        })
        let assets = PHAsset.fetchAssets(with: nil)
        var matched: [Candidate] = []
        var checked = 0
        for index in 0..<assets.count {
            if Task.isCancelled || byDigest.isEmpty { break }
            let asset = assets.object(at: index)
            let isVideo = asset.mediaType == .video
            guard isVideo || asset.mediaType == .image else { continue }
            // Scan only resources named like Silverline exports or with the
            // capture date of a candidate. A digest is still required to match.
            let dateMatch = asset.creationDate.map { date in
                candidates.contains { candidate in
                    candidate.isVideo == isVideo && candidate.captureDate.map { abs($0.timeIntervalSince(date)) < 2 } == true
                }
            } ?? false
            for resource in PHAssetResource.assetResources(for: asset) {
                guard resource.type == (isVideo ? .video : .photo) else { continue }
                let name = resource.originalFilename.lowercased()
                guard names.contains(name) || dateMatch else { continue }
                checked += 1
                if checked == 1 || checked.isMultiple(of: 5) {
                    await progress("Checking Photos · \(checked) files · \(matched.count) found")
                }
                do {
                    let digest = try await digestResource(resource)
                    if let matches = byDigest.removeValue(forKey: digest) { matched.append(contentsOf: matches) }
                } catch { unreadable += 1 }
            }
        }
        return (matched, checked, unreadable)
    }

    nonisolated private static func digestFile(_ url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty { digest.update(data: chunk) }
        return Data(digest.finalize())
    }

    private final class ResourceDigest: @unchecked Sendable {
        private let lock = NSLock()
        private var digest = SHA256()
        func update(_ data: Data) { lock.lock(); digest.update(data: data); lock.unlock() }
        func finish() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return Data(digest.finalize())
        }
    }

    nonisolated private static func digestResource(_ resource: PHAssetResource) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            let digest = ResourceDigest()
            PHAssetResourceManager.default().requestData(for: resource, options: options) { data in
                digest.update(data)
            } completionHandler: { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: digest.finish()) }
            }
        }
    }

    nonisolated static func save(_ url: URL, as identity: ExportIdentity, turns: Int = 0, captureDate: Date? = nil, video: Bool = false) async throws {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw FilmError.message("This scan file is unavailable. Redevelop the frame before saving it.")
        }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw FilmError.message("Allow Silverline to add photos in \(Device.isMac ? "System" : "iPhone") Settings.")
        }
        // PhotoKit invokes this block on its own queue.
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            let request = PHAssetCreationRequest.forAsset()
            if let captureDate { request.creationDate = captureDate }
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = identity.filename(for: url.lastPathComponent, turns: turns)
            request.addResource(with: video ? .video : .photo, fileURL: url, options: options)
        }
    }
}

private struct FilmPlayer: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .onAppear { if player == nil { player = AVPlayer(url: url) } }
            .onChange(of: url) { player = AVPlayer(url: url) }
            .onDisappear { player?.pause() }
            .accessibilityLabel("Developed film")
    }
}

private struct Microscope: View {
    let run: URL
    let report: Report
    let point: CGPoint
    @State private var layer = 0
    @State private var mode = "Dye"
    @State private var population = "Both"
    @State private var sites: [CrystalGrid.Site] = []
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Grain microscope").font(.title.weight(.semibold))
            if !report.stock.silver {
                Picker("Layer", selection: $layer) {
                    Text("Red").tag(0)
                    Text("Green").tag(1)
                    Text("Blue").tag(2)
                }
                .pickerStyle(.segmented)
            }
            Picker("Structure", selection: $mode) {
                ForEach(["Crystals", "Latent", "Silver", "Dye", "Density"], id: \.self) { Text($0) }
            }
            .pickerStyle(.segmented)
            if report.engine >= 5 {
                Picker("Crystal population", selection: $population) {
                    ForEach(["Both", "Fast", "Slow"], id: \.self) { Text($0) }
                }
                .pickerStyle(.segmented)
            }
            if failed { Text("The emulsion exposure checkpoint is unavailable.").font(.caption) }
            Canvas { context, size in
                let color: Color = report.stock.silver ? .white : [.cyan, .pink, .yellow][layer]
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                for site in sites {
                    if (population == "Fast" && !site.fast) || (population == "Slow" && site.fast) { continue }
                    if mode == "Latent" && !site.latent { continue }
                    if ["Silver", "Dye", "Density"].contains(mode) && !site.developed { continue }
                    let diameter: CGFloat
                    if report.engine >= 5 {
                        let pitch = 36_000 / Double(max(1, max(report.width, report.height)))
                        let isCloud = mode == "Dye" || mode == "Density"
                        let radius = isCloud ? report.stock.cloudRadiusMicrons
                            : report.stock.cloudRadiusMicrons / (report.stock.silver ? 1 : 2.8)
                        diameter = max(0.7, 2 * CGFloat(radius * sqrt(site.area)) / pitch * size.height)
                    } else {
                        diameter = CGFloat(sqrt(site.area)) * (mode == "Crystals" ? 1.7 : mode == "Silver" ? 2 : 4.5)
                    }
                    let x = (size.width - size.height) / 2 + CGFloat(site.x) * size.height
                    let y = CGFloat(site.y) * size.height
                    let dot = CGRect(x: x - diameter / 2, y: y - diameter / 2, width: diameter, height: diameter)
                    let fill = mode == "Dye" || mode == "Density" ? color : .white
                    let opacity = mode == "Density" ? 0.18 : mode == "Dye" ? 0.42 : 0.75
                    context.fill(Path(ellipseIn: dot), with: .color(fill.opacity(opacity)))
                }
                var scale = Path()
                scale.move(to: CGPoint(x: center.x, y: size.height - 8))
                scale.addLine(to: CGPoint(x: center.x + size.height / 4, y: size.height - 8))
                context.stroke(scale, with: .color(paper), lineWidth: 2)
            }
            .background(.black)
            let microns = 36_000 / Double(max(1, max(report.width, report.height))) / 4
            Text("Scale bar  \(microns.formatted(.number.precision(.fractionLength(1)))) µm · \(report.settings.quality.rawValue) · \(sites.count) modeled sites")
                .font(.caption)
        }
        .padding(20)
        .background(ink.ignoresSafeArea())
        .foregroundStyle(paper)
        .task(id: layer) { load() }
    }

    private func load() {
        let width = report.width
        let height = report.height
        guard width > 0, height > 0 else { failed = true; return }
        let x = min(width - 1, max(0, Int(point.x * Double(width))))
        let y = min(height - 1, max(0, Int(point.y * Double(height))))
        do {
            let file = try FileHandle(forReadingFrom: run.appending(path: "exposure.bin"))
            defer { try? file.close() }
            try file.seek(toOffset: UInt64((y * width + x) * 8 + layer * 2))
            guard let bytes = try file.read(upToCount: 2), bytes.count == 2 else { failed = true; return }
            let bits = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
            let grid = CrystalGrid(width: width, height: height, stock: report.stock,
                                   seed: report.seed, settings: report.settings, revision: report.engine)
            sites = grid.sites(x: x, y: y, layer: layer, exposure: Float(Float16(bitPattern: bits)))
            failed = false
        } catch { failed = true }
    }
}

#if DEBUG
/// Records and develops a short Bayer clip on device, logging each step to the fixture library.
@MainActor private struct VideoSelfTest {
    let library: Library
    let camera: Camera
    let stocks: [Stock]

    func run() async {
        var log: [String: Any] = ["started": Date().ISO8601Format()]
        let url = library.directory.appending(path: "video-selftest.json")
        func note(_ key: String, _ value: Any) {
            log[key] = value
            if let data = try? JSONSerialization.data(withJSONObject: log, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: url, options: .atomic)
            }
        }
        do {
            for _ in 0..<100 where camera.input == nil || camera.busy { try await Task.sleep(for: .milliseconds(100)) }
            note("photoInput", camera.input?.rawValue ?? "none")
            guard camera.input == .bayer else { throw FilmError.message("Bayer still capture is unavailable.") }
            let stills = try await camera.capture(useBracket: false)
            guard let still = stills.first else { throw FilmError.message("No Bayer reference.") }
            try still.data.write(to: library.directory.appending(path: "reference.dng"))
            note("reference", (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(still.info))) ?? [:])
            // Unattended: never block on the microphone prompt.
            await camera.chooseMode(.video, requestMicrophone: false)
            note("videoInput", camera.input?.rawValue ?? "none")
            note("status", camera.status)
            note("supportsVideo", camera.supportsVideo)
            guard camera.input == .video else { throw FilmError.message("Video mode did not start: \(camera.status)") }
            try await Task.sleep(for: .seconds(1.5))
            while camera.preparingVideo { try await Task.sleep(for: .milliseconds(100)) }
            try await camera.startRecording(in: library.prepareRecordingDirectory())
            note("recording", "started")
            try await Task.sleep(for: .seconds(3))
            let recording = try await camera.stopRecording()
            let encoder = JSONEncoder()
            note("recipe", (try? JSONSerialization.jsonObject(with: encoder.encode(recording.recipe))) ?? [:])
            note("movieBytes", (try? recording.movie.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)
            let preview = await LogVideoDecoder.poster(movie: recording.movie, recipe: recording.recipe, zoom: 1)
            note("previewBytes", preview?.count ?? 0)
            guard let stock = stocks.first(where: { $0.id == "daybreak" }) ?? stocks.first else { throw FilmError.message("No stock.") }
            let frame = try library.adoptVideo(recording, preview: preview, stock: stock)
            note("frame", frame.id.uuidString)
            await camera.chooseMode(.photo)
            camera.hardware.stop()
            let began = Date()
            var settings = frame.settings
            if CommandLine.arguments.contains("--stabilize-video") { settings.stabilizeVideo = true }
            library.enqueue([frame.id], settings: settings)
            while true {
                try await Task.sleep(for: .milliseconds(500))
                guard let current = library.frames.first(where: { $0.id == frame.id }) else { throw FilmError.message("Frame vanished.") }
                if let progress = library.progress { note("progress", "\(progress.stage) \(progress.tiles)/\(progress.total)") }
                if current.state == .developed {
                    note("developSeconds", Date().timeIntervalSince(began))
                    if let run = current.finishedID {
                        note("run", run.uuidString)
                        let report = current.run(run, in: library.directory).appending(path: "report.json")
                        note("report", (try? JSONSerialization.jsonObject(with: Data(contentsOf: report))) ?? [:])
                    }
                    break
                }
                if current.state == .attention || current.state == .paused {
                    throw FilmError.message("Development stopped: \(current.state.rawValue) \(current.error ?? "")")
                }
            }
            note("result", "passed")
        } catch {
            note("result", "failed: \(error.localizedDescription)")
        }
        note("finished", Date().ISO8601Format())
    }
}
#endif

/// How much of a frame has arrived from Google Drive.
private struct DownloadProgress: View {
    let download: DriveSync.Download?

    var body: some View {
        if let download, download.total > 0 {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: Double(min(download.received, download.total)), total: Double(download.total))
                Text("Downloading from Google Drive · \(download.received.formatted(.byteCount(style: .file))) of \(download.total.formatted(.byteCount(style: .file)))")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        } else {
            HStack { ProgressView(); Text("Downloading from Google Drive…") }
        }
    }
}
