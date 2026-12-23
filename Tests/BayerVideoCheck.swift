import AVFoundation
import CoreImage
import Foundation
import simd

/// Round-trips synthetic packed 12-bit Bayer frames through the binning encoder,
/// 10-bit HEVC and the log decoder, then develops a few frames into a film.
@main struct BayerVideoCheck {
    static func main() async throws {
        setvbuf(stdout, nil, _IONBF, 0)
        try checkStabilization()
        try checkDenoising()
        let resources = URL(fileURLWithPath: CommandLine.arguments[1])
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "bayer-video-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { if !CommandLine.arguments.contains("--keep") { try? FileManager.default.removeItem(at: folder) } else { print(folder.path) } }

        let sensorWidth = 512, sensorHeight = 384
        let rowBytes = sensorWidth / 2 * 3
        let black: Float = 16, white: Float = 4095
        let wbRed: Float = 1.5, wbBlue: Float = 3.1
        let size = VideoRecipe.encodedSize(sensorWidth: sensorWidth, sensorHeight: sensorHeight)
        // sRGB to XYZ, so the decoder's camera-to-sRGB matrix is the identity.
        let srgbToXYZ: [Float] = [0.4124564, 0.3575761, 0.1804375, 0.2126729, 0.7151522, 0.0721750, 0.0193339, 0.1191920, 0.9503041]
        var recipe = VideoRecipe(width: size.width, height: size.height, sensorWidth: sensorWidth, sensorHeight: sensorHeight,
                                 bayerPattern: 3, blackLevel: black, whiteLevel: white, whiteBalanceRed: wbRed,
                                 whiteBalanceBlue: wbBlue, whiteBalanceCCT: nil, colorMatrix: srgbToXYZ, gainFactor: 1,
                                 rotation: 0, frameRate: 24)
        let origin = recipe.rawOrigin
        print("encoded", size, "raw origin", origin)

        // Expected white-balanced camera RGB per encoded pixel (before log encoding).
        func expected(_ x: Int, _ y: Int) -> SIMD3<Float> {
            if x < 12 && y < 12 { return SIMD3(repeating: -1) } // clipped marker
            let u = Float(x) / Float(size.width - 1)
            let green = exp2(-12 + 11.8 * u) * (y < size.height / 2 ? 1 : 0.5)
            return SIMD3(green * 0.9, green, green * 0.93)
        }
        // Pack BGGR samples as the camera does: per pair, two high bytes then a byte of low nibbles.
        var raw = [UInt8](repeating: 0, count: rowBytes * sensorHeight)
        func put(_ x: Int, _ y: Int, _ normalized: Float) {
            let code = Int(min(4095, max(0, (normalized * (white - black) + black).rounded())))
            let offset = y * rowBytes + (x / 2) * 3
            raw[offset + x % 2] = UInt8(code >> 4)
            raw[offset + 2] |= UInt8((code & 15) << (4 * (x % 2)))
        }
        for by in 0..<(sensorHeight / 2) {
            for bx in 0..<(sensorWidth / 2) {
                let ex = bx - origin.x / 2, ey = by - origin.y / 2
                var value = (ex >= 0 && ey >= 0 && ex < size.width && ey < size.height) ? expected(ex, ey) : SIMD3(0.01, 0.01, 0.01)
                if value.x < 0 { value = SIMD3(1.2, 1.1, 1.3) } // clips every photosite
                // Frames arrive white balanced; the recipe's factors are informational.
                let r = value.x, g = value.y, b = value.z
                put(bx * 2, by * 2, b); put(bx * 2 + 1, by * 2, g); put(bx * 2, by * 2 + 1, g); put(bx * 2 + 1, by * 2 + 1, r)
            }
        }

        // Encode a clip long enough to exercise sustained audio/video writer backpressure.
        let movie = folder.appending(path: "Original.mov")
        let encoder = try BayerBinningEncoder()
        let writer = try BayerVideoWriter(url: movie, width: size.width, height: size.height, audioSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000
        ])
        var written = 0
        while written < 80 {
            let time = CMTime(value: CMTimeValue(written), timescale: 24)
            let accepted = try raw.withUnsafeBytes { bytes in
                try writer.appendVideo(at: time) { buffer in
                    try encoder.encode(raw: bytes.baseAddress!, rowBytes: rowBytes, rows: sensorHeight, recipe: recipe, into: buffer)
                }
            }
            if accepted {
                writer.appendAudio(try audioSample(at: time))
                written += 1
            } else { try await Task.sleep(for: .milliseconds(5)) }
        }
        try await writer.finish()
        guard writer.hasAudio, writer.droppedAudioSamples == 0 else {
            throw FilmError.message("The original audio was lost.")
        }
        recipe.hasAudio = writer.hasAudio
        recipe.frames = written
        recipe.duration = Double(written) / 24
        try recipe.write(beside: movie)

        // Decode the first frame and compare.
        let asset = AVURLAsset(url: movie)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: VideoLog.pixelFormat])
        reader.add(output)
        guard reader.startReading(), let sample = output.copyNextSampleBuffer(), let buffer = CMSampleBufferGetImageBuffer(sample) else {
            throw FilmError.message("Could not decode the encoded clip: \(reader.error?.localizedDescription ?? "")")
        }
        let image = try LogVideoDecoder.linear(buffer, recipe: recipe)
        let context = CIContext(options: [.workingColorSpace: SceneDecoder.linear])
        var pixels = [SIMD4<Float>](repeating: .zero, count: size.width * size.height)
        pixels.withUnsafeMutableBytes {
            context.render(image, toBitmap: $0.baseAddress!, rowBytes: size.width * 16, bounds: image.extent, format: .RGBAf, colorSpace: SceneDecoder.linear)
        }
        // CIImage(bitmapData:) keeps the first data row at the top of the rendered bitmap.
        var errors: [Float] = [], chroma: [Float] = []
        for y in 2..<(size.height - 2) {
            for x in 14..<(size.width - 2) where !(x < 14 && y < 14) && abs(y - size.height / 2) > 2 {
                let e = expected(x, y)
                guard e.y > 0.001 else { continue }
                let p = pixels[y * size.width + x]
                errors.append(abs(log2(max(1e-6, p.y) / e.y)))
                chroma.append(abs(log2(max(1e-6, p.x / p.y) / (e.x / e.y))) + abs(log2(max(1e-6, p.z / p.y) / (e.z / e.y))))
            }
        }
        errors.sort(); chroma.sort()
        let clipped = pixels[5 * size.width + 5]
        print(String(format: "luminance error EV median %.4f p95 %.4f max %.4f", errors[errors.count / 2], errors[errors.count * 95 / 100], errors.last!))
        print(String(format: "chroma ratio error median %.4f p95 %.4f", chroma[chroma.count / 2], chroma[chroma.count * 95 / 100]))
        print("clipped marker", clipped.x, clipped.y, clipped.z, "expected neutral ≈ 1")
        guard errors[errors.count / 2] < 0.03, errors[errors.count * 95 / 100] < 0.1 else { throw FilmError.message("Round-trip luminance error is too large.") }
        guard chroma[chroma.count / 2] < 0.05 else { throw FilmError.message("Round-trip color error is too large.") }
        guard abs(clipped.x - clipped.y) < 0.05 * clipped.y, abs(clipped.z - clipped.y) < 0.05 * clipped.y, clipped.y > 0.9 else {
            throw FilmError.message("Clipped highlights are not neutral.")
        }

        // Rotation: the clipped marker (top-left) must land top-right after a 90° clockwise turn.
        var rotated = recipe
        rotated.rotation = 90
        let turned = try LogVideoDecoder.scene(buffer, recipe: rotated, zoom: 1, maxLongSide: 4096)
        let tw = Int(turned.extent.width), th = Int(turned.extent.height)
        var turnedPixels = [SIMD4<Float>](repeating: .zero, count: tw * th)
        turnedPixels.withUnsafeMutableBytes {
            context.render(turned, toBitmap: $0.baseAddress!, rowBytes: tw * 16, bounds: turned.extent, format: .RGBAf, colorSpace: SceneDecoder.linear)
        }
        let brightest = turnedPixels.indices.max { turnedPixels[$0].y < turnedPixels[$1].y }!
        print("rotated size", tw, th, "marker at", brightest % tw, brightest / tw)
        guard tw == size.height, th == size.width, brightest % tw > tw - 14, brightest / tw < 14 else {
            throw FilmError.message("Rotation does not place the frame upright.")
        }

        // Develop the complete clip, including its final audio samples.
        guard let stock = try Stock.load(resources: resources).first else { throw FilmError.message("No stock.") }
        var settings = Settings()
        settings.quality = .equivalent
        guard settings.videoStabilizationEnabled else { throw FilmError.message("Video stabilization should default to on.") }
        settings.stabilizeVideo = false
        guard !settings.videoStabilizationEnabled else { throw FilmError.message("Video stabilization should honor an explicit opt-out.") }
        settings.stabilizeVideo = nil
        var info = CaptureInfo(lens: "Synthetic Bayer video")
        info.duration = recipe.duration
        let frame = Frame(id: UUID(), date: Date(), stock: stock, seed: 0x5eed, input: .video, capture: info)
        let run = folder.appending(path: "run")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        let report = Report(id: UUID(), frame: frame.id, stock: stock, seed: frame.seed, input: .video, capture: info,
                            settings: settings, engine: Developer.revision, appVersion: "test", os: "macOS")
        let started = Date()
        let result = try await Developer(resources: resources).renderVideo(frame: frame, directory: folder, run: run, settings: settings,
                                                                          report: report, sourceOverride: movie) { _ in }
        var referenceDigests: [String]?
        for mode in [0, 1, 2, 3] {
            let comparison = folder.appending(path: "comparison-\(mode)")
            try FileManager.default.createDirectory(at: comparison, withIntermediateDirectories: true)
            let comparisonReport = try await Developer(resources: resources).renderVideo(frame: frame, directory: folder,
                run: comparison, settings: settings, report: report, sourceOverride: movie, maxFrames: 12,
                concurrency: mode, verifyPixels: true) { _ in }
            let digests = try JSONDecoder().decode([String].self, from: Data(contentsOf: comparison.appending(path: "video-pixel-digests.json")))
            guard digests.count == 12, comparisonReport.automaticBalanceEV == result.automaticBalanceEV,
                  referenceDigests == nil || referenceDigests == digests else {
                throw FilmError.message("Concurrent video development changed the developed pixels or exposure.")
            }
            referenceDigests = digests
            print("Scheduling mode", mode, "identical", digests.count, "frames")
        }
        let film = AVURLAsset(url: run.appending(path: "film.mov"))
        let filmTrack = try await film.loadTracks(withMediaType: .video).first!
        let filmReader = try AVAssetReader(asset: film)
        // Count decoded pictures; compressed sample streams can include empty marker samples.
        let filmOutput = AVAssetReaderTrackOutput(track: filmTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        filmReader.add(filmOutput)
        filmReader.startReading()
        var filmFrames = 0
        while filmOutput.copyNextSampleBuffer() != nil { filmFrames += 1 }
        let filmSize = try await filmTrack.load(.naturalSize)
        print("developed", filmFrames, "frames at", filmSize, "in", String(format: "%.1f s", Date().timeIntervalSince(started)),
              "balance", result.automaticBalanceEV ?? .nan)
        guard filmFrames == written, Int(filmSize.width) == size.width, Int(filmSize.height) == size.height else {
            throw FilmError.message("The developed film has the wrong frame count or size.")
        }
        for name in ["scan.heic", "scan.jpg", "negative.jpg", "linear.jpg", "recipe.json", "report.json"] {
            guard FileManager.default.fileExists(atPath: run.appending(path: name).path) else { throw FilmError.message("Missing \(name).") }
        }
        guard let originalAudio = try await asset.loadTracks(withMediaType: .audio).first,
              let developedAudio = try await film.loadTracks(withMediaType: .audio).first else {
            throw FilmError.message("Missing audio track.")
        }
        let originalAudioDuration = try await originalAudio.load(.timeRange).duration.seconds
        let developedAudioDuration = try await developedAudio.load(.timeRange).duration.seconds
        print("audio durations original/developed", originalAudioDuration, developedAudioDuration)
        guard developedAudioDuration >= recipe.duration - 0.025 else {
            throw FilmError.message("The developed audio was cut short.")
        }

        // A manifest that promises more frames than the movie contains must fail.
        var truncated = recipe
        truncated.frames += 1
        try truncated.write(beside: movie)
        let failedRun = folder.appending(path: "incomplete")
        try FileManager.default.createDirectory(at: failedRun, withIntermediateDirectories: true)
        do {
            _ = try await Developer(resources: resources).renderVideo(frame: frame, directory: folder, run: failedRun,
                                                                      settings: settings, report: report, sourceOverride: movie) { _ in }
            throw FilmError.message("An incomplete clip was accepted.")
        } catch let error as FilmError {
            guard error.localizedDescription.contains("ended early") else { throw error }
        }
        try recipe.write(beside: movie)
        print("Passed Bayer video round trip, highlight clipping, rotation, stabilization, audio, incomplete-clip rejection and film development.")
    }

    private static func checkDenoising() throws {
        let width = 64, height = 64
        let pixels: [SIMD4<Float>] = (0..<(width * height)).map { index in
            let noise: Float = (index / width + index % width).isMultiple(of: 2) ? 0.005 : -0.005
            return SIMD4(0.18 + noise, 0.18 - noise, 0.18 + noise, 1)
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        let source = CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: height),
                             format: .RGBAf, colorSpace: SceneDecoder.linear)
        let context = CIContext(options: [.workingColorSpace: SceneDecoder.linear])
        func render(_ image: CIImage) -> [SIMD4<Float>] {
            var result = [SIMD4<Float>](repeating: .zero, count: width * height)
            result.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: width * 16, bounds: source.extent,
                               format: .RGBAf, colorSpace: SceneDecoder.linear)
            }
            return result
        }
        let automatic = SceneDecoder.denoiseVideo(source, noiseReduction: .init())
        let off = render(SceneDecoder.denoiseVideo(source, noiseReduction: .disabled))
        let cleaned = render(automatic)
        func residual(_ values: [SIMD4<Float>]) -> Float {
            values.reduce(0) { $0 + abs($1.x - $1.y) } / Float(values.count)
        }
        guard automatic.extent == source.extent, off == render(source), residual(cleaned) < residual(off) else {
            throw FilmError.message("Video denoising did not preserve extent, bypass, or reduce chromatic noise.")
        }
        print("Video noise residual", residual(off), "→", residual(cleaned))
    }

    private static func checkStabilization() throws {
        let width = 384, height = 216
        var pixels = [UInt8](repeating: 16, count: width * height)
        var random: UInt32 = 1
        func next() -> Int {
            random = random &* 1664525 &+ 1013904223
            return Int(random >> 8)
        }
        for _ in 0..<280 {
            let x = next() % (width - 12), y = next() % (height - 12)
            let size = 2 + next() % 9, value = UInt8(next() % 240 + 15)
            for row in y..<y+size {
                for col in x..<x+size { pixels[row * width + col] = value }
            }
        }
        let size = CGSize(width: width, height: height)
        let image = CIImage(bitmapData: Data(pixels), bytesPerRow: width, size: size,
                            format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        let context = CIContext()
        let bounds = image.extent
        guard let reference = context.createCGImage(image, from: bounds) else { throw FilmError.message("Could not create registration fixture.") }
        for motion in [VideoPose(x: 11, y: -6), VideoPose(x: 7, y: 5, angle: 0.045),
                       VideoPose(x: -7, y: -5, angle: -0.045)] {
            let transform = CGAffineTransform(translationX: -bounds.midX, y: -bounds.midY)
                .concatenating(motion.transform)
                .concatenating(.init(translationX: bounds.midX, y: bounds.midY))
            let shifted = image.transformed(by: transform).cropped(to: bounds)
            guard let current = context.createCGImage(shifted, from: bounds),
                  let result = VideoStabilization.imageAlignment(current: current, previous: reference),
                  hypot(result.x - motion.inverse.x, result.y - motion.inverse.y) < 1,
                  abs(result.angle - motion.inverse.angle) < 0.01 else {
                throw FilmError.message("Image motion registration failed.")
            }
        }
        let gyro = VideoGyroTrack(horizontalFieldOfView: 70, samples: (0...30).map {
            .init(time: Double($0) / 100, x: 0.2, y: -0.4, z: 0.5)
        })
        guard let rotation = gyro.rotation(from: 0.025, to: 0.175),
              simd_length(rotation - SIMD3(0.03, -0.06, 0.075)) < 0.0001 else {
            throw FilmError.message("Gyroscope timestamp integration failed.")
        }
        let path = (0..<100).map { i in VideoPose(x: Double(i) * 0.2 + (i % 2 == 0 ? 8 : -8)) }
        let stabilized = VideoStabilization.smooth(path: path, times: (0..<100).map { Double($0) / 24 },
                                                  sections: Array(repeating: 0, count: 100), size: size,
                                                  gyroFrames: 0, imageFrames: 99)
        let before = path[50].x - path[51].x
        let after = (path[50].x - stabilized.poses[50].x) - (path[51].x - stabilized.poses[51].x)
        guard abs(after) < 0.1 * abs(before), stabilized.zoom < 1.22,
              stabilized.poses.allSatisfy({ $0.requiredZoom(size: size) <= stabilized.zoom }) else {
            throw FilmError.message("Camera path smoothing or crop coverage failed.")
        }
        let opaque = CIImage(color: .white).cropped(to: bounds)
        let corrected = stabilized.apply(opaque, at: 50)
        var bitmap = [UInt8](repeating: 0, count: width * height * 4)
        bitmap.withUnsafeMutableBytes {
            context.render(corrected, toBitmap: $0.baseAddress!, rowBytes: width * 4,
                           bounds: bounds, format: .RGBA8, colorSpace: SceneDecoder.display)
        }
        guard stride(from: 3, to: bitmap.count, by: 4).allSatisfy({ bitmap[$0] == 255 }) else {
            throw FilmError.message("Stabilization exposed an empty edge.")
        }
        print("stabilization: known image motion recovered, gyro integration verified, shake reduced from", abs(before), "to", abs(after), "pixels")
    }

    private static func audioSample(at time: CMTime) throws -> CMSampleBuffer {
        let count = 2_000, byteCount = count * 2
        var pcm = (0..<count).map { Int16(sin(Double($0) * 2 * .pi * 440 / 48_000) * 1_000) }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: byteCount,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: byteCount, flags: 0, blockBufferOut: &block) == noErr,
              let block,
              pcm.withUnsafeMutableBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount) }) == noErr else {
            throw FilmError.message("Could not construct test audio data.")
        }
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil,
                                              magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                              formatDescriptionOut: &format) == noErr, let format else {
            throw FilmError.message("Could not construct test audio format.")
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var bytesPerSample = 2
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
                                         sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                         sampleSizeEntryCount: 1, sampleSizeArray: &bytesPerSample, sampleBufferOut: &sample) == noErr,
              let sample else {
            throw FilmError.message("Could not construct test audio sample.")
        }
        return sample
    }
}
