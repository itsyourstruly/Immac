import AppKit
import Observation

/// Shows the icon chosen in Settings > Appearance in the Dock while immac runs. Once it quits, the Dock goes back to the built-in icon.
@MainActor
final class AppIconController {
    private let settings: AppSettings
    private var theme: IconTheme?
    private var shown: (style: IconStyle, isDark: Bool)?

    init(settings: AppSettings) {
        self.settings = settings
        theme = IconTheme { [weak self] in self?.update() }
        follow()
    }

    private func follow() {
        withObservationTracking {
            _ = settings.iconStyle
        } onChange: { [weak self] in
            Task { @MainActor in self?.follow() }
        }
        update()
    }

    private func update() {
        let style = settings.iconStyle, isDark = IconTheme.isDark
        guard shown == nil || shown! != (style, isDark) else { return }
        // The icon built into the app follows the Mac by itself
        if style != .standard {
            NSApp.applicationIconImage = style.image(size: 512, isDark: isDark)
        } else if let shown, shown.style != .standard {
            NSApp.applicationIconImage = nil
        }
        shown = (style, isDark)
    }
}
