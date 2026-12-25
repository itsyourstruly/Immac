import CoreGraphics
import Foundation

/// Changes that haven't been applied to a photo or video yet.
///
/// The photo is turned, flipped, tilted back or sideways, then straightened, and the crop is taken from what is
/// seen at the end. All rectangles start at the top left.
struct PhotoEdit: Equatable, Sendable {
    /// Clockwise quarter turns, 0 to 3.
    private(set) var quarterTurns = 0
    /// Mirrored left to right.
    private(set) var isFlipped = false
    /// Clockwise degrees, -45 to 45.
    var straighten: Double = 0
    /// Perspective from -45 to 45. Above zero enlarges the top, below zero the bottom.
    var vertical: Double = 0
    /// Perspective from -45 to 45. Above zero enlarges the right side, below zero the left.
    var horizontal: Double = 0
    var color = PhotoColor()
    /// Drawings, shapes and text. Never empty.
    var markup: PhotoMarkup?
    /// Set when the background was taken away.
    var background: PhotoBackground?
    /// Blemishes painted over, in the order they were made. They belong to the original, before any turn or color.
    var repairs: [PhotoRepair] = []
    /// Only used for videos.
    var clip = VideoClip()
    /// The chosen crop as a fraction of the turned photo. `visibleCrop` is what fits once straightened.
    var crop = Self.wholePhoto

    static let wholePhoto = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Size of the photo after quarter turns.
    func frameSize(of source: CGSize) -> CGSize {
        quarterTurns.isMultiple(of: 2) ? source : CGSize(width: source.height, height: source.width)
    }

    mutating func turnClockwise() {
        quarterTurns = (quarterTurns + (isFlipped ? 3 : 1)) % 4
        crop = CGRect(x: 1 - crop.maxY, y: crop.minX, width: crop.height, height: crop.width)
        (vertical, horizontal) = (0 - horizontal, vertical)
        markup?.turnClockwise()
    }

    mutating func turnCounterclockwise() {
        for _ in 0..<3 { turnClockwise() }
    }

    mutating func flip() {
        isFlipped.toggle()
        straighten = 0 - straighten // not -straighten, which turns 0 into a visible "-0.0"
        horizontal = 0 - horizontal
        crop.origin.x = 1 - crop.maxX
        markup?.flip()
    }

    // MARK: Perspective

    /// Where perspective moves the points of the turned photo: every point is divided by its depth,
    /// `w0 + x * kx + y * ky`, measured from the middle. The nearest side keeps its size and the others
    /// grow, so the result always covers the whole frame.
    struct Perspective: Equatable, Sendable {
        let kx, ky, w0: CGFloat
        let center: CGPoint

        func move(_ point: CGPoint) -> CGPoint {
            let depth = w0 + point.x * kx + point.y * ky
            return CGPoint(x: center.x + (point.x - center.x) / depth, y: center.y + (point.y - center.y) / depth)
        }

        /// Where a moved point came from.
        func undo(_ point: CGPoint) -> CGPoint {
            let x = point.x - center.x, y = point.y - center.y
            let depth = (w0 + center.x * kx + center.y * ky) / (1 - x * kx - y * ky)
            return CGPoint(x: center.x + x * depth, y: center.y + y * depth)
        }
    }

    /// `size` is the turned photo's size in any unit. Nil when there is no perspective.
    func perspective(in size: CGSize) -> Perspective? {
        guard vertical != 0 || horizontal != 0, size.width > 0, size.height > 0 else { return nil }
        let up = 0.2 * vertical / 45, right = 0.2 * horizontal / 45
        // A hair under 1, so the photo's soft outermost pixels stay outside the crop.
        let nearest = 0.998 - abs(up) - abs(right)
        return Perspective(
            kx: -2 * right / size.width, ky: 2 * up / size.height, w0: nearest + right - up,
            center: CGPoint(x: size.width / 2, y: size.height / 2)
        )
    }

    /// Which point of the original photo is seen at a point of the frame. Both are fractions, from the top left.
    func sourcePoint(at point: CGPoint, of source: CGSize) -> CGPoint {
        let frame = frameSize(of: source), angle = -straighten * .pi / 180
        let dx = (point.x - 0.5) * frame.width, dy = (point.y - 0.5) * frame.height
        var spot = CGPoint(
            x: frame.width / 2 + dx * cos(angle) - dy * sin(angle), y: frame.height / 2 + dx * sin(angle) + dy * cos(angle)
        )
        if let perspective = perspective(in: frame) { spot = perspective.undo(spot) }
        spot = CGPoint(x: spot.x / frame.width, y: spot.y / frame.height)
        if isFlipped { spot.x = 1 - spot.x }
        for _ in 0..<quarterTurns { spot = CGPoint(x: spot.y, y: 1 - spot.x) }
        return spot
    }

    /// Where a point of the original photo is seen in the frame. The way back from `sourcePoint`.
    func framePoint(of point: CGPoint, in source: CGSize) -> CGPoint {
        var spot = point
        for _ in 0..<quarterTurns { spot = CGPoint(x: 1 - spot.y, y: spot.x) }
        if isFlipped { spot.x = 1 - spot.x }
        let frame = frameSize(of: source), angle = straighten * .pi / 180
        spot = CGPoint(x: spot.x * frame.width, y: spot.y * frame.height)
        if let perspective = perspective(in: frame) { spot = perspective.move(spot) }
        let dx = spot.x - frame.width / 2, dy = spot.y - frame.height / 2
        return CGPoint(
            x: 0.5 + (dx * cos(angle) - dy * sin(angle)) / frame.width, y: 0.5 + (dx * sin(angle) + dy * cos(angle)) / frame.height
        )
    }

    // MARK: Straightening

    /// The crop moved, and shrunk if needed, so it never shows the empty corners of a tilted photo.
    func visibleCrop(of source: CGSize) -> CGRect {
        let frame = frameSize(of: source)
        guard straighten != 0, frame.width > 0, frame.height > 0 else { return crop }
        let angle = straighten * .pi / 180
        let c = cos(angle), s = sin(angle)
        let width = crop.width * frame.width, height = crop.height * frame.height
        // Half the space the crop needs, measured along the tilted photo's own sides.
        let needX = (width * abs(c) + height * abs(s)) / 2
        let needY = (width * abs(s) + height * abs(c)) / 2
        let scale = min(1, frame.width / 2 / needX, frame.height / 2 / needY)

        let dx = (crop.midX - 0.5) * frame.width, dy = (crop.midY - 0.5) * frame.height
        let roomX = max(0, frame.width / 2 - needX * scale), roomY = max(0, frame.height / 2 - needY * scale)
        let x = min(max(dx * c + dy * s, -roomX), roomX)
        let y = min(max(dy * c - dx * s, -roomY), roomY)
        let midX = (x * c - y * s) / frame.width + 0.5, midY = (x * s + y * c) / frame.height + 0.5
        return CGRect(
            x: midX - crop.width * scale / 2, y: midY - crop.height * scale / 2,
            width: crop.width * scale, height: crop.height * scale
        )
    }

    /// Whether a crop fits inside the straightened photo without being moved or shrunk.
    private func fits(_ candidate: CGRect, in source: CGSize) -> Bool {
        var edit = self
        edit.crop = candidate
        let visible = edit.visibleCrop(of: source)
        return abs(visible.midX - candidate.midX) < 1e-6 && abs(visible.midY - candidate.midY) < 1e-6
            && abs(visible.width - candidate.width) < 1e-6
    }

    // MARK: Dragging the crop

    /// Which sides a handle moves: -1 for left or top, 1 for right or bottom, 0 for neither.
    struct Handle: Equatable, Sendable {
        let x: Int
        let y: Int
        static let move = Handle(x: 0, y: 0)
    }

    /// The crop after dragging a handle by a distance given as a fraction of the turned photo.
    /// `ratio` is width divided by height in pixels, or nil for any shape.
    /// `symmetric` moves the opposite side the same distance the other way.
    func crop(
        _ start: CGRect, dragging handle: Handle, by delta: CGSize, ratio: CGFloat?, symmetric: Bool = false, in source: CGSize
    ) -> CGRect {
        guard handle != .move else {
            var moved = self
            moved.crop = start.offsetBy(dx: delta.width, dy: delta.height)
            moved.crop.origin.x = min(max(moved.crop.minX, 0), 1 - start.width)
            moved.crop.origin.y = min(max(moved.crop.minY, 0), 1 - start.height)
            return moved.visibleCrop(of: source)
        }
        let frame = frameSize(of: source)
        let target = symmetric
            ? resizedFromMiddle(start, handle: handle, delta: delta, ratio: ratio, frame: frame)
            : resized(start, handle: handle, delta: delta, ratio: ratio, frame: frame)
        guard straighten != 0, !fits(target, in: source) else { return target }
        // Go as far towards the target as the tilted photo allows.
        func between(_ t: CGFloat) -> CGRect {
            CGRect(
                x: start.minX + (target.minX - start.minX) * t, y: start.minY + (target.minY - start.minY) * t,
                width: start.width + (target.width - start.width) * t, height: start.height + (target.height - start.height) * t
            )
        }
        var low: CGFloat = 0, high: CGFloat = 1
        for _ in 0..<20 {
            let middle = (low + high) / 2
            if fits(between(middle), in: source) { low = middle } else { high = middle }
        }
        return between(low)
    }

    /// The smallest crop, as a fraction of the frame.
    private func smallestCrop(from start: CGRect, frame: CGSize) -> CGSize {
        let side = max(32, 0.04 * min(frame.width, frame.height))
        return CGSize(width: min(side / frame.width, start.width), height: min(side / frame.height, start.height))
    }

    private func resizedFromMiddle(_ start: CGRect, handle: Handle, delta: CGSize, ratio: CGFloat?, frame: CGSize) -> CGRect {
        let smallest = smallestCrop(from: start, frame: frame)
        let roomX = 2 * min(start.midX, 1 - start.midX), roomY = 2 * min(start.midY, 1 - start.midY)
        var width = min(max(start.width + 2 * CGFloat(handle.x) * delta.width, smallest.width), roomX)
        var height = min(max(start.height + 2 * CGFloat(handle.y) * delta.height, smallest.height), roomY)
        if let ratio {
            let perWidth = frame.width / ratio / frame.height
            if handle.x == 0 { width = height / perWidth } else if handle.y != 0 { width = max(width, height / perWidth) }
            width = min(max(width, smallest.width, smallest.height / perWidth), roomX, roomY / perWidth)
            height = width * perWidth
        }
        return CGRect(x: start.midX - width / 2, y: start.midY - height / 2, width: width, height: height)
    }

    private func resized(_ start: CGRect, handle: Handle, delta: CGSize, ratio: CGFloat?, frame: CGSize) -> CGRect {
        let smallest = smallestCrop(from: start, frame: frame)
        let minWidth = smallest.width, minHeight = smallest.height
        var left = start.minX, right = start.maxX, top = start.minY, bottom = start.maxY
        if handle.x < 0 { left = min(max(left + delta.width, 0), right - minWidth) }
        if handle.x > 0 { right = max(min(right + delta.width, 1), left + minWidth) }
        if handle.y < 0 { top = min(max(top + delta.height, 0), bottom - minHeight) }
        if handle.y > 0 { bottom = max(min(bottom + delta.height, 1), top + minHeight) }
        guard let ratio else { return CGRect(x: left, y: top, width: right - left, height: bottom - top) }

        // Work in widths; `perWidth` turns a width fraction into the matching height fraction.
        let perWidth = frame.width / ratio / frame.height
        let roomX = handle.x < 0 ? start.maxX : handle.x > 0 ? 1 - start.minX : 2 * min(start.midX, 1 - start.midX)
        let roomY = handle.y < 0 ? start.maxY : handle.y > 0 ? 1 - start.minY : 2 * min(start.midY, 1 - start.midY)
        var width = handle.x == 0 ? (bottom - top) / perWidth : right - left
        if handle.x != 0, handle.y != 0 { width = max(width, (bottom - top) / perWidth) }
        width = min(max(width, minWidth, minHeight / perWidth), roomX, roomY / perWidth)
        let height = width * perWidth
        return CGRect(
            x: handle.x < 0 ? start.maxX - width : handle.x > 0 ? start.minX : start.midX - width / 2,
            y: handle.y < 0 ? start.maxY - height : handle.y > 0 ? start.minY : start.midY - height / 2,
            width: width, height: height
        )
    }

    /// The largest centered crop with a given width divided by height.
    mutating func fillFrame(ratio: CGFloat, in source: CGSize) {
        let frame = frameSize(of: source)
        let width = min(1, frame.height * ratio / frame.width)
        let height = min(1, frame.width / ratio / frame.height)
        crop = CGRect(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height)
    }

    // MARK: Immich's own edits

    /// The same edit as Immich stores it, or nil when Immich can't do it, as with a tilt, color change or drawing.
    func immichEdits(for source: CGSize) -> [AssetEditDTO]? {
        guard abs(straighten) < 0.01, vertical == 0, horizontal == 0, color.isNeutral, markup == nil, background == nil, repairs.isEmpty else { return nil }
        var rect = crop
        if isFlipped { rect.origin.x = 1 - rect.maxX }
        for _ in 0..<quarterTurns {
            rect = CGRect(x: rect.minY, y: 1 - rect.maxX, width: rect.height, height: rect.width)
        }
        let x = max(0, Int((rect.minX * source.width).rounded())), y = max(0, Int((rect.minY * source.height).rounded()))
        let width = min(Int(source.width) - x, max(1, Int((rect.width * source.width).rounded())))
        let height = min(Int(source.height) - y, max(1, Int((rect.height * source.height).rounded())))

        var edits: [AssetEditDTO] = []
        if width < Int(source.width) || height < Int(source.height) {
            edits.append(.crop(x: x, y: y, width: width, height: height))
        }
        if quarterTurns > 0 { edits.append(.rotate(angle: quarterTurns * 90)) }
        if isFlipped { edits.append(.mirror(axis: "horizontal")) }
        return edits
    }

    init() {}

    /// Continues from an edit already stored in Immich.
    init(immichEdits: [AssetEditDTO], source: CGSize) {
        for edit in immichEdits {
            switch edit {
            case let .crop(x, y, width, height):
                crop = CGRect(
                    x: CGFloat(x) / source.width, y: CGFloat(y) / source.height,
                    width: CGFloat(width) / source.width, height: CGFloat(height) / source.height
                ).intersection(Self.wholePhoto)
            case let .rotate(angle):
                for _ in 0..<(angle / 90) { turnClockwise() }
            case let .mirror(axis):
                flip()
                if axis == "vertical" {
                    turnClockwise()
                    turnClockwise()
                }
            }
        }
    }
}

/// The steps Immich keeps for a photo it edits itself.
struct AssetEditsDTO: Codable, Sendable {
    let edits: [AssetEditDTO]
}

/// One step of a non-destructive edit stored by Immich.
enum AssetEditDTO: Codable, Equatable, Sendable {
    case crop(x: Int, y: Int, width: Int, height: Int)
    case rotate(angle: Int)
    case mirror(axis: String)

    private enum Keys: String, CodingKey { case action, parameters }
    private enum Parameters: String, CodingKey { case x, y, width, height, angle, axis }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let values = try container.nestedContainer(keyedBy: Parameters.self, forKey: .parameters)
        // Immich 2 may send these numbers with decimals.
        func number(_ key: Parameters) throws -> Int { Int(try values.decode(Double.self, forKey: key).rounded()) }
        switch try container.decode(String.self, forKey: .action) {
        case "crop":
            self = .crop(x: try number(.x), y: try number(.y), width: try number(.width), height: try number(.height))
        case "rotate":
            self = .rotate(angle: try number(.angle))
        case "mirror":
            self = .mirror(axis: try values.decode(String.self, forKey: .axis))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .action, in: container, debugDescription: "Unknown edit \(other)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        var values = container.nestedContainer(keyedBy: Parameters.self, forKey: .parameters)
        switch self {
        case let .crop(x, y, width, height):
            try container.encode("crop", forKey: .action)
            try values.encode(x, forKey: .x)
            try values.encode(y, forKey: .y)
            try values.encode(width, forKey: .width)
            try values.encode(height, forKey: .height)
        case let .rotate(angle):
            try container.encode("rotate", forKey: .action)
            try values.encode(angle, forKey: .angle)
        case let .mirror(axis):
            try container.encode("mirror", forKey: .action)
            try values.encode(axis, forKey: .axis)
        }
    }
}
