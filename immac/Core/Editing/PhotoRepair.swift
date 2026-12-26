import Accelerate
import CoreGraphics
import CoreImage
import Foundation
import simd

/// A blemish that was painted over, and where on the photo the texture that hides it comes from.
struct PhotoRepair: Equatable, Sendable {
    /// Long strokes are repaired bit by bit, each from the place that suits it best.
    struct Part: Equatable, Sendable {
        /// Which points of the stroke.
        let points: ClosedRange<Int>
        /// The way to its texture, as a fraction of the photo. Nil fills with the colors around it only.
        let offset: CGSize?
    }

    /// The painted line as fractions of the upright original, from the top left.
    let stroke: [CGPoint]
    /// Half the brush, as a fraction of the photo's longer side.
    let radius: CGFloat
    fileprivate(set) var parts: [Part] = []
}

/// Repairs one photo. Works on whatever size it is given, so the saved file matches the preview.
///
/// Each part takes the texture of a nearby place and shifts its colors until they meet those around the blemish.
actor PhotoRepairer {
    private let photo: CIImage
    private let context: CIContext
    private let width, height: CGFloat
    /// What the last repairs came to, so another one doesn't start over.
    private var done: [(repair: PhotoRepair, patches: [CIImage])] = []

    private static let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    /// The brush's edge fades out over this much more than its radius.
    private static let soft: CGFloat = 1.18

    init(_ photo: CIImage, context: CIContext = CIContext(options: [.cacheIntermediates: false])) {
        self.photo = photo
        self.context = context
        (width, height) = (photo.extent.width, photo.extent.height)
    }

    func image(with repairs: [PhotoRepair]) throws -> CIImage {
        try make(repairs)
        return done.flatMap(\.patches).reduce(photo) { $1.composited(over: $0) }
            .cropped(to: photo.extent)
            // Lost by drawing over it, and colors need it for HDR
            .withHeadroom(photo.contentHeadroom, context: context)
    }

    /// The repaired photo for the screen.
    func picture(with repairs: [PhotoRepair]) throws -> CGImage? {
        context.createCGImage(try image(with: repairs), from: photo.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
    }

    private func make(_ repairs: [PhotoRepair]) throws {
        let same = zip(done, repairs).prefix { $0.repair == $1 }.count
        done.removeSubrange(same...)
        for repair in repairs[same...] {
            var patches: [CIImage] = []
            for part in repair.parts { patches.append(try patch(for: part, of: repair, over: patches)) }
            done.append((repair, patches))
        }
    }

    // MARK: Finding texture

    /// Chooses where the texture for a stroke comes from.
    /// - Parameter source: Where the person said to take it from for the start of the stroke.
    func repair(stroke points: [CGPoint], radius: CGFloat, source: CGPoint?, after repairs: [PhotoRepair]) throws -> PhotoRepair {
        try make(repairs)
        let pixels = radius * max(width, height)
        // Points closer together than this change nothing
        var stroke: [CGPoint] = []
        for (index, point) in points.enumerated() {
            if let last = stroke.last, index < points.count - 1,
               hypot((point.x - last.x) * width, (point.y - last.y) * height) < pixels / 3 { continue }
            stroke.append(point)
        }
        var repair = PhotoRepair(stroke: stroke, radius: radius), patches: [CIImage] = []
        var first = 0
        while first < stroke.count {
            var last = first, length: CGFloat = 0
            while last + 1 < stroke.count {
                let step = hypot((stroke[last + 1].x - stroke[last].x) * width, (stroke[last + 1].y - stroke[last].y) * height)
                if last > first, length + step > pixels * 3 { break }
                length += step
                last += 1
            }
            let range = first...last
            let offset = try source.map { CGSize(width: $0.x - stroke[0].x, height: $0.y - stroke[0].y) }
                ?? findOffset(for: range, of: repair, over: patches)
            let part = PhotoRepair.Part(points: range, offset: offset)
            repair.parts.append(part)
            if last == stroke.count - 1 { break }
            patches.append(try patch(for: part, of: repair, over: patches))
            first = last
        }
        return repair
    }

    /// Looks around the blemish for the place whose surroundings are most like the blemish's own.
    private func findOffset(for range: ClosedRange<Int>, of repair: PhotoRepair, over patches: [CIImage]) throws -> CGSize? {
        let radius = repair.radius * max(width, height), scale = min(1, 10 / radius), small = radius * scale
        let own = bounds(of: repair, range, reach: 1.7)
        let area = own.insetBy(dx: -radius * 7 - 12, dy: -radius * 7 - 12).intersection(CGRect(x: 0, y: 0, width: width, height: height)).integral
        let pixels = try read(area, scale: scale, over: patches)
        let w = pixels.width, h = pixels.height
        let mask = try coverage(of: repair, 0...(repair.stroke.count - 1), in: area, scale: scale, width: w, height: h)
        let part = try coverage(of: repair, range, in: area, scale: scale, width: w, height: h)
        let box = own.offsetBy(dx: -area.minX, dy: -area.minY)
            .applying(CGAffineTransform(scaleX: scale, y: scale)).integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))

        // The pixels under this part, and those just around it
        var inside: [SIMD2<Int32>] = [], around: [SIMD2<Int32>] = []
        for y in Int(box.minY)..<Int(box.maxY) {
            for x in Int(box.minX)..<Int(box.maxX) {
                if part[y * w + x] > 0 { inside.append([Int32(x), Int32(y)]) } else if mask[y * w + x] == 0 { around.append([Int32(x), Int32(y)]) }
            }
        }
        func some(_ all: [SIMD2<Int32>], _ count: Int) -> [SIMD2<Int32>] {
            all.count <= count ? all : (0..<count).map { all[$0 * all.count / count] }
        }
        let wide = around, edge = some(around, 160), middle = some(inside, 120)
        guard !edge.isEmpty, !middle.isEmpty else { return nil }

        return pixels.values.withUnsafeBufferPointer { values in
            mask.withUnsafeBufferPointer { mask in
                func color(_ x: Int, _ y: Int) -> SIMD3<Float> {
                    let i = (y * w + x) * 4
                    return SIMD3(values[i], values[i + 1], values[i + 2])
                }
                func spread(_ places: [SIMD2<Int32>], _ dx: Int, _ dy: Int) -> (mean: SIMD3<Float>, variance: Float) {
                    var sum = SIMD3<Float>.zero, squares = SIMD3<Float>.zero
                    for place in places {
                        let c = color(Int(place.x) + dx, Int(place.y) + dy)
                        sum += c
                        squares += c * c
                    }
                    let mean = sum / Float(places.count), variance = squares / Float(places.count) - mean * mean
                    return (mean, max(0, variance.sum()))
                }
                let normal = spread(edge, 0, 0)
                func cost(_ dx: Int, _ dy: Int, _ edge: [SIMD2<Int32>]) -> Float? {
                    guard Int(box.minX) + dx >= 0, Int(box.minY) + dy >= 0, Int(box.maxX) + dx <= w, Int(box.maxY) + dy <= h else { return nil }
                    // Nothing from under the brush
                    for place in middle where mask[(Int(place.y) + dy) * w + Int(place.x) + dx] > 0 { return nil }
                    var sum = SIMD3<Float>.zero, squares: Float = 0
                    for place in edge {
                        let x = Int(place.x), y = Int(place.y), d = color(x, y) - color(x + dx, y + dy)
                        sum += d
                        squares += simd_length_squared(d)
                    }
                    let count = Float(edge.count), shift = simd_length_squared(sum / count)
                    let texture = spread(middle, dx, dy)
                    // The colors are shifted anyway, so a difference in them matters less than one in the pattern. A place
                    // busier than the surroundings, or of another color than its own, likely holds a blemish or detail itself.
                    let ringThere = sum / count + texture.mean - normal.mean
                    return squares / count - shift + shift * 0.3 + max(0, texture.variance - normal.variance) * 1.5
                        + simd_length_squared(ringThere) * 1.5 + 1e-6 * Float(dx * dx + dy * dy) / Float(small * small)
                }
                let step = max(1, Int(small / 4))
                var best: (cost: Float, dx: Int, dy: Int)?
                for dy in stride(from: -Int(box.minY), through: h - Int(box.maxY), by: step) {
                    for dx in stride(from: -Int(box.minX), through: w - Int(box.maxX), by: step) {
                        if let cost = cost(dx, dy, edge), cost < best?.cost ?? .infinity { best = (cost, dx, dy) }
                    }
                }
                guard let rough = best else { return nil }
                let more = some(wide, 600)
                best = nil
                for dy in (rough.dy - step)...(rough.dy + step) {
                    for dx in (rough.dx - step)...(rough.dx + step) {
                        if let cost = cost(dx, dy, more), cost < best?.cost ?? .infinity { best = (cost, dx, dy) }
                    }
                }
                let found = best ?? rough
                return CGSize(width: CGFloat(found.dx) / scale / width, height: CGFloat(found.dy) / scale / height)
            }
        }
    }

    // MARK: Healing

    /// The repaired bit, with soft edges, to be drawn over the photo.
    private func patch(for part: PhotoRepair.Part, of repair: PhotoRepair, over patches: [CIImage]) throws -> CIImage {
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        let area = bounds(of: repair, part.points, reach: 1.7).insetBy(dx: -3, dy: -3).intersection(whole).integral
        guard !area.isEmpty else { return CIImage.empty() }
        let here = try read(area, over: patches)
        let w = here.width, h = here.height
        let mask = try coverage(of: repair, 0...(repair.stroke.count - 1), in: area, width: w, height: h)
        let alpha = try coverage(of: repair, part.points, in: area, width: w, height: h)
        var there = [Float](repeating: 0, count: w * h * 4)
        if let offset = part.offset {
            // Stay on the photo, when the place was chosen by hand
            let dx = min(max((offset.width * width).rounded(), -area.minX), width - area.maxX)
            let dy = min(max((offset.height * height).rounded(), -area.minY), height - area.maxY)
            there = try read(area.offsetBy(dx: dx, dy: dy), over: patches).values
        }

        // How far the colors differ around the brush, on a coarse grid, which also evens out noise. Under the brush,
        // the difference is spread evenly from all sides, like a film stretched over a frame.
        let cell = max(1, (Float(max(w, h)) / 96).rounded(.up)), size = Int(cell)
        let columns = (w + size - 1) / size, rows = (h + size - 1) / size
        var film = [SIMD4<Float>](repeating: .zero, count: columns * rows) // w counts the pixels
        here.values.withUnsafeBufferPointer { here in
            there.withUnsafeBufferPointer { there in
                mask.withUnsafeBufferPointer { mask in
                    film.withUnsafeMutableBufferPointer { film in
                        for y in 0..<h {
                            for x in 0..<w where mask[y * w + x] == 0 {
                                let i = (y * w + x) * 4
                                film[y / size * columns + x / size] += SIMD4(here[i] - there[i], here[i + 1] - there[i + 1], here[i + 2] - there[i + 2], 1)
                            }
                        }
                    }
                }
            }
        }
        Self.stretch(&film, columns: columns, rows: rows)

        var result = [Float](repeating: 0, count: w * h * 4)
        film.withUnsafeBufferPointer { film in
            there.withUnsafeBufferPointer { there in
                result.withUnsafeMutableBufferPointer { result in
                    for y in 0..<h {
                        let v = min(max((Float(y) + 0.5) / cell - 0.5, 0), Float(rows - 1)), top = Int(v), bottom = min(top + 1, rows - 1)
                        for x in 0..<w where alpha[y * w + x] > 0 {
                            let u = min(max((Float(x) + 0.5) / cell - 0.5, 0), Float(columns - 1)), left = Int(u), right = min(left + 1, columns - 1)
                            let fx = u - Float(left), fy = v - Float(top), i = (y * w + x) * 4
                            let upper = film[top * columns + left] * (1 - fx) + film[top * columns + right] * fx
                            let lower = film[bottom * columns + left] * (1 - fx) + film[bottom * columns + right] * fx
                            let shift = upper * (1 - fy) + lower * fy
                            for channel in 0..<3 { result[i + channel] = max(0, there[i + channel] + shift[channel]) }
                        }
                    }
                }
            }
        }
        Self.power(&result, 2.2)
        for index in 0..<(w * h) {
            let cover = Float(alpha[index]) / 255, i = index * 4
            result[i] *= cover
            result[i + 1] *= cover
            result[i + 2] *= cover
            result[i + 3] = cover
        }
        return CIImage(
            bitmapData: result.withUnsafeBytes { Data($0) }, bytesPerRow: w * 16, size: CGSize(width: w, height: h),
            format: .RGBAf, colorSpace: Self.space
        ).transformed(by: CGAffineTransform(translationX: photo.extent.minX + area.minX, y: photo.extent.maxY - area.maxY))
    }

    /// Fills the cells that counted no pixels, so that each is the average of its neighbors.
    private static func stretch(_ film: inout [SIMD4<Float>], columns: Int, rows: Int) {
        var sum = SIMD4<Float>.zero, open: [Int] = []
        for index in film.indices {
            let count = film[index].w
            if count > 0 {
                film[index] /= count
                sum += film[index]
            } else {
                open.append(index)
            }
        }
        guard sum.w > 0, !open.isEmpty else { return }
        for index in open { film[index] = sum / sum.w }
        film.withUnsafeMutableBufferPointer { film in
            for _ in 0..<150 {
                for index in open {
                    let x = index % columns, y = index / columns
                    var total = SIMD4<Float>.zero, count: Float = 0
                    if x > 0 { total += film[index - 1]; count += 1 }
                    if x < columns - 1 { total += film[index + 1]; count += 1 }
                    if y > 0 { total += film[index - columns]; count += 1 }
                    if y < rows - 1 { total += film[index + columns]; count += 1 }
                    // Overshooting gets there sooner
                    film[index] += (total / count - film[index]) * 1.7
                }
            }
        }
    }

    // MARK: Pixels

    private struct Pixels {
        let width, height: Int
        /// Red, green, blue and alpha, brightness spaced as the eye sees it.
        var values: [Float]
    }

    /// Around the points of a stroke, in pixels from the top left.
    private func bounds(of repair: PhotoRepair, _ range: ClosedRange<Int>, reach: CGFloat) -> CGRect {
        let points = repair.stroke[range].map { CGPoint(x: $0.x * width, y: $0.y * height) }
        let xs = points.map(\.x), ys = points.map(\.y), radius = repair.radius * max(width, height) * reach
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!).insetBy(dx: -radius, dy: -radius)
    }

    /// The photo with the repairs so far. Beyond its edges, the outermost pixels go on.
    private func read(_ area: CGRect, scale: CGFloat = 1, over patches: [CIImage]) throws -> Pixels {
        let place = CGRect(x: photo.extent.minX + area.minX, y: photo.extent.maxY - area.maxY, width: area.width, height: area.height)
        var image = photo
        for patch in done.flatMap(\.patches) + patches where patch.extent.intersects(place) { image = patch.composited(over: image) }
        image = image.cropped(to: photo.extent).clampedToExtent().transformed(by: CGAffineTransform(translationX: -place.minX, y: -place.minY))
        let w = max(1, Int(area.width * scale)), h = max(1, Int(area.height * scale))
        if scale < 1 {
            // Averages instead of skipping pixels
            image = image.applyingGaussianBlur(sigma: 0.4 / scale)
                .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / area.width, y: CGFloat(h) / area.height))
        }
        var values = [Float](repeating: 0, count: w * h * 4)
        context.render(image, toBitmap: &values, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: Self.space)
        Self.power(&values, 1 / 2.2)
        return Pixels(width: w, height: h, values: values)
    }

    private static func power(_ values: inout [Float], _ exponent: Float) {
        var exponent = exponent, count = Int32(values.count)
        values.withUnsafeMutableBufferPointer { values in
            let base = values.baseAddress!
            var zero: Float = 0
            vDSP_vthr(base, 1, &zero, base, 1, vDSP_Length(count))
            vvpowsf(base, &exponent, base, &count)
        }
    }

    /// How much of each pixel the brush covers, 0 to 255, fading out past its radius. From the top left.
    private func coverage(
        of repair: PhotoRepair, _ range: ClosedRange<Int>, in area: CGRect, scale: CGFloat = 1, width w: Int, height h: Int
    ) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: w * h)
        let points = repair.stroke[range].map { CGPoint(x: ($0.x * width - area.minX) * scale, y: ($0.y * height - area.minY) * scale) }
        let radius = repair.radius * max(width, height) * scale
        try bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { throw PhotoExporter.ExportError.notWritten }
            context.translateBy(x: 0, y: CGFloat(h))
            context.scaleBy(x: 1, y: -1)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            let steps = 12
            for step in 1...steps {
                let share = CGFloat(step) / CGFloat(steps), reach = radius + max(1.5, radius * (Self.soft - 1)) * (1 - share)
                context.setStrokeColor(gray: share, alpha: 1)
                context.setLineWidth(reach * 2)
                context.move(to: points[0])
                if points.count == 1 { context.addLine(to: points[0]) } else { points.dropFirst().forEach { context.addLine(to: $0) } }
                context.strokePath()
            }
        }
        return bytes
    }
}
