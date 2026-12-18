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
        return info
    }

    static func image(url: URL, input: Input, maxLongSide: CGFloat = 4242, rawColor: Float = defaultRawColor) throws -> CIImage {
        let image: CIImage?
        switch input {
        case .chart:
            return chart()
        case .multiple:
            let recipe = try JSONDecoder().decode(MultipleExposure.self, from: Data(contentsOf: url))
            guard recipe.layers.count == 2 else { throw FilmError.message("The multiple exposure is incomplete.") }
            let folder = url.deletingLastPathComponent()
            let sources = recipe.layers.indices.map { folder.appending(path: recipe.filename($0)) }
            return try multiple(sources: sources, recipe: recipe, maximum: maxLongSide, rawColor: rawColor)
        case .heic:
            image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
        case .bayer, .proRAW, .imported:
            guard let raw = CIRAWFilter(imageURL: url) else {
                throw FilmError.message("The system RAW decoder could not open this DNG.")
            }
            raw.boostAmount = 0
            raw.boostShadowAmount = 0
            // Retain the DNG baseline exposure for the selected sensor.
            raw.shadowBias = 0
            raw.localToneMapAmount = 0
            raw.luminanceNoiseReductionAmount = 0
            raw.colorNoiseReductionAmount = 0
            raw.sharpnessAmount = 0
            raw.detailAmount = 0
            raw.contrastAmount = 0
            raw.isGamutMappingEnabled = false
            if #available(iOS 26.0, macOS 26.0, *) { raw.isHighlightRecoveryEnabled = false }
            raw.extendedDynamicRangeAmount = 1
            // Leave the DNG's as-shot neutral intact so RAW development shares the camera's white balance.
            image = raw.outputImage.map { source in
                rawRendering?.apply(extent: source.extent, arguments: [source, min(1, max(0, rawColor))]) ?? source
            }
        }
        guard let image, !image.extent.isEmpty, !image.extent.isInfinite else {
            throw FilmError.message("This input did not produce a usable scene image.")
        }
        return image
    }

    static func thumbnail(_ image: CIImage) -> Data? {
        CIContext(options: [.workingColorSpace: linear]).jpegRepresentation(of: image, colorSpace: display)
    }

    static func multiple(sources: [URL], recipe: MultipleExposure, maximum: CGFloat, rawColor: Float = defaultRawColor) throws -> CIImage {
        let images = try zip(sources, recipe.layers).map { url, layer in
            guard layer.input != .multiple, layer.input != .chart, layer.gain.isFinite,
                  layer.gain > 0, layer.gain <= 2 else { throw FilmError.message("Invalid multiple exposure layer.") }
            return frame(try image(url: url, input: layer.input, rawColor: rawColor), maxLongSide: maximum, zoom: layer.digitalZoomFactor ?? 1)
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
