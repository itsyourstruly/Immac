import AppKit

/// Loaded by the Dock, so that immac keeps the icon chosen in its settings while it isn't running.
@objc(ImmacDockTilePlugIn)
final class DockTilePlugIn: NSObject, NSDockTilePlugIn {
    @MainActor private static var tile: NSDockTile?
    @MainActor private static var theme: IconTheme?
    @MainActor private static var styleObserver: (any NSObjectProtocol)?

    nonisolated func setDockTile(_ dockTile: NSDockTile?) {
        // The Dock calls this on the main thread, with nil when the icon is removed
        nonisolated(unsafe) let dockTile = dockTile
        MainActor.assumeIsolated {
            Self.tile = dockTile
            guard dockTile != nil else { return }
            if Self.theme == nil {
                Self.theme = IconTheme { Self.update() }
                Self.styleObserver = DistributedNotificationCenter.default().addObserver(
                    forName: IconStyle.changedNotification, object: nil, queue: .main
                ) { _ in
                    MainActor.assumeIsolated { Self.update() }
                }
            }
            Self.update()
        }
    }

    @MainActor private static func update() {
        guard let tile else { return }
        let style = IconStyle.shared
        // Without a view the Dock shows the icon built into the app
        tile.contentView = style == .standard ? nil : NSImageView(image: style.image(size: 512, isDark: IconTheme.isDark))
        tile.display()
    }
}
