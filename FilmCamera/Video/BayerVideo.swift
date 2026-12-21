@preconcurrency import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import Metal
import VideoToolbox

/// Scene-referred log encoding used for Silverline's binned Bayer video.
/// Values are white-balanced camera RGB normalized to the sensor white level,
/// before the capture gain (`VideoRecipe.gainFactor`) is applied.
enum VideoLog {
    static let floor: Float = 1.0 / 16_384
    static let ceiling: Float = 4
    static let logFloor = log2(floor)
    static let span = log2(ceiling + floor) - log2(floor)
    /// A raw sample at or above this normalized level is treated as clipped.
    static let clip: Float = 0.98
    static let frameRate = 24.0
    static let bitRate = 60_000_000
    /// The encoded stream is 16:9.
    static let aspect = 16.0 / 9.0
    static let fileType = AVFileType.mov
    static let pixelFormat = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    static let bayerPixelFormat = kCVPixelFormatType_96VersatileBayerPacked12

    static func encode(_ x: Float) -> Float { min(1, max(0, (log2(max(0, x) + floor) - logFloor) / span)) }
    static func decode(_ v: Float) -> Float { max(0, exp2(v * span + logFloor) - floor) }
}

/// Per-clip metadata stored beside the encoded movie. The ProRes RAW sensor
/// attachments are captured from the first frame; exposure and white balance
/// are locked for the length of the recording.
struct VideoRecipe: Codable, Sendable {
    static let filename = "video.json"

    var encoding = "silverline-bayer-log-v1"
    var width: Int
    var height: Int
    var sensorWidth: Int
    var sensorHeight: Int
    var bayerPattern: Int
    var blackLevel: Float
    var whiteLevel: Float
    /// As-shot white balance. Live Bayer frames arrive already balanced, so these are informational.
    var whiteBalanceRed: Float
    var whiteBalanceBlue: Float
    var whiteBalanceCCT: Float?
    /// Row-major matrix from white-balanced camera RGB to CIE XYZ (D65).
    var colorMatrix: [Float]?
    var gainFactor: Float
    /// Clockwise rotation in degrees that displays the frame upright.
    var rotation: Double
    var frameRate: Double
    var frames = 0
    var droppedFrames = 0
    var duration: Double = 0
    var hasAudio = false
    var droppedAudioSamples: Int?
    var interruption: String?
    /// Bytes per packed sensor row, recorded for diagnostics.
    var rawRowBytes: Int?

    static func load(beside movie: URL) throws -> VideoRecipe {
        let url = movie.deletingLastPathComponent().appending(path: filename)
        return try JSONDecoder().decode(VideoRecipe.self, from: Data(contentsOf: url))
    }

    func write(beside movie: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: movie.deletingLastPathComponent().appending(path: Self.filename), options: .atomic)
    }

    /// Converts white-balanced camera RGB to scene-linear sRGB, including the capture gain.
    var sceneMatrix: simd_float3x3 {
        let toSRGB = simd_float3x3(rows: [[3.2404542, -1.5371385, -0.4985314],
                                          [-0.9692660, 1.8760108, 0.0415560],
                                          [0.0556434, -0.2040259, 1.0572252]])
        var camera = matrix_identity_float3x3
        if let m = colorMatrix, m.count == 9, m.allSatisfy(\.isFinite) {
            let xyz = simd_float3x3(rows: [[m[0], m[1], m[2]], [m[3], m[4], m[5]], [m[6], m[7], m[8]]])
            // A white-balanced neutral must map to a positive luminance.
            if (xyz * SIMD3<Float>(repeating: 1)).y > 0.2 { camera = toSRGB * xyz }
        }
        // Live frames sit log2(gain) stops below their metered exposure (12.2× on the
        // iPhone 17 Pro wide lens indoors, putting a dim room's highlights near 1.0).
        let gain = gainFactor.isFinite && gainFactor > 0 ? gainFactor : 1
        return camera * gain
    }

    /// Crop of the binned frame, in raw sensor pixels, that yields the encoded size.
    var rawOrigin: (x: Int, y: Int) {
        (((sensorWidth / 2 - width) / 2) * 2, ((sensorHeight / 2 - height) / 2) * 2)
    }

    /// Chooses a 16:9 encoded size from a raw sensor size.
    static func encodedSize(sensorWidth: Int, sensorHeight: Int) -> (width: Int, height: Int) {
        let binnedWidth = sensorWidth / 2, binnedHeight = sensorHeight / 2
        var width = binnedWidth & ~1
        var height = Int(Double(width) / VideoLog.aspect) & ~1
        if height > binnedHeight {
            height = binnedHeight & ~1
            width = Int(Double(height) * VideoLog.aspect) & ~1
        }
        return (width, height)
    }
}

/// A finished Bayer video recording, ready to move into the library.
struct Recording: Sendable {
    static let manifest = "recording.json"
    let movie: URL
    let recipe: VideoRecipe
    let info: CaptureInfo

    func persist() throws {
        try recipe.write(beside: movie)
        try JSONEncoder().encode(info).write(to: movie.deletingLastPathComponent().appending(path: Self.manifest), options: .atomic)
    }

    static func recover(in folder: URL) throws -> Recording {
        let movie = folder.appending(path: "Original.mov")
        let info = try JSONDecoder().decode(CaptureInfo.self, from: Data(contentsOf: folder.appending(path: manifest)))
        return Recording(movie: movie, recipe: try VideoRecipe.load(beside: movie), info: info)
    }
}

/// Metadata attached to each ProRes RAW sensor buffer.
struct BayerAttachments: Sendable {
    var pattern = 0
    var black: Float = 0
    var white: Float = 4095
    var red: Float = 1
    var blue: Float = 1
    var cct: Float?
    var matrix: [Float]?
    var gain: Float = 1

    init() {}

    init(buffer: CVPixelBuffer) {
        func value(_ key: CFString) -> Any? {
            CVBufferCopyAttachment(buffer, key, nil)
        }
        func number(_ key: CFString) -> Float? { (value(key) as? NSNumber)?.floatValue }
        pattern = (value(kCVPixelBufferVersatileBayerKey_BayerPattern) as? NSNumber)?.intValue ?? 0
        black = number(kCVPixelBufferProResRAWKey_BlackLevel) ?? 0
        white = number(kCVPixelBufferProResRAWKey_WhiteLevel) ?? 4095
        red = number(kCVPixelBufferProResRAWKey_WhiteBalanceRedFactor) ?? 1
        blue = number(kCVPixelBufferProResRAWKey_WhiteBalanceBlueFactor) ?? 1
        cct = number(kCVPixelBufferProResRAWKey_WhiteBalanceCCT)
        gain = number(kCVPixelBufferProResRAWKey_GainFactor) ?? 1
        if let data = value(kCVPixelBufferProResRAWKey_ColorMatrix) as? Data, data.count == 36 {
            matrix = data.withUnsafeBytes { bytes in (0..<9).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: Float32.self) } }
        }
    }
}

/// Bins each 2×2 Bayer quad into one RGB pixel and writes 10-bit full-range
/// Y'CbCr 4:2:0 of the log-encoded camera RGB. Frames arrive already white balanced.
final class BayerBinningEncoder: @unchecked Sendable {
    private struct Parameters {
        var rowBytes, originX, originY, pattern: UInt32
        var black, scale: Float
        var logFloor, span, floor, clip: Float
    }

    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let pipeline: any MTLComputePipelineState
    private let cache: CVMetalTextureCache
    private var staging: (any MTLBuffer)?

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw FilmError.message("Metal is unavailable for video recording.")
        }
        let library = try device.makeLibrary(source: Self.source, options: nil)
        guard let function = library.makeFunction(name: "binLog") else { throw FilmError.message("Missing video kernel.") }
        pipeline = try device.makeComputePipelineState(function: function)
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw FilmError.message("Could not create the video texture cache.")
        }
        self.device = device
        self.queue = queue
        self.cache = cache
    }

    /// `raw` holds MIPI-style packed 12-bit samples: each 3 bytes hold two samples, as their
    /// high bytes followed by a byte of low nibbles (first sample in the low nibble). Verified
    /// on iPhone 17 Pro by comparing layouts against the black level and green-pair balance.
    func encode(raw: UnsafeRawPointer, rowBytes: Int, rows: Int, recipe: VideoRecipe, into output: CVPixelBuffer) throws {
        let length = rowBytes * rows
        if staging == nil || staging!.length < length {
            staging = device.makeBuffer(length: length, options: .storageModeShared)
        }
        guard let staging else { throw FilmError.message("There is insufficient memory to record video.") }
        staging.contents().copyMemory(from: raw, byteCount: length)
        let width = CVPixelBufferGetWidth(output), height = CVPixelBufferGetHeight(output)
        func texture(_ plane: Int, _ format: MTLPixelFormat, _ w: Int, _ h: Int) throws -> any MTLTexture {
            var result: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, output, nil, format, w, h, plane, &result) == kCVReturnSuccess,
                  let result, let texture = CVMetalTextureGetTexture(result) else {
                throw FilmError.message("Could not map the video frame for encoding.")
            }
            return texture
        }
        let luma = try texture(0, .r16Unorm, width, height)
        let chroma = try texture(1, .rg16Unorm, width / 2, height / 2)
        let origin = recipe.rawOrigin
        var parameters = Parameters(rowBytes: UInt32(rowBytes), originX: UInt32(origin.x), originY: UInt32(origin.y),
                                    pattern: UInt32(recipe.bayerPattern), black: recipe.blackLevel,
                                    scale: 1 / max(1, recipe.whiteLevel - recipe.blackLevel),
                                    logFloor: VideoLog.logFloor, span: VideoLog.span, floor: VideoLog.floor, clip: VideoLog.clip)
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
            throw FilmError.message("Could not encode a video frame.")
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(staging, offset: 0, index: 0)
        encoder.setBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 1)
        encoder.setTexture(luma, index: 0)
        encoder.setTexture(chroma, index: 1)
        encoder.dispatchThreads(MTLSize(width: width / 2, height: height / 2, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error { throw error }
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Parameters {
        uint rowBytes, originX, originY, pattern;
        float black, scale;
        float logFloor, span, floorValue, clip;
    };
    inline float sampleAt(device const uchar* bytes, uint rowBytes, uint x, uint y) {
        uint base = y * rowBytes + (x >> 1) * 3;
        uint low = bytes[base + 2];
        uint v = (x & 1) ? (uint(bytes[base + 1]) << 4) | (low >> 4) : (uint(bytes[base]) << 4) | (low & 15u);
        return float(v);
    }
    inline float encodeLog(float x, constant Parameters& p) {
        return clamp((log2(max(x, 0.0f) + p.floorValue) - p.logFloor) / p.span, 0.0f, 1.0f);
    }
    inline float quantize(float v) { return round(v * 1023.0f) * 64.0f / 65535.0f; }
    kernel void binLog(device const uchar* raw [[buffer(0)]], constant Parameters& p [[buffer(1)]],
                       texture2d<float, access::write> luma [[texture(0)]],
                       texture2d<float, access::write> chroma [[texture(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= chroma.get_width() || gid.y >= chroma.get_height()) return;
        float2 cbcr = 0;
        for (uint j = 0; j < 2; ++j) {
            for (uint i = 0; i < 2; ++i) {
                uint2 o = gid * 2 + uint2(i, j);
                uint rx = p.originX + o.x * 2, ry = p.originY + o.y * 2;
                float4 q = (float4(sampleAt(raw, p.rowBytes, rx, ry), sampleAt(raw, p.rowBytes, rx + 1, ry),
                                   sampleAt(raw, p.rowBytes, rx, ry + 1), sampleAt(raw, p.rowBytes, rx + 1, ry + 1))
                            - p.black) * p.scale;
                float r, g, b;
                switch (p.pattern) {
                    case 0: r = q.x; g = 0.5f * (q.y + q.z); b = q.w; break;
                    case 1: r = q.y; g = 0.5f * (q.x + q.w); b = q.z; break;
                    case 2: r = q.z; g = 0.5f * (q.x + q.w); b = q.y; break;
                    default: r = q.w; g = 0.5f * (q.y + q.z); b = q.x; break;
                }
                float3 rgb = float3(r, g, b);
                // A clipped photosite has no valid color ratio: render it as neutral.
                if (max(max(q.x, q.y), max(q.z, q.w)) >= p.clip) rgb = float3(max(rgb.r, max(rgb.g, rgb.b)));
                float3 code = float3(encodeLog(rgb.r, p), encodeLog(rgb.g, p), encodeLog(rgb.b, p));
                float y = dot(code, float3(0.2126f, 0.7152f, 0.0722f));
                luma.write(float4(quantize(y)), o);
                cbcr += float2((code.b - y) / 1.8556f, (code.r - y) / 1.5748f);
            }
        }
        cbcr = clamp(cbcr * 0.25f + 0.5f, 0.0f, 1.0f);
        chroma.write(float4(quantize(cbcr.x), quantize(cbcr.y), 0, 0), gid);
    }
    """
}

/// Writes log-encoded frames to 10-bit HEVC with optional AAC audio.
final class BayerVideoWriter: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AVAssetWriterInput?
    private(set) var started = false
    private(set) var frames = 0
    private(set) var firstTime: CMTime?
    private(set) var lastTime: CMTime?

    init(url: URL, width: Int, height: Int, audioSettings: [String: Any]?) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: VideoLog.fileType)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: VideoLog.bitRate,
                AVVideoExpectedSourceFrameRateKey: VideoLog.frameRate,
                AVVideoMaxKeyFrameIntervalKey: Int(VideoLog.frameRate),
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: VideoLog.pixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ])
        guard writer.canAdd(video) else { throw FilmError.message("The video encoder is unavailable.") }
        writer.add(video)
        if let audioSettings {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) { writer.add(input); audio = input } else { audio = nil }
        } else {
            audio = nil
        }
    }

    private var pendingAudio: [CMSampleBuffer] = []
    private var audioSamples = 0
    private(set) var droppedAudioSamples = 0
    var hasAudio: Bool { audioSamples > 0 }

    /// Returns false if the encoder could not accept the frame in time.
    @discardableResult
    func appendVideo(at time: CMTime, fill: (CVPixelBuffer) throws -> Void) throws -> Bool {
        if !started {
            guard writer.startWriting() else {
                throw writer.error ?? FilmError.message("The video file could not be started.")
            }
            writer.startSession(atSourceTime: time)
            started = true
            firstTime = time
        }
        guard writer.status == .writing else { throw writer.error ?? FilmError.message("The video file stopped writing.") }
        guard video.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return false }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return false }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        try fill(buffer)
        guard adaptor.append(buffer, withPresentationTime: time) else {
            throw writer.error ?? FilmError.message("A video frame could not be written.")
        }
        frames += 1
        lastTime = time
        return true
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard started, writer.status == .writing, audio != nil,
              let firstTime, CMSampleBufferGetPresentationTimeStamp(sample) >= firstTime else { return }
        // Keep a bounded backlog during temporary encoder backpressure.
        pendingAudio.append(sample)
        drainAudio()
        if pendingAudio.count > 200 {
            pendingAudio.removeFirst()
            droppedAudioSamples += 1
        }
    }

    private func drainAudio() {
        guard let audio else { return }
        while !pendingAudio.isEmpty, audio.isReadyForMoreMediaData, writer.status == .writing {
            if audio.append(pendingAudio.removeFirst()) { audioSamples += 1 }
            else { droppedAudioSamples += 1 }
        }
    }

    func finish() async throws {
        guard started else {
            writer.cancelWriting()
            throw FilmError.message("No video frames were recorded.")
        }
        video.markAsFinished()
        let deadline = Date().addingTimeInterval(3)
        while !pendingAudio.isEmpty, writer.status == .writing, Date() < deadline {
            drainAudio()
            if !pendingAudio.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        }
        droppedAudioSamples += pendingAudio.count
        pendingAudio.removeAll()
        audio?.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? FilmError.message("The video file could not be finished.")
        }
    }

    func cancel() { writer.cancelWriting() }
}

/// Reads Silverline log frames back to scene-linear sRGB.
enum LogVideoDecoder {
    /// Converts one decoded 10-bit full-range frame to a linear CIImage at the encoded size.
    static func linear(_ buffer: CVPixelBuffer, recipe: VideoRecipe) throws -> CIImage {
        guard CVPixelBufferGetPixelFormatType(buffer) == VideoLog.pixelFormat, CVPixelBufferGetPlaneCount(buffer) == 2 else {
            throw FilmError.message("The video decoder returned an unexpected frame format.")
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        guard let lumaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let chromaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
            throw FilmError.message("The video frame could not be read.")
        }
        let lumaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let chromaRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let chromaWidth = CVPixelBufferGetWidthOfPlane(buffer, 1), chromaHeight = CVPixelBufferGetHeightOfPlane(buffer, 1)
        let matrix = recipe.sceneMatrix
        var table = [Float](repeating: 0, count: 4096)
        for index in table.indices { table[index] = VideoLog.decode(Float(index) / 4095) }
        @inline(__always) func linearize(_ code: Float) -> Float {
            let position = min(4095, max(0, code * 4095))
            let lower = Int(position)
            let upper = min(4095, lower + 1)
            let t = position - Float(lower)
            return table[lower] + (table[upper] - table[lower]) * t
        }
        var output = [Float16](repeating: 0, count: width * height * 4)
        output.withUnsafeMutableBufferPointer { out in
            for y in 0..<height {
                let lumaLine = (lumaBase + y * lumaRow).assumingMemoryBound(to: UInt16.self)
                let cy = min(chromaHeight - 1, y / 2)
                let chromaLine = (chromaBase + cy * chromaRow).assumingMemoryBound(to: UInt16.self)
                for x in 0..<width {
                    let cx = min(chromaWidth - 1, x / 2)
                    let luma = Float(lumaLine[x] >> 6) / 1023
                    let cb = Float(chromaLine[cx * 2] >> 6) / 1023 - 0.5
                    let cr = Float(chromaLine[cx * 2 + 1] >> 6) / 1023 - 0.5
                    let r = luma + 1.5748 * cr
                    let b = luma + 1.8556 * cb
                    let g = (luma - 0.2126 * r - 0.0722 * b) / 0.7152
                    let camera = SIMD3<Float>(linearize(r), linearize(g), linearize(b))
                    let scene = matrix * camera
                    let index = (y * width + x) * 4
                    out[index] = Float16(scene.x)
                    out[index + 1] = Float16(scene.y)
                    out[index + 2] = Float16(scene.z)
                    out[index + 3] = 1
                }
            }
        }
        let data = output.withUnsafeBytes { Data($0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 8, size: CGSize(width: width, height: height),
                       format: .RGBAh, colorSpace: SceneDecoder.linear)
    }

    /// Rotates upright, applies a centered digital crop, and fits the long side.
    static func scene(_ buffer: CVPixelBuffer, recipe: VideoRecipe, zoom: Double, maxLongSide: CGFloat) throws -> CIImage {
        var image = try linear(buffer, recipe: recipe)
        let orientation: CGImagePropertyOrientation = switch Int(recipe.rotation.rounded()) % 360 {
        case 90, -270: .right
        case 180, -180: .down
        case 270, -90: .left
        default: .up
        }
        image = image.oriented(orientation)
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let factor = zoom.isFinite ? max(1, zoom) : 1
        let cropWidth = (image.extent.width / factor).rounded(.down), cropHeight = (image.extent.height / factor).rounded(.down)
        let crop = CGRect(x: ((image.extent.width - cropWidth) / 2).rounded(.down),
                          y: ((image.extent.height - cropHeight) / 2).rounded(.down), width: cropWidth, height: cropHeight)
        let scale = min(1, maxLongSide / max(cropWidth, cropHeight))
        let width = (cropWidth * scale / 2).rounded(.down) * 2, height = (cropHeight * scale / 2).rounded(.down) * 2
        return image.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: CGAffineTransform(scaleX: width / cropWidth, y: height / cropHeight))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// A small upright preview of the first frame.
    static func poster(movie: URL, recipe: VideoRecipe, zoom: Double) async -> Data? {
        let asset = AVURLAsset(url: movie)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: VideoLog.pixelFormat])
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading(), let sample = output.copyNextSampleBuffer(),
              let buffer = CMSampleBufferGetImageBuffer(sample),
              let image = try? scene(buffer, recipe: recipe, zoom: zoom, maxLongSide: 480) else { return nil }
        reader.cancelReading()
        return SceneDecoder.thumbnail(image)
    }
}
