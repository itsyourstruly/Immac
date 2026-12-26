import AppKit

/// The five rounded blades of immac's icon, in a square of 100 × 100 with its top left corner at zero.
enum IconBlades {
    static let count = 5
    /// The part of a turn that one blade and the gap after it take.
    private static let turn = CGFloat.pi * 2 / CGFloat(count)
    private static let center = CGPoint(x: 50, y: 50)

    /// Clockwise from the top. Each is one outline, so a see-through color doesn't show where its parts overlap.
    /// The paths never change, so any thread may read them.
    private nonisolated(unsafe) static let paths: [CGPath] = {
        let blade = CGMutablePath()
        blade.move(to: CGPoint(x: 54.5, y: 35))
        blade.addLine(to: CGPoint(x: 54.5, y: 7.5))
        blade.addCurve(to: CGPoint(x: 79.5, y: 29), control1: CGPoint(x: 70, y: 4.5), control2: CGPoint(x: 82, y: 15))
        blade.addCurve(to: CGPoint(x: 54.5, y: 35), control1: CGPoint(x: 77.5, y: 36), control2: CGPoint(x: 69, y: 38.5))
        blade.closeSubpath()
        // The border rounds the corners
        let outline = blade.union(blade.copy(strokingWithWidth: 5, lineCap: .round, lineJoin: .round, miterLimit: 10))
        return (0..<count).compactMap { index in
            var rotation = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: turn * CGFloat(index)).translatedBy(x: -center.x, y: -center.y)
            return outline.copy(using: &rotation)
        }
    }()

    /// Draws into a context whose y axis points up, as usual on the Mac.
    static func draw(in rect: CGRect, _ context: CGContext, color: (Int) -> CGColor) {
        inBladeSpace(rect, context) {
            for (index, path) in paths.enumerated() {
                context.setFillColor(color(index))
                context.addPath(path)
                context.fillPath()
            }
        }
    }

    /// Draws the first part of one blade, in the direction the blades turn.
    static func drawPart(_ part: CGFloat, of index: Int, in rect: CGRect, _ context: CGContext, color: CGColor) {
        inBladeSpace(rect, context) {
            // Where a blade begins and how far it reaches, seen from the center
            let start = turn * CGFloat(index) + (2 - 90) * .pi / 180, reach = 62 * CGFloat.pi / 180
            context.move(to: center)
            context.addArc(center: center, radius: 60, startAngle: start, endAngle: start + reach * part, clockwise: false)
            context.closePath()
            context.clip()
            context.setFillColor(color)
            context.addPath(paths[index])
            context.fillPath()
        }
    }

    private static func inBladeSpace(_ rect: CGRect, _ context: CGContext, _ draw: () -> Void) {
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: rect.width / 100, y: -rect.height / 100)
        draw()
        context.restoreGState()
    }
}

extension IconStyle {
    /// The app icon as the Dock shows it, with the margins macOS leaves around every icon unless `isFullSize`.
    func image(size: CGFloat, isDark: Bool, isFullSize: Bool = false) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let margin = isFullSize ? 0 : rect.width * 100 / 1024
            let tile = rect.insetBy(dx: margin, dy: margin)
            let radius = tile.width * 0.235
            context.setFillColor(background(isDark: isDark))
            context.addPath(CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
            // A light icon would otherwise have no edge on a light background
            let edge = max(tile.width / 200, 0.5)
            context.setStrokeColor(isDark ? .hex(0xffffff, alpha: 0.14) : .hex(0x000000, alpha: 0.1))
            context.setLineWidth(edge)
            let inside = tile.insetBy(dx: edge / 2, dy: edge / 2)
            context.addPath(CGPath(roundedRect: inside, cornerWidth: radius - edge / 2, cornerHeight: radius - edge / 2, transform: nil))
            context.strokePath()

            let colors = blades(isDark: isDark)
            IconBlades.draw(in: tile.insetBy(dx: tile.width * 0.1225, dy: tile.height * 0.1225), context) { colors[$0] }
            return true
        }
    }
}

/// Whether macOS shows app icons light or dark, from "Icon & widget style" in System Settings > Appearance.
@MainActor
final class IconTheme: NSObject {
    private static let styleKey = "AppleIconAppearanceTheme", interfaceKey = "AppleInterfaceStyle"

    /// The default style is always light. The others are light or dark, or follow the rest of the Mac.
    static var isDark: Bool {
        let defaults = UserDefaults.standard
        let style = defaults.string(forKey: styleKey) ?? ""
        if style.hasSuffix("Automatic") { return defaults.string(forKey: interfaceKey) == "Dark" }
        return style.hasSuffix("Dark")
    }

    private let onChange: @MainActor () -> Void

    /// Lives as long as the app or the plug-in.
    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        super.init()
        for key in [Self.styleKey, Self.interfaceKey] {
            UserDefaults.standard.addObserver(self, forKeyPath: key, context: nil)
        }
    }

    override nonisolated func observeValue(
        forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?
    ) {
        Task { @MainActor in self.onChange() }
    }
}
