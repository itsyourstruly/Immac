import CoreGraphics

/// How the blades tell what the app is doing, in the menu bar and in the widget.
enum BladeLook: Codable, Equatable, Hashable, Sendable {
    case idle
    /// Files are held over the icon.
    case dropTarget
    /// Out of `fillSteps`.
    case filling(Int)
    case done, failed, disconnected, missingFolder, updated, upToDate

    static let stepsPerBlade = 10
    static let fillSteps = IconBlades.count * stepsPerBlade

    func draw(in rect: CGRect, _ context: CGContext, isDark: Bool) {
        let blue = CGColor.hex(0x0a84ff), green = CGColor.hex(0x30b454)
        // The menu bar gives the idle icon its own color
        let solid = CGColor.hex(self == .idle || !isDark ? 0x000000 : 0xffffff)
        let dimmed = solid.copy(alpha: 0.3) ?? solid
        switch self {
        case .idle:
            IconBlades.draw(in: rect, context) { _ in solid }
        case .dropTarget:
            IconBlades.draw(in: rect, context) { _ in blue }
        case .filling(let step):
            let (full, rest) = step.quotientAndRemainder(dividingBy: Self.stepsPerBlade)
            IconBlades.draw(in: rect, context) { $0 < full ? blue : dimmed }
            if rest > 0 {
                IconBlades.drawPart(CGFloat(rest) / CGFloat(Self.stepsPerBlade), of: full, in: rect, context, color: blue)
            }
        case .done:
            IconBlades.draw(in: rect, context) { _ in green }
        case .failed:
            IconBlades.draw(in: rect, context) { _ in .hex(0xff3b30) }
        case .disconnected:
            IconBlades.draw(in: rect, context) { $0 < 2 ? solid : dimmed }
        case .missingFolder:
            IconBlades.draw(in: rect, context) { $0 == 0 ? .hex(0xffb800) : solid }
        case .updated:
            // The top one and the one below it
            IconBlades.draw(in: rect, context) { $0 < 2 ? green : solid }
        case .upToDate:
            IconBlades.draw(in: rect, context) { $0 == 0 ? green : solid }
        }
    }
}
