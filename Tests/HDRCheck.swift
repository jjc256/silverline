import CoreImage
import Foundation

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
        print("Passed HDR merge, translation registration, exposure normalization and motion rejection.")
    }
}
