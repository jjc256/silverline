@preconcurrency import AVFoundation
import Foundation
@preconcurrency import CoreMotion
import ImageIO
import Observation
import UIKit

enum MeteringMode: String, CaseIterable, Identifiable, Sendable {
    case matrix = "Matrix", center = "Center-weighted", spot = "Spot"
    var id: Self { self }
    var icon: String {
        switch self {
        case .matrix: "rectangle.split.3x3"
        case .center: "circle.circle"
        case .spot: "scope"
        }
    }
}

struct Lens: Identifiable, Sendable {
    let id, name: String
    let front: Bool
    let opticalZoom: CGFloat
}

enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case photo = "Photo", video = "Video"
    var id: Self { self }
}

struct Shot: Sendable {
    let data: Data
    let preview: Data?
    let input: Input
    let info: CaptureInfo
}

@MainActor @Observable final class Camera {
    let hardware = CameraHardware()
    var lenses: [Lens] = []
    var selected = ""
    var zoom: CGFloat = 1
    private var zooming = false

    var rearLenses: [Lens] { lenses.filter { !$0.front }.sorted { $0.opticalZoom < $1.opticalZoom } }
    var isFront: Bool { lenses.first { $0.id == selected }?.front == true }
    private var opticalZoom: CGFloat { lenses.first { $0.id == selected }?.opticalZoom ?? 1 }
    /// A recording stays on the lens it started with, so it can't zoom out past that lens.
    var minimumZoom: CGFloat { isFront ? 1 : recording ? opticalZoom : rearLenses.first?.opticalZoom ?? 1 }
    var maximumZoom: CGFloat {
        if isFront { return 3 }
        // Far enough to reach the next lens's view, which the recording can't switch to.
        if recording { return max(zoom, opticalZoom * 3, rearLenses.first { $0.opticalZoom > opticalZoom }?.opticalZoom ?? 1) }
        return max(3, (rearLenses.last?.opticalZoom ?? 1) * 3)
    }
    var canAdjustZoom: Bool { input != nil && (!busy || zooming) }
    var zoomDetents: [CGFloat] {
        var levels = isFront ? [CGFloat(1)] : rearLenses.map(\.opticalZoom)
        if !isFront, minimumZoom <= 2, maximumZoom >= 2,
           !levels.contains(where: { abs($0 - 2) < 0.05 }) {
            levels.append(2)
        }
        return levels.filter { !recording || ($0 >= minimumZoom - 0.001 && $0 <= maximumZoom + 0.001) }.sorted()
    }
    var cropFactor: CGFloat {
        max(1, zoom / opticalZoom)
    }

    func setZoom(_ requested: CGFloat) async {
        guard input != nil, (!busy || zooming), requested.isFinite else { return }
        zoom = min(maximumZoom, max(minimumZoom, requested))
        hardware.setMeterCrop(cropFactor)
        if recording {
            hardware.setVideoZoom(cropFactor)
            return
        }
        guard !isFront, !zooming else { return }
        zooming = true
        defer { zooming = false }
        while let target = rearLenses.last(where: { $0.opticalZoom <= zoom }),
              target.id != selected {
            await select(target.id, retainZoom: true)
            guard input != nil else { break }
        }
    }
    var input: Input?
    var status = "Starting camera…"
    var busy = false
    var bias: Float = 0
    var fallbackAllowed = false
    var histogram: [Double] = []
    var metering = MeteringMode.matrix
    var exposureLocked = false
    var bracket: Float = 0
    var supportsBracket = false
    var supportsProRAW = false
    private(set) var preferProRAW = false
    private(set) var mode = CaptureMode.photo
    var supportsVideo = false
    /// False until the video encoder has opened once, which can take several seconds after launch.
    private(set) var videoReady = false
    var preparingVideo: Bool { mode == .video && input == .video && !videoReady }
    /// Whether video can be recorded once any brief camera work finishes. The record button is gray until then.
    var videoAvailableNow: Bool { input == .video && videoReady }
    private(set) var recordingStarted: Date?
    var recording: Bool { recordingStarted != nil }
    var meterReading: Int?
    private var captureRotation: AVCaptureDevice.RotationCoordinator?
    private var spotPoint = CGPoint(x: 0.5, y: 0.5)

    func configureMeter(manual: Bool) {
        guard !recording else { return }
        hardware.setMeter(metering, point: spotPoint, enabled: !manual)
    }

    func aim(_ point: CGPoint, manual: Bool) {
        guard !busy, !recording, !manual else { return }
        spotPoint = point
        hardware.focus(point)
        configureMeter(manual: manual)
    }

    func toggleExposureLock() {
        guard !busy, !recording else { return }
        Task { exposureLocked = await hardware.setExposureLock(!exposureLocked) }
    }

    var canCapture: Bool {
        guard !busy, !zooming, let input else { return false }
        if mode == .video { return videoAvailableNow }
        return input == .bayer || (input == .proRAW && preferProRAW) || fallbackAllowed
    }

    func start() async {
        lenses = hardware.lenses()
        guard let lens = lenses.first(where: { $0.name == "Wide" }) ?? lenses.first else {
            status = "No camera is available on this device."
            return
        }
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            status = "Camera access is off. You can enable it in Settings."
            return
        }
        await select(selected.isEmpty ? lens.id : selected, retainZoom: !selected.isEmpty)
    }

    func select(_ id: String, retainZoom: Bool = false) async {
        guard !busy, !recording else { return }
        busy = true
        defer { busy = false }
        do {
            input = try await hardware.configure(id: id, preferProRAW: preferProRAW, video: mode == .video)
            selected = id
            if input == .video, !videoReady {
                Task {
                    await hardware.encoderReady()
                    videoReady = true
                }
            }
            if !retainZoom { zoom = lenses.first { $0.id == id }?.opticalZoom ?? 1 }
            hardware.setMeterCrop(cropFactor)
            captureRotation = hardware.captureDevice(id: id).map {
                AVCaptureDevice.RotationCoordinator(device: $0, previewLayer: nil)
            }
            exposureLocked = false
            let proRAW = await hardware.proRAWAvailable()
            supportsProRAW = mode == .photo && proRAW
            supportsVideo = hardware.videoAvailable(id: id)
            supportsBracket = await hardware.bracketAvailable()
            if !supportsBracket { bracket = 0 }
            // Choosing the selfie camera explicitly opts into its labeled processed capture when RAW is unavailable.
            fallbackAllowed = lenses.first(where: { $0.id == id })?.front == true
            status = input == .video ? "Bayer video · 24 fps log" : input == .bayer ? "Bayer RAW" : input == .proRAW && preferProRAW ? "Apple ProRAW · up to 48 MP" : "This lens and capture format do not expose Bayer RAW."
        } catch {
            input = nil
            status = error.localizedDescription
        }
    }

    func chooseMode(_ next: CaptureMode, requestMicrophone: Bool = true) async {
        guard !busy, !recording, next != mode, !selected.isEmpty else { return }
        if next == .video, requestMicrophone, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            busy = true
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            busy = false
        }
        mode = next
        if next == .video, isFront, !hardware.videoAvailable(id: selected), let wide = rearLenses.first(where: { $0.name == "Wide" }) ?? rearLenses.first {
            await select(wide.id)
        } else {
            await select(selected, retainZoom: true)
        }
    }

    /// Starts a Bayer video recording into `folder`. Exposure and white balance lock until it stops.
    func startRecording(in folder: URL) async throws {
        guard mode == .video, input == .video, canCapture, let captureRotation else {
            throw FilmError.message("Select a camera that provides Bayer video.")
        }
        busy = true
        defer { busy = false }
        let take = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: take, withIntermediateDirectories: true)
        let movie = take.appending(path: "Original.mov")
        try await hardware.startVideo(url: movie, rotation: captureRotation.videoRotationAngleForHorizonLevelCapture,
                                      cropFactor: cropFactor, bias: bias)
        recordingStarted = Date()
    }

    func stopRecording() async throws -> Recording {
        guard recording, !busy else { throw FilmError.message("No recording is in progress.") }
        busy = true
        defer {
            busy = false
            recordingStarted = nil
        }
        return try await hardware.stopVideo()
    }

    func chooseProRAW(_ enabled: Bool) async {
        guard !busy, !recording, !selected.isEmpty else { return }
        preferProRAW = enabled
        await select(selected, retainZoom: true)
    }

    func capture(useBracket: Bool) async throws -> [Shot] {
        guard let input, canCapture else {
            throw FilmError.message("Select an available capture format.")
        }
        busy = true
        defer { busy = false }
        guard let captureRotation else { throw FilmError.message("The camera orientation is unavailable.") }
        return try await hardware.capture(bias: bias, expected: input, bracket: useBracket ? bracket : 0,
                                          rotationAngle: captureRotation.videoRotationAngleForHorizonLevelCapture, cropFactor: cropFactor)
    }

    func refreshHistogram() async {
        let (bins, reading) = await hardware.readHistogram()
        histogram = bins
        meterReading = reading
    }
}

final class CameraHardware: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                            AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "silverline.capture", qos: .userInitiated)
    private let output = AVCapturePhotoOutput()
    private let meter = AVCaptureVideoDataOutput()
    private var bins: [Double] = []
    private var mode = MeteringMode.matrix
    private var spot = CGPoint(x: 0.5, y: 0.5)
    private var meteringEnabled = true
    private var meterCrop: CGFloat = 1
    private var userBias: Float = 0
    private var correction: Float = 0
    private var lastMeterUpdate: CFTimeInterval = 0
    private var reading: Int?
    private var device: AVCaptureDevice?
    private var pending: [Int64: PhotoReceiver] = [:]
    private var preferProRAW = false
    // Video (configured on `queue`, frames handled on `videoQueue`).
    private let rawVideo = AVCaptureVideoDataOutput()
    private let audioData = AVCaptureAudioDataOutput()
    private let videoQueue = DispatchQueue(label: "silverline.video", qos: .userInitiated)
    private var videoMode = false
    private var videoTarget: URL?
    private var videoRotation: Double = 0
    /// Selfies are shown and developed as a mirror image, for video and photos alike.
    private var videoMirrored = false
    private var videoInfo = CaptureInfo()
    private var videoWriter: BayerVideoWriter?
    private var videoEncoder: BayerBinningEncoder?
    private var videoRecipe: VideoRecipe?
    private var videoError: (any Error)?
    private var droppedFrames = 0
    private var lateFrames = 0
    private var videoRecipeRowBytes: Int?
    private var videoSensorSize: (width: Int, height: Int)?
    /// The graded viewfinder image for Bayer video.
    let bayerPreview = BayerPreview()
    private var videoDrops: [(time: CMTime, reason: String)] = []
    private let videoMotion = VideoMotionRecorder()
    private var videoFieldOfView: Double = 0
    private var videoFirstHostTime: Double?
    /// The zoom asked for, the zoom the latest frame reached, and the changes recorded so far.
    private var videoZoomTarget = 1.0, videoZoom = 1.0
    private var videoZooms: [VideoZoom] = []
    /// Capture time at which the encoder was ready. Older queued frames are not part of the take.
    private var videoStart = CMTime.invalid
    private var encoderWarmed = false
    private let encoderWarming = DispatchGroup()

    private func devices() -> [AVCaptureDevice] {
        let rear = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera,
                                                                  .builtInTelephotoCamera], mediaType: .video, position: .back).devices
        // The same front camera appears under several device types. On iPhone 17 Pro only
        // the ultra-wide one (the full square sensor) offers Bayer stills and video.
        let square = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .front)
            .flatMap { Self.bayerVideoFormat($0) == nil ? nil : $0 }
        let front = square ?? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        return rear + (front.map { [$0] } ?? [])
    }

    func captureDevice(id: String) -> AVCaptureDevice? {
        devices().first { $0.uniqueID == id }
    }

    func lenses() -> [Lens] {
        let physical = devices()
        // Read the manufacturer's optical switch points from the virtual
        // camera, but capture from each constituent directly to retain Bayer RAW.
        let virtual = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back)
        var optical: [String: CGFloat] = [:]
        if let virtual {
            let stops = [CGFloat(1)] + virtual.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
            if let wideIndex = virtual.constituentDevices.firstIndex(where: { $0.deviceType == .builtInWideAngleCamera }),
               stops.indices.contains(wideIndex) {
                for (device, stop) in zip(virtual.constituentDevices, stops) {
                    optical[device.uniqueID] = stop / stops[wideIndex]
                }
            }
        }
        let wide = physical.first { $0.position == .back && $0.deviceType == .builtInWideAngleCamera }
        let wideFOV = Double(wide?.activeFormat.videoFieldOfView ?? 0)
        return physical.map { device in
            let name = switch device.deviceType {
            case .builtInUltraWideCamera: "Ultra Wide"
            case .builtInTelephotoCamera: "Telephoto"
            default: "Wide"
            }
            let front = device.position == .front
            let fov = Double(device.activeFormat.videoFieldOfView)
            let nominal = device.deviceType == .builtInUltraWideCamera ? 0.5 : device.deviceType == .builtInTelephotoCamera ? 3.0 : 1.0
            let estimated = wideFOV > 0 && fov > 0
                ? (tan(wideFOV * .pi / 360) / tan(fov * .pi / 360) * 10).rounded() / 10 : nominal
            let factor = front || device.deviceType == .builtInWideAngleCamera ? 1 : optical[device.uniqueID] ?? CGFloat(estimated)
            return Lens(id: device.uniqueID, name: front ? "Selfie" : name, front: front, opticalZoom: factor)
        }
    }

    /// The camera's largest packed Bayer video format that runs at 24 fps. The square front
    /// sensor lists each size in both directions; the wider one runs along the phone's long side.
    static func bayerVideoFormat(_ camera: AVCaptureDevice) -> AVCaptureDevice.Format? {
        camera.formats.filter { format in
            CMFormatDescriptionGetMediaSubType(format.formatDescription) == VideoLog.bayerPixelFormat
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= VideoLog.frameRate && $0.maxFrameRate >= VideoLog.frameRate }
        }.max { a, b in
            let x = CMVideoFormatDescriptionGetDimensions(a.formatDescription), y = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            let areas = (Int(x.width) * Int(x.height), Int(y.width) * Int(y.height))
            return areas.0 == areas.1 ? x.width < y.width : areas.0 < areas.1
        }
    }

    func videoAvailable(id: String) -> Bool {
        guard let camera = captureDevice(id: id) else { return false }
        return Self.bayerVideoFormat(camera) != nil
    }

    func configure(id: String, preferProRAW: Bool, video: Bool = false) async throws -> Input {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let format = video ? try self.configureVideoOnQueue(id: id)
                        : try self.configureOnQueue(id: id, preferProRAW: preferProRAW)
                    continuation.resume(returning: format)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func configureOnQueue(id: String, preferProRAW: Bool) throws -> Input {
        if session.isRunning { session.stopRunning() }
        bins = []
        reading = nil
        correction = 0
        guard let camera = captureDevice(id: id) else {
            throw FilmError.message("The selected lens is unavailable.")
        }
        let input = try AVCaptureDeviceInput(device: camera)
        session.beginConfiguration()
        do {
            defer { session.commitConfiguration() }
            for oldInput in session.inputs { session.removeInput(oldInput) }
            if session.outputs.contains(rawVideo) { session.removeOutput(rawVideo) }
            if session.outputs.contains(audioData) { session.removeOutput(audioData) }
            videoMode = false
            videoQueue.async { self.bayerPreview.clear() }
            videoMotion.idle()
            session.sessionPreset = .photo
            guard session.canAddInput(input) else { throw FilmError.message("Could not open this lens.") }
            session.addInput(input)
            if !session.outputs.contains(output) {
                guard session.canAddOutput(output) else { throw FilmError.message("Photo capture is unavailable.") }
                session.addOutput(output)
            }
            if output.isAppleProRAWSupported { output.isAppleProRAWEnabled = camera.position == .back }
            self.preferProRAW = preferProRAW && camera.position == .back && output.isAppleProRAWSupported
            if !session.outputs.contains(meter), session.canAddOutput(meter) {
                meter.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
                meter.alwaysDiscardsLateVideoFrames = true
                meter.setSampleBufferDelegate(self, queue: queue)
                session.addOutput(meter)
            }
            // The front sensor is upright in portrait, but this output turns it sideways by default.
            if camera.position == .front, let connection = meter.connection(with: .video), connection.isVideoRotationAngleSupported(0) {
                connection.videoRotationAngle = 0
            }
            if let dimensions = camera.activeFormat.supportedMaxPhotoDimensions.max(by: {
                Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
            }), self.preferProRAW {
                output.maxPhotoDimensions = dimensions
            }
            output.maxPhotoQualityPrioritization = .quality
            try camera.lockForConfiguration()
            // Video's shutter limit must not reach photos.
            camera.activeMaxExposureDuration = .invalid
            camera.videoZoomFactor = max(camera.minAvailableVideoZoomFactor, 1)
            camera.unlockForConfiguration()
            device = camera
        }
        session.startRunning()
        guard session.isRunning else { throw FilmError.message("The capture session did not start.") }
        if self.preferProRAW, let pixel = output.availableRawPhotoPixelFormatTypes.first(where: AVCapturePhotoOutput.isAppleProRAWPixelFormat) {
            let prepared = AVCapturePhotoSettings(rawPixelFormatType: pixel)
            prepared.maxPhotoDimensions = output.maxPhotoDimensions
            prepared.photoQualityPrioritization = .quality
            output.setPreparedPhotoSettingsArray([prepared], completionHandler: nil)
        }
        return bestFormat().0
    }

    private func configureVideoOnQueue(id: String) throws -> Input {
        if session.isRunning { session.stopRunning() }
        bins = []
        reading = nil
        correction = 0
        guard let camera = captureDevice(id: id), let format = Self.bayerVideoFormat(camera) else {
            throw FilmError.message("This camera does not offer Bayer video.")
        }
        let input = try AVCaptureDeviceInput(device: camera)
        session.beginConfiguration()
        do {
            defer { session.commitConfiguration() }
            for oldInput in session.inputs { session.removeInput(oldInput) }
            if session.outputs.contains(output) { session.removeOutput(output) }
            if session.outputs.contains(meter) { session.removeOutput(meter) }
            guard session.canAddInput(input) else { throw FilmError.message("Could not open this lens.") }
            session.addInput(input)
            try camera.lockForConfiguration()
            camera.activeFormat = format
            let frame = CMTime(value: 1, timescale: CMTimeScale(VideoLog.frameRate))
            camera.activeVideoMinFrameDuration = frame
            camera.activeVideoMaxFrameDuration = frame
            limitShutter(camera, to: VideoShutter.usual)
            camera.videoZoomFactor = max(camera.minAvailableVideoZoomFactor, 1)
            camera.unlockForConfiguration()
            if !session.outputs.contains(rawVideo) {
                guard session.canAddOutput(rawVideo) else { throw FilmError.message("Bayer video output is unavailable.") }
                session.addOutput(rawVideo)
                // Let the camera queue frames through a brief stall instead of discarding them.
                rawVideo.alwaysDiscardsLateVideoFrames = false
                rawVideo.setSampleBufferDelegate(self, queue: videoQueue)
            }
            guard rawVideo.availableVideoPixelFormatTypes.contains(VideoLog.bayerPixelFormat) else {
                throw FilmError.message("This lens does not deliver Bayer video frames.")
            }
            rawVideo.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: VideoLog.bayerPixelFormat]
            // RAW buffers are never rotated; the recipe records the upright angle instead.
            if let connection = rawVideo.connection(with: .video), connection.isVideoRotationAngleSupported(0) {
                connection.videoRotationAngle = 0
            }
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
               let microphone = AVCaptureDevice.default(for: .audio),
               let audioInput = try? AVCaptureDeviceInput(device: microphone), session.canAddInput(audioInput) {
                session.addInput(audioInput)
                if !session.outputs.contains(audioData), session.canAddOutput(audioData) {
                    session.addOutput(audioData)
                    audioData.setSampleBufferDelegate(self, queue: videoQueue)
                }
            }
            device = camera
            videoMode = true
            let mirrored = camera.position == .front
            videoQueue.async { self.videoMirrored = mirrored }
            videoMotion.warm()
            warmEncoder()
        }
        session.startRunning()
        guard session.isRunning else { throw FilmError.message("The capture session did not start.") }
        return .video
    }

    /// The first encoder a launch opens can take about five seconds. Open a throwaway one
    /// as video mode starts, away from the queue that receives frames.
    private func warmEncoder() {
        guard !encoderWarmed else { return }
        encoderWarmed = true
        let audio = videoAudioSettings()
        encoderWarming.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { self.encoderWarming.leave() }
            let url = FileManager.default.temporaryDirectory.appending(path: "warm-\(UUID().uuidString).mov")
            if let writer = try? BayerVideoWriter(url: url, width: 2112, height: 1188, audioSettings: audio) {
                try? writer.prepare()
                writer.cancel()
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Returns once the encoder has opened, however long that takes. If opening it failed,
    /// this still returns, and starting a recording reports the error.
    func encoderReady() async {
        await withCheckedContinuation { continuation in
            encoderWarming.notify(queue: .global(qos: .userInitiated)) { continuation.resume() }
        }
    }

    func startVideo(url: URL, rotation: CGFloat, cropFactor: CGFloat, bias: Float) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                guard self.videoMode, self.session.isRunning, let device = self.device else {
                    continuation.resume(throwing: FilmError.message("Start the camera in video mode before recording."))
                    return
                }
                // Lock exposure and white balance so every frame shares one sensor calibration.
                guard (try? device.lockForConfiguration()) != nil else {
                    continuation.resume(throwing: FilmError.message("Could not lock video exposure."))
                    return
                }
                do {
                    if device.isExposureModeSupported(.locked), device.exposureMode != .custom { device.exposureMode = .locked }
                    if device.isWhiteBalanceModeSupported(.locked) {
                        let gains = device.deviceWhiteBalanceGains, limit = device.maxWhiteBalanceGain
                        device.setWhiteBalanceModeLocked(with: .init(redGain: min(limit, max(1, gains.redGain)),
                                                                     greenGain: min(limit, max(1, gains.greenGain)),
                                                                     blueGain: min(limit, max(1, gains.blueGain))))
                    }
                    device.unlockForConfiguration()
                }
                let gains = device.deviceWhiteBalanceGains
                var info = CaptureInfo(lens: device.localizedName, iso: Double(device.iso),
                                       seconds: CMTimeGetSeconds(device.exposureDuration),
                                       aperture: Double(device.lensAperture), focus: device.lensPosition,
                                       whiteBalance: [gains.redGain, gains.greenGain, gains.blueGain],
                                       device: Self.modelIdentifier(), bias: bias)
                info.meteringMode = self.mode.rawValue
                if cropFactor > 1 { info.digitalZoomFactor = Double(cropFactor) }
                let fieldOfView = Double(device.activeFormat.videoFieldOfView)
                self.videoQueue.async {
                    self.videoMotion.start()
                    self.videoFieldOfView = fieldOfView
                    self.videoFirstHostTime = nil
                    self.videoZoomTarget = max(1, Double(cropFactor))
                    self.videoZoom = self.videoZoomTarget
                    self.videoZooms = []
                    self.videoRotation = Double(rotation)
                    self.videoInfo = info
                    self.videoWriter = nil
                    self.videoRecipe = nil
                    self.videoError = nil
                    self.droppedFrames = 0
                    self.lateFrames = 0
                    self.videoDrops = []
                    // Start the encoder before accepting frames, so the first one doesn't hold up the next.
                    if let sensor = self.videoSensorSize {
                        let size = VideoRecipe.encodedSize(sensorWidth: sensor.width, sensorHeight: sensor.height)
                        do {
                            let writer = try BayerVideoWriter(url: url, width: size.width, height: size.height, audioSettings: self.videoAudioSettings())
                            try writer.prepare()
                            self.videoWriter = writer
                        } catch {
                            _ = self.videoMotion.stop(relativeTo: nil, fieldOfView: 0)
                            try? FileManager.default.removeItem(at: url)
                            continuation.resume(throwing: error)
                            return
                        }
                    }
                    self.videoStart = CMClockGetTime(self.session.synchronizationClock ?? CMClockGetHostTimeClock())
                    self.videoTarget = url
                    continuation.resume()
                }
            }
        }
    }

    /// Zooms the recording in progress. The crop is applied when the video is developed.
    func setVideoZoom(_ factor: CGFloat) {
        videoQueue.async { self.videoZoomTarget = max(1, Double(factor)) }
    }

    func stopVideo() async throws -> Recording {
        let (writer, target, recipe, info, error, dropped, drops, motion, zooms) = await withCheckedContinuation { continuation in
            videoQueue.async {
                let motion = self.videoMotion.stop(relativeTo: self.videoFirstHostTime, fieldOfView: self.videoFieldOfView)
                let result = (self.videoWriter, self.videoTarget, self.videoRecipe, self.videoInfo, self.videoError,
                              self.droppedFrames + self.lateFrames, self.videoDrops, motion, self.videoZooms)
                self.videoTarget = nil
                self.videoWriter = nil
                continuation.resume(returning: result)
            }
        }
        guard let writer, let target, var recipe else {
            writer?.cancel()
            if let target { try? FileManager.default.removeItem(at: target) }
            throw error ?? FilmError.message("The camera delivered no Bayer video frames.")
        }
        do {
            try await writer.finish()
        } catch {
            // Preserve the file on disk in case the writer produced recoverable media.
            throw error
        }
        recipe.frames = writer.frames
        recipe.droppedFrames = dropped + writer.unwrittenFrames + (error == nil ? 0 : 1)
        if !drops.isEmpty, let first = writer.firstTime {
            recipe.drops = drops.map { String(format: "%.3f ", CMTimeSubtract($0.time, first).seconds) + $0.reason }
        }
        recipe.interruption = error?.localizedDescription
        recipe.droppedAudioSamples = writer.droppedAudioSamples
        if let first = writer.firstTime, let last = writer.lastTime {
            recipe.duration = CMTimeSubtract(last, first).seconds + 1 / recipe.frameRate
        }
        recipe.hasAudio = writer.hasAudio
        recipe.motion = motion
        recipe.zooms = zooms.isEmpty ? nil : zooms
        var finishedInfo = info
        finishedInfo.duration = recipe.duration
        finishedInfo.pixelWidth = recipe.width
        finishedInfo.pixelHeight = recipe.height
        let recording = Recording(movie: target, recipe: recipe, info: finishedInfo)
        try recording.persist()
        return recording
    }

    private func videoAudioSettings() -> [String: Any]? {
        session.outputs.contains(audioData)
            ? audioData.recommendedAudioSettingsForAssetWriter(writingTo: VideoLog.fileType) as? [String: Any] : nil
    }

    private func noteDrop(at time: CMTime, _ reason: String) {
        if videoDrops.count < 100 { videoDrops.append((time, reason)) }
    }

    /// Describes one packed Bayer frame, using the calibration the camera attached to it.
    private func videoRecipe(for pixels: CVPixelBuffer, rotation: Double) -> VideoRecipe {
        let attachments = BayerAttachments(buffer: pixels)
        let sensorWidth = CVPixelBufferGetWidth(pixels), sensorHeight = CVPixelBufferGetHeight(pixels)
        let size = VideoRecipe.encodedSize(sensorWidth: sensorWidth, sensorHeight: sensorHeight)
        return VideoRecipe(width: size.width, height: size.height, sensorWidth: sensorWidth, sensorHeight: sensorHeight,
                           bayerPattern: attachments.pattern, blackLevel: attachments.black,
                           whiteLevel: attachments.white, whiteBalanceRed: attachments.red,
                           whiteBalanceBlue: attachments.blue, whiteBalanceCCT: attachments.cct,
                           colorMatrix: attachments.matrix, gainFactor: attachments.gain,
                           rotation: rotation, mirrored: videoMirrored ? true : nil, frameRate: VideoLog.frameRate)
    }

    /// Draws a viewfinder frame while not recording. The first frame of each size also runs
    /// the recording kernel once, so starting a recording doesn't wait for it.
    private func previewRawFrame(_ pixels: CVPixelBuffer) {
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        guard CVPixelBufferGetPixelFormatType(pixels) == VideoLog.bayerPixelFormat,
              CVPixelBufferGetBytesPerRow(pixels) >= width * 3 / 2 else { return }
        let first = videoSensorSize.map { $0.width != width || $0.height != height } ?? true
        if first {
            videoSensorSize = (width, height)
            if videoEncoder == nil { videoEncoder = try? BayerBinningEncoder() }
        }
        guard let videoEncoder, CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return }
        let recipe = videoRecipe(for: pixels, rotation: 0)
        var scratch: CVPixelBuffer?
        if first {
            CVPixelBufferCreate(nil, recipe.width, recipe.height, VideoLog.pixelFormat, [
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ] as CFDictionary, &scratch)
        }
        let image = bayerPreview.buffer(for: recipe)
        guard (try? videoEncoder.encode(raw: base, rowBytes: CVPixelBufferGetBytesPerRow(pixels), rows: height,
                                        recipe: recipe, into: scratch, preview: image)) != nil, let image else { return }
        bayerPreview.show(image)
    }

    /// Runs on `videoQueue` for each packed Bayer frame.
    private func recordRawFrame(_ sampleBuffer: CMSampleBuffer) {
        if videoTarget == nil, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) { previewRawFrame(pixels); return }
        guard let target = videoTarget, videoError == nil, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        // Frames that queued up while the encoder opened came before the take.
        guard time >= videoStart else { return }
        do {
            if videoRecipe == nil {
                guard CVPixelBufferGetPixelFormatType(pixels) == VideoLog.bayerPixelFormat else {
                    throw FilmError.message("The camera did not deliver packed Bayer frames.")
                }
                let recipe = videoRecipe(for: pixels, rotation: videoRotation)
                let sensorWidth = recipe.sensorWidth, sensorHeight = recipe.sensorHeight
                videoRecipeRowBytes = CVPixelBufferGetBytesPerRow(pixels)
                if videoEncoder == nil { videoEncoder = try BayerBinningEncoder() }
                // The writer is normally ready; the size differs only if the format changed since the last preview frame.
                if videoWriter == nil || videoSensorSize.map({ $0.width != sensorWidth || $0.height != sensorHeight }) ?? true {
                    videoWriter?.cancel()
                    try? FileManager.default.removeItem(at: target)
                    videoWriter = try BayerVideoWriter(url: target, width: recipe.width, height: recipe.height, audioSettings: videoAudioSettings())
                    videoSensorSize = (sensorWidth, sensorHeight)
                }
                videoRecipe = recipe
                videoRecipe?.rawRowBytes = videoRecipeRowBytes
            }
            guard let writer = videoWriter, let encoder = videoEncoder, let recipe = videoRecipe else { return }
            guard CVPixelBufferGetPixelFormatType(pixels) == VideoLog.bayerPixelFormat,
                  CVPixelBufferGetWidth(pixels) == recipe.sensorWidth,
                  CVPixelBufferGetHeight(pixels) == recipe.sensorHeight,
                  CVPixelBufferGetBytesPerRow(pixels) >= recipe.sensorWidth * 3 / 2,
                  CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else {
                throw FilmError.message("The Bayer video format changed during recording.")
            }
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pixels) else {
                throw FilmError.message("The Bayer video frame could not be read.")
            }
            let rowBytes = CVPixelBufferGetBytesPerRow(pixels), rows = CVPixelBufferGetHeight(pixels)
            #if DEBUG
            if writer.frames == 10, ProcessInfo.processInfo.environment["SILVERLINE_DUMP_RAW"] != nil {
                try? Data(bytes: base, count: rowBytes * rows)
                    .write(to: target.deletingLastPathComponent().appending(path: "raw-frame.bin"))
            }
            #endif
            let image = bayerPreview.buffer(for: recipe)
            let accepted = try writer.appendVideo(at: time) { output in
                try encoder.encode(raw: base, rowBytes: rowBytes, rows: rows, recipe: recipe, into: output, preview: image)
            }
            if accepted, let image { bayerPreview.show(image) }
            if accepted, videoZoom != videoZoomTarget, let first = writer.firstTime {
                videoZoom = VideoZoom.step(from: videoZoom, toward: videoZoomTarget)
                videoZooms.append(.init(time: CMTimeSubtract(time, first).seconds, factor: videoZoom))
            }
            if accepted, videoFirstHostTime == nil {
                let host = CMClockGetHostTimeClock()
                let hostTime = session.synchronizationClock.map { CMSyncConvertTime(time, from: $0, to: host) } ?? time
                if hostTime.isNumeric { videoFirstHostTime = hostTime.seconds }
            }
            if !accepted { lateFrames += 1; noteDrop(at: time, "encoder busy") }
        } catch {
            videoError = error
        }
    }

    private func bestFormat() -> (Input, OSType?) {
        let formats = output.availableRawPhotoPixelFormatTypes
        if preferProRAW, let pro = formats.first(where: AVCapturePhotoOutput.isAppleProRAWPixelFormat) { return (.proRAW, pro) }
        if let bayer = formats.first(where: AVCapturePhotoOutput.isBayerRAWPixelFormat) { return (.bayer, bayer) }
        if let pro = formats.first(where: AVCapturePhotoOutput.isAppleProRAWPixelFormat) { return (.proRAW, pro) }
        return (.heic, nil)
    }

    func stop() { queue.async { if self.session.isRunning { self.session.stopRunning() } } }

    func proRAWAvailable() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                let available = self.output.availableRawPhotoPixelFormatTypes.contains(where: AVCapturePhotoOutput.isAppleProRAWPixelFormat)
                let maxPixels = self.device?.activeFormat.supportedMaxPhotoDimensions.map {
                    Int64($0.width) * Int64($0.height)
                }.max() ?? 0
                continuation.resume(returning: available && maxPixels >= 40_000_000)
            }
        }
    }

    func bracketAvailable() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.bestFormat().0 == .bayer
                                              && self.output.maxBracketedCapturePhotoCount >= 3) }
        }
    }

    func setMeterCrop(_ factor: CGFloat) {
        queue.async { self.meterCrop = max(1, factor) }
    }

    func setMeter(_ mode: MeteringMode, point: CGPoint, enabled: Bool) {
        queue.async {
            if self.mode != mode { self.correction = 0 }
            self.mode = mode
            self.spot = point
            self.meteringEnabled = enabled
            guard enabled, let device = self.device, device.exposureMode != .locked,
                  (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = mode == .spot ? point : CGPoint(x: 0.5, y: 0.5)
            }
            self.applyBias(device)
        }
    }

    func setExposureLock(_ locked: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let device = self.device, (try? device.lockForConfiguration()) != nil else {
                    continuation.resume(returning: false)
                    return
                }
                defer { device.unlockForConfiguration() }
                let mode: AVCaptureDevice.ExposureMode = locked ? .locked : .continuousAutoExposure
                if device.isExposureModeSupported(mode) { device.exposureMode = mode }
                continuation.resume(returning: device.exposureMode == .locked)
            }
        }
    }

    func readHistogram() async -> ([Double], Int?) {
        await withCheckedContinuation { continuation in
            queue.async {
                self.followLight()
                continuation.resume(returning: (self.bins, self.reading))
            }
        }
    }

    /// Lets video use a longer shutter in the dark. Recording locks the exposure, which ends this.
    private func followLight() {
        guard videoMode, let device, device.exposureMode == .continuousAutoExposure else { return }
        let limit = VideoShutter.limit(iso: Double(device.iso), seconds: device.exposureDuration.seconds, maximumISO: Double(device.activeFormat.maxISO))
        // Small changes would only make the exposure hunt.
        guard abs(log2(limit / device.activeMaxExposureDuration.seconds)) > 0.1, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        limitShutter(device, to: limit)
    }

    /// Call with the device locked for configuration.
    private func limitShutter(_ device: AVCaptureDevice, to seconds: Double) {
        let limit = CMTime(seconds: seconds, preferredTimescale: 1_000_000), format = device.activeFormat
        device.activeMaxExposureDuration = CMTimeMinimum(format.maxExposureDuration, CMTimeMaximum(format.minExposureDuration, limit))
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === rawVideo, videoTarget != nil, videoRecipe != nil,
           CMSampleBufferGetPresentationTimeStamp(sampleBuffer) >= videoStart {
            droppedFrames += 1
            let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil) as? String
            noteDrop(at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer), reason ?? "camera")
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output === rawVideo {
            recordRawFrame(sampleBuffer)
            return
        }
        if output === audioData {
            if videoTarget != nil { videoWriter?.appendAudio(sampleBuffer) }
            return
        }
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer),
              CVPixelBufferGetPlaneCount(pixels) >= 2 else { return }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let address = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return }
        let bytes = address.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let width = CVPixelBufferGetWidthOfPlane(pixels, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixels, 0)
        var counts = Array(repeating: 0, count: 24)
        var weighted: Double = 0, total: Double = 0, highlights: Double = 0
        let chroma = CVPixelBufferGetBaseAddressOfPlane(pixels, 1)?.assumingMemoryBound(to: UInt8.self)
        let chromaRow = CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)
        let halfX = width / 2, halfY = height / 2
        let radiusX = max(1, Int(CGFloat(halfX) / meterCrop))
        let radiusY = max(1, Int(CGFloat(halfY) / meterCrop))
        for y in stride(from: max(0, halfY - radiusY), to: min(height, halfY + radiusY), by: max(1, radiusY / 16)) {
            for x in stride(from: max(0, halfX - radiusX), to: min(width, halfX + radiusX), by: max(1, radiusX / 24)) {
                let code = Int(bytes[y * row + x])
                counts[code * 24 / 256] += 1
                let nx = Double(x) / Double(width), ny = Double(y) / Double(height)
                let center = hypot(nx - 0.5, ny - 0.5) * meterCrop < 1.0 / 6
                let inSpot = hypot(nx - spot.x, (ny - spot.y) * Double(height) / Double(width)) < 0.06
                let weight: Double
                switch mode {
                case .matrix: weight = center ? 3 : 1
                case .center: weight = center ? 25 : 1
                case .spot: weight = inSpot ? 1 : 0
                }
                weighted += Double(code) * weight
                total += weight
                if code >= 246 {
                    highlights += weight
                } else if mode == .matrix, code >= 178, let chroma {
                    let offset = (y / 2) * chromaRow + (x / 2) * 2
                    let saturation = max(abs(Int(chroma[offset]) - 128), abs(Int(chroma[offset + 1]) - 128))
                    if saturation > 52 { highlights += 0.75 * weight }
                }
            }
        }
        let peak = Double(max(1, counts.max() ?? 1))
        bins = counts.map { sqrt(Double($0) / peak) }
        guard total > 0 else { return }
        let mean = weighted / total
        reading = Int((mean / 255 * 100).rounded())
        guard meteringEnabled, pending.isEmpty, let device, device.exposureMode == .continuousAutoExposure,
              CACurrentMediaTime() - lastMeterUpdate > 0.35 else { return }
        lastMeterUpdate = CACurrentMediaTime()
        // Use preview luma as feedback. Matrix mode also reserves headroom
        // when bright values cover a meaningful part of the image.
        let target = mode == .matrix && highlights / total > 0.12 ? 102.0 : 116.0
        let error = log2(target / max(12, mean)) * 0.4
        let next = min(1.5, max(-1.5, correction + Float(error)))
        guard abs(next - correction) > 0.045, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        correction = next
        applyBias(device)
    }

    private func applyBias(_ device: AVCaptureDevice) {
        device.setExposureTargetBias(min(device.maxExposureTargetBias,
                                         max(device.minExposureTargetBias, userBias + correction)))
    }

    func exposure(_ bias: Float) {
        queue.async {
            self.userBias = bias
            guard let device = self.device, device.exposureMode != .locked,
                  (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            self.applyBias(device)
        }
    }

    func manual(iso: Float, shutter: Double, focus: Float, kelvin: Float) {
        queue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            let format = device.activeFormat
            if device.isExposureModeSupported(.custom) {
                let seconds = min(format.maxExposureDuration.seconds, max(format.minExposureDuration.seconds, shutter))
                device.setExposureModeCustom(duration: CMTime(seconds: seconds, preferredTimescale: 1_000_000),
                                             iso: min(format.maxISO, max(format.minISO, iso)))
            }
            if device.isLockingFocusWithCustomLensPositionSupported {
                device.setFocusModeLocked(lensPosition: focus)
            }
            if device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                let gains = device.deviceWhiteBalanceGains(for: .init(temperature: kelvin, tint: 0))
                let limit = device.maxWhiteBalanceGain
                device.setWhiteBalanceModeLocked(with: .init(redGain: min(limit, max(1, gains.redGain)),
                                                            greenGain: min(limit, max(1, gains.greenGain)),
                                                            blueGain: min(limit, max(1, gains.blueGain))))
            }
        }
    }

    func automatic() {
        queue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        }
    }

    func focus(_ point: CGPoint) {
        queue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = point
                device.focusMode = .autoFocus
            }

        }
    }

    func capture(bias: Float, expected: Input, bracket: Float, rotationAngle: CGFloat, cropFactor: CGFloat) async throws -> [Shot] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.session.isRunning, let device = self.device else {
                    continuation.resume(throwing: FilmError.message("Start the camera before taking a photo."))
                    return
                }
                let (input, pixel) = self.bestFormat()
                guard input == expected else {
                    continuation.resume(throwing: FilmError.message("Capture formats changed. Reopen this lens to continue."))
                    return
                }
                let settings: AVCapturePhotoSettings
                if bracket > 0 {
                    guard input == .bayer, let pixel, self.output.maxBracketedCapturePhotoCount >= 3 else {
                        continuation.resume(throwing: FilmError.message("This camera cannot take a three-frame Bayer RAW bracket."))
                        return
                    }
                    let format = device.activeFormat
                    let seconds = device.exposureDuration.seconds
                    let exposures = [-bracket, 0, bracket].map { ev in
                        let factor = exp2(Double(ev))
                        let duration = min(format.maxExposureDuration.seconds,
                                           max(format.minExposureDuration.seconds, seconds * factor))
                        let gain = Float(seconds * factor / duration)
                        let iso = min(format.maxISO, max(format.minISO, device.iso * gain))
                        return AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                            exposureDuration: CMTime(seconds: duration, preferredTimescale: 1_000_000), iso: iso)
                    }
                    let products = exposures.map { $0.exposureDuration.seconds * Double($0.iso) }
                    guard products[0] < products[1], products[1] < products[2] else {
                        continuation.resume(throwing: FilmError.message("The camera has reached an exposure limit. Adjust EV or choose a smaller bracket."))
                        return
                    }
                    settings = AVCapturePhotoBracketSettings(rawPixelFormatType: pixel, processedFormat: nil,
                                                             bracketedSettings: exposures)
                } else if input == .proRAW, let pixel {
                    settings = AVCapturePhotoSettings(rawPixelFormatType: pixel)
                } else if let pixel {
                    let jpeg: [String: Any]? = self.output.availablePhotoCodecTypes.contains(.jpeg)
                        ? [AVVideoCodecKey: AVVideoCodecType.jpeg] : nil
                    settings = AVCapturePhotoSettings(rawPixelFormatType: pixel, processedFormat: jpeg)
                } else if self.output.availablePhotoCodecTypes.contains(.hevc) {
                    settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                } else {
                    continuation.resume(throwing: FilmError.message("This lens provides neither RAW nor HEIC capture."))
                    return
                }
                settings.photoQualityPrioritization = input == .bayer ? .speed : .quality
                if input == .proRAW, self.preferProRAW {
                    settings.maxPhotoDimensions = self.output.maxPhotoDimensions
                }
                if input == .bayer { settings.isAutoStillImageStabilizationEnabled = false }
                settings.flashMode = .off
                if let connection = self.output.connection(with: .video) {
                    if connection.isVideoRotationAngleSupported(rotationAngle) {
                        connection.videoRotationAngle = rotationAngle
                    }
                    if connection.isVideoMirroringSupported {
                        connection.automaticallyAdjustsVideoMirroring = false
                        // A DNG keeps its sensor data and records the mirroring in its orientation tag.
                        connection.isVideoMirrored = device.position == .front
                    }
                }
                let gains = device.deviceWhiteBalanceGains
                var info = CaptureInfo(lens: device.localizedName, iso: Double(device.iso),
                                       seconds: CMTimeGetSeconds(device.exposureDuration),
                                       aperture: Double(device.lensAperture), focus: device.lensPosition,
                                       whiteBalance: [gains.redGain, gains.greenGain, gains.blueGain],
                                       device: Self.modelIdentifier(), bias: bias)
                if cropFactor > 1 { info.digitalZoomFactor = Double(cropFactor) }
                let id = settings.uniqueID
                let receiver = PhotoReceiver(input: input, info: info, bracket: bracket, metering: self.mode.rawValue) { result in
                    continuation.resume(with: result)
                    self.queue.async { self.pending.removeValue(forKey: id) }
                }
                self.pending[id] = receiver
                self.output.capturePhoto(with: settings, delegate: receiver)
            }
        }
    }

    private static func modelIdentifier() -> String {
        var length = 0
        sysctlbyname("hw.machine", nil, &length, nil, 0)
        var result = [CChar](repeating: 0, count: length)
        guard length > 0, sysctlbyname("hw.machine", &result, &length, nil, 0) == 0 else { return "iPhone" }
        return String(decoding: result.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

private final class PhotoReceiver: NSObject, AVCapturePhotoCaptureDelegate {
    private let input: Input
    private var info: CaptureInfo
    private let completion: @Sendable (Result<[Shot], any Error>) -> Void
    private let bracket: Float
    private let groupID = UUID()
    private var bracketShots: [Int: Shot] = [:]
    private var original: Data?
    private var preview: Data?
    private var processingError: (any Error)?

    init(input: Input, info: CaptureInfo, bracket: Float, metering: String,
         completion: @escaping @Sendable (Result<[Shot], any Error>) -> Void) {
        self.input = input
        self.info = info
        self.info.meteringMode = metering
        self.bracket = bracket
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        let data = photo.fileDataRepresentation()
        if photo.isRawPhoto || input == .heic {
            processingError = error
            original = data
            if input == .proRAW, let data {
                preview = Self.thumbnail(data, zoom: info.digitalZoomFactor ?? 1)
            }
            let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
            info.focalLength = exif?[kCGImagePropertyExifFocalLength as String] as? Double
            info.seconds = exif?[kCGImagePropertyExifExposureTime as String] as? Double ?? info.seconds
            info.aperture = exif?[kCGImagePropertyExifFNumber as String] as? Double ?? info.aperture
            info.iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue ?? info.iso
            info.orientation = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value
            if let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] {
                info.pixelWidth = (properties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue
                info.pixelHeight = (properties[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue
            }
            if bracket > 0, photo.isRawPhoto, let data, error == nil {
                let slot = photo.sequenceCount
                var exposure = info
                exposure.bracketID = groupID
                exposure.bracketEV = Float(slot - 2) * bracket
                bracketShots[slot] = Shot(data: data, preview: Self.thumbnail(data, zoom: info.digitalZoomFactor ?? 1), input: input, info: exposure)
            }
        }
        if !photo.isRawPhoto, let data { preview = Self.thumbnail(data, zoom: info.digitalZoomFactor ?? 1) }
    }

    private static func thumbnail(_ data: Data, zoom: Double) -> Data? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 480
                  ] as CFDictionary) {
            if zoom > 1 {
                let ratio: CGFloat = image.width > image.height ? 1.5 : 2.0 / 3
                let width = min(CGFloat(image.width), CGFloat(image.height) * ratio) / zoom
                let height = width / ratio
                let crop = CGRect(x: (CGFloat(image.width) - width) / 2,
                                  y: (CGFloat(image.height) - height) / 2, width: width, height: height).integral
                if let cropped = image.cropping(to: crop) {
                    return UIImage(cgImage: cropped).jpegData(compressionQuality: 0.82)
                }
            }
            return UIImage(cgImage: image).jpegData(compressionQuality: 0.78)
        }
        return nil
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: (any Error)?) {
        if bracket > 0, !bracketShots.isEmpty {
            completion(.success(bracketShots.sorted { $0.key < $1.key }.map(\.value)))
        } else if bracket == 0, let original {
            completion(.success([Shot(data: original, preview: preview, input: input, info: info)]))
        } else {
            completion(.failure(processingError ?? error ?? FilmError.message("The camera returned no source image.")))
        }
    }
}


/// Core Motion reports rotation rates in device axes and timestamps in uptime
/// seconds. Convert them to the capture host-clock timeline and retain only the
/// samples spanning the recording.
private final class VideoMotionRecorder: @unchecked Sendable {
    private let manager = CMMotionManager()
    private let operations = OperationQueue()
    private let lock = NSLock()
    private var samples: [VideoGyroSample] = []
    private var generation = 0

    init() {
        operations.maxConcurrentOperationCount = 1
        operations.qualityOfService = .userInitiated
    }

    /// Runs the gyroscope without recording, so its first readings don't arrive late.
    func warm() {
        lock.lock()
        generation += 1
        lock.unlock()
        guard manager.isGyroAvailable, !manager.isGyroActive else { return }
        manager.gyroUpdateInterval = 0.01
        manager.startGyroUpdates(to: operations) { _, _ in }
    }

    func idle() { manager.stopGyroUpdates() }

    func start() {
        manager.stopGyroUpdates()
        lock.lock()
        generation += 1
        let token = generation
        samples.removeAll(keepingCapacity: true)
        lock.unlock()
        guard manager.isGyroAvailable else { return }
        manager.gyroUpdateInterval = 0.01
        let offset = CMClockGetTime(CMClockGetHostTimeClock()).seconds - ProcessInfo.processInfo.systemUptime
        manager.startGyroUpdates(to: operations) { [weak self] data, _ in
            guard let self, let data else { return }
            let value = data.rotationRate
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.generation == token else { return }
            self.samples.append(.init(time: data.timestamp + offset, x: value.x, y: value.y, z: value.z))
        }
    }

    func stop(relativeTo origin: Double?, fieldOfView: Double) -> VideoGyroTrack? {
        manager.stopGyroUpdates()
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        defer { samples.removeAll(keepingCapacity: true) }
        guard let origin, fieldOfView > 0, samples.count >= 2 else { return nil }
        let relative = samples.compactMap { sample -> VideoGyroSample? in
            let time = sample.time - origin
            guard time >= -0.2, time.isFinite else { return nil }
            return .init(time: time, x: sample.x, y: sample.y, z: sample.z)
        }
        guard relative.count >= 2, relative[0].time < 0.1 else { return nil }
        return .init(horizontalFieldOfView: fieldOfView, samples: relative)
    }
}
