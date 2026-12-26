import CoreGraphics
import Foundation

/// The colors the app icon can have.
enum IconStyle: String, CaseIterable, Identifiable, Sendable {
    case blue, teal, green, coral, amber, purple, graphite, multicolor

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
        case .multicolor:
            // Each more see-through than the one before
            return zip([0xfa2921, 0xffb400, 0x18c249, 0x1e83f7, 0xed79b5], [1, 0.72, 0.5, 0.34, 0.22]).map { CGColor.hex($0, alpha: $1) }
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
        case .multicolor: return .hex(isDark ? 0x15171c : 0xffffff)
        }
    }

    private func colors(_ hexes: [Int]) -> [CGColor] { hexes.map { CGColor.hex($0) } }

    // MARK: - Shared with the Dock plug-in

    /// Preferences of their own, as the plug-in runs in the Dock's process and can't read the app's sandbox.
    /// The app may write them because of an exception in immac.entitlements.
    private static let sharedDomain = "amo.immac.dock"
    private static let sharedKey = "iconStyle"
    /// Tells the plug-in that the person chose another icon.
    static let changedNotification = Notification.Name("amo.immac.iconStyleChanged")

    /// What the Dock shows while immac isn't running.
    static var shared: IconStyle {
        get {
            CFPreferencesAppSynchronize(sharedDomain as CFString)
            let value = CFPreferencesCopyAppValue(sharedKey as CFString, sharedDomain as CFString) as? String
            return value.flatMap(IconStyle.init) ?? .standard
        }
        set {
            CFPreferencesSetAppValue(sharedKey as CFString, newValue.rawValue as CFString, sharedDomain as CFString)
            CFPreferencesAppSynchronize(sharedDomain as CFString)
            DistributedNotificationCenter.default().postNotificationName(changedNotification, object: nil, userInfo: nil, deliverImmediately: true)
        }
    }
}

extension CGColor {
    static func hex(_ value: Int, alpha: CGFloat = 1) -> CGColor {
        CGColor(
            srgbRed: CGFloat(value >> 16 & 0xff) / 255, green: CGFloat(value >> 8 & 0xff) / 255, blue: CGFloat(value & 0xff) / 255, alpha: alpha
        )
    }
}
