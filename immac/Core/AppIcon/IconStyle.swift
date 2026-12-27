import CoreGraphics
import Foundation

/// The colors the app icon can have.
enum IconStyle: String, CaseIterable, Identifiable, Sendable {
    case blue, teal, green, coral, amber, purple, graphite

    /// The icon that is built into the app, in ImmacIcon.icon. Its colors there are the same as here.
    static let standard = IconStyle.blue

    var id: Self { self }

    var label: String { rawValue.capitalized }

    /// One color for each blade, clockwise from the top.
    func blades(isDark: Bool) -> [CGColor] {
        switch self {
        case .blue: return colors(isDark ? [0xf2f5ff, 0xb9c8fb, 0x8aa3f7, 0x5a7cf0, 0x3b57c9] : [0x1f3fb8, 0x3358dc, 0x5a7cf0, 0x8aa3f7, 0xb9c8fb])
        case .teal: return colors(isDark ? [0xe6fbfb, 0xa5e0e2, 0x6cc3c7, 0x3f9da3, 0x27737a] : [0x0c5c63, 0x17808a, 0x3fa3ab, 0x7cc3c8, 0xb5dfe1])
        case .green: return colors(isDark ? [0xeafbf1, 0xb2e3c8, 0x7cc8a0, 0x4da377, 0x2f7553] : [0x1d5c46, 0x2f8262, 0x55a784, 0x8bc8ab, 0xbfe2d0])
        case .coral: return colors(isDark ? [0xfff0ea, 0xfbbdae, 0xf38f7c, 0xdd6353, 0xa5443b] : [0xc23a35, 0xe25a4c, 0xf0816e, 0xf7a896, 0xfbcdc0])
        case .amber: return colors(isDark ? [0xfff6e0, 0xfbd691, 0xf0b34c, 0xcc8a24, 0x8f5d14] : [0xa65a00, 0xd07a08, 0xeb9d2f, 0xf5be6c, 0xfadcaa])
        case .purple: return colors(isDark ? [0xf5f1ff, 0xcfc2fb, 0xa78ff3, 0x7d62dc, 0x5642a3] : [0x4a2bb0, 0x6a48d8, 0x8d70ec, 0xb19cf5, 0xd3c7fb])
        case .graphite: return colors(isDark ? [0xffffff, 0xcfd3da, 0xa1a7b2, 0x757c89, 0x525966] : [0x1b1d22, 0x474c56, 0x757c89, 0xa3a9b4, 0xcdd1d8])
        }
    }

    func background(isDark: Bool) -> CGColor {
        switch self {
        case .blue: return .hex(isDark ? 0x141a33 : 0xeef1fb)
        case .teal: return .hex(isDark ? 0x0d2a2e : 0xeaf6f6)
        case .green: return .hex(isDark ? 0x11291f : 0xeff7f1)
        case .coral: return .hex(isDark ? 0x351614 : 0xfff3ee)
        case .amber: return .hex(isDark ? 0x2f200a : 0xfff7e8)
        case .purple: return .hex(isDark ? 0x1f1740 : 0xf4f1fe)
        case .graphite: return .hex(isDark ? 0x1b1d22 : 0xf3f4f6)
        }
    }

    private func colors(_ hexes: [Int]) -> [CGColor] { hexes.map { CGColor.hex($0) } }
}

extension CGColor {
    static func hex(_ value: Int, alpha: CGFloat = 1) -> CGColor {
        CGColor(
            srgbRed: CGFloat(value >> 16 & 0xff) / 255, green: CGFloat(value >> 8 & 0xff) / 255, blue: CGFloat(value & 0xff) / 255, alpha: alpha
        )
    }
}
