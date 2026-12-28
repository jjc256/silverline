@preconcurrency import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import Metal
import VideoToolbox
import Vision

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
    /// The encoded stream is 16:9, along the sensor's long side.
    static let aspect = 16.0 / 9.0
    static let fileType = AVFileType.mov
    static let pixelFormat = kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
    static let bayerPixelFormat = kCVPixelFormatType_96VersatileBayerPacked12

    static func encode(_ x: Float) -> Float { min(1, max(0, (log2(max(0, x) + floor) - logFloor) / span)) }
    static func decode(_ v: Float) -> Float { max(0, exp2(v * span + logFloor) - floor) }
}

/// The longest shutter auto exposure may use for video. Stabilizing can't remove the blur of a
/// shaking phone, so this holds to a film camera's 1/48 s until the light is too low for it.
enum VideoShutter {
    static let usual = 1.0 / 48, longest = 1.0 / VideoLog.frameRate
    /// Beyond this ISO, a longer shutter looks better than more noise.
    static let noisyISO = 3200.0

    /// `iso` and `seconds` are the current exposure. Their product depends only on the scene, so
    /// changing the limit doesn't change the answer.
    static func limit(iso: Double, seconds: Double, maximumISO: Double) -> Double {
        let needed = iso * seconds / min(noisyISO, maximumISO * 0.9)
        return needed.isFinite ? min(longest, max(usual, needed)) : usual
    }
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
    /// True for the front camera, whose upright image is flipped left to right like a mirror.
    var mirrored: Bool?
    var frameRate: Double
    var frames = 0
    var droppedFrames = 0
    /// When frames were lost and why, for diagnosis: "seconds reason".
    var drops: [String]?
    var duration: Double = 0
    var hasAudio = false
    var droppedAudioSamples: Int?
    var interruption: String?
    /// Timestamped gyroscope readings, relative to the first recorded video frame.
    var motion: VideoGyroTrack?
    /// Digital zoom changes during the take, oldest first. Empty or missing if it stayed the same.
    var zooms: [VideoZoom]?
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

    /// Chooses a 16:9 encoded size from a raw sensor size, or 9:16 for a sensor mounted upright.
    static func encodedSize(sensorWidth: Int, sensorHeight: Int) -> (width: Int, height: Int) {
        if sensorHeight > sensorWidth {
            let turned = encodedSize(sensorWidth: sensorHeight, sensorHeight: sensorWidth)
            return (turned.height, turned.width)
        }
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
    private let pipeline, previewPipeline: any MTLComputePipelineState
    private let cache: CVMetalTextureCache
    private var staging: (any MTLBuffer)?

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw FilmError.message("Metal is unavailable for video recording.")
        }
        let library = try device.makeLibrary(source: Self.source, options: nil)
        guard let function = library.makeFunction(name: "binLog"), let preview = library.makeFunction(name: "previewFrame") else { throw FilmError.message("Missing video kernel.") }
        pipeline = try device.makeComputePipelineState(function: function)
        previewPipeline = try device.makeComputePipelineState(function: preview)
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
    /// `output` receives the log recording; `preview` receives a display-ready sRGB image of the
    /// same frame, in BGRA at any size with the recording's aspect ratio. Either can be omitted.
    func encode(raw: UnsafeRawPointer, rowBytes: Int, rows: Int, recipe: VideoRecipe, into output: CVPixelBuffer?,
                preview: CVPixelBuffer? = nil) throws {
        guard output != nil || preview != nil else { return }
        let length = rowBytes * rows
        if staging == nil || staging!.length < length {
            staging = device.makeBuffer(length: length, options: .storageModeShared)
        }
        guard let staging else { throw FilmError.message("There is insufficient memory to record video.") }
        staging.contents().copyMemory(from: raw, byteCount: length)
        // The GPU uses these textures until the command completes below.
        var mapped: [CVMetalTexture] = []
        func texture(_ buffer: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat, _ w: Int, _ h: Int) throws -> any MTLTexture {
            var result: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format, w, h, plane, &result) == kCVReturnSuccess,
                  let result, let texture = CVMetalTextureGetTexture(result) else {
                throw FilmError.message("Could not map the video frame for encoding.")
            }
            mapped.append(result)
            return texture
        }
        let origin = recipe.rawOrigin
        var parameters = Parameters(rowBytes: UInt32(rowBytes), originX: UInt32(origin.x), originY: UInt32(origin.y),
                                    pattern: UInt32(recipe.bayerPattern), black: recipe.blackLevel,
                                    scale: 1 / max(1, recipe.whiteLevel - recipe.blackLevel),
                                    logFloor: VideoLog.logFloor, span: VideoLog.span, floor: VideoLog.floor, clip: VideoLog.clip)
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
            throw FilmError.message("Could not encode a video frame.")
        }
        defer { withExtendedLifetime(mapped) {} }
        encoder.setBuffer(staging, offset: 0, index: 0)
        encoder.setBytes(&parameters, length: MemoryLayout<Parameters>.stride, index: 1)
        let group = MTLSize(width: 16, height: 8, depth: 1)
        do {
            if let output {
                let width = CVPixelBufferGetWidth(output), height = CVPixelBufferGetHeight(output)
                encoder.setComputePipelineState(pipeline)
                encoder.setTexture(try texture(output, 0, .r16Unorm, width, height), index: 0)
                encoder.setTexture(try texture(output, 1, .rg16Unorm, width / 2, height / 2), index: 1)
                encoder.dispatchThreads(MTLSize(width: width / 2, height: height / 2, depth: 1), threadsPerThreadgroup: group)
            }
            if let preview {
                let width = CVPixelBufferGetWidth(preview), height = CVPixelBufferGetHeight(preview)
                var matrix = recipe.sceneMatrix
                var size = SIMD2(UInt32(recipe.width), UInt32(recipe.height))
                encoder.setComputePipelineState(previewPipeline)
                encoder.setBytes(&matrix, length: MemoryLayout<simd_float3x3>.stride, index: 2)
                encoder.setBytes(&size, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 3)
                encoder.setTexture(try texture(preview, 0, .bgra8Unorm, width, height), index: 0)
                encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: group)
            }
        } catch {
            encoder.endEncoding()
            throw error
        }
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
    // One white-balanced camera RGB value from the Bayer quad at an encoded pixel.
    inline float3 quadRGB(device const uchar* raw, constant Parameters& p, uint2 o) {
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
        // A clipped photosite has no valid color ratio: render it as neutral.
        if (max(max(q.x, q.y), max(q.z, q.w)) >= p.clip) return float3(max(r, max(g, b)));
        return float3(r, g, b);
    }
    // Viewfinder image: scene-linear color, a soft highlight shoulder, the sRGB curve, then a
    // contrast and saturation boost by eye, so it looks as lively as the photo viewfinder.
    kernel void previewFrame(device const uchar* raw [[buffer(0)]], constant Parameters& p [[buffer(1)]],
                             constant float3x3& matrix [[buffer(2)]], constant uint2& size [[buffer(3)]],
                             texture2d<float, access::write> image [[texture(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        uint2 count = uint2(image.get_width(), image.get_height());
        if (gid.x >= count.x || gid.y >= count.y) return;
        uint2 start = gid * size / count;
        float3 camera = 0;
        for (uint j = 0; j < 2; ++j)
            for (uint i = 0; i < 2; ++i) camera += quadRGB(raw, p, min(start + uint2(i, j), size - 1));
        float3 light = max(matrix * (camera * 0.25f), 0.0f);
        light = select(light, 0.5f + 0.5f * (1 - exp(-2 * (light - 0.5f))), light > 0.5f);
        float3 shown = select(light * 12.92f, 1.055f * pow(light, float3(1.0f / 2.4f)) - 0.055f, light > 0.0031308f);
        shown = clamp(shown, 0.0f, 1.0f);
        shown = mix(shown, shown * shown * (3 - 2 * shown), 0.4f);
        shown = mix(float3(dot(shown, float3(0.2126f, 0.7152f, 0.0722f))), shown, 1.75f);
        image.write(float4(clamp(shown, 0.0f, 1.0f), 1), gid);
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
                float3 rgb = quadRGB(raw, p, o);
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

/// Shows graded Bayer frames in the viewfinder. The system preview layer displays this
/// format as a flat log image. Frames are enqueued from the video queue.
final class BayerPreview: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    private let renderer: AVSampleBufferVideoRenderer
    private var pool: CVPixelBufferPool?
    private var size = (width: 0, height: 0)

    init() {
        renderer = layer.sampleBufferRenderer
        layer.videoGravity = .resizeAspectFill
    }

    /// A half-size buffer to render the next frame into.
    func buffer(for recipe: VideoRecipe) -> CVPixelBuffer? {
        let width = recipe.width / 2, height = recipe.height / 2
        if pool == nil || size != (width, height) {
            pool = nil
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 3] as CFDictionary, [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ] as CFDictionary, &pool)
            size = (width, height)
        }
        guard let pool else { return nil }
        var result: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &result)
        if let result {
            CVBufferSetAttachment(result, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(result, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        }
        return result
    }

    func show(_ buffer: CVPixelBuffer) {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately as String] = true
        }
        // Returning from the background can leave the renderer needing a flush.
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
    }

    func clear() { renderer.flush(removingDisplayedImage: true, completionHandler: nil) }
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

    /// Encoded-size frames waiting for a briefly busy encoder: half a second, about 60 MB.
    static let videoBacklog = 12
    private var pendingVideo: [(buffer: CVPixelBuffer, time: CMTime)] = []
    private var pendingAudio: [CMSampleBuffer] = []
    private var audioSamples = 0
    private(set) var droppedAudioSamples = 0
    var hasAudio: Bool { audioSamples > 0 }

    /// Starts the encoder ahead of the first frame. This can take several frame intervals.
    func prepare() throws {
        guard writer.status == .unknown else { return }
        guard writer.startWriting() else {
            throw writer.error ?? FilmError.message("The video file could not be started.")
        }
    }

    /// Returns false if the encoder has fallen too far behind to keep the frame.
    @discardableResult
    func appendVideo(at time: CMTime, fill: (CVPixelBuffer) throws -> Void) throws -> Bool {
        if !started {
            try prepare()
            writer.startSession(atSourceTime: time)
            started = true
            firstTime = time
        }
        guard writer.status == .writing else { throw writer.error ?? FilmError.message("The video file stopped writing.") }
        try drainVideo()
        guard pendingVideo.count < Self.videoBacklog, let pool = adaptor.pixelBufferPool else { return false }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return false }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        try fill(buffer)
        pendingVideo.append((buffer, time))
        try drainVideo()
        return true
    }

    private func drainVideo() throws {
        while let next = pendingVideo.first, video.isReadyForMoreMediaData {
            guard adaptor.append(next.buffer, withPresentationTime: next.time) else {
                throw writer.error ?? FilmError.message("A video frame could not be written.")
            }
            pendingVideo.removeFirst()
            frames += 1
            lastTime = next.time
        }
    }

    private(set) var unwrittenFrames = 0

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
        // Audio and video drain together: either input can wait for the other.
        let deadline = Date().addingTimeInterval(5)
        var videoFinished = false
        while writer.status == .writing, Date() < deadline {
            try drainVideo()
            if pendingVideo.isEmpty, !videoFinished { video.markAsFinished(); videoFinished = true }
            drainAudio()
            if pendingVideo.isEmpty, pendingAudio.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        unwrittenFrames = pendingVideo.count
        pendingVideo.removeAll()
        if !videoFinished { video.markAsFinished() }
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
        try uprightCrop(linear(buffer, recipe: recipe), recipe: recipe, zoom: zoom, maxLongSide: maxLongSide)
    }

    static func uprightCrop(_ source: CIImage, recipe: VideoRecipe, zoom: Double, maxLongSide: CGFloat) -> CIImage {
        var image = source
        let orientation: CGImagePropertyOrientation = switch Int((recipe.rotation / 90).rounded()) * 90 % 360 {
        case 90, -270: .right
        case 180, -180: .down
        case 270, -90: .left
        default: .up
        }
        image = image.oriented(orientation)
        if recipe.mirrored == true { image = image.oriented(.upMirrored) }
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
        guard let image = try? await firstFrame(of: movie, { try scene($0, recipe: recipe, zoom: zoom, maxLongSide: 480) }) else { return nil }
        return SceneDecoder.thumbnail(image)
    }

    /// Decodes only the first frame of a recording.
    static func firstFrame(of movie: URL, _ body: @Sendable (CVPixelBuffer) throws -> CIImage) async throws -> CIImage {
        let asset = AVURLAsset(url: movie)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw FilmError.message("The original video has no picture track.")
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: VideoLog.pixelFormat])
        guard reader.canAdd(output) else { throw FilmError.message("The original video cannot be read.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? FilmError.message("The original video cannot be read.") }
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() {
            if let buffer = CMSampleBufferGetImageBuffer(sample) { return try body(buffer) }
        }
        throw reader.error ?? FilmError.message("The original video contains no frames.")
    }

    /// The scene that goes on film for one frame, the same in a preview as in the full development.
    /// `closer` is how much further than `zoom` this frame is zoomed in, or nil when the take never zooms.
    static func filmScene(_ buffer: CVPixelBuffer, recipe: VideoRecipe, zoom: Double, closer: Double?,
                          stabilization: VideoStabilization?, at index: Int, settings: Settings) throws -> CIImage {
        var image = try scene(buffer, recipe: recipe, zoom: zoom, maxLongSide: closer == nil ? 1920 : .greatestFiniteMagnitude)
        image = SceneDecoder.denoiseVideo(image, noiseReduction: settings.rawNoiseReduction)
        if let closer {
            image = VideoStabilization.reframe(image, closer: closer, stabilization: stabilization, at: index, maxLongSide: 1920)
        } else if let stabilization { image = stabilization.apply(image, at: index) }
        return SceneDecoder.renderedRAW(image, rawColor: settings.rawColor ?? SceneDecoder.defaultRawColor)
    }
}

/// The digital zoom from `time` on, in seconds after the first recorded frame.
struct VideoZoom: Codable, Sendable, Equatable {
    let time, factor: Double

    /// Moves a fraction of the way to the requested zoom with each frame, so jumping to a
    /// zoom stop becomes a quick, smooth move.
    static func step(from current: Double, toward target: Double) -> Double {
        let next = current * pow(target / current, 0.3)
        return abs(log(target / next)) < 0.002 ? target : next
    }
}

extension VideoRecipe {
    /// The same video developed further clockwise. A selfie is mirrored after it is turned, so
    /// its angle runs the other way.
    func turned(by turns: Int) -> VideoRecipe {
        var recipe = self
        let angle = (rotation + Double(turns) * (mirrored == true ? -90 : 90)).truncatingRemainder(dividingBy: 360)
        recipe.rotation = angle < 0 ? angle + 360 : angle
        return recipe
    }

    /// The widest framing of the take, which sets the film's size and the stabilizer's view.
    func widestZoom(initial: Double) -> Double {
        max(1, ([initial] + (zooms ?? []).map(\.factor)).filter(\.isFinite).min() ?? 1)
    }

    func zoom(at time: Double, initial: Double) -> Double {
        // Half a frame of slack absorbs timestamp rounding.
        let factor = zooms?.last { $0.time <= time + 0.5 / VideoLog.frameRate }?.factor ?? initial
        return factor.isFinite ? max(1, factor) : 1
    }
}

struct VideoGyroSample: Codable, Sendable {
    let time, x, y, z: Double
}

struct VideoGyroTrack: Codable, Sendable {
    let horizontalFieldOfView: Double
    let samples: [VideoGyroSample]
    /// How long before its timestamp a frame matches the gyroscope, in recordings at 1/30 s.
    static let frameLead = 0.012

    /// A frame matches the gyroscope halfway through its exposure, so a short shutter moves the
    /// match past the timestamp. iPhone 17 Pro rear recordings from 1/4700 s to 1/30 s agree within
    /// 1 ms. The stabilizer refines this for each take.
    static func frameLead(shutter: Double?) -> Double {
        guard let shutter, shutter > 0, shutter <= 0.05 else { return frameLead }
        return shutter / 2 - 0.0045
    }

    /// Trapezoidal integration between adjacent video presentation timestamps.
    func rotation(from start: Double, to end: Double) -> SIMD3<Double>? {
        guard end > start, end - start < 0.5, samples.count > 1,
              start >= samples[0].time - 0.025, end <= samples[samples.count - 1].time + 0.025 else { return nil }
        var low = 0, high = samples.count
        while low < high {
            let middle = (low + high) / 2
            if samples[middle].time <= start { low = middle + 1 } else { high = middle }
        }
        var index = max(0, low - 1)
        var result = SIMD3<Double>.zero
        var covered = 0.0
        while index + 1 < samples.count {
            let a = samples[index], b = samples[index + 1]
            if a.time >= end { break }
            let span = b.time - a.time
            guard span > 0, span < 0.075 else { return nil }
            let left = max(start, a.time), right = min(end, b.time)
            if right > left {
                let av = SIMD3(a.x, a.y, a.z), bv = SIMD3(b.x, b.y, b.z)
                let l = av + (bv - av) * ((left - a.time) / span)
                let r = av + (bv - av) * ((right - a.time) / span)
                result += (l + r) * (0.5 * (right - left))
                covered += right - left
            }
            index += 1
        }
        guard covered >= 0.7 * (end - start), result.x.isFinite, result.y.isFinite, result.z.isFinite else { return nil }
        return result
    }

    /// The camera's turn as a rotation vector in the upright image's axes: x right, y up, z toward
    /// the viewer. Applied to a ray through a point of the later frame, it gives the earlier frame's ray.
    func turn(from start: Double, to end: Double, recipe: VideoRecipe,
              lead: Double = VideoGyroTrack.frameLead) -> SIMD3<Double>? {
        guard let angular = rotation(from: start - lead, to: end - lead) else { return nil }
        // Rear sensors sit sideways in the phone; the front one is upright and faces the viewer.
        let front = recipe.mirrored == true
        let upright: Double = recipe.sensorHeight > recipe.sensorWidth ? 0 : 90
        let angle = (upright - (recipe.rotation / 90).rounded() * 90) * .pi / 180
        // Device axes are portrait x-right, y-up, z-toward-viewer.
        // Seen from the front camera, pitch and roll reverse; mirroring then reverses x and roll.
        let dx = -angular.y, dy = front ? -angular.x : angular.x
        let x = dx * cos(angle) - dy * sin(angle), y = dx * sin(angle) + dy * cos(angle)
        return SIMD3(y, front ? x : -x, angular.z)
    }

    func lens(recipe: VideoRecipe, zoom: Double, size: CGSize) -> VideoLens? {
        guard horizontalFieldOfView > 10, horizontalFieldOfView < 170, size.width > 0, size.height > 0 else { return nil }
        let focal = max(size.width, size.height) * max(1, zoom) / (2 * tan(horizontalFieldOfView * .pi / 360))
        let sideways = Int((recipe.rotation / 90).rounded()) % 2 != 0
        return .init(focal: focal, rows: sideways ? SIMD2(2 / Double(size.width), 0) : SIMD2(0, 2 / Double(size.height)))
    }
}

/// Pinhole geometry of the upright frame, in pixels about its center.
struct VideoLens: Sendable {
    let focal: Double
    /// The dot product with a point gives its place in the sensor's readout, from -1 to 1 across the frame.
    let rows: SIMD2<Double>

    static func rotation(_ turn: SIMD3<Double>) -> simd_quatd {
        let angle = simd_length(turn)
        return angle > 1e-12 ? simd_quatd(angle: angle, axis: turn / angle) : simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
    }

    func project(_ ray: SIMD3<Double>) -> SIMD2<Double> { SIMD2(ray.x, ray.y) * (-focal / ray.z) }

    func turned(_ point: SIMD2<Double>, by rotation: simd_quatd) -> SIMD2<Double> {
        project(rotation.act(SIMD3(point.x, point.y, -focal)))
    }

    /// Where the picture's center moves under a small turn.
    func center(_ turn: SIMD3<Double>) -> SIMD2<Double> { SIMD2(-turn.y, turn.x) * focal }
}

/// A point in a frame and the same point in the frame before it, in pixels about the image center.
struct VideoMatch: Sendable {
    let source, previous: SIMD2<Double>
}

/// Where a steadied camera points, and how far its picture has slid beyond that.
struct CameraPlace: Sendable {
    var direction: simd_quatd
    var slide: SIMD2<Double>

    func moved(toward other: CameraPlace, by amount: Double) -> CameraPlace {
        .init(direction: simd_slerp(direction, other.direction, amount), slide: slide + (other.slide - slide) * amount)
    }
}

/// Maps one steadied frame back to the recorded one.
struct VideoView: Sendable {
    /// Turns a steadied ray to the camera's direction halfway through the frame's readout.
    var turn: simd_quatd
    /// Image shift the gyroscope can't see, from optical stabilization or moving the phone.
    var shift: SIMD2<Double>
    /// The camera's turn during readout: `sway` grows with the row's place, `bend` with its square.
    var sway = SIMD3<Double>.zero
    var bend = SIMD3<Double>.zero

    /// The stabilizer's warp kernel repeats this for every pixel.
    func source(of point: SIMD2<Double>, lens: VideoLens) -> SIMD2<Double> {
        let ray = turn.act(SIMD3(point.x, point.y, -lens.focal))
        let row = simd_dot(lens.project(ray) + shift, lens.rows)
        let late = sway * row + bend * (row * row)
        return lens.project(ray - simd_cross(late, ray)) + shift
    }

    /// A weaker correction. Readout skew is always fully removed.
    func scaled(_ value: Double) -> VideoView {
        var result = self
        result.turn = simd_slerp(simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), turn, value)
        result.shift = shift * value
        return result
    }

    /// Whether a centered crop contains only real pixels.
    func covers(size: CGSize, zoom: Double, lens: VideoLens) -> Bool {
        let half = SIMD2(Double(size.width), Double(size.height)) / 2
        for x in [-1.0, 0, 1] {
            for y in [-1.0, 0, 1] where x != 0 || y != 0 {
                let at = source(of: SIMD2(x, y) * half / zoom, lens: lens)
                guard abs(at.x) <= half.x + 1e-6, abs(at.y) <= half.y + 1e-6 else { return false }
            }
        }
        return true
    }

    func requiredZoom(size: CGSize, limit: Double, lens: VideoLens) -> Double {
        if covers(size: size, zoom: 1, lens: lens) { return 1 }
        var low = 1.0, high = limit
        for _ in 0..<16 {
            let middle = (low + high) / 2
            if covers(size: size, zoom: middle, lens: lens) { high = middle } else { low = middle }
        }
        return high
    }
}

/// A rigid image alignment, measured in pixels about the image center.
struct VideoPose: Sendable {
    var x: Double = 0
    var y: Double = 0
    var angle: Double = 0
    static let zero = VideoPose()

    var transform: CGAffineTransform {
        CGAffineTransform(rotationAngle: angle).concatenating(.init(translationX: x, y: y))
    }

    func scaled(_ value: Double) -> VideoPose { .init(x: x * value, y: y * value, angle: angle * value) }

    func followed(by other: VideoPose) -> VideoPose {
        let result = transform.concatenating(other.transform)
        return .init(x: result.tx, y: result.ty, angle: angle + other.angle)
    }

    var inverse: VideoPose {
        let result = transform.inverted()
        return .init(x: result.tx, y: result.ty, angle: -angle)
    }

    /// Smallest centered crop that contains only real pixels after alignment.
    func requiredZoom(size: CGSize) -> Double {
        let inverse = inverse
        let w = size.width / 2, h = size.height / 2
        let c = abs(cos(angle)), s = abs(sin(angle))
        guard w > abs(inverse.x), h > abs(inverse.y) else { return .infinity }
        return max(1, (c * w + s * h) / (w - abs(inverse.x)),
                   (s * w + c * h) / (h - abs(inverse.y)))
    }
}

struct VideoStabilization: Sendable {
    let poses: [VideoPose]
    let zoom: Double
    let proxySize: CGSize
    let gyroFrames: Int
    let imageFrames: Int
    /// Per-frame views of takes with gyroscope readings. Older takes use the rigid `poses` instead.
    var views: [VideoView] = []
    var lens: VideoLens?
    /// Seconds a frame trails the gyroscope, and seconds from its first row to its last, measured in this take.
    var lead: Double?
    var readout: Double?

    /// Turns each pixel's ray, which moves the edges further than the center just as turning the
    /// camera does. It then undoes the turn between the middle row's readout and this row's.
    private static let steadyKernel = CIWarpKernel(source: """
        kernel vec2 steady(vec4 place, vec4 full, vec3 r0, vec3 r1, vec3 r2, vec3 sway, vec3 bend, vec2 shift, vec3 lens) {
            vec3 ray = vec3((destCoord() - place.xy) * place.zw, -lens.x);
            vec3 d = vec3(dot(r0, ray), dot(r1, ray), dot(r2, ray));
            float row = dot(d.xy * (-lens.x / d.z) + shift, lens.yz);
            d = d - cross(sway * row + bend * (row * row), d);
            return (d.xy * (-lens.x / d.z) + shift) * full.xy + full.zw;
        }
        """)

    private func warp(_ image: CIImage, into frame: CGRect, closer: Double, at index: Int) -> CIImage? {
        guard let kernel = Self.steadyKernel, let lens, views.indices.contains(index), zoom > 1 else { return nil }
        let view = views[index], extent = image.extent
        let magnified = zoom * closer
        let step = SIMD2(Double(proxySize.width / frame.width), Double(proxySize.height / frame.height)) / magnified
        let full = SIMD2(Double(extent.width / proxySize.width), Double(extent.height / proxySize.height))
        let middle = SIMD2(Double(frame.midX), Double(frame.midY)), target = SIMD2(Double(extent.midX), Double(extent.midY))
        let matrix = simd_double3x3(view.turn).transpose
        func vector(_ v: SIMD3<Double>) -> CIVector { CIVector(x: v.x, y: v.y, z: v.z) }
        return kernel.apply(extent: frame, roiCallback: { _, rect in
            // The readout bend curves edges by a few pixels at most.
            var low = SIMD2(repeating: Double.infinity), high = -low
            for x in [rect.minX, rect.maxX] {
                for y in [rect.minY, rect.maxY] {
                    let at = view.source(of: (SIMD2(Double(x), Double(y)) - middle) * step, lens: lens) * full + target
                    low = simd_min(low, at)
                    high = simd_max(high, at)
                }
            }
            return CGRect(x: low.x, y: low.y, width: high.x - low.x, height: high.y - low.y).insetBy(dx: -12, dy: -12)
        }, image: image, arguments: [
            CIVector(x: middle.x, y: middle.y, z: step.x, w: step.y), CIVector(x: full.x, y: full.y, z: target.x, w: target.y),
            vector(matrix.columns.0), vector(matrix.columns.1), vector(matrix.columns.2),
            vector(view.sway), vector(view.bend), CIVector(x: view.shift.x, y: view.shift.y),
            CIVector(x: lens.focal, y: lens.rows.x, z: lens.rows.y)
        ])
    }

    /// Frames are indexed in presentation order, exactly as in development.
    func apply(_ image: CIImage, at index: Int) -> CIImage {
        if let warped = warp(image, into: image.extent, closer: 1, at: index) { return warped }
        guard poses.indices.contains(index), zoom > 1 else { return image }
        let extent = image.extent
        let pose = poses[index]
        let transform = CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
            .concatenating(.init(rotationAngle: pose.angle))
            .concatenating(.init(translationX: pose.x * extent.width / proxySize.width,
                                 y: pose.y * extent.height / proxySize.height))
            .concatenating(.init(scaleX: zoom, y: zoom))
            .concatenating(.init(translationX: extent.midX, y: extent.midY))
        return image.transformed(by: transform).cropped(to: extent)
    }

    /// Stabilizes and zooms a frame in one step. `image` shows the take's widest framing at full
    /// resolution, and `closer` is how much further this frame is zoomed in. Every frame comes
    /// out the same size, and a close crop keeps the sensor's detail.
    static func reframe(_ image: CIImage, closer: Double, stabilization: VideoStabilization?, at index: Int, maxLongSide: CGFloat) -> CIImage {
        let extent = image.extent
        let fit = min(1, maxLongSide / max(extent.width, extent.height))
        let size = CGSize(width: (extent.width * fit / 2).rounded(.down) * 2, height: (extent.height * fit / 2).rounded(.down) * 2)
        if let warped = stabilization?.warp(image, into: CGRect(origin: .zero, size: size), closer: max(1, closer), at: index) { return warped }
        var transform = CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
        var scale = max(1, closer)
        if let stabilization, stabilization.poses.indices.contains(index), stabilization.zoom > 1 {
            let pose = stabilization.poses[index]
            transform = transform.concatenating(.init(rotationAngle: pose.angle))
                .concatenating(.init(translationX: pose.x * extent.width / stabilization.proxySize.width,
                                     y: pose.y * extent.height / stabilization.proxySize.height))
            scale *= stabilization.zoom
        }
        return image.transformed(by: transform
            .concatenating(.init(scaleX: scale * size.width / extent.width, y: scale * size.height / extent.height))
            .concatenating(.init(translationX: size.width / 2, y: size.height / 2)))
            .cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Smooth the camera trajectory symmetrically, preserving a slow deliberate pan.
    /// Bound the correction, then use one crop for the entire take to prevent zoom pumping.
    /// This rigid version serves takes without gyroscope readings, whose field of view is unknown.
    static func smooth(path: [VideoPose], times: [Double], sections: [Int], size: CGSize,
                       gyroFrames: Int, imageFrames: Int) -> VideoStabilization {
        let radius = 0.45
        let maxZoom = 1.20
        var corrections: [VideoPose] = []
        var zoom = 1.0
        var left = 0, right = 0
        for i in path.indices {
            while left < i && (sections[left] != sections[i] || times[i] - times[left] > radius) { left += 1 }
            right = max(i, right)
            while right + 1 < path.count, sections[right + 1] == sections[i], times[right + 1] - times[i] <= radius { right += 1 }
            var average = VideoPose.zero
            var weight = 0.0
            for j in left...right where sections[j] == sections[i] {
                let t = (times[j] - times[i]) / 0.16
                let w = exp(-0.5 * t * t)
                average.x += path[j].x * w
                average.y += path[j].y * w
                average.angle += path[j].angle * w
                weight += w
            }
            average = average.scaled(1 / max(weight, 0.001))
            var correction = path[i].followed(by: average.inverse)
            if correction.requiredZoom(size: size) > maxZoom {
                var low = 0.0, high = 1.0
                for _ in 0..<16 {
                    let middle = (low + high) / 2
                    if correction.scaled(middle).requiredZoom(size: size) <= maxZoom { low = middle }
                    else { high = middle }
                }
                correction = correction.scaled(low)
            }
            zoom = max(zoom, correction.requiredZoom(size: size))
            corrections.append(correction)
        }
        // A subpixel margin covers interpolation at transformed edges.
        if zoom > 1 { zoom *= 1 + 2 / min(size.width, size.height) }
        return .init(poses: corrections, zoom: zoom, proxySize: size, gyroFrames: gyroFrames, imageFrames: imageFrames)
    }

    /// Steadies a take from its gyroscope readings, adding the image shift the gyroscope can't see.
    /// `matches[i]` and `visual[i]` link frame i + 1 to frame i. `visual` fills gaps in the readings.
    static func steady(matches: [[VideoMatch]], visual: [VideoPose?], motion: VideoGyroTrack, recipe: VideoRecipe,
                       lens: VideoLens, times: [Double], size: CGSize, shutter: Double? = nil) -> VideoStabilization? {
        let steps = 0..<max(0, times.count - 1)
        guard matches.count == steps.count, visual.count == steps.count else { return nil }
        func turns(_ lead: Double) -> [SIMD3<Double>?] {
            steps.map { motion.turn(from: times[$0], to: times[$0 + 1], recipe: recipe, lead: lead) }
        }
        func shifts(_ turns: [SIMD3<Double>?]) -> [(shift: SIMD2<Double>, inliers: [Int])?] {
            steps.map { i in turns[i].flatMap { shift(matches[i], turn: $0, lens: lens, size: size) } }
        }
        let usual = VideoGyroTrack.frameLead(shutter: shutter)
        var gyro = turns(usual)
        guard gyro.contains(where: { $0 != nil }) else { return nil }
        var found = shifts(gyro)
        let seen = steps.map { i -> SIMD2<Double>? in
            guard let turn = gyro[i], let shift = found[i]?.shift else { return nil }
            return lens.center(turn) + shift
        }
        let lead = Self.lead(seen: seen, usual: usual) { turns($0).map { $0.map(lens.center) } }
        if lead != usual {
            gyro = turns(lead)
            found = shifts(gyro)
        }
        let readout = Self.readout(matches: matches, inliers: found.map { $0?.inliers ?? [] }, turns: gyro, lens: lens) {
            motion.turn(from: times[$0] - 0.006, to: times[$0] + 0.006, recipe: recipe, lead: lead).map { $0 / 0.012 }
        }
        let seenShifts = steadyShifts(found.map { $0?.shift }, motion: gyro.map { $0.map(lens.center) },
                                 times: Array(times.dropFirst()), side: Double(max(size.width, size.height)))
        // A phone on a table doesn't turn at all. Any shift seen then is something moving in front of
        // it, which must not move the picture.
        let extra = steps.map { i -> SIMD2<Double> in
            let near = max(0, i - 12)...min(steps.count - 1, i + 12)
            let speeds = near.compactMap { j in gyro[j].map { simd_length($0) / max(1e-6, times[j + 1] - times[j]) } }
            guard !speeds.isEmpty else { return seenShifts[i] }
            let speed = speeds.reduce(0, +) / Double(speeds.count)
            return seenShifts[i] * min(1, max(0, (speed - Self.restingSpeed) / Self.restingSpeed))
        }

        // The camera's direction in every frame, and how far its picture has slid beyond that.
        var directions = [simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)], slides = [SIMD2<Double>.zero], sections = [0]
        for i in steps {
            let turn = gyro[i] ?? visual[i].map { SIMD3($0.y / lens.focal, -$0.x / lens.focal, $0.angle) }
            if let turn, simd_length(lens.center(turn) + extra[i]) < Double(max(size.width, size.height)) * 0.25, abs(turn.z) < 0.35 {
                directions.append(simd_normalize(directions[i] * VideoLens.rotation(turn)))
                slides.append(slides[i] - extra[i])
                sections.append(sections[i])
            } else {
                // Shot cuts and untrackable motion start a new independent path.
                directions.append(simd_quatd(ix: 0, iy: 0, iz: 0, r: 1))
                slides.append(.zero)
                sections.append(sections[i] + 1)
            }
        }
        /// Frames of the same section within `radius` seconds.
        func near(_ i: Int, _ radius: Double) -> Range<Int> {
            var low = i, high = i + 1
            while low > 0, sections[low - 1] == sections[i], times[i] - times[low - 1] <= radius { low -= 1 }
            while high < times.count, sections[high] == sections[i], times[high] - times[i] <= radius { high += 1 }
            return low..<high
        }
        func weight(_ i: Int, _ j: Int, _ spread: Double) -> Double {
            let t = (times[j] - times[i]) / spread
            return exp(-0.5 * t * t)
        }

        let maxZoom = Self.maximumZoom
        // Readout skew doesn't depend on the smoothing, so find it once.
        let skews = times.indices.map { i -> (sway: SIMD3<Double>, bend: SIMD3<Double>) in
            guard readout != 0 else { return (.zero, .zero) }
            let half = abs(readout) / 2
            let after = motion.turn(from: times[i], to: times[i] + half, recipe: recipe, lead: lead) ?? .zero
            let before = motion.turn(from: times[i] - half, to: times[i], recipe: recipe, lead: lead) ?? .zero
            return ((after + before) * (readout > 0 ? 0.5 : -0.5), (after - before) * 0.5)
        }
        /// The weighted average of a path around a frame.
        func average(_ path: [CameraPlace], _ i: Int, _ range: Range<Int>, _ weight: (Int) -> Double) -> CameraPlace {
            var direction = SIMD4<Double>.zero, slide = SIMD2<Double>.zero, total = 0.0
            let reference = path[i].direction.vector
            for j in range {
                let w = weight(j), q = path[j].direction.vector
                direction += q * (simd_dot(q, reference) < 0 ? -w : w)
                slide += path[j].slide * w
                total += w
            }
            return .init(direction: simd_normalize(simd_quatd(vector: direction)), slide: slide / total)
        }
        /// The correction that shows frame `i` from `place`.
        func view(_ i: Int, from place: CameraPlace) -> VideoView {
            VideoView(turn: directions[i].inverse * place.direction, shift: slides[i] - place.slide, sway: skews[i].sway, bend: skews[i].bend)
        }

        /// The share of a correction that keeps the crop filled with picture.
        func share(_ view: VideoView, _ zoom: Double) -> Double {
            if view.covers(size: size, zoom: zoom, lens: lens) { return 1 }
            var low = 0.0, high = 1.0
            for _ in 0..<12 {
                let middle = (low + high) / 2
                if view.scaled(middle).covers(size: size, zoom: zoom, lens: lens) { low = middle } else { high = middle }
            }
            return low
        }
        // Smooth the path again and again, and after each pass pull back only the frames whose crop
        // would leave the picture. Walking sway and small drifts smooth away, so a phone held still
        // comes to rest, while a pan still pulls the picture along. The crop is one size for the
        // whole take, so a take that needs a large one anyway can use all of it.
        let recorded = times.indices.map { CameraPlace(direction: directions[$0], slide: slides[$0]) }
        let gentle = times.indices.map { i in average(recorded, i, near(i, 0.45)) { weight(i, $0, 0.16) } }
        let needed = times.indices.map { view($0, from: gentle[$0]).requiredZoom(size: size, limit: maxZoom, lens: lens) }.max() ?? 1
        let budget = min(maxZoom, max(Self.comfortableZoom, needed))
        var places = gentle
        for _ in 0..<Self.passes {
            let smoother = times.indices.map { i in average(places, i, near(i, 0.75)) { weight(i, $0, 0.30) } }
            places = times.indices.map { i in
                // Stopping short of the edge leaves room to round off these points below.
                let kept = share(view(i, from: smoother[i]), 1 + (budget - 1) * 0.8)
                return kept == 1 ? smoother[i] : recorded[i].moved(toward: smoother[i], by: kept)
            }
        }
        // Round off the points where frames were pulled back.
        places = times.indices.map { i in average(places, i, near(i, 0.45)) { weight(i, $0, 0.16) } }

        var views: [VideoView] = [], strengths: [Double] = []
        for i in times.indices {
            let view = view(i, from: places[i])
            let strength = share(view, budget)
            views.append(view)
            strengths.append(strength)
        }
        // Ease into and out of a bounded correction, never exceeding any frame's own limit.
        if strengths.contains(where: { $0 < 1 }) {
            let floors = times.indices.map { i in near(i, 0.25).map { strengths[$0] }.min() ?? 1 }
            for i in times.indices {
                var sum = 0.0, total = 0.0
                for j in near(i, 0.25) {
                    let w = weight(i, j, 0.12)
                    sum += floors[j] * w
                    total += w
                }
                views[i] = views[i].scaled(sum / total)
            }
        }
        var zoom = views.map { $0.requiredZoom(size: size, limit: maxZoom, lens: lens) }.max() ?? 1
        // A subpixel margin covers interpolation at transformed edges.
        if zoom > 1 { zoom *= 1 + 2 / min(size.width, size.height) }
        return .init(poses: [], zoom: zoom, proxySize: size, gyroFrames: gyro.compactMap { $0 }.count,
                     imageFrames: found.compactMap { $0 }.count, views: views, lens: lens, lead: lead, readout: readout)
    }

    static let maximumZoom = 1.20
    /// Radians a second. A phone in the hand turns several times faster even when held still.
    static let restingSpeed = 0.012
    /// A steady take isn't cropped further than this to smooth it more.
    static let comfortableZoom = 1.12
    /// Each pass smooths over about a third of a second, so this many reach about a second.
    static let passes = 12

    /// The shift left between two frames once the camera's turn is removed. Points near the
    /// edges count more, so the background wins over a subject in the middle.
    static func shift(_ matches: [VideoMatch], turn: SIMD3<Double>, lens: VideoLens, size: CGSize) -> (shift: SIMD2<Double>, inliers: [Int])? {
        guard matches.count >= 4 else { return nil }
        let rotation = VideoLens.rotation(turn), reach = Double(hypot(size.width, size.height)) / 2
        let left = matches.map { $0.previous - lens.turned($0.source, by: rotation) }
        let weights = matches.map { 0.5 + simd_length($0.source) / reach }
        var inliers: [Int] = [], best = 0.0
        for seed in left {
            let agreeing = left.indices.filter { simd_distance(left[$0], seed) <= 1.5 }
            let score = agreeing.reduce(0.0) { $0 + weights[$1] }
            if score > best { best = score; inliers = agreeing }
        }
        guard inliers.count >= 4, best >= 0.4 * weights.reduce(0, +) else { return nil }
        return (inliers.reduce(SIMD2<Double>.zero) { $0 + left[$1] * weights[$1] } / best, inliers)
    }

    /// Shake alone: each value less the average of its neighbors, which holds the pan.
    private static func shake(_ values: [SIMD2<Double>?]) -> [SIMD2<Double>?] {
        values.indices.map { i in
            guard let value = values[i] else { return nil }
            let near = (max(0, i - 3)...min(values.count - 1, i + 3)).compactMap { values[$0] }
            guard near.count >= 4 else { return nil }
            let mean = near.reduce(SIMD2<Double>.zero) { $0 + $1 } / Double(near.count)
            return value - mean
        }
    }

    /// Finds how far frames trail the gyroscope by sliding its shake along the picture's. Keeps the
    /// usual value if the take is too still, or if optical stabilization hides most of the shake.
    static func lead(seen: [SIMD2<Double>?], usual: Double = VideoGyroTrack.frameLead, motion: (Double) -> [SIMD2<Double>?]) -> Double {
        let picture = shake(seen)
        var best = usual, bestMatch = 0.8
        for milliseconds in -12...30 {
            let lead = Double(milliseconds) / 1000
            let gyro = shake(motion(lead))
            var count = 0.0, pictures = 0.0, gyros = 0.0, both = 0.0
            for i in picture.indices {
                guard let p = picture[i], let g = gyro[i] else { continue }
                count += 1
                pictures += simd_dot(p, p)
                gyros += simd_dot(g, g)
                both += simd_dot(p, g)
            }
            guard count >= 24, gyros > 0.25 * count, pictures > 0, both > 0.5 * gyros else { continue }
            let match = both / (pictures * gyros).squareRoot()
            if match > bestMatch { best = lead; bestMatch = match }
        }
        return best
    }

    /// Measures the time from the first row to the last from how much further a turning camera moves
    /// late rows than early ones. Negative if the sensor reads the other way; 0 if the take can't tell.
    static func readout(matches: [[VideoMatch]], inliers: [[Int]], turns: [SIMD3<Double>?], lens: VideoLens,
                        rate: (Int) -> SIMD3<Double>?) -> Double {
        var count = 0.0, xx = 0.0, xy = 0.0, yy = 0.0
        for i in matches.indices where inliers[i].count >= 6 {
            guard let turn = turns[i], let before = rate(i), let now = rate(i + 1) else { continue }
            let rotation = VideoLens.rotation(turn)
            let rows = inliers[i].map { index -> (x: SIMD2<Double>, y: SIMD2<Double>) in
                let match = matches[i][index]
                let skew = (now * simd_dot(match.source, lens.rows) - before * simd_dot(match.previous, lens.rows)) / 2
                // The skew per second is large, so scale it down to stay in the linear range.
                let moved = (lens.turned(match.source, by: VideoLens.rotation(skew * 0.01)) - match.source) / 0.01
                return (moved, match.previous - lens.turned(match.source, by: rotation))
            }
            let x = rows.reduce(SIMD2<Double>.zero) { $0 + $1.x } / Double(rows.count)
            let y = rows.reduce(SIMD2<Double>.zero) { $0 + $1.y } / Double(rows.count)
            for row in rows {
                xx += simd_dot(row.x - x, row.x - x)
                xy += simd_dot(row.x - x, row.y - y)
                yy += simd_dot(row.y - y, row.y - y)
            }
            count += Double(rows.count * 2 - 2)
        }
        guard count >= 200, xx > 0 else { return 0 }
        let time = xy / xx, error = (max(0, yy - time * xy) / count / xx).squareRoot()
        return abs(time) > 5 * error && abs(time) < 0.035 ? time : 0
    }

    /// Splits the leftover shift in two. The part that follows the camera's shake is optical
    /// stabilization, fitted over the whole take so it keeps its speed. The rest is steadied across
    /// neighboring frames, so a bad or missing match, or a subject passing close, doesn't jolt the picture.
    static func steadyShifts(_ shifts: [SIMD2<Double>?], motion: [SIMD2<Double>?], times: [Double], side: Double) -> [SIMD2<Double>] {
        let shiftShake = shake(shifts), motionShake = shake(motion)
        let pairs = shifts.indices.compactMap { i -> (g: SIMD2<Double>, s: SIMD2<Double>)? in
            guard let s = shiftShake[i], let g = motionShake[i] else { return nil }
            return (g, s)
        }
        var gain = 0.0, limit = Double.infinity
        if pairs.count >= 24, pairs.reduce(0.0, { $0 + simd_dot($1.g, $1.g) }) > 0.25 * Double(pairs.count) {
            for _ in 0..<4 {
                let kept = pairs.filter { simd_length($0.s - $0.g * gain) <= limit }
                let both = kept.reduce(0.0) { $0 + simd_dot($1.g, $1.s) }
                let power = kept.reduce(0.0) { $0 + simd_dot($1.g, $1.g) }
                gain = both / max(1e-9, power)
                let left = pairs.map { simd_length($0.s - $0.g * gain) }.sorted()
                limit = max(0.2, 3 * left[left.count / 2])
            }
            gain = min(0.2, max(-1, gain))
        }
        let quick = shifts.indices.map { (motionShake[$0] ?? .zero) * gain }
        let rest = shifts.indices.map { i -> SIMD2<Double>? in
            guard let shift = shifts[i], let g = motion[i] else { return nil }
            let left = shift - quick[i]
            return simd_length(left) < side * 0.015 + 0.35 * simd_length(g) ? left : nil
        }
        return shifts.indices.map { i in
            let near = (max(0, i - 4)...min(shifts.count - 1, i + 4)).compactMap { j in rest[j].map { (shift: $0, time: times[j]) } }
            guard !near.isEmpty else { return quick[i] }
            let middle = SIMD2(near.map(\.shift.x).sorted()[near.count / 2], near.map(\.shift.y).sorted()[near.count / 2])
            // The small starting weight fades the shift out where no match can be trusted.
            var sum = SIMD2<Double>.zero, weight = 0.02
            for item in near {
                let t = (item.time - times[i]) / 0.05, d = simd_length(item.shift - middle) / (side * 0.005)
                let w = exp(-0.5 * t * t - 0.5 * d * d)
                sum += item.shift * w
                weight += w
            }
            return quick[i] + sum / weight
        }
    }

    /// Decode only small log-luma proxies in a separate prepass. Avoid allocating
    /// the full RGB scene or developing any emulsion layers during analysis.
    static func analyze(movie: URL, recipe: VideoRecipe, digitalZoom: Double, shutter: Double? = nil, frameLimit: Int,
                        progress: @Sendable (Int) async -> Void) async throws -> VideoStabilization? {
        let asset = AVURLAsset(url: movie)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: VideoLog.pixelFormat])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? FilmError.message("Unable to analyze video motion.") }
        defer { reader.cancelReading() }
        let context = CIContext(options: [.cacheIntermediates: false])
        var previous: CGImage?
        // Motion from each frame to the one before it, so these start at the second frame.
        var matched: [[VideoMatch]] = [], visuals: [VideoPose?] = [], times: [Double] = []
        var lens: VideoLens?
        var size = CGSize.zero
        var start: Double?
        while times.count < frameLimit, let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            let timestamp = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if start == nil { start = timestamp }
            let time = timestamp - (start ?? timestamp)
            guard let image = try autoreleasepool(invoking: { try proxy(pixels, recipe: recipe, zoom: digitalZoom, context: context) }) else {
                throw FilmError.message("Could not analyze a video frame.")
            }
            size = .init(width: image.width, height: image.height)
            if lens == nil { lens = recipe.motion?.lens(recipe: recipe, zoom: digitalZoom, size: size) }
            if let previous, let previousTime = times.last {
                if let lens, let turn = recipe.motion?.turn(from: previousTime, to: time, recipe: recipe) {
                    let rotation = VideoLens.rotation(turn)
                    matched.append(autoreleasepool { matches(current: image, previous: previous) { lens.turned($0, by: rotation) } })
                    visuals.append(nil)
                } else {
                    matched.append([])
                    visuals.append(autoreleasepool { imageAlignment(current: image, previous: previous) })
                }
            }
            times.append(time)
            previous = image
            if times.count % 8 == 0 { await progress(times.count) }
        }
        if reader.status == .failed { throw reader.error ?? FilmError.message("Video motion analysis stopped early.") }
        guard times.count > 1, size.width > 0, size.height > 0 else { return nil }
        if let motion = recipe.motion, let lens,
           let steadied = steady(matches: matched, visual: visuals, motion: motion, recipe: recipe, lens: lens, times: times, size: size, shutter: shutter) {
            return steadied
        }
        var path = [VideoPose.zero], sections = [0]
        for alignment in visuals {
            if let alignment, hypot(alignment.x, alignment.y) < max(size.width, size.height) * 0.25, abs(alignment.angle) < 0.35 {
                path.append(alignment.followed(by: path[path.count - 1]))
                sections.append(sections[sections.count - 1])
            } else {
                // Shot cuts and untrackable motion start a new independent path.
                path.append(.zero)
                sections.append(sections[sections.count - 1] + 1)
            }
        }
        return smooth(path: path, times: times, sections: sections, size: size,
                      gyroFrames: 0, imageFrames: visuals.compactMap { $0 }.count)
    }

    private static func proxy(_ buffer: CVPixelBuffer, recipe: VideoRecipe, zoom: Double, context: CIContext) throws -> CGImage? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        // Zoomed takes keep only the middle, which needs as many pixels as a whole frame.
        let factor = min(1, 480 * max(1, zoom) / Double(max(w, h)))
        let width = max(2, Int(Double(w) * factor)), height = max(2, Int(Double(h) * factor))
        var data = Data(count: width * height)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let dest = bytes.bindMemory(to: UInt8.self)
            // Average every pixel, since skipping some makes edges crawl as the picture moves.
            let columns = (0...width).map { $0 * w / width }
            var sums = [Int](repeating: 0, count: width)
            for y in 0..<height {
                let rows = (y * h / height)..<max(y * h / height + 1, (y + 1) * h / height)
                for x in 0..<width { sums[x] = 0 }
                for row in rows {
                    let src = (base + row * stride).assumingMemoryBound(to: UInt16.self)
                    for x in 0..<width { for column in columns[x]..<columns[x + 1] { sums[x] += Int(src[column]) } }
                }
                for x in 0..<width { dest[y * width + x] = UInt8(sums[x] / (256 * rows.count * (columns[x + 1] - columns[x]))) }
            }
        }
        let gray = CIImage(bitmapData: data, bytesPerRow: width, size: .init(width: width, height: height),
                           format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        let upright = LogVideoDecoder.uprightCrop(gray, recipe: recipe, zoom: zoom, maxLongSide: 384)
        return context.createCGImage(upright, from: upright.extent)
    }

    /// Match textured patches across the image. `predict` says about where a point of the
    /// current frame was in the previous one.
    static func matches(current: CGImage, previous: CGImage, predict: (SIMD2<Double>) -> SIMD2<Double>) -> [VideoMatch] {
        let w = current.width, h = current.height
        guard w == previous.width, h == previous.height, w >= 64, h >= 64 else { return [] }
        func samples(_ image: CGImage) -> [UInt8]? {
            var pixels = [UInt8](repeating: 0, count: w * h)
            let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                              bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            return rendered ? pixels : nil
        }
        guard let floating = samples(current), let reference = samples(previous) else { return [] }
        let center = SIMD2(Double(w - 1) / 2, Double(h - 1) / 2)
        var pairs: [VideoMatch] = []
        let gridX = 7, gridY = 5, patch = 5, search = 20
        // Choose a well-textured corner from each cell rather than clustering
        // all matches on one subject.
        for gy in 0..<gridY {
            for gx in 0..<gridX {
                let x0 = max(8, gx * w / gridX), x1 = min(w - 8, (gx + 1) * w / gridX)
                let y0 = max(8, gy * h / gridY), y1 = min(h - 8, (gy + 1) * h / gridY)
                guard x1 > x0, y1 > y0 else { continue }
                var bestTexture = 0.0, fx = x0, fy = y0
                for y in stride(from: y0, to: y1, by: 4) {
                    for x in stride(from: x0, to: x1, by: 4) {
                        var xx = 0.0, yy = 0.0, xy = 0.0
                        for v in [-3, 0, 3] {
                            for u in [-3, 0, 3] {
                                let i = (y + v) * w + x + u
                                let dx = Double(Int(floating[i + 1]) - Int(floating[i - 1]))
                                let dy = Double(Int(floating[i + w]) - Int(floating[i - w]))
                                xx += dx * dx; yy += dy * dy; xy += dx * dy
                            }
                        }
                        let texture = min(xx, yy) - abs(xy)
                        if texture > bestTexture { bestTexture = texture; fx = x; fy = y }
                    }
                }
                guard bestTexture > 100 else { continue }
                let source = SIMD2(Double(fx), Double(h - 1 - fy)) - center
                let prediction = predict(source)
                let px = Int((prediction.x + center.x).rounded())
                let py = h - 1 - Int((prediction.y + center.y).rounded())
                let minX = max(patch, px - search), maxX = min(w - patch - 1, px + search)
                let minY = max(patch, py - search), maxY = min(h - patch - 1, py + search)
                guard minX <= maxX, minY <= maxY else { continue }
                // Compare an 11×11 patch sampled at every second pixel first; then
                // refine the best candidate at full pixel resolution.
                func cost(_ x: Int, _ y: Int, step: Int) -> Int {
                    var total = 0
                    for v in stride(from: -patch, through: patch, by: step) {
                        for u in stride(from: -patch, through: patch, by: step) {
                            total += abs(Int(floating[(fy + v) * w + fx + u]) - Int(reference[(y + v) * w + x + u]))
                        }
                    }
                    return total
                }
                var best = Int.max, bx = minX, by = minY
                for y in minY...maxY {
                    for x in minX...maxX {
                        let value = cost(x, y, step: 2)
                        if value < best { best = value; bx = x; by = y }
                    }
                }
                guard best < 36 * 30 else { continue }
                var alternative = Int.max
                for y in stride(from: minY, through: maxY, by: 2) {
                    for x in stride(from: minX, through: maxX, by: 2) where abs(x - bx) > 3 || abs(y - by) > 3 {
                        alternative = min(alternative, cost(x, y, step: 2))
                    }
                }
                guard Double(best) < Double(alternative) * 0.82 else { continue }
                var refined = Int.max, rx = bx, ry = by
                for y in max(minY, by-1)...min(maxY, by+1) {
                    for x in max(minX, bx-1)...min(maxX, bx+1) {
                        let value = cost(x, y, step: 1)
                        if value < refined { refined = value; rx = x; ry = y }
                    }
                }
                // Interpolate between pixels: the difference rises about linearly either side of the match.
                func fraction(_ before: Int, _ after: Int) -> Double {
                    let rise = max(before, after) - refined
                    return rise > 0 ? min(0.5, max(-0.5, Double(before - after) / Double(2 * rise))) : 0
                }
                let sx = rx > minX && rx < maxX ? fraction(cost(rx - 1, ry, step: 1), cost(rx + 1, ry, step: 1)) : 0
                let sy = ry > minY && ry < maxY ? fraction(cost(rx, ry - 1, step: 1), cost(rx, ry + 1, step: 1)) : 0
                pairs.append(.init(source: source, previous: SIMD2(Double(rx) + sx, Double(h - 1 - ry) - sy) - center))
            }
        }
        return pairs
    }

    /// Robustly fit a rigid alignment to matched patches. Consensus rejects independently
    /// moving foreground regions.
    static func imageAlignment(current: CGImage, previous: CGImage) -> VideoPose? {
        // A quick global translation seeds patch search when the camera pans.
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: current)
        let handler = VNImageRequestHandler(cgImage: previous)
        var seed = SIMD2<Double>.zero
        if (try? handler.perform([request])) != nil, let t = request.results?.first?.alignmentTransform,
           hypot(t.tx, t.ty) < Double(max(current.width, current.height)) * 0.22 {
            seed = SIMD2(Double(t.tx), Double(t.ty))
        }
        let pairs = matches(current: current, previous: previous) { $0 + seed }
        guard pairs.count >= 3 else { return nil }
        func fit(_ a: Int, _ b: Int) -> VideoPose? {
            let p = pairs[b].source - pairs[a].source, q = pairs[b].previous - pairs[a].previous
            guard simd_length(p) > 25, abs(simd_length(q) / simd_length(p) - 1) < 0.12 else { return nil }
            let angle = atan2(p.x * q.y - p.y * q.x, simd_dot(p, q))
            guard abs(angle) < 0.35 else { return nil }
            let u = pairs[a].source, v = pairs[a].previous
            let shift = v - SIMD2(cos(angle)*u.x - sin(angle)*u.y, sin(angle)*u.x + cos(angle)*u.y)
            return .init(x: shift.x, y: shift.y, angle: angle)
        }
        func inliers(_ pose: VideoPose) -> [Int] {
            pairs.indices.filter { index in
                let pair = pairs[index]
                let aligned = CGPoint(x: pair.source.x, y: pair.source.y).applying(pose.transform)
                return hypot(aligned.x - pair.previous.x, aligned.y - pair.previous.y) <= 2.5
            }
        }
        var consensus: [Int] = []
        for a in 0..<pairs.count {
            for b in (a+1)..<pairs.count {
                if let pose = fit(a,b) {
                    let matches = inliers(pose)
                    if matches.count > consensus.count { consensus = matches }
                }
            }
        }
        guard consensus.count >= max(3, Int(Double(pairs.count) * 0.45)) else { return nil }
        // Least-squares rigid fit on inliers.
        let n = Double(consensus.count)
        let p = consensus.reduce(SIMD2<Double>.zero) { $0 + pairs[$1].source } / n
        let q = consensus.reduce(SIMD2<Double>.zero) { $0 + pairs[$1].previous } / n
        var dot = 0.0, cross = 0.0
        for index in consensus {
            let a = pairs[index].source - p, b = pairs[index].previous - q
            dot += simd_dot(a,b)
            cross += a.x * b.y - a.y * b.x
        }
        let angle = atan2(cross, dot)
        let shift = q - SIMD2(cos(angle)*p.x - sin(angle)*p.y, sin(angle)*p.x + cos(angle)*p.y)
        return .init(x: shift.x, y: shift.y, angle: angle)
    }
}
