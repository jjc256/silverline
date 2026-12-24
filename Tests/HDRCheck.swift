import CoreImage
import Foundation
import simd

@main struct HDRCheck {
    static func main() throws {
        let width = 192, height = 128
        let context = CIContext(options: [.workingColorSpace: SceneDecoder.linear])
        func source(ratio: Float, shiftX: Int, shiftY: Int, moved: Bool) -> CIImage {
            var values: [SIMD4<Float>] = []
            for y in 0..<height {
                for x in 0..<width {
                    let sx = x - shiftX, sy = y - shiftY
                    var value: Float = 0.11 + Float(abs((sx / 7 * 23 + sy / 9 * 17) % 37)) / 85
                    if (50..<80).contains(sx) && (35..<65).contains(sy) { value = 1.8 }
                    if (100..<130).contains(sx) && (35..<65).contains(sy) { value = 0.04 }
                    if (140..<165).contains(sx) && (35..<65).contains(sy) { value = moved ? 0.13 : 0.025 }
                    let signal = min(1, value * ratio)
                    values.append(SIMD4(signal, signal, signal, 1))
                }
            }
            return CIImage(bitmapData: values.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
                           size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: SceneDecoder.linear)
        }
        func sample(_ image: CIImage, _ x: Int, _ y: Int) -> Float {
            var pixel = SIMD4<Float>.zero
            context.render(image, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: x, y: height - 1 - y, width: 1, height: 1),
                           format: .RGBAf, colorSpace: SceneDecoder.linear)
            return pixel.x
        }
        let middle = source(ratio: 1, shiftX: 0, shiftY: 0, moved: false)
        let result = try SceneDecoder.hdr([
            source(ratio: 0.25, shiftX: 5, shiftY: -3, moved: false),
            middle,
            source(ratio: 4, shiftX: -4, shiftY: 6, moved: true)
        ], exposures: [0.25, 1, 4])
        let highlight = sample(result, 65, 50)
        let shadow = sample(result, 115, 50)
        let motion = sample(result, 150, 50)
        FileHandle.standardError.write(Data("HDR highlight=\(highlight), shadow=\(shadow), motion=\(motion)\n".utf8))
        precondition(sample(result, 51, 36) > 1.65, "Align translated highlight edge")
        precondition(highlight > 1.65, "Recover clipped reference highlights")
        precondition(abs(shadow - 0.04) < 0.007, "Normalize shadow exposure")
        precondition(abs(motion - 0.025) < 0.007, "Reject moving objects")

        // DNG BaselineExposure moves the decoded clip point above 1, and white balance gives
        // each channel its own. These levels come from a real bracket. The lights are white,
        // red, and one so bright that it clips in every exposure.
        let clip = SIMD3<Float>(3, 1.57, 3.9)
        func lights(ratio: Float) -> CIImage {
            var values: [SIMD4<Float>] = []
            for y in 0..<height {
                for x in 0..<width {
                    let gray: Float = 0.11 + Float(abs((x / 7 * 23 + y / 9 * 17) % 37)) / 85
                    var value = SIMD3<Float>(repeating: gray)
                    if (35..<65).contains(y) {
                        if (50..<80).contains(x) { value = SIMD3(repeating: 4.4) }
                        if (100..<130).contains(x) { value = SIMD3(4.4, 0.9, 0.45) }
                        if (140..<165).contains(x) { value = SIMD3(repeating: 60) }
                    }
                    let signal = simd_min(value * ratio, clip)
                    values.append(SIMD4(signal.x, signal.y, signal.z, 1))
                }
            }
            return CIImage(bitmapData: values.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
                           size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: SceneDecoder.linear)
        }
        func color(_ image: CIImage, _ x: Int, _ y: Int) -> SIMD4<Float> {
            var pixel = SIMD4<Float>.zero
            context.render(image, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: x, y: height - 1 - y, width: 1, height: 1),
                           format: .RGBAf, colorSpace: SceneDecoder.linear)
            return pixel
        }
        let bright = try SceneDecoder.hdr([lights(ratio: 0.25), lights(ratio: 1), lights(ratio: 4)],
                                          exposures: [0.25, 1, 4], shortClip: 1.57)
        let lamp = color(bright, 65, 50), red = color(bright, 115, 50), sun = color(bright, 150, 50)
        FileHandle.standardError.write(Data("HDR lamp=\(lamp), red=\(red), sun=\(sun)\n".utf8))
        precondition(abs(lamp.x - 4.4) < 0.3 && abs(lamp.y - 4.4) < 0.3, "Recover highlights when the clip point exceeds 1")
        precondition(abs(red.x - 4.4) < 0.3 && red.y < 1.1 && red.z < 0.7, "Recover the color of a clipped light")
        precondition(abs(sun.x - sun.y) < 0.02 * sun.x && abs(sun.z - sun.y) < 0.02 * sun.x,
                     "Keep lights that clip in every exposure neutral")
        let compressed = SceneDecoder.compressHighlights(bright, white: SceneDecoder.highlightWhite(bright))
        let shoulder = color(compressed, 115, 50)
        precondition(shoulder.x <= 1.22 && shoulder.x > 1.5 * shoulder.y, "Compress highlights and keep a red light red")
        precondition(abs(sample(compressed, 5, 5) - sample(bright, 5, 5)) < 0.002, "Leave midtones unchanged")
        print("Passed HDR merge, translation registration, exposure normalization and motion rejection.")
    }
}
