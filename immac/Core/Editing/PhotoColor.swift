import CoreImage
import Foundation
import simd
import Synchronization

/// The light and color part of an edit: sliders from -100 to 100, or 0 to 100, plus a filter.
struct PhotoColor: Equatable, Sendable {
    enum Adjustment: String, CaseIterable, Identifiable, Sendable {
        case exposure = "Exposure", brightness = "Brightness", highlights = "Highlights", shadows = "Shadows"
        case contrast = "Contrast", saturation = "Saturation", vibrance = "Vibrance", warmth = "Warmth", tint = "Tint"
        case sharpness = "Sharpness", noise = "Noise", vignette = "Vignette"

        var id: Self { self }

        var range: ClosedRange<Double> {
            switch self {
            case .sharpness, .noise, .vignette: 0...100
            default: -100...100
            }
        }
    }

    /// Looks made from the same adjustments as the sliders.
    enum Filter: String, CaseIterable, Identifiable, Sendable {
        case vivid = "Vivid", vividWarm = "Vivid Warm", vividCool = "Vivid Cool"
        case dramatic = "Dramatic", dramaticWarm = "Dramatic Warm", dramaticCool = "Dramatic Cool"
        case mono = "Mono", silver = "Silver", noir = "Noir"

        var id: Self { self }

        fileprivate var values: [Adjustment: Double] {
            let vivid: [Adjustment: Double] = [.contrast: 20, .saturation: 25, .vibrance: 20]
            let dramatic: [Adjustment: Double] = [.contrast: 45, .highlights: -40, .shadows: 10, .saturation: -20]
            switch self {
            case .vivid: return vivid
            case .vividWarm: return vivid.merging([.warmth: 30]) { $1 }
            case .vividCool: return vivid.merging([.warmth: -30]) { $1 }
            case .dramatic: return dramatic
            case .dramaticWarm: return dramatic.merging([.warmth: 30]) { $1 }
            case .dramaticCool: return dramatic.merging([.warmth: -30]) { $1 }
            case .mono: return [.saturation: -100]
            case .silver: return [.saturation: -100, .contrast: -15, .shadows: 25, .highlights: 25]
            case .noir: return [.saturation: -100, .contrast: 75, .shadows: -40]
            }
        }
    }

    /// Only the sliders that aren't at zero.
    private var values: [Adjustment: Double] = [:]
    var filter: Filter?
    /// 0 to 100.
    var filterStrength: Double = 100

    init() {}

    init(filter: Filter) {
        self.filter = filter
    }

    subscript(adjustment: Adjustment) -> Double {
        get { values[adjustment] ?? 0 }
        set { values[adjustment] = newValue == 0 ? nil : min(max(newValue, adjustment.range.lowerBound), adjustment.range.upperBound) }
    }

    var isNeutral: Bool { values.isEmpty && (filter == nil || filterStrength == 0) }

    /// Without the vignette, which follows the crop and so is drawn after it.
    var beforeCrop: PhotoColor {
        var color = self
        color[.vignette] = 0
        return color
    }

    // MARK: Drawing

    /// Applies everything except the vignette. Brighter-than-white HDR values are kept.
    func apply(to photo: CIImage) -> CIImage {
        var image = photo
        if self[.noise] > 0 {
            image = image.clampedToExtent().applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": self[.noise] / 100 * 0.06, "inputSharpness": 0
            ]).cropped(to: photo.extent)
        }
        // Core Image cuts the table off at white, so an HDR photo is dimmed to fit and brightened again after.
        // The table is finer then, because it covers more.
        let peak = max(1, photo.contentHeadroom), cubeSize = peak > 1 ? 65 : 33
        if let cube = cube(size: cubeSize, peak: peak) {
            image = Self.scaled(image, by: 1 / peak).applyingFilter("CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": cubeSize,
                "inputCubeData": cube,
                "inputColorSpace": CGColorSpace(name: CGColorSpace.extendedDisplayP3)!, // plain Display P3 dulls HDR highlights
                "inputExtrapolate": true
            ])
            image = Self.scaled(image, by: peak)
        }
        if self[.sharpness] > 0 {
            // The radius follows the photo's size, so a small preview looks like the full file.
            let radius = max(photo.extent.width, photo.extent.height) / 3000 * 1.7
            image = image.clampedToExtent().applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: self[.sharpness] / 100 * 1.2, kCIInputRadiusKey: radius
            ]).cropped(to: photo.extent)
        }
        return image
    }

    private static func scaled(_ image: CIImage, by factor: Float) -> CIImage {
        guard factor != 1 else { return image }
        let factor = CGFloat(factor)
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: factor, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: factor, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: factor, w: 0)
        ])
    }

    /// How dark the vignette is at a distance from the middle, where 1 is a corner.
    static func vignetteOpacity(at distance: Double, amount: Double) -> Double {
        let t = min(max((distance - 0.3) / 0.7, 0), 1)
        return amount / 100 * 0.85 * t * t * (3 - 2 * t)
    }

    /// Darkens the corners of an already cropped photo.
    func applyVignette(to photo: CIImage) -> CIImage {
        let amount = self[.vignette], size = 128
        guard amount > 0, !photo.extent.isEmpty else { return photo }
        var pixels = [Float](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let dx = (Double(x) + 0.5) / Double(size) * 2 - 1, dy = (Double(y) + 0.5) / Double(size) * 2 - 1
                let opacity = Self.vignetteOpacity(at: (dx * dx + dy * dy).squareRoot() / 2.0.squareRoot(), amount: amount)
                // The preview darkens the values as displayed, while Core Image works in linear light.
                pixels[(y * size + x) * 4 + 3] = Float(1 - pow(1 - opacity, 2.2))
            }
        }
        let mask = CIImage(
            bitmapData: pixels.withUnsafeBytes { Data($0) }, bytesPerRow: size * 16,
            size: CGSize(width: size, height: size), format: .RGBAf, colorSpace: nil
        )
        let extent = photo.extent
        return mask.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: extent.width / CGFloat(size), y: extent.height / CGFloat(size)))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)
            // Leaves clear places clear, where the background was taken away
            .applyingFilter("CISourceAtopCompositing", parameters: [kCIInputBackgroundImageKey: photo])
    }

    // MARK: Color table

    /// The sliders first, then the filter on top of them.
    private var passes: [Pass] {
        var passes = [Pass(values, strength: 1)]
        if let filter { passes.append(Pass(filter.values, strength: filterStrength / 100)) }
        return passes.filter { !$0.isNeutral }
    }

    private struct Table {
        let color: PhotoColor
        let size: Int
        let peak: Float
        let data: Data?
    }

    /// Every frame of a video needs the same one.
    private static let lastTable = Mutex<Table?>(nil)

    private func cube(size: Int, peak: Float) -> Data? {
        if let last = Self.lastTable.withLock({ $0 }), last.color == self, last.size == size, last.peak == peak { return last.data }
        let data = Self.cube(for: passes, size: size, peak: peak)
        Self.lastTable.withLock { $0 = Table(color: self, size: size, peak: peak, data: data) }
        return data
    }

    /// `peak` is the brightest light in the photo, where 1 is white. The table takes and gives light divided by it.
    private static func cube(for passes: [Pass], size: Int, peak: Float) -> Data? {
        guard !passes.isEmpty else { return nil }
        let steps = (0..<size).map { step in
            let value = Float(step) / Float(size - 1)
            return peak > 1 ? encoded(light(value) * peak) : value
        }
        var data = Data(count: size * size * size * MemoryLayout<SIMD4<Float>>.stride)
        data.withUnsafeMutableBytes { bytes in
            nonisolated(unsafe) let table = bytes.bindMemory(to: SIMD4<Float>.self).baseAddress! // each round fills its own part
            DispatchQueue.concurrentPerform(iterations: size) { blue in
                var index = blue * size * size
                for green in 0..<size {
                    for red in 0..<size {
                        var color = SIMD3(steps[red], steps[green], steps[blue])
                        for pass in passes { color = pass.apply(color) }
                        if peak > 1 {
                            for channel in 0..<3 { color[channel] = encoded(min(light(color[channel]) / peak, 1)) }
                        }
                        table[index] = SIMD4(color, 1)
                        index += 1
                    }
                }
            }
        }
        return data
    }

    /// Display P3's encoding, which carries on above white.
    private static func light(_ value: Float) -> Float {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    private static func encoded(_ light: Float) -> Float {
        light <= 0.0031308 ? light * 12.92 : 1.055 * pow(light, 1 / 2.4) - 0.055
    }

    /// One round of adjustments on display-encoded red, green and blue.
    struct Pass {
        private let gain: SIMD3<Float>
        private let gamma, contrast, shadows, highlights, saturation, vibrance: Float
        private let white, slope: Float
        let isNeutral: Bool

        init(_ values: [Adjustment: Double], strength: Double) {
            func value(_ adjustment: Adjustment) -> Float { Float((values[adjustment] ?? 0) / 100 * strength) }
            // 100 is two stops. Dividing by 2.2 turns gains on light into gains on display values.
            let exposure = value(.exposure) * 2, warmth = value(.warmth) * 0.45, tint = value(.tint) * 0.35
            func gain(_ stops: Float) -> Float { pow(2, stops / 2.2) }
            self.gain = SIMD3(gain(exposure + warmth), gain(exposure - tint), gain(exposure - warmth))
            gamma = pow(2, -value(.brightness) * 0.9)
            contrast = value(.contrast)
            shadows = value(.shadows)
            highlights = value(.highlights)
            saturation = value(.saturation)
            vibrance = value(.vibrance)
            isNeutral = self.gain == SIMD3(repeating: 1) && gamma == 1 && contrast == 0 && shadows == 0
                && highlights == 0 && saturation == 0 && vibrance == 0
            white = Self.curve(1, gamma, contrast, shadows, highlights)
            slope = min(max((white - Self.curve(0.98, gamma, contrast, shadows, highlights)) / 0.02, 0.2), 1)
        }

        func apply(_ input: SIMD3<Float>) -> SIMD3<Float> {
            let lit = input * gain
            let toned = SIMD3(tone(lit.x), tone(lit.y), tone(lit.z))
            let gray = simd_dot(toned, SIMD3(0.229, 0.692, 0.079))
            let high = toned.max(), low = toned.min()
            // Vibrance leaves colors that are already strong mostly alone.
            let amount = max(0, 1 + saturation + vibrance * (1 - (high - low) / max(high, 0.001)))
            return simd_max(SIMD3(repeating: gray) + (toned - gray) * amount, SIMD3(repeating: 0))
        }

        private func tone(_ value: Float) -> Float {
            value > 1 ? white + slope * (value - 1) : Self.curve(value, gamma, contrast, shadows, highlights)
        }

        /// Always rising, from black at 0 to white at 1.
        private static func curve(_ input: Float, _ gamma: Float, _ contrast: Float, _ shadows: Float, _ highlights: Float) -> Float {
            var v = gamma == 1 ? input : pow(input, gamma)
            v += contrast * 2 * (v - 0.5) * v * (1 - v)
            let dark = 1 - v
            v += shadows * (shadows > 0 ? 2 : 0.95) * v * dark * dark * dark
            v += highlights * (highlights > 0 ? 0.95 : 2) * v * v * v * (1 - v)
            return v
        }
    }
}

/// Draws color previews of one photo, away from the main thread.
final class PhotoColorPreview: @unchecked Sendable { // CIContext and CIImage are safe to share
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let full: CIImage, draft: CIImage, small: CIImage

    init(_ photo: CGImage) {
        let image = CIImage(cgImage: photo)
        full = image
        draft = Self.scaled(image, to: 1500)
        small = Self.scaled(image, to: 160)
    }

    private static func scaled(_ image: CIImage, to size: CGFloat) -> CIImage {
        let scale = size / max(image.extent.width, image.extent.height)
        guard scale < 1 else { return image }
        let result = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale])
        return result.cropped(to: result.extent.insetBy(dx: 1, dy: 1))
    }

    /// `isDraft` is quicker, for while a slider is moving.
    func render(_ color: PhotoColor, background: PhotoBackground?, subjects: PhotoSubjects?, isDraft: Bool) -> CGImage? {
        let image = color.apply(to: isDraft ? draft : full)
        guard let background, let mask = try? subjects?.previewMask(for: background.subjects, from: full) else { return draw(image) }
        return draw(background.apply(to: image, mask: mask))
    }

    func thumbnail(_ filter: PhotoColor.Filter?) -> CGImage? {
        draw(filter.map { PhotoColor(filter: $0).apply(to: small) } ?? small)
    }

    private func draw(_ image: CIImage) -> CGImage? {
        context.createCGImage(image, from: image.extent.integral, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
    }

    /// Gentle light and color settings from how bright the photo's pixels are.
    func automatic() -> PhotoColor {
        let width = Int(small.extent.width), height = Int(small.extent.height)
        guard width > 0, height > 0 else { return PhotoColor() }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        context.render(
            small, toBitmap: &pixels, rowBytes: width * 4,
            bounds: CGRect(x: small.extent.minX.rounded(.up), y: small.extent.minY.rounded(.up), width: CGFloat(width), height: CGFloat(height)),
            format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)
        )
        let levels = stride(from: 0, to: pixels.count, by: 4).map { index in
            (0.229 * Double(pixels[index]) + 0.692 * Double(pixels[index + 1]) + 0.079 * Double(pixels[index + 2])) / 255
        }.sorted()
        return Self.automatic(levels: levels)
    }

    /// `levels` are the pixels' brightness from 0 to 1, darkest first.
    static func automatic(levels: [Double]) -> PhotoColor {
        guard !levels.isEmpty else { return PhotoColor() }
        func level(_ share: Double) -> Double { levels[Int(share * Double(levels.count - 1))] }
        let black = level(0.01), dark = level(0.15), middle = level(0.5), bright = level(0.9), white = level(0.99)

        var color = PhotoColor()
        // Move the middle part of the way to a normal brightness, and less when the photo is already bright at the top.
        let stops = min(max(2.2 * log2(0.46 / max(middle, 0.05)) * 0.35, -0.5), 0.8)
        let exposure = stops > 0 ? stops * min(1, max(0, 1.15 - bright)) * 1.6 : stops
        color[.exposure] = (exposure * 50).rounded()
        color[.highlights] = -(max(0, bright - 0.8) * 150).rounded()
        color[.shadows] = (max(0, 0.22 - dark) * 160).rounded()
        color[.contrast] = (max(0, 0.85 - (white - black)) * 60).rounded()
        color[.vibrance] = 15
        return color
    }
}
