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
        try checkZoom()
        // Ordinary rooms keep the usual shutter, dim ones get a longer one, and feeding the result back settles at once.
        let slow: Double = 1.0 / 24, usual: Double = 1.0 / 48, room: Double = 1.0 / 30, dim: Double = 1.0 / 32
        let exposures: [[Double]] = [[120, room, usual], [880, room, usual], [5184, slow, slow], [3200, dim, dim], [0, 0, usual]]
        for exposure in exposures {
            let iso = exposure[0], seconds = exposure[1], expected = exposure[2]
            let limit = VideoShutter.limit(iso: iso, seconds: seconds, maximumISO: 12_000)
            let again = VideoShutter.limit(iso: iso * seconds / limit, seconds: limit, maximumISO: 12_000)
            guard abs(limit - expected) < 1e-9, abs(again - limit) < 1e-9 else { throw FilmError.message("Video shutter limit is wrong: \(iso) \(seconds) \(limit) \(again).") }
        }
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

        // The viewfinder image shows scene color through the sRGB curve, not the log recording.
        let finder = BayerPreview()
        guard let shown = finder.buffer(for: recipe) else { throw FilmError.message("No viewfinder buffer.") }
        try raw.withUnsafeBytes { bytes in
            try encoder.encode(raw: bytes.baseAddress!, rowBytes: rowBytes, rows: sensorHeight, recipe: recipe, into: nil, preview: shown)
        }
        CVPixelBufferLockBaseAddress(shown, .readOnly)
        let shownWidth = CVPixelBufferGetWidth(shown), shownRow = CVPixelBufferGetBytesPerRow(shown)
        let shownBytes = CVPixelBufferGetBaseAddress(shown)!.assumingMemoryBound(to: UInt8.self)
        var worst: Float = 0
        for x in stride(from: 10, to: shownWidth - 2, by: 3) {
            for y in [12, CVPixelBufferGetHeight(shown) * 3 / 4] {
                let value = (expected(x * 2, y * 2) + expected(x * 2 + 1, y * 2)) / 2
                // Soft shoulder, sRGB curve, then the viewfinder's contrast and saturation boost.
                var code = SIMD3<Float>.zero
                for channel in 0..<3 {
                    let light = value[channel], soft = light > 0.5 ? 0.5 + 0.5 * (1 - exp(-2 * (light - 0.5))) : light
                    let plain = min(1, soft > 0.0031308 ? 1.055 * pow(soft, 1 / 2.4) - 0.055 : 12.92 * soft)
                    code[channel] = plain + 0.4 * (plain * plain * (3 - 2 * plain) - plain)
                }
                let luma = simd_dot(code, SIMD3(0.2126, 0.7152, 0.0722))
                for channel in 0..<3 {
                    let boosted = min(1, max(0, luma + 1.75 * (code[channel] - luma)))
                    worst = max(worst, abs(Float(shownBytes[y * shownRow + x * 4 + 2 - channel]) / 255 - boosted))
                }
            }
        }
        let marker = (0..<3).map { shownBytes[2 * shownRow + 2 * 4 + $0] }
        CVPixelBufferUnlockBaseAddress(shown, .readOnly)
        print("viewfinder error", worst, "clipped marker", marker)
        guard worst < 0.02, marker.min()! > 200, marker.max()! - marker.min()! < 6 else {
            throw FilmError.message("The viewfinder image is wrong.")
        }

        // A burst faster than the encoder starts must not lose frames.
        let burstMovie = folder.appending(path: "Burst.mov")
        let burst = try BayerVideoWriter(url: burstMovie, width: size.width, height: size.height, audioSettings: nil)
        try burst.prepare()
        for index in 0..<BayerVideoWriter.videoBacklog {
            let accepted = try raw.withUnsafeBytes { bytes in
                try burst.appendVideo(at: CMTime(value: CMTimeValue(index), timescale: 24)) { buffer in
                    try encoder.encode(raw: bytes.baseAddress!, rowBytes: rowBytes, rows: sensorHeight, recipe: recipe, into: buffer)
                }
            }
            guard accepted else { throw FilmError.message("Frame \(index) of a burst was dropped.") }
        }
        try await burst.finish()
        guard burst.frames == BayerVideoWriter.videoBacklog, burst.unwrittenFrames == 0,
              burst.lastTime == CMTime(value: CMTimeValue(BayerVideoWriter.videoBacklog - 1), timescale: 24) else {
            throw FilmError.message("The burst lost frames: \(burst.frames) written.")
        }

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

        // Selfie: an upright sensor keeps its long side, and the developed frame is mirrored.
        let tall = VideoRecipe.encodedSize(sensorWidth: 3024, sensorHeight: 4224)
        let wide = VideoRecipe.encodedSize(sensorWidth: 4224, sensorHeight: 3024)
        guard tall == (1188, 2112), wide == (2112, 1188) else { throw FilmError.message("Encoded size does not follow the sensor.") }
        for (turn, corner) in [(0.0, "top right"), (90.0, "top left")] {
            var selfie = recipe
            selfie.rotation = turn
            selfie.mirrored = true
            let image = try LogVideoDecoder.scene(buffer, recipe: selfie, zoom: 1, maxLongSide: 4096)
            let w = Int(image.extent.width), h = Int(image.extent.height)
            var pixels = [SIMD4<Float>](repeating: .zero, count: w * h)
            pixels.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: image.extent, format: .RGBAf, colorSpace: SceneDecoder.linear)
            }
            let at = pixels.indices.max { pixels[$0].y < pixels[$1].y }!
            print("mirrored, turned", turn, "size", w, h, "marker at", at % w, at / w, "expected", corner)
            guard at / w < 14, corner == "top right" ? at % w > w - 14 : at % w < 14 else { throw FilmError.message("Selfie video is not mirrored upright.") }
        }
        // Yawing the phone left moves the scene right for the rear camera and, mirrored, left for the selfie camera.
        var held = recipe
        held.rotation = 90
        held.motion = VideoGyroTrack(horizontalFieldOfView: 70, samples: (0...30).map { .init(time: Double($0) / 100, x: 0, y: 0.4, z: 0) })
        let rearTurn = held.motion?.turn(from: 0.05, to: 0.1, recipe: held)
        (held.sensorWidth, held.sensorHeight, held.rotation, held.mirrored) = (sensorHeight, sensorWidth, 0, true)
        let selfieTurn = held.motion?.turn(from: 0.05, to: 0.1, recipe: held)
        guard let rearTurn, let selfieTurn, rearTurn.y > 0, abs(selfieTurn.y + rearTurn.y) < 1e-9, abs(selfieTurn.x) < 1e-9 else {
            throw FilmError.message("Selfie motion does not follow the phone.")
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
        // The first-frame preview must match the first frame of an unstabilized film, also when it starts zoomed in.
        func picture(_ url: URL) throws -> (width: Int, height: Int, pixels: Data) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let pixels = image.dataProvider?.data else { throw FilmError.message("Unreadable picture.") }
            return (image.width, image.height, pixels as Data)
        }
        var steady = settings
        steady.stabilizeVideo = false
        var zoomedIn = recipe
        zoomedIn.zooms = [.init(time: 0, factor: 1.5), .init(time: 0.25, factor: 1)]
        for (name, clip) in [("plain", recipe), ("zoomed", zoomedIn), ("turned", recipe.turned(by: 1))] {
            try clip.write(beside: movie)
            let whole = folder.appending(path: "preview-\(name)")
            try FileManager.default.createDirectory(at: whole, withIntermediateDirectories: true)
            let developer = Developer(resources: resources)
            _ = try await developer.renderVideo(frame: frame, directory: folder, run: whole, settings: steady, report: report,
                                                sourceOverride: movie, maxFrames: 1) { _ in }
            let preview = whole.appending(path: "preview.jpg"), began = Date()
            try await developer.previewVideo(frame: frame, directory: folder, settings: settings, to: preview, sourceOverride: movie)
            print("preview", name, String(format: "%.2f s", Date().timeIntervalSince(began)))
            guard try picture(preview) == picture(whole.appending(path: "scan.jpg")) else {
                throw FilmError.message("The \(name) preview differs from the film's first frame.")
            }
        }
        try recipe.write(beside: movie)
        // The same clip with a zoom in the middle develops to a film of the same size.
        var zoomed = recipe
        zoomed.zooms = [.init(time: 0.1, factor: 1.4), .init(time: 0.25, factor: 2)]
        try zoomed.write(beside: movie)
        let zoomRun = folder.appending(path: "zoom")
        try FileManager.default.createDirectory(at: zoomRun, withIntermediateDirectories: true)
        _ = try await Developer(resources: resources).renderVideo(frame: frame, directory: folder, run: zoomRun, settings: settings,
                                                                  report: report, sourceOverride: movie, maxFrames: 12) { _ in }
        try recipe.write(beside: movie)
        let zoomTrack = try await AVURLAsset(url: zoomRun.appending(path: "film.mov")).loadTracks(withMediaType: .video).first!
        guard try await zoomTrack.load(.naturalSize) == CGSize(width: size.width, height: size.height) else {
            throw FilmError.message("A zoomed clip developed to the wrong size.")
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
        // Turning edits the film in place, one step at a time.
        let turnedURL = run.appending(path: "turned.mov")
        try FileManager.default.copyItem(at: run.appending(path: "film.mov"), to: turnedURL)
        for turns in 1...3 {
            try FileRotation.turn([turnedURL], by: 1, stage: folder.appending(path: "stage"))
            let turned = AVURLAsset(url: turnedURL), picture = try await turned.loadTracks(withMediaType: .video).first!
            let transform = try await picture.load(.preferredTransform), natural = try await picture.load(.naturalSize)
            let shown = CGRect(origin: .zero, size: natural).applying(transform)
            // The top-left corner moves clockwise around the frame.
            let corner = CGPoint.zero.applying(transform)
            let expectedCorner = [CGPoint(x: natural.height, y: 0), CGPoint(x: natural.width, y: natural.height), CGPoint(x: 0, y: natural.width)][turns - 1]
            guard natural == filmSize, shown.origin == .zero, shown.width == (turns == 2 ? natural.width : natural.height), corner == expectedCorner,
                  try await turned.loadTracks(withMediaType: .audio).count == 1, try await turned.load(.duration) == film.load(.duration) else {
                throw FilmError.message("The turned film is wrong: \(transform) \(shown).")
            }
        }
        try FileRotation.turn([turnedURL], by: 1, stage: folder.appending(path: "stage"))
        guard try Data(contentsOf: turnedURL) == Data(contentsOf: run.appending(path: "film.mov")) else { throw FilmError.message("A full turn changed the film.") }
        let identities = try await film.load(.metadata)
        guard let development = AVMetadataItem.metadataItems(from: identities, filteredByIdentifier: ExportIdentity.movieKey).first,
              try await development.load(.stringValue) == report.id.uuidString else {
            throw FilmError.message("The developed film doesn't carry its development's identity.")
        }
        // Turning the original changes how it develops, for rear and mirrored selfie videos alike.
        for mirrored in [nil, true] as [Bool?] {
            var start = recipe
            start.mirrored = mirrored
            for turns in 1...3 {
                let plain = try LogVideoDecoder.scene(buffer, recipe: start, zoom: 1, maxLongSide: 4096)
                let turned = try LogVideoDecoder.scene(buffer, recipe: start.turned(by: turns), zoom: 1, maxLongSide: 4096)
                let wanted = plain.oriented([.up, .right, .down, .left][turns])
                func light(_ image: CIImage) -> [SIMD4<Float>] {
                    var pixels = [SIMD4<Float>](repeating: .zero, count: 32 * 32)
                    let small = image.transformed(by: .init(translationX: -image.extent.minX, y: -image.extent.minY))
                        .transformed(by: .init(scaleX: 32 / image.extent.width, y: 32 / image.extent.height))
                    pixels.withUnsafeMutableBytes { context.render(small, toBitmap: $0.baseAddress!, rowBytes: 512, bounds: CGRect(x: 0, y: 0, width: 32, height: 32), format: .RGBAf, colorSpace: SceneDecoder.linear) }
                    return pixels
                }
                let error = zip(light(turned), light(wanted)).map { simd_length($0 - $1) }.reduce(0, +) / 1024
                guard turned.extent.size == wanted.extent.size, error < 0.02 else { throw FilmError.message("A turned original develops the wrong way: \(turns) \(error).") }
            }
        }
        let captured = folder.appending(path: "original"), stage = folder.appending(path: "stage")
        try FileManager.default.createDirectory(at: captured, withIntermediateDirectories: true)
        let source = captured.appending(path: "Original.mov"), calibration = captured.appending(path: VideoRecipe.filename)
        try FileManager.default.copyItem(at: movie, to: source)
        try recipe.write(beside: source)
        guard try FileRotation.turn([], by: 1, originals: [source, calibration], originalsBy: 1, stage: stage),
              try VideoRecipe.load(beside: source).rotation == 90,
              try await AVURLAsset(url: source).loadTracks(withMediaType: .video).first!.load(.preferredTransform).b == 1 else {
            throw FilmError.message("The original video was not turned.")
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

    /// Zooming keeps the film's size, magnifies about the center and never shows an empty edge.
    private static func checkZoom() throws {
        var recipe = VideoRecipe(width: 256, height: 144, sensorWidth: 512, sensorHeight: 384, bayerPattern: 3, blackLevel: 16,
                                 whiteLevel: 4095, whiteBalanceRed: 1, whiteBalanceBlue: 1, whiteBalanceCCT: nil, colorMatrix: nil,
                                 gainFactor: 1, rotation: 0, frameRate: 24)
        guard recipe.zoom(at: 1, initial: 1.5) == 1.5, recipe.widestZoom(initial: 1.5) == 1.5 else { throw FilmError.message("A steady zoom changed.") }
        recipe.zooms = [.init(time: 0.5, factor: 1.2), .init(time: 1, factor: 2)]
        guard recipe.zoom(at: 0.2, initial: 1.5) == 1.5, recipe.zoom(at: 0.5, initial: 1.5) == 1.2, recipe.zoom(at: 0.9, initial: 1.5) == 1.2,
              recipe.zoom(at: 3, initial: 1.5) == 2, recipe.widestZoom(initial: 1.5) == 1.2 else { throw FilmError.message("Recorded zoom is misread.") }
        var factor = 1.0, steps = 0
        while factor != 3, steps < 100 { let next = VideoZoom.step(from: factor, toward: 3); guard next > factor else { break }; factor = next; steps += 1 }
        guard factor == 3, steps > 5, steps < 24 else { throw FilmError.message("Zoom steps don't settle.") }

        let extent = CGRect(x: 0, y: 0, width: 400, height: 224)
        let mark = CIImage(color: .white).cropped(to: CGRect(x: 248, y: 110, width: 4, height: 4))
        let scene = mark.composited(over: CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2)).cropped(to: extent))
        let context = CIContext()
        let shake = VideoStabilization.smooth(path: (0..<48).map { VideoPose(x: $0 % 2 == 0 ? 5 : -5, y: 3, angle: 0.01) }, times: (0..<48).map { Double($0) / 24 },
                                              sections: Array(repeating: 0, count: 48), size: extent.size, gyroFrames: 0, imageFrames: 47)
        for (closer, plan) in [(1.0, nil), (2.0, nil), (1.0, shake), (2.5, shake)] as [(Double, VideoStabilization?)] {
            let image = VideoStabilization.reframe(scene, closer: closer, stabilization: plan, at: 20, maxLongSide: 200)
            guard image.extent == CGRect(x: 0, y: 0, width: 200, height: 112) else { throw FilmError.message("Zoom changed the film's size.") }
            var pixels = [UInt8](repeating: 0, count: 200 * 112 * 4)
            pixels.withUnsafeMutableBytes { context.render(image, toBitmap: $0.baseAddress!, rowBytes: 800, bounds: image.extent, format: .RGBA8, colorSpace: SceneDecoder.display) }
            guard stride(from: 3, to: pixels.count, by: 4).allSatisfy({ pixels[$0] == 255 }) else { throw FilmError.message("Zoom exposed an empty edge.") }
            if plan == nil {
                let bright = (0..<200 * 112).filter { pixels[$0 * 4] > 180 }
                let x = Double(bright.map { $0 % 200 }.reduce(0, +)) / Double(max(1, bright.count)) + 0.5
                guard !bright.isEmpty, abs(x - (100 + 25 * closer)) < 1 else { throw FilmError.message("Zoom is not centered: \(x).") }
            }
        }
        print("zoom: steady size, centered magnification, full coverage, settles in", steps, "frames")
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
        try checkPerspective()
        try checkSmoothing()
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

    /// Films distant points with a shaking camera that reads its rows one after another, moves its
    /// lens to cancel part of the shake, and runs late against the gyroscope. Edges must end up as steady as the center.
    private static func checkPerspective() throws {
        let size = CGSize(width: 384, height: 216), frames = 96
        let recipe = VideoRecipe(width: 2112, height: 1188, sensorWidth: 4224, sensorHeight: 3024, bayerPattern: 3,
                                 blackLevel: 0, whiteLevel: 4095, whiteBalanceRed: 1, whiteBalanceBlue: 1, whiteBalanceCCT: nil,
                                 colorMatrix: nil, gainFactor: 1, rotation: 90, frameRate: 24)
        // Rows read across the picture's width when a sideways sensor is held upright.
        var level = recipe
        level.rotation = 0
        func rate(_ t: Double) -> SIMD3<Double> {
            SIMD3(0.10 * sin(19 * t) + 0.05 * sin(37 * t + 1), 0.12 * sin(23 * t + 2) + 0.05 * sin(41 * t), 0.05 * sin(17 * t + 3))
        }
        // In bright light the match falls after the timestamp, as measured on real takes.
        for (shutter, expected) in [(1.0 / 4700, -0.0044), (0.01, 0.0005), (1.0 / 30, 0.0122)] as [(Double?, Double)] + [(nil, VideoGyroTrack.frameLead)] {
            guard abs(VideoGyroTrack.frameLead(shutter: shutter) - expected) < 0.001 else { throw FilmError.message("The gyroscope timing ignores the shutter.") }
        }
        let times = (0..<frames).map { Double($0) / 24 }
        let track = VideoGyroTrack(horizontalFieldOfView: 70, samples: (-20...420).map {
            let t = Double($0) / 100, r = rate(t)
            return .init(time: t, x: r.x, y: r.y, z: r.z)
        })
        for (held, trueLead, trueReadout, cancelled) in [(level, 0.012, 0.0, 0.0), (level, 0.020, 0.010, 0.0), (recipe, 0.012, -0.010, 0.0),
                                                         (level, 0.012, 0.010, 0.7), (level, -0.0045, 0.0, 0.0)] {
            guard let lens = track.lens(recipe: held, zoom: 1, size: size) else { throw FilmError.message("No lens geometry.") }
            // Integrate the camera's direction finely, on the gyroscope's clock.
            var directions = [simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)]
            for step in -200..<4200 {
                let from = Double(step) / 1000
                let turn = track.turn(from: from, to: from + 0.001, recipe: held, lead: 0) ?? .zero
                directions.append(directions[directions.count - 1] * VideoLens.rotation(turn))
            }
            func direction(_ t: Double) -> simd_quatd {
                let at = (t + 0.2) * 1000, index = min(directions.count - 2, max(0, Int(at)))
                return simd_slerp(directions[index], directions[index + 1], at - Double(index))
            }
            func film(_ point: SIMD2<Double>, _ frame: Int) -> SIMD2<Double> {
                let time = times[frame] - trueLead
                let slide = lens.turned(.zero, by: direction(time).inverse) * -cancelled
                var at = lens.turned(point, by: direction(time).inverse) + slide
                for _ in 0..<4 {
                    at = lens.turned(point, by: direction(time + simd_dot(at, lens.rows) * trueReadout / 2).inverse) + slide
                }
                return at
            }
            var matches: [[VideoMatch]] = []
            for frame in 1..<frames {
                matches.append((0..<35).map { cell in
                    // Uneven positions, with about a quarter pixel of matching error.
                    let point = SIMD2(Double(cell % 7 - 3) * 50, Double(cell / 7 - 2) * 38)
                    let error = SIMD2(sin(Double(frame * 131 + cell * 57)), cos(Double(frame * 71 + cell * 97))) * 0.25
                    return VideoMatch(source: film(point, frame), previous: film(point, frame - 1) + error)
                })
            }
            guard let result = VideoStabilization.steady(matches: matches, visual: Array(repeating: nil, count: frames - 1), motion: track,
                                                         recipe: held, lens: lens, times: times, size: size),
                  let lead = result.lead, let readout = result.readout else { throw FilmError.message("Gyroscope stabilization failed.") }
            guard abs(readout - trueReadout) < 0.003, cancelled > 0 || abs(lead - trueLead) < 0.0025 else {
                throw FilmError.message("Sensor timing was misread: lead \(lead), readout \(readout).")
            }
            guard result.zoom < 1.22, result.views.allSatisfy({ $0.covers(size: size, zoom: result.zoom, lens: lens) }) else {
                throw FilmError.message("Perspective stabilization exposed an edge.")
            }
            /// How unevenly a distant point moves from frame to frame, in steadied pixels.
            func jitter(_ point: SIMD2<Double>) -> Double {
                let path = (0..<frames).map { frame -> SIMD2<Double> in
                    // Find the steadied position that shows this recorded one.
                    let target = film(point, frame)
                    var at = target
                    for _ in 0..<12 { at += target - result.views[frame].source(of: at, lens: lens) }
                    return at
                }
                let bends = (6..<frames - 6).map { frame -> Double in
                    let around: SIMD2<Double> = path[frame - 1] + path[frame + 1]
                    return simd_length_squared(around - path[frame] * 2)
                }
                return (bends.reduce(0, +) / Double(bends.count)).squareRoot()
            }
            let center = jitter(.zero), edges = [SIMD2(-160.0, 0), SIMD2(160.0, 0), SIMD2(150.0, 85), SIMD2(-150.0, -85)].map(jitter).max() ?? .infinity
            print("perspective: center jitter", center, "edge jitter", edges, "lead", lead, "readout", readout, "crop", result.zoom)
            guard center < 0.15, edges < 0.15 else { throw FilmError.message("The picture's edges jitter.") }

            // The kernel must put each pixel where the geometry says.
            let image = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: CGRect(origin: .zero, size: size))
            guard let sharpest = result.views.indices.max(by: { simd_length(result.views[$0].sway) < simd_length(result.views[$1].sway) }) else { continue }
            let spot = SIMD2(120.0, 60.0)
            let source = result.views[sharpest].source(of: spot, lens: lens) + SIMD2(192, 108)
            let mark = CIImage(color: .white).cropped(to: CGRect(x: source.x.rounded() - 3, y: source.y.rounded() - 3, width: 6, height: 6))
            let warped = result.apply(mark.composited(over: image), at: sharpest)
            var pixels = [UInt8](repeating: 0, count: 384 * 216 * 4)
            pixels.withUnsafeMutableBytes {
                CIContext().render(warped, toBitmap: $0.baseAddress!, rowBytes: 384 * 4, bounds: warped.extent, format: .RGBA8, colorSpace: SceneDecoder.display)
            }
            let bright = (0..<384 * 216).filter { pixels[$0 * 4] > 128 }
            // Rows of the bitmap run downward.
            let count = Double(max(1, bright.count))
            let across = Double(bright.reduce(0) { $0 + $1 % 384 }), down = Double(bright.reduce(0) { $0 + $1 / 384 })
            let x = across / count + 0.5 - 192, y = 108 - down / count - 0.5
            guard !bright.isEmpty, simd_distance(SIMD2(x, y), spot * result.zoom) < 1.5 else {
                throw FilmError.message("The warp kernel disagrees with its geometry: \(x), \(y).")
            }
        }

        // A pan with a little parallax. A close subject captures five matches, and three are missing.
        let motion = [SIMD2<Double>?](repeating: SIMD2(4, -1), count: 40)
        var shifts = [SIMD2<Double>?](repeating: SIMD2(0.8, -0.2), count: 40)
        for i in 10..<15 { shifts[i] = SIMD2(-13, 8) }
        for i in 25..<28 { shifts[i] = nil }
        let steadied = VideoStabilization.steadyShifts(shifts, motion: motion, times: (1...40).map { Double($0) / 24 }, side: 384)
        guard steadied.allSatisfy({ simd_distance($0, SIMD2(0.8, -0.2)) < 0.3 }) else {
            throw FilmError.message("A bad image match disturbed the camera motion.")
        }
    }

    /// Walking sway is steadied, a phone held still comes to rest, and a pan still gets where it was going.
    private static func checkSmoothing() throws {
        let size = CGSize(width: 384, height: 216), frames = 24 * 8
        let recipe = VideoRecipe(width: 2112, height: 1188, sensorWidth: 4224, sensorHeight: 3024, bayerPattern: 3,
                                 blackLevel: 0, whiteLevel: 4095, whiteBalanceRed: 1, whiteBalanceBlue: 1, whiteBalanceCCT: nil,
                                 colorMatrix: nil, gainFactor: 1, rotation: 0, frameRate: 24)
        let times = (0..<frames).map { Double($0) / 24 }
        // Turning rates about the vertical, in radians a second.
        func pan(_ t: Double) -> Double { t > 3 && t < 5 ? 0.25 * (1 - cos(.pi * (t - 3))) : 0 }
        let sway: (Double) -> Double = { 0.09 * cos(2 * .pi * $0) }, tremble: (Double) -> Double = { 0.02 * cos(2 * .pi * 0.7 * $0) }
        for (name, rate, limit) in [("sway", sway, 0.35), ("held still", tremble, 0.25), ("pan", pan, 1.0)] {
            let track = VideoGyroTrack(horizontalFieldOfView: 70, samples: (-20...840).map { .init(time: Double($0) / 100, x: 0, y: rate(Double($0) / 100), z: 0) })
            guard let lens = track.lens(recipe: recipe, zoom: 1, size: size),
                  let result = VideoStabilization.steady(matches: Array(repeating: [], count: frames - 1), visual: Array(repeating: nil, count: frames - 1),
                                                         motion: track, recipe: recipe, lens: lens, times: times, size: size) else {
                throw FilmError.message("Smoothing failed.")
            }
            guard result.zoom < 1.22, result.views.allSatisfy({ $0.covers(size: size, zoom: result.zoom, lens: lens) }) else {
                throw FilmError.message("Smoothing exposed an edge.")
            }
            var recorded = [simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)]
            for i in 1..<frames { recorded.append(recorded[i - 1] * VideoLens.rotation(track.turn(from: times[i - 1], to: times[i], recipe: recipe) ?? .zero)) }
            // Where the camera points, before and after steadying, in pixels moved per frame.
            func speeds(_ path: [simd_quatd]) -> [Double] {
                (25..<frames - 24).map { simd_length(lens.turned(.zero, by: path[$0 - 1].inverse * path[$0])) }
            }
            let steadied = zip(recorded, result.views).map { $0 * $1.turn }
            let before = speeds(recorded).reduce(0, +), after = speeds(steadied).reduce(0, +)
            print("smoothing", name, "keeps", after / before, "of the movement, crop", result.zoom)
            guard after < limit * before + 1 else { throw FilmError.message("Smoothing left too much \(name).") }
            if name == "pan" {
                let turned = (steadied[0].inverse * steadied[frames - 1]).angle, wanted = (recorded[0].inverse * recorded[frames - 1]).angle
                let quickest = speeds(steadied).max() ?? 0, original = speeds(recorded).max() ?? 0
                guard abs(turned - wanted) < 0.02, quickest <= original * 1.02 else { throw FilmError.message("A pan went astray: \(turned) of \(wanted), \(quickest) from \(original).") }
            }
        }
        // Someone walks past a phone standing on a table. Every match follows them, and the picture must not.
        let resting = VideoGyroTrack(horizontalFieldOfView: 70, samples: (-20...840).map { .init(time: Double($0) / 100, x: 0.002, y: -0.002, z: 0.001) })
        let passing = (1..<frames).map { frame -> [VideoMatch] in
            (0..<35).map { cell in
                let point = SIMD2(Double(cell % 7 - 3) * 50, Double(cell / 7 - 2) * 38)
                return VideoMatch(source: point, previous: point + SIMD2(2 * sin(Double(frame) / 12), 0))
            }
        }
        guard let lens = resting.lens(recipe: recipe, zoom: 1, size: size),
              let result = VideoStabilization.steady(matches: passing, visual: Array(repeating: nil, count: frames - 1), motion: resting,
                                                     recipe: recipe, lens: lens, times: times, size: size) else { throw FilmError.message("Smoothing failed.") }
        let moved = result.views.map { simd_length($0.shift) }.max() ?? .infinity
        guard moved < 0.05 else { throw FilmError.message("A passing subject moved a resting picture by \(moved).") }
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
