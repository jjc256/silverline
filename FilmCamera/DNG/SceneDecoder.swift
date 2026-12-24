import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

enum SceneDecoder {
    static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    static let defaultRawColor: Float = 0.55
    static let display = CGColorSpace(name: CGColorSpace.sRGB)!

    // Expand moderate chroma in linear light before exposing the emulsion.
    // Expand about equal-luminance gray, then lift midtones with a common
    // RGB gain. Keep deep shadows and highlight headroom in the RAW input.
    private static let rawRendering = CIColorKernel(source: """
        kernel vec4 rawRendering(__sample pixel, float strength) {
            vec3 rgb = pixel.rgb;
            float peak = max(rgb.r, max(rgb.g, rgb.b));
            float low = min(rgb.r, min(rgb.g, rgb.b));
            if (low < 0.0 || peak <= 0.0 || peak >= 1.0) return pixel;
            float y = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
            float spread = (peak - low) / peak;
            float moderate = smoothstep(0.04, 0.18, spread) * (1.0 - smoothstep(0.50, 0.85, spread));
            float detail = smoothstep(0.012, 0.05, y) * (1.0 - smoothstep(0.75, 1.0, peak));
            float expansion = 1.0 + strength * moderate * detail;
            float lift = 1.0 + 0.22 * smoothstep(0.025, 0.10, y)
                       * (1.0 - smoothstep(0.40, 0.85, peak));
            lift = min(lift, 1.0 / peak);
            float lowerLimit = y / max(y - low, 0.000001);
            float upperLimit = (1.0 / lift - y) / max(peak - y, 0.000001);
            float gain = max(1.0, min(expansion, min(lowerLimit, upperLimit)));
            return vec4(lift * (vec3(y) + gain * (rgb - vec3(y))), pixel.a);
        }
        """)

    static func importInfo(url: URL, requireDNG: Bool = true) throws -> CaptureInfo {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              (!requireDNG || CGImageSourceGetType(source) as String? == "com.adobe.raw-image"),
              CIRAWFilter(imageURL: url) != nil else {
            throw FilmError.message(requireDNG ? "This file is not a supported DNG." : "This RAW file is unsupported.")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        let exif = properties?[kCGImagePropertyExifDictionary as String] as? [String: Any]
        var info = CaptureInfo()
        info.iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue ?? 100
        info.seconds = exif?[kCGImagePropertyExifExposureTime as String] as? Double ?? 1 / 60
        info.aperture = exif?[kCGImagePropertyExifFNumber as String] as? Double ?? 2
        info.focalLength = exif?[kCGImagePropertyExifFocalLength as String] as? Double
        info.orientation = (properties?[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value
        info.pixelWidth = (properties?[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue
        info.pixelHeight = (properties?[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue
        return info
    }

    static func image(url: URL, input: Input, maxLongSide: CGFloat = 4242, rawColor: Float = defaultRawColor,
                      noiseReduction: RAWNoiseReduction = .init()) throws -> CIImage {
        let image: CIImage?
        switch input {
        case .chart:
            return chart()
        case .multiple:
            let recipe = try JSONDecoder().decode(MultipleExposure.self, from: Data(contentsOf: url))
            guard recipe.layers.count == 2 else { throw FilmError.message("The multiple exposure is incomplete.") }
            let folder = url.deletingLastPathComponent()
            let sources = recipe.layers.indices.map { folder.appending(path: recipe.filename($0)) }
            return try multiple(sources: sources, recipe: recipe, maximum: maxLongSide, rawColor: rawColor,
                                noiseReduction: noiseReduction)
        case .hdr:
            let recipe = try JSONDecoder().decode(HDRBracket.self, from: Data(contentsOf: url))
            guard recipe.exposures.count == 3 else { throw FilmError.message("The HDR bracket is incomplete.") }
            let folder = url.deletingLastPathComponent()
            let images = try (0..<3).map { try linearRAW(folder.appending(path: HDRBracket.filename($0)),
                                                        noiseReduction: noiseReduction) }
            let exposures = recipe.exposures.map { $0.seconds * $0.iso }
            // Green clips first after white balance, at the DNG's baseline exposure gain.
            let baseline = configuredRAW(folder.appending(path: HDRBracket.filename(0)))?.baselineExposure ?? 0
            let merged = try hdr(images, exposures: exposures, shortClip: baseline.isFinite ? exp2(baseline) : 1)
            return renderedRAW(compressHighlights(merged, white: highlightWhite(merged)), rawColor: rawColor)
        case .heic:
            image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
        case .bayer, .proRAW, .imported:
            image = renderedRAW(try linearRAW(url, noiseReduction: noiseReduction), rawColor: rawColor)
        case .video:
            throw FilmError.message("Video frames are developed frame by frame.")
        }
        guard let image, !image.extent.isEmpty, !image.extent.isInfinite else {
            throw FilmError.message("This input did not produce a usable scene image.")
        }
        return image
    }

    private static func linearRAW(_ url: URL, noiseReduction: RAWNoiseReduction) throws -> CIImage {
        guard let raw = configuredRAW(url, noiseReduction: noiseReduction) else {
            throw FilmError.message("The system RAW decoder could not open this DNG.")
        }
        // Apple ProRAW stores part of the capture's exposure in its gain table map,
        // which the decoder applies only with local tone mapping. Restore the map's
        // global gain as plain exposure while leaving its local shaping disabled.
        if raw.isLocalToneMapSupported { raw.exposure = gainTableExposure(url) }
        guard let image = raw.outputImage, !image.extent.isEmpty, !image.extent.isInfinite else {
            throw FilmError.message("The RAW decoder returned no image.")
        }
        return image
    }

    static func configuredRAW(_ url: URL, scale: Float = 1, noiseReduction: RAWNoiseReduction = .init()) -> CIRAWFilter? {
        guard let raw = CIRAWFilter(imageURL: url) else { return nil }
        raw.scaleFactor = scale
        raw.boostAmount = 0
        raw.boostShadowAmount = 0
        // BaselineExposure normalizes the DNG's stored scene values. Keep it for
        // both inputs. Creative local and global tone mapping are independently disabled.
        raw.exposure = 0
        raw.shadowBias = 0
        raw.localToneMapAmount = 0
        // Retain each channel's image-dependent default at the slider midpoint.
        // Changes interpolate from off to automatic to maximum before film rendering.
        if noiseReduction.strength != RAWNoiseReduction.automatic, raw.isLuminanceNoiseReductionSupported {
            let amount = raw.luminanceNoiseReductionAmount
            raw.luminanceNoiseReductionAmount = noiseReduction.amount(for: amount)
        }
        if noiseReduction.strength != RAWNoiseReduction.automatic, raw.isColorNoiseReductionSupported {
            let amount = raw.colorNoiseReductionAmount
            raw.colorNoiseReductionAmount = noiseReduction.amount(for: amount)
        }
        raw.sharpnessAmount = 0
        raw.detailAmount = 0
        raw.contrastAmount = 0
        raw.isGamutMappingEnabled = false
        if #available(iOS 26.0, macOS 26.0, *) { raw.isHighlightRecoveryEnabled = false }
        raw.extendedDynamicRangeAmount = 1
        // Leave the DNG's as-shot neutral intact so RAW development shares the camera's white balance.
        return raw
    }

    /// The exposure, in EV, that the DNG's gain table map applies to the frame's
    /// unclipped midtones: the median per-pixel gain between proxies decoded with
    /// and without the map. Returns 0 when too few pixels can be compared.
    static func gainTableExposure(_ url: URL) -> Float {
        guard let probe = CIRAWFilter(imageURL: url) else { return 0 }
        let longSide = max(probe.nativeSize.width, probe.nativeSize.height)
        guard longSide > 0 else { return 0 }
        let scale = Float(min(1, 512 / longSide))
        let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
        func pixels(toneMapped: Bool) -> [SIMD4<Float>]? {
            // Measure the gain table independently of the image's denoising choices.
            guard let raw = configuredRAW(url, scale: scale, noiseReduction: .disabled) else { return nil }
            raw.localToneMapAmount = toneMapped ? 1 : 0
            guard let image = raw.outputImage, !image.extent.isEmpty, !image.extent.isInfinite else { return nil }
            let width = Int(image.extent.width), height = Int(image.extent.height)
            guard width > 0, height > 0 else { return nil }
            var rgba = [SIMD4<Float>](repeating: .zero, count: width * height)
            rgba.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: width * 16,
                               bounds: image.extent, format: .RGBAf, colorSpace: linear)
            }
            return rgba
        }
        guard let plain = pixels(toneMapped: false), let mapped = pixels(toneMapped: true),
              plain.count == mapped.count else { return 0 }
        func luma(_ p: SIMD4<Float>) -> Float { 0.2126 * p.x + 0.7152 * p.y + 0.0722 * p.z }
        func peak(_ p: SIMD4<Float>) -> Float { max(p.x, max(p.y, p.z)) }
        // Compare the interquartile range of unclipped pixels, where local
        // contrast shaping is weakest and sensor noise does not dominate.
        let usable = plain.indices.filter {
            luma(plain[$0]) > 0.00001 && luma(mapped[$0]) > 0.00001 && peak(plain[$0]) < 0.95 && peak(mapped[$0]) < 0.95
        }
        guard usable.count >= 64 else { return 0 }
        let levels = usable.map { luma(plain[$0]) }.sorted()
        let low = levels[levels.count / 4], high = levels[levels.count * 3 / 4]
        let gains = usable.compactMap { index -> Float? in
            let level = luma(plain[index])
            guard level >= low, level <= high else { return nil }
            return log2(luma(mapped[index]) / level)
        }.filter(\.isFinite).sorted()
        guard gains.count >= 32 else { return 0 }
        return min(4, max(-4, gains[gains.count / 2]))
    }

    static func renderedRAW(_ source: CIImage, rawColor: Float) -> CIImage {
        rawRendering?.apply(extent: source.extent, arguments: [source, min(1, max(0, rawColor))]) ?? source
    }

    /// Bayer video has already been demosaiced into a scene-linear log recording,
    /// so the DNG decoder's adaptive noise controls are unavailable for its frames.
    static func denoiseVideo(_ source: CIImage, noiseReduction: RAWNoiseReduction) -> CIImage {
        guard noiseReduction.strength != 0 else { return source }
        let filter = CIFilter.noiseReduction()
        let defaultLevel = filter.noiseLevel
        let maximum = (filter.attributes["inputNoiseLevel"] as? [String: Any])?[kCIAttributeSliderMax] as? NSNumber
        filter.inputImage = source.clampedToExtent()
        filter.noiseLevel = noiseReduction.amount(for: defaultLevel, maximum: max(defaultLevel, maximum?.floatValue ?? 0.1))
        filter.sharpness = 0
        return filter.outputImage?.cropped(to: source.extent) ?? source
    }

    // Both comparisons take place in the reference exposure's linear-light domain.
    // Clipped channels are compared as censored measurements rather than exact values.
    private static let hdrMerge = CIColorKernel(source: """
        float peak(vec3 a) { return max(a.r, max(a.g, a.b)); }
        float mismatch(vec3 sample, vec3 reference, float ratio) {
            vec3 expected = max(reference * ratio, vec3(0.0));
            vec3 observed = max(sample, vec3(0.0));
            vec3 difference = abs(min(expected, vec3(0.94)) - min(observed, vec3(0.94)));
            // A saturated reference only supplies a lower bound on scene radiance.
            vec3 lower = max(vec3(0.0), min(expected, vec3(0.94)) - min(observed, vec3(0.94)));
            vec3 error = mix(difference, lower, step(vec3(0.94), reference));
            vec3 tolerance = vec3(0.015 + 0.009 * ratio) + 0.16 * max(expected, observed);
            // Channels clip at different levels and change the color, so only luminance
            // is a usable lower bound once the reference clips.
            vec3 luma = vec3(0.2126, 0.7152, 0.0722);
            float e = dot(expected, luma);
            float o = dot(observed, luma);
            float bound = max(0.0, e - o) / (0.015 + 0.009 * ratio + 0.16 * max(e, o));
            return mix(peak(error / tolerance), bound, step(0.94, peak(reference)));
        }
        kernel vec4 merge(__sample low, __sample middle, __sample high, float lowRatio, float highRatio, float lowClip) {
            vec3 ref = middle.rgb;
            float bright = peak(ref);
            float dark = dot(max(ref, vec3(0.0)), vec3(0.2126, 0.7152, 0.0722));
            // BaselineExposure scales the decoded clip point above 1, so neither frame's
            // absolute level shows that it is unclipped. The short exposure always holds
            // at least as much highlight information as the reference.
            float lowWeight = smoothstep(0.65, 0.98, bright) * step(0.99, low.a);
            float highWeight = (1.0 - smoothstep(0.018, 0.15, dark))
                * (1.0 - smoothstep(0.75, 0.98, peak(high.rgb))) * step(0.99, high.a);
            float lowMotion = mismatch(low.rgb, ref, lowRatio);
            float highMotion = mismatch(high.rgb, ref, highRatio);
            lowWeight *= 1.0 - smoothstep(0.7, 1.3, lowMotion);
            highWeight *= 1.0 - smoothstep(0.7, 1.3, highMotion);
            // Channels that clip at different levels turn white lights magenta.
            // Fade to neutral where the short exposure clips too.
            float lowPeak = peak(low.rgb);
            vec3 lowValue = mix(low.rgb, vec3(lowPeak), smoothstep(0.75, 1.0, lowPeak / lowClip)) / lowRatio;
            vec3 highValue = high.rgb / highRatio;
            return vec4(mix(mix(ref, highValue, highWeight), lowValue, lowWeight), middle.a);
        }
        """)

    // Register downsampled linear images against the middle exposure. The robust
    // cost is capped so moving objects cannot dominate the camera-motion estimate.
    static func hdr(_ images: [CIImage], exposures: [Double], shortClip: Float = 1) throws -> CIImage {
        guard images.count == 3, exposures.count == 3,
              exposures.allSatisfy({ $0.isFinite && $0 > 0 }),
              exposures[0] < exposures[1], exposures[1] < exposures[2],
              images.allSatisfy({ $0.extent.size == images[1].extent.size }) else {
            throw FilmError.message("Invalid HDR exposure sequence.")
        }
        let reference = images[1]
        let bounds = reference.extent
        let scale = min(1, 768 / max(bounds.width, bounds.height))
        let width = Int(bounds.width * scale)
        let height = Int(bounds.height * scale)
        guard width >= 16, height >= 16 else { return reference }
        let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
        func samples(_ image: CIImage) -> [Float] {
            var rgba = [SIMD4<Float>](repeating: .zero, count: width * height)
            let reduced = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            rgba.withUnsafeMutableBytes {
                context.render(reduced, toBitmap: $0.baseAddress!, rowBytes: width * 16,
                               bounds: CGRect(x: 0, y: 0, width: width, height: height),
                               format: .RGBAf, colorSpace: linear)
            }
            return rgba.map { max(0, 0.2126 * $0.x + 0.7152 * $0.y + 0.0722 * $0.z) }
        }
        let base = samples(reference)
        var ratios = exposures.map { Float($0 / exposures[1]) }
        var aligned = images
        for index in [0, 2] {
            let other = samples(images[index])
            let ratio = ratios[index]
            let radius = min(80, min(width, height) / 8)
            let coarseStep = max(2, Int(max(width, height) / 96))
            let sampleStep = max(4, Int(max(width, height) / 48))
            // Find the displacement of the source relative to the reference.
            func cost(_ dx: Int, _ dy: Int, stride step: Int) -> Float {
                var error: Float = 0
                var count = 0
                for y in stride(from: radius, to: height - radius, by: step) {
                    for x in stride(from: radius, to: width - radius, by: step) {
                        let a = base[y * width + x]
                        let b = other[(y + dy) * width + x + dx]
                        guard a > 0.008, a < 0.72, b > 0.004, b < 0.85 else { continue }
                        let residual = abs(log2((b + 0.006) / (a * ratio + 0.006)))
                        error += min(residual, 0.8)
                        count += 1
                    }
                }
                return count > 16 ? error / Float(count) + 0.00008 * Float(abs(dx) + abs(dy)) : .infinity
            }
            var dx = 0, dy = 0
            var best = cost(0, 0, stride: sampleStep)
            for y in stride(from: -radius, through: radius, by: coarseStep) {
                for x in stride(from: -radius, through: radius, by: coarseStep) {
                    let score = cost(x, y, stride: sampleStep)
                    if score < best { best = score; dx = x; dy = y }
                }
            }
            let coarseX = dx, coarseY = dy
            best = cost(dx, dy, stride: max(2, sampleStep / 2))
            for y in max(-radius, coarseY - coarseStep)...min(radius, coarseY + coarseStep) {
                for x in max(-radius, coarseX - coarseStep)...min(radius, coarseX + coarseStep) {
                    let score = cost(x, y, stride: max(2, sampleStep / 2))
                    if score < best { best = score; dx = x; dy = y }
                }
            }
            // Refine the metadata ratio with unsaturated registered measurements.
            // This accommodates differences in RAW decoder baseline exposure.
            var measured: [Float] = []
            for y in stride(from: radius, to: height - radius, by: 3) {
                for x in stride(from: radius, to: width - radius, by: 3) {
                    let a = base[y * width + x]
                    let b = other[(y + dy) * width + x + dx]
                    if a > 0.035, a < 0.65, b > 0.018, b < 0.72 { measured.append(b / a) }
                }
            }
            if measured.count >= 32 {
                measured.sort()
                let estimate = measured[measured.count / 2]
                if estimate > ratio * 0.67, estimate < ratio * 1.5 { ratios[index] = estimate }
            }
            aligned[index] = images[index]
                .transformed(by: CGAffineTransform(translationX: bounds.minX - images[index].extent.minX - CGFloat(dx) / scale,
                                                   y: bounds.minY - images[index].extent.minY + CGFloat(dy) / scale))
                .composited(over: CIImage(color: .clear).cropped(to: bounds)).cropped(to: bounds)
            if !best.isFinite || best > 0.55 {
                aligned[index] = CIImage(color: .clear).cropped(to: bounds)
            }
        }
        guard let merged = hdrMerge?.apply(extent: bounds, arguments: [aligned[0], reference, aligned[2], ratios[0], ratios[2], shortClip]) else {
            throw FilmError.message("HDR merge could not be initialized.")
        }
        return merged
    }

    // A logarithmic shoulder with a continuous slope at the knee. Scaling all channels
    // together keeps color, and mapping each one separately fades it toward white as
    // film does. The blend keeps lamps colored without tinting bright white objects.
    private static let highlightShoulder = CIColorKernel(source: """
        kernel vec4 highlightShoulder(__sample pixel, float knee, float curve) {
            float bright = max(pixel.r, max(pixel.g, pixel.b));
            if (bright <= knee) return pixel;
            float mapped = knee + log(1.0 + curve * (bright - knee)) / curve;
            vec3 over = max(pixel.rgb - vec3(knee), vec3(0.0));
            vec3 separate = min(pixel.rgb, vec3(knee)) + log(vec3(1.0) + curve * over) / curve;
            return vec4(mix(pixel.rgb * (mapped / bright), separate, 0.6), pixel.a);
        }
        """)

    /// The scene level of the brightest lights, ignoring isolated hot pixels.
    static func highlightWhite(_ image: CIImage) -> Float {
        let extent = image.extent
        guard !extent.isEmpty, !extent.isInfinite else { return 1 }
        let scale = min(1, 768 / max(extent.width, extent.height))
        let width = Int(extent.width * scale), height = Int(extent.height * scale)
        guard width > 0, height > 0 else { return 1 }
        var rgba = [SIMD4<Float>](repeating: .zero, count: width * height)
        let reduced = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])
        rgba.withUnsafeMutableBytes {
            context.render(reduced, toBitmap: $0.baseAddress!, rowBytes: width * 16,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height),
                           format: .RGBAf, colorSpace: linear)
        }
        let peaks = rgba.map { max($0.x, max($0.y, $0.z)) }.filter(\.isFinite).sorted()
        guard !peaks.isEmpty else { return 1 }
        return min(64, max(1, peaks[Int(Double(peaks.count - 1) * 0.9998)]))
    }

    /// Fit recovered highlights into the range where the film print still separates
    /// tones, just above scene white. Levels up to the knee are unchanged, and a scene
    /// without recovered highlights is returned as it is.
    static func compressHighlights(_ image: CIImage, white: Float) -> CIImage {
        let knee: Float = 0.5, target: Float = 1.2
        guard white.isFinite, white > target * 1.02 else { return image }
        // Solve for the curvature that maps `white` to `target` with unit slope at the knee.
        var low: Float = 0.0001, high: Float = 1000
        for _ in 0..<40 {
            let middle = (low * high).squareRoot()
            if (target - knee) * middle < log(1 + middle * (white - knee)) { low = middle } else { high = middle }
        }
        return highlightShoulder?.apply(extent: image.extent, arguments: [image, knee, high]) ?? image
    }

    static func thumbnail(_ image: CIImage) -> Data? {
        CIContext(options: [.workingColorSpace: linear]).jpegRepresentation(of: image, colorSpace: display)
    }

    static func multiple(sources: [URL], recipe: MultipleExposure, maximum: CGFloat, rawColor: Float = defaultRawColor,
                         noiseReduction: RAWNoiseReduction = .init()) throws -> CIImage {
        let images = try zip(sources, recipe.layers).map { url, layer in
            guard layer.input != .multiple, layer.input != .chart, layer.input != .hdr, layer.gain.isFinite,
                  layer.gain > 0, layer.gain <= 2 else { throw FilmError.message("Invalid multiple exposure layer.") }
            return frame(try image(url: url, input: layer.input, rawColor: rawColor, noiseReduction: noiseReduction),
                         maxLongSide: maximum, zoom: layer.digitalZoomFactor ?? 1)
        }
        guard images.count == 2,
              (images[0].extent.width >= images[0].extent.height) == (images[1].extent.width >= images[1].extent.height) else {
            throw FilmError.message("Choose two photos with the same orientation.")
        }
        let width = min(images[0].extent.width, images[1].extent.width)
        let height = min(images[0].extent.height, images[1].extent.height)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let weighted = images.enumerated().map { index, image in
            let gain = CGFloat(recipe.layers[index].gain)
            return image.transformed(by: CGAffineTransform(scaleX: width / image.extent.width,
                                                            y: height / image.extent.height))
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0)
                ])
        }
        return weighted[0].applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: weighted[1]])
            .cropped(to: bounds)
    }

    static func frame(_ image: CIImage, maxLongSide: CGFloat, zoom: Double = 1) -> CIImage {
        let extent = image.extent
        let ratio: CGFloat = extent.width >= extent.height ? 1.5 : 1 / 1.5
        let factor = zoom.isFinite ? max(1, zoom) : 1
        let width = min(extent.width, extent.height * ratio) / factor
        let height = width / ratio
        let crop = CGRect(x: extent.midX - width / 2, y: extent.midY - height / 2,
                          width: width, height: height)
        let scale = min(1, maxLongSide / max(width, height))
        let fitted = image.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return fitted.cropped(to: CGRect(x: 0, y: 0, width: floor(width * scale), height: floor(height * scale)))
    }

    /// Deterministic scene-linear target with unclipped emitters, neutral steps and a slanted edge.
    static func chart() -> CIImage {
        let width = 900
        let height = 600
        var pixels = [SIMD4<Float>](repeating: .zero, count: width * height)
        let lamps: [SIMD3<Float>] = [[25, 25, 25], [30, 0.02, 0.01], [0.01, 25, 0.02], [0.01, 0.02, 25]]
        let colors: [SIMD3<Float>] = [[0.32, 0.065, 0.045], [0.065, 0.31, 0.072],
                                      [0.042, 0.085, 0.31], [0.35, 0.18, 0.12]]
        for y in 0..<height {
            for x in 0..<width {
                let value: SIMD3<Float>
                if y < 130 {
                    let step = min(20, x * 21 / width)
                    value = SIMD3(repeating: exp2(Float(step) * 0.5 - 8))
                } else if y >= 480 && y < 550 {
                    value = colors[min(3, x / 225)]
                } else if y > 390 {
                    value = Float(x) > 445 + Float(y - 490) * 0.17
                        ? [0.24, 0.24, 0.24] : [0.018, 0.018, 0.018]
                } else {
                    let lamp = min(3, x / 225)
                    let dx = x - (lamp * 225 + 112)
                    let dy = y - 260
                    value = dx * dx + dy * dy < 13 * 13 ? lamps[lamp] : [0.018, 0.024, 0.038]
                }
                pixels[y * width + x] = SIMD4(value.x, value.y, value.z, 1)
            }
        }
        return CIImage(bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
                       size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
    }
}
