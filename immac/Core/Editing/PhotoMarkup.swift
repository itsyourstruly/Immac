import CoreGraphics
import Foundation
import PaperKit
import PencilKit

/// Drawings, shapes and text on a photo. They are placed on the turned and flipped photo, before it is straightened,
/// on a canvas whose longer side is always `longSide`, so pens and text have the same size on every photo.
struct PhotoMarkup: Equatable, Sendable {
    static let longSide: CGFloat = 1000

    /// What can be put on a photo. Left out are kinds that couldn't be mirrored, or that need the photo to be part of the canvas.
    static var features: FeatureSet {
        var features = FeatureSet.latest
        for feature in [FeatureSet.Feature.images, .stickers, .loupes, .links] { features.remove(feature) }
        features.colorMaximumLinearExposure = 1
        return features
    }

    /// Before macOS 27, PaperKit gives no access to single elements, and moves shapes to wrong places when asked to turn them all.
    static var canMove: Bool {
        if #available(macOS 27.0, *) { true } else { false }
    }

    static func canvas(for frame: CGSize) -> CGRect {
        let scale = longSide / max(frame.width, frame.height, 1)
        return CGRect(x: 0, y: 0, width: max(1, frame.width * scale), height: max(1, frame.height * scale))
    }

    private(set) var paper: PaperMarkup
    /// Changes with every change, so comparing two edits doesn't have to look at the drawings.
    private var version = UUID()

    init(_ paper: PaperMarkup) {
        self.paper = paper
    }

    static func == (a: PhotoMarkup, b: PhotoMarkup) -> Bool { a.version == b.version }

    var isEmpty: Bool { paper.contentsRenderFrame.isNull }

    // MARK: Following the photo

    mutating func turnClockwise() {
        let size = paper.bounds.size
        move(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: size.height, ty: 0), angle: .pi / 2, isMirrored: false)
        if Self.canMove { paper.bounds = CGRect(x: 0, y: 0, width: size.height, height: size.width) }
    }

    /// Mirrors left to right. Text moves along but stays readable.
    mutating func flip() {
        move(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: paper.bounds.width, ty: 0), angle: 0, isMirrored: true)
    }

    /// Turned around the middle of the photo, clockwise in degrees.
    func tilted(by degrees: Double) -> PhotoMarkup {
        guard degrees != 0 else { return self }
        let angle = degrees * .pi / 180, middle = CGPoint(x: paper.bounds.midX, y: paper.bounds.midY)
        var result = self
        result.move(
            CGAffineTransform(translationX: -middle.x, y: -middle.y)
                .concatenating(CGAffineTransform(rotationAngle: angle))
                .concatenating(CGAffineTransform(translationX: middle.x, y: middle.y)),
            angle: angle, isMirrored: false
        )
        return result
    }

    private mutating func move(_ transform: CGAffineTransform, angle: CGFloat, isMirrored: Bool) {
        guard #available(macOS 27.0, *) else { return }
        version = UUID()
        for element in Array(paper.subelements) {
            if var stroke = element as? PKStroke {
                stroke.applyTransform(transform)
                paper.subelements.updateOrAppend(stroke)
            } else if let shape = element as? ShapeMarkup {
                paper.subelements.updateOrAppend(Self.moved(shape, transform, angle: angle, isMirrored: isMirrored))
            }
        }
    }

    @available(macOS 27.0, *)
    private static func moved(_ original: ShapeMarkup, _ transform: CGAffineTransform, angle: CGFloat, isMirrored: Bool) -> ShapeMarkup {
        var shape = original
        let frame = original.frame, middle = CGPoint(x: frame.midX, y: frame.midY)
        if case let .line(line) = original.shape {
            // Its points are in units of the frame, which can be as small as one point.
            let own = CGAffineTransform(scaleX: frame.width, y: frame.height)
                .concatenating(CGAffineTransform(translationX: -frame.width / 2, y: -frame.height / 2))
                .concatenating(CGAffineTransform(rotationAngle: original.rotation))
                .concatenating(CGAffineTransform(translationX: middle.x, y: middle.y))
                .concatenating(transform)
            let start = line.start.applying(own), end = line.end.applying(own), control = line.control?.applying(own)
            func fromStart(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - start.x, y: point.y - start.y) }
            shape.rotation = 0
            shape.frame = CGRect(x: start.x, y: start.y, width: 1, height: 1)
            shape.shape = .line(start: .zero, control: control.map(fromStart), end: fromStart(end))
            return shape
        }
        let moved = middle.applying(transform)
        shape.frame = CGRect(x: moved.x - frame.width / 2, y: moved.y - frame.height / 2, width: frame.width, height: frame.height)
        shape.rotation = original.rotation + angle
        if isMirrored {
            shape.rotation = -original.rotation
            switch original.shape {
            case let .chatBubble(bubble):
                shape.shape = .chatBubble(tailLocation: CGPoint(x: 1 - bubble.tailLocation.x, y: bubble.tailLocation.y), tailAngle: bubble.tailAngle)
            case .arrowShape where original.attributedText.characters.isEmpty:
                // The same above and below, so half a turn makes it point the other way.
                shape.rotation = .pi - original.rotation
            default:
                break
            }
        }
        return shape
    }

    // MARK: Drawing

    /// The marks alone on a clear background, drawn sharp at any size.
    @concurrent func image(size: CGSize) async -> CGImage? {
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.displayP3), let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / paper.bounds.width, y: -CGFloat(height) / paper.bounds.height)
        await paper.draw(in: context, frame: paper.bounds)
        return context.makeImage()
    }
}
