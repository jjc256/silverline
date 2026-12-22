import CoreImage
import Foundation

@main struct RAWNoiseReductionCheck {
    static func main() throws {
        let settings = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(Settings()))
        precondition(settings.rawNoiseReduction.strength == RAWNoiseReduction.automatic)
        let context = CIContext(options: [.workingColorSpace: SceneDecoder.linear, .cacheIntermediates: false])
        for name in CommandLine.arguments.dropFirst() {
            let url = URL(fileURLWithPath: name)
            guard let original = CIRAWFilter(imageURL: url),
                  let automatic = SceneDecoder.configuredRAW(url),
                  let reduced = SceneDecoder.configuredRAW(url, noiseReduction: .init(strength: 0.25)),
                  let increased = SceneDecoder.configuredRAW(url, noiseReduction: .init(strength: 0.75)),
                  let maximum = SceneDecoder.configuredRAW(url, noiseReduction: .init(strength: 1)),
                  let disabled = SceneDecoder.configuredRAW(url, noiseReduction: .disabled) else {
                throw FilmError.message("Cannot decode test DNG.")
            }
            let colorSupported = original.isColorNoiseReductionSupported
            let lumaSupported = original.isLuminanceNoiseReductionSupported
            if colorSupported {
                precondition(automatic.colorNoiseReductionAmount == original.colorNoiseReductionAmount)
                precondition(disabled.colorNoiseReductionAmount == 0 && maximum.colorNoiseReductionAmount == 1)
                precondition(abs(reduced.colorNoiseReductionAmount - original.colorNoiseReductionAmount * 0.5) < 0.001)
                precondition(abs(increased.colorNoiseReductionAmount - (0.5 + original.colorNoiseReductionAmount * 0.5)) < 0.001)
            }
            if lumaSupported {
                precondition(automatic.luminanceNoiseReductionAmount == original.luminanceNoiseReductionAmount)
                precondition(disabled.luminanceNoiseReductionAmount == 0 && maximum.luminanceNoiseReductionAmount == 1)
                precondition(abs(reduced.luminanceNoiseReductionAmount - original.luminanceNoiseReductionAmount * 0.5) < 0.001)
                precondition(abs(increased.luminanceNoiseReductionAmount - (0.5 + original.luminanceNoiseReductionAmount * 0.5)) < 0.001)
            }
            guard let scene = disabled.outputImage else { throw FilmError.message("Empty RAW decode.") }
            let bounds = CGRect(x: floor(scene.extent.midX - 256), y: floor(scene.extent.midY - 256), width: 512, height: 512)
            func sample(_ filter: CIRAWFilter) throws -> [SIMD4<Float>] {
                guard let image = filter.outputImage, image.extent == scene.extent else {
                    throw FilmError.message("Noise reduction changed the source dimensions.")
                }
                var values = [SIMD4<Float>](repeating: .zero, count: 512 * 512)
                values.withUnsafeMutableBytes {
                    context.render(image, toBitmap: $0.baseAddress!, rowBytes: 512 * 16, bounds: bounds,
                                   format: .RGBAf, colorSpace: SceneDecoder.linear)
                }
                return values
            }
            let baseline = try sample(disabled)
            func difference(_ filter: CIRAWFilter) throws -> Double {
                let values = try sample(filter)
                let sum = zip(baseline, values).reduce(0.0) { result, pair in
                    result + Double(abs(pair.0.x - pair.1.x) + abs(pair.0.y - pair.1.y) + abs(pair.0.z - pair.1.z))
                }
                return sum / Double(values.count * 3)
            }
            let reducedDifference = try difference(reduced), increasedDifference = try difference(increased)
            let autoDifference = try difference(automatic)
            print("\(Int(scene.extent.width))×\(Int(scene.extent.height)): chromatic supported=\(colorSupported) default=\(automatic.colorNoiseReductionAmount), luminance supported=\(lumaSupported) default=\(automatic.luminanceNoiseReductionAmount)")
            print("Mean absolute linear RGB change from disabled: auto=\(autoDifference), reduced=\(reducedDifference), increased=\(increasedDifference)")
        }
        print("Passed: automatic decoder values, combined adjustment, and unchanged dimensions.")
    }
}
