import CoreGraphics
import Foundation

/// What the app tells its widget, which runs on its own and can't ask the server or the app.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    struct Line: Codable, Equatable, Hashable, Sendable {
        /// The raw value of a `MenuBarActivity.Kind`.
        var kind: Int
        var text: String
    }

    /// False once the app has quit.
    var isAppOpen = true
    var look = BladeLook.idle
    /// What is going on, the most important first.
    var lines: [Line] = []
    /// After this the widget is back to normal by itself, as something like "Upload complete" is only news for a while.
    var endsAt: Date?
    var lastSyncedAt: Date?
    /// When the app last finished a sync that the widget asked for.
    var answeredAt: Date?
    var photos: Int?
    var videos: Int?
    var storageLabel: String?
    var storageFraction: Double?
    var iconStyle = IconStyle.standard.rawValue

    /// The same without news that is over.
    func settled() -> WidgetSnapshot {
        var copy = self
        if endsAt != nil { (copy.look, copy.lines, copy.endsAt) = (.idle, [], nil) }
        return copy
    }

    // MARK: - The file both can reach

    private static let file: URL? = WidgetLink.appGroup
        .flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }?
        .appendingPathComponent("widget.json")

    static func load() -> WidgetSnapshot? {
        file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(WidgetSnapshot.self, from: $0) }
    }

    func save() {
        guard let file = Self.file, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: file, options: .atomic)
    }
}

extension WidgetSnapshot {
    /// macOS may keep the widget of an older version running for a while. What that doesn't know is left out,
    /// so it can still read the rest.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys) -> T? { try? values.decodeIfPresent(T.self, forKey: key) }
        self.init()
        isAppOpen = value(.isAppOpen) ?? isAppOpen
        look = value(.look) ?? look
        lines = value(.lines) ?? lines
        endsAt = value(.endsAt)
        lastSyncedAt = value(.lastSyncedAt)
        answeredAt = value(.answeredAt)
        photos = value(.photos)
        videos = value(.videos)
        storageLabel = value(.storageLabel)
        storageFraction = value(.storageFraction)
        iconStyle = value(.iconStyle) ?? iconStyle
    }
}

/// Where the widget has its icon, so the app can color it while files are held over it.
enum WidgetLayout {
    static let padding: CGFloat = 16, iconSize: CGFloat = 40
    /// How much larger the widget's window is on each side, until the widget has told its size.
    private static let usualMargin: CGFloat = 8

    private static func key(_ family: Int) -> String { "widgetSize\(family)" }
    private static var defaults: UserDefaults? { WidgetLink.appGroup.flatMap(UserDefaults.init(suiteName:)) }

    /// `family` is the raw value of a `WidgetFamily`.
    static func save(_ size: CGSize, family: Int) {
        let new = [size.width, size.height].map(Double.init)
        guard let defaults, defaults.array(forKey: key(family)) as? [Double] != new else { return }
        defaults.set(new, forKey: key(family))
    }

    /// In a window of this size, with the origin at the bottom left.
    static func iconFrame(in window: CGSize, family: Int) -> CGRect {
        var margin = CGSize(width: usualMargin, height: usualMargin)
        if let size = defaults?.array(forKey: key(family)) as? [Double], size.count == 2, size[0] <= window.width, size[1] <= window.height {
            margin = CGSize(width: (window.width - size[0]) / 2, height: (window.height - size[1]) / 2)
        }
        return CGRect(
            x: margin.width + padding, y: window.height - margin.height - padding - iconSize, width: iconSize, height: iconSize
        )
    }
}

enum WidgetLink {
    static let appGroup = Bundle.main.object(forInfoDictionaryKey: "ImmacAppGroup") as? String
    /// How long the widget waits for the app to sync. Longer than `SyncActivity.longestTail`.
    static let patience: TimeInterval = 25
    static let kind = "amo.immac.status"
    static let appId = "amo.immac"
    /// The widget's icon was clicked.
    static let syncRequested = Notification.Name("amo.immac.widget.sync")
    /// macOS asked the widget what to show, so there may be a new one.
    static let shown = Notification.Name("amo.immac.widget.shown")

    static let open = URL(string: "immac://open")!
    static func status(_ kind: Int) -> URL { URL(string: "immac://status/\(kind)")! }

    static func post(_ name: Notification.Name) {
        DistributedNotificationCenter.default().postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: true)
    }
}
