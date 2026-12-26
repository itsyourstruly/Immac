import CoreGraphics
import Foundation
import Observation

/// What happens to finished uploads, besides joining the Library.
enum UploadAlbumMode: String, CaseIterable, Identifiable, Sendable {
    case off, ask, auto

    var id: Self { self }

    var label: String {
        switch self {
        case .off: return "Off"
        case .ask: return "Ask"
        case .auto: return "Auto"
        }
    }
}

/// When the drag-to-upload popup shows up.
enum DropPopupTrigger: String, CaseIterable, Identifiable, Sendable {
    case approaching, immediately

    var id: Self { self }

    var label: String {
        switch self {
        case .approaching: return "When Approaching"
        case .immediately: return "Immediately"
        }
    }
}

/// Where the popup shows up when it appears immediately.
enum DropPopupPlacement: String, CaseIterable, Identifiable, Sendable {
    case menuBarIcon, cursor, top, bottom

    var id: Self { self }

    var label: String {
        switch self {
        case .menuBarIcon: return "Below Menu Bar Icon"
        case .cursor: return "Next to Cursor"
        case .top: return "Top"
        case .bottom: return "Bottom"
        }
    }
}

/// Which side of the cursor the popup goes on when it appears next to it.
enum DropPopupCursorSide: String, CaseIterable, Identifiable, Sendable {
    case left, right, above, below, on

    var id: Self { self }

    var label: String {
        switch self {
        case .left: return "Left"
        case .right: return "Right"
        case .above: return "Above"
        case .below: return "Below"
        case .on: return "On Cursor"
        }
    }
}

/// Where the person placed the upload popup, as a share of the room it has on each display, so it keeps its place
/// when the resolution changes. Displays without a place of their own use the one saved last.
struct DropPopupPosition: Codable, Equatable, Sendable {
    private(set) var places: [String: CGPoint] = [:]
    private(set) var latest = CGPoint(x: 0.5, y: 0.5)

    mutating func save(_ center: CGPoint, display: String, area: CGRect) {
        let room = DropPopupLayout.room(in: area)
        let point = DropPopupLayout.clamped(center, to: area)
        latest = CGPoint(
            x: room.width > 0 ? (point.x - room.minX) / room.width : 0.5,
            y: room.height > 0 ? (point.y - room.minY) / room.height : 0.5
        )
        places[display] = latest
    }

    func center(display: String, area: CGRect) -> CGPoint {
        let place = places[display] ?? latest
        let room = DropPopupLayout.room(in: area)
        return DropPopupLayout.clamped(CGPoint(x: room.minX + place.x * room.width, y: room.minY + place.y * room.height), to: area)
    }
}

struct WatchedFolder: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var path: String
    var bookmark: Data
}

/// An expandable group in the sidebar.
enum SidebarGroup: String, CaseIterable, Sendable {
    case explore
    case utilities

    var title: String {
        switch self {
        case .explore: return "Explore"
        case .utilities: return "Utilities"
        }
    }
}

/// One row of the sidebar order: a page, or the heading of a group that holds the pages below it.
struct SidebarItem: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var isEnabled: Bool = true

    var section: SidebarSection? { SidebarSection(rawValue: id) }
    var group: SidebarGroup? { SidebarGroup(rawValue: id) }

    init(_ section: SidebarSection) { id = section.rawValue }
    init(_ group: SidebarGroup) { id = group.rawValue }

    private static let utilityPages: [SidebarSection] = [.duplicates, .tags]

    static let defaultOrder: [SidebarItem] =
        ([.library, .albums, .favorites, .shared, .archive, .trash] as [SidebarSection]).map { SidebarItem($0) }
        + [SidebarItem(SidebarGroup.explore)]
        + ([.people, .places, .memories, .lockedFolder] as [SidebarSection]).map { SidebarItem($0) }
        + [SidebarItem(SidebarGroup.utilities)]
        + utilityPages.map { SidebarItem($0) }

    /// Repairs a saved order: drops unknown and repeated rows, and adds pages it doesn't know about yet.
    static func normalized(_ saved: [SidebarItem]) -> [SidebarItem] {
        var seen = Set<String>()
        var items = saved.filter { ($0.section != nil || $0.group != nil) && seen.insert($0.id).inserted }
        if !items.isEmpty, !seen.contains(SidebarGroup.utilities.rawValue) {
            // Saved before Utilities existed, so move its pages there and keep whether they were on
            let pages = utilityPages.map { page in
                items.first { $0.section == page } ?? SidebarItem(page)
            }
            items.removeAll { item in pages.contains { $0.id == item.id } }
            seen.formUnion(pages.map(\.id))
            seen.insert(SidebarGroup.utilities.rawValue)
            let missing = defaultOrder.filter { !seen.contains($0.id) }
            return normalized(items + missing + [SidebarItem(SidebarGroup.utilities)] + pages)
        }
        for item in defaultOrder where !seen.contains(item.id) {
            items.append(item)
        }
        if !items.contains(where: { $0.section != nil && $0.isEnabled }) {
            for i in items.indices { items[i].isEnabled = true }
        }
        return items
    }
}

@Observable
@MainActor
final class AppSettings {
    static let shared = AppSettings()

    private let defaults: UserDefaults

    var groupByMonth: Bool {
        didSet { defaults.set(groupByMonth, forKey: Keys.groupByMonth) }
    }

    var gridRowHeight: Double {
        didSet { defaults.set(gridRowHeight, forKey: Keys.gridRowHeight) }
    }

    /// Number of items per row (smaller = zoomed in / bigger tiles, larger = zoomed out / more tiles).
    var gridColumns: Int {
        didSet { defaults.set(gridColumns, forKey: Keys.gridColumns) }
    }

    var showImagesInLibrary: Bool {
        didSet { defaults.set(showImagesInLibrary, forKey: Keys.showImagesInLibrary) }
    }

    var showVideosInLibrary: Bool {
        didSet { defaults.set(showVideosInLibrary, forKey: Keys.showVideosInLibrary) }
    }

    var matchAspectRatio: Bool {
        didSet { defaults.set(matchAspectRatio, forKey: Keys.matchAspectRatio) }
    }

    static let minGridColumns = 2
    static let maxGridColumns = 10

    var canZoomInGrid: Bool { gridColumns > Self.minGridColumns }
    var canZoomOutGrid: Bool { gridColumns < Self.maxGridColumns }

    func zoomInGrid() {
        gridColumns = max(Self.minGridColumns, gridColumns - 1)
    }

    func zoomOutGrid() {
        gridColumns = min(Self.maxGridColumns, gridColumns + 1)
    }

    var realtimeWebSocketEnabled: Bool {
        didSet { defaults.set(realtimeWebSocketEnabled, forKey: Keys.realtimeWebSocketEnabled) }
    }

    /// 0 = Off (Manual & Push only), up to 120 minutes.
    /// Syncs once after the Mac wakes or is unlocked, or when the connection comes back.
    var catchUpAutomatically: Bool {
        didSet { defaults.set(catchUpAutomatically, forKey: Keys.catchUpAutomatically) }
    }
    var backgroundSyncMinutes: Double {
        didSet { defaults.set(backgroundSyncMinutes, forKey: Keys.backgroundSyncMinutes) }
    }

    var pauseOnLowPowerOrConstrained: Bool {
        didSet { defaults.set(pauseOnLowPowerOrConstrained, forKey: Keys.pauseOnLowPowerOrConstrained) }
    }

    /// The library is a location in Finder's sidebar.
    var showInFinder: Bool {
        didSet { defaults.set(showInFinder, forKey: Keys.showInFinder) }
    }

    var finderFolders: FinderFolders {
        didSet { defaults.set(finderFolders.rawValue, forKey: Keys.finderFolders) }
    }

    var allowDeletionInFinder: Bool {
        didSet { defaults.set(allowDeletionInFinder, forKey: Keys.allowDeletionInFinder) }
    }

    var runInBackground: Bool {
        didSet { defaults.set(runInBackground, forKey: Keys.runInBackground) }
    }

    /// Only applies when running in the background, as there is no menu bar icon otherwise.
    var showMenuBarIcon: Bool {
        didSet { defaults.set(showMenuBarIcon, forKey: Keys.showMenuBarIcon) }
    }

    var isMenuBarIconShown: Bool { runInBackground && showMenuBarIcon }

    /// The colors of the app icon.
    var iconStyle: IconStyle {
        didSet { defaults.set(iconStyle.rawValue, forKey: Keys.iconStyle) }
    }

    /// Whether nothing at all shows that the app is running while its window is closed.
    var isInvisibleWhenClosed: Bool { runInBackground && hideDockIcon && !showMenuBarIcon }

    /// Hides the Dock icon while no window is open, and keeps the window closed when launched at login.
    /// Only applies when running in the background.
    var hideDockIcon: Bool {
        didSet { defaults.set(hideDockIcon, forKey: Keys.hideDockIcon) }
    }

    /// Whether a launch by Launch at Login opens no window, and shows no Dock icon.
    var opensInMenuBarAtLogin: Bool { runInBackground && hideDockIcon }

    /// Shows a small drop target while media is dragged anywhere on the Mac.
    var dropPopupEnabled: Bool {
        didSet { defaults.set(dropPopupEnabled, forKey: Keys.dropPopupEnabled) }
    }

    var dropPopupTrigger: DropPopupTrigger {
        didSet { defaults.set(dropPopupTrigger.rawValue, forKey: Keys.dropPopupTrigger) }
    }

    var dropPopupPlacement: DropPopupPlacement {
        didSet { defaults.set(dropPopupPlacement.rawValue, forKey: Keys.dropPopupPlacement) }
    }

    var dropPopupCursorSide: DropPopupCursorSide {
        didSet { defaults.set(dropPopupCursorSide.rawValue, forKey: Keys.dropPopupCursorSide) }
    }

    var dropPopupNearMenuBarIcon: Bool {
        didSet { defaults.set(dropPopupNearMenuBarIcon, forKey: Keys.dropPopupNearMenuBarIcon) }
    }

    var dropPopupNearEdges: Bool {
        didSet { defaults.set(dropPopupNearEdges, forKey: Keys.dropPopupNearEdges) }
    }

    /// Puts the popup where the person placed it, whichever way it appears.
    var dropPopupCustomPosition: Bool {
        didSet { defaults.set(dropPopupCustomPosition, forKey: Keys.dropPopupCustomPosition) }
    }

    var dropPopupPosition: DropPopupPosition {
        didSet { defaults.set(try? JSONEncoder().encode(dropPopupPosition), forKey: Keys.dropPopupPosition) }
    }

    var dropPopupShowsProgress: Bool {
        didSet { defaults.set(dropPopupShowsProgress, forKey: Keys.dropPopupShowsProgress) }
    }

    /// Shown at launch until the server answers.
    var lastStorageSummary: StorageSummary? {
        didSet { defaults.set(lastStorageSummary.flatMap { try? JSONEncoder().encode($0) }, forKey: Keys.lastStorageSummary) }
    }

    /// Shown until the server was asked again.
    var lastServerVersion: String? {
        didSet { defaults.set(lastServerVersion, forKey: Keys.lastServerVersion) }
    }

    var maxDiskCacheGB: Double {
        didSet { defaults.set(maxDiskCacheGB, forKey: Keys.maxDiskCacheGB) }
    }

    var watchedFolders: [WatchedFolder] {
        didSet { defaults.set(try? JSONEncoder().encode(watchedFolders), forKey: Keys.watchedFolders) }
    }

    /// Whether files added to a watched folder while the app was closed are uploaded when it opens.
    var checkWatchedFoldersOnStart: Bool {
        didSet { defaults.set(checkWatchedFoldersOnStart, forKey: Keys.checkWatchedFoldersOnStart) }
    }

    var sidebarItems: [SidebarItem] {
        didSet { defaults.set(try? JSONEncoder().encode(sidebarItems), forKey: Keys.sidebarItems) }
    }

    /// Names the person gave to groups of the sidebar.
    private var groupTitles: [String: String] {
        didSet { defaults.set(groupTitles, forKey: Keys.groupTitles) }
    }

    func title(of group: SidebarGroup) -> String { groupTitles[group.rawValue] ?? group.title }

    /// Without a name, the group gets its own one back.
    func rename(_ group: SidebarGroup, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        groupTitles[group.rawValue] = name.isEmpty || name == group.title ? nil : name
    }

    /// Whether the scrollbar over photos tells the month it is at.
    var showDateOnScrollbar: Bool {
        didSet { defaults.set(showDateOnScrollbar, forKey: Keys.showDateOnScrollbar) }
    }

    /// Whether the server's storage is shown at the bottom of the sidebar.
    var showServerStorage: Bool {
        didSet { defaults.set(showServerStorage, forKey: Keys.showServerStorage) }
    }

    /// Only pages whose bar was changed.
    private var selectionBars: [String: SelectionBarLayout.Saved] {
        didSet { defaults.set(try? JSONEncoder().encode(selectionBars), forKey: Keys.selectionBars) }
    }

    func selectionBar(of page: SelectionBarPage) -> SelectionBarLayout {
        selectionBars[page.rawValue].map { SelectionBarLayout(page, saved: $0) } ?? SelectionBarLayout(page)
    }

    func setSelectionBar(_ layout: SelectionBarLayout, of page: SelectionBarPage) {
        selectionBars[page.rawValue] = layout == SelectionBarLayout(page) ? nil : layout.saved
    }

    /// Whether other pages show the icons they have in common with this one differently.
    func canApplySelectionBarToAll(from page: SelectionBarPage) -> Bool {
        let layout = selectionBar(of: page)
        return SelectionBarPage.allCases.contains { selectionBar(of: $0).matching(layout) != selectionBar(of: $0) }
    }

    func applySelectionBarToAll(from page: SelectionBarPage) {
        let layout = selectionBar(of: page)
        for other in SelectionBarPage.allCases where other != page {
            setSelectionBar(selectionBar(of: other).matching(layout), of: other)
        }
    }

    /// The page chosen to open at launch. Use `resolvedDefaultPage`, since this one may have been turned off.
    var defaultPage: SidebarSection {
        didSet { defaults.set(defaultPage.rawValue, forKey: Keys.defaultPage) }
    }

    var enabledPages: [SidebarSection] {
        sidebarItems.filter(\.isEnabled).compactMap(\.section)
    }

    var resolvedDefaultPage: SidebarSection {
        enabledPages.contains(defaultPage) ? defaultPage : (enabledPages.first ?? .library)
    }

    var uploadAlbumMode: UploadAlbumMode {
        didSet { defaults.set(uploadAlbumMode.rawValue, forKey: Keys.uploadAlbumMode) }
    }

    /// The album uploads go to. `nil` until a new album has been created on first use.
    var uploadAlbumId: String? {
        didSet { defaults.set(uploadAlbumId, forKey: Keys.uploadAlbumId) }
    }

    var uploadAlbumName: String {
        didSet { defaults.set(uploadAlbumName, forKey: Keys.uploadAlbumName) }
    }

    /// The album name to show and create, falling back to this Mac's name when left blank.
    var resolvedUploadAlbumName: String {
        let trimmed = uploadAlbumName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.deviceName : trimmed
    }

    static let deviceName: String = Host.current().localizedName ?? "Mac"

    var lastSyncedAt: Date? {
        didSet {
            if let date = lastSyncedAt {
                defaults.set(date.timeIntervalSince1970, forKey: Keys.lastSyncedAt)
            } else {
                defaults.removeObject(forKey: Keys.lastSyncedAt)
            }
        }
    }

    var deviceId: String {
        if let existing = defaults.string(forKey: Keys.deviceId), !existing.isEmpty {
            return existing
        }
        let generated = "immac-macos-\(UUID().uuidString.lowercased())"
        defaults.set(generated, forKey: Keys.deviceId)
        return generated
    }

    private enum Keys {
        static let groupByMonth = "pref.groupByMonth"
        static let gridRowHeight = "pref.gridRowHeight"
        static let gridColumns = "pref.gridColumns"
        static let showImagesInLibrary = "pref.showImagesInLibrary"
        static let showVideosInLibrary = "pref.showVideosInLibrary"
        static let matchAspectRatio = "pref.matchAspectRatio"
        static let realtimeWebSocketEnabled = "pref.realtimeWebSocketEnabled"
        static let catchUpAutomatically = "pref.catchUpAutomatically"
        static let backgroundSyncMinutes = "pref.backgroundSyncMinutes"
        static let pauseOnLowPowerOrConstrained = "pref.pauseOnLowPowerOrConstrained"
        static let runInBackground = "pref.runInBackground"
        static let showInFinder = "pref.showInFinder"
        static let finderFolders = "pref.finderFolders"
        static let allowDeletionInFinder = "pref.allowDeletionInFinder"
        static let showMenuBarIcon = "pref.showMenuBarIcon"
        static let iconStyle = "pref.iconStyle"
        static let hideDockIcon = "pref.hideDockIcon"
        static let dropPopupEnabled = "pref.dropPopupEnabled"
        static let dropPopupTrigger = "pref.dropPopupTrigger"
        static let dropPopupPlacement = "pref.dropPopupPlacement"
        static let dropPopupCursorSide = "pref.dropPopupCursorSide"
        static let dropPopupNearMenuBarIcon = "pref.dropPopupNearMenuBarIcon"
        static let dropPopupNearEdges = "pref.dropPopupNearEdges"
        static let dropPopupCustomPosition = "pref.dropPopupCustomPosition"
        static let dropPopupPosition = "pref.dropPopupPosition"
        static let dropPopupShowsProgress = "pref.dropPopupShowsProgress"
        static let lastStorageSummary = "pref.lastStorageSummary"
        static let lastServerVersion = "pref.lastServerVersion"
        static let maxDiskCacheGB = "pref.maxDiskCacheGB"
        static let watchedFolderBookmark = "pref.watchedFolderBookmark"
        static let watchedFolderDisplayPath = "pref.watchedFolderDisplayPath"
        static let watchedFolders = "pref.watchedFolders"
        static let checkWatchedFoldersOnStart = "pref.checkWatchedFoldersOnStart"
        static let sidebarItems = "pref.sidebarItems"
        static let groupTitles = "pref.sidebarGroupTitles"
        static let showDateOnScrollbar = "pref.showDateOnScrollbar"
        static let showServerStorage = "pref.showServerStorage"
        static let selectionBars = "pref.selectionBars"
        static let defaultPage = "pref.defaultPage"
        static let uploadAlbumMode = "pref.uploadAlbumMode"
        static let uploadAlbumId = "pref.uploadAlbumId"
        static let uploadAlbumName = "pref.uploadAlbumName"
        static let lastSyncedAt = "pref.lastSyncedAt"
        static let deviceId = "pref.deviceId"
    }

    /// The self-test passes its own `defaults`, so it can't change what the person saved.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.groupByMonth = defaults.object(forKey: Keys.groupByMonth) as? Bool ?? true
        let savedRowHeight = defaults.double(forKey: Keys.gridRowHeight)
        self.gridRowHeight = savedRowHeight > 0 ? min(max(savedRowHeight, 120), 360) : 210
        let savedCols = defaults.object(forKey: Keys.gridColumns) as? Int
        self.gridColumns = savedCols.map { min(max($0, Self.minGridColumns), Self.maxGridColumns) } ?? 5
        self.showImagesInLibrary = defaults.object(forKey: Keys.showImagesInLibrary) as? Bool ?? true
        self.showVideosInLibrary = defaults.object(forKey: Keys.showVideosInLibrary) as? Bool ?? true
        self.matchAspectRatio = defaults.object(forKey: Keys.matchAspectRatio) as? Bool ?? true
        self.realtimeWebSocketEnabled = defaults.object(forKey: Keys.realtimeWebSocketEnabled) as? Bool ?? true
        self.catchUpAutomatically = defaults.object(forKey: Keys.catchUpAutomatically) as? Bool ?? true
        self.backgroundSyncMinutes = defaults.object(forKey: Keys.backgroundSyncMinutes) as? Double ?? 15
        self.pauseOnLowPowerOrConstrained = defaults.object(forKey: Keys.pauseOnLowPowerOrConstrained) as? Bool ?? true
        self.runInBackground = defaults.object(forKey: Keys.runInBackground) as? Bool ?? false
        self.showInFinder = defaults.object(forKey: Keys.showInFinder) as? Bool ?? false
        self.finderFolders = defaults.string(forKey: Keys.finderFolders).flatMap(FinderFolders.init) ?? .months
        self.allowDeletionInFinder = defaults.object(forKey: Keys.allowDeletionInFinder) as? Bool ?? false
        self.showMenuBarIcon = defaults.object(forKey: Keys.showMenuBarIcon) as? Bool ?? true
        self.iconStyle = defaults.string(forKey: Keys.iconStyle).flatMap(IconStyle.init) ?? .standard
        self.hideDockIcon = defaults.object(forKey: Keys.hideDockIcon) as? Bool ?? false
        self.dropPopupEnabled = defaults.object(forKey: Keys.dropPopupEnabled) as? Bool ?? false
        self.dropPopupTrigger = defaults.string(forKey: Keys.dropPopupTrigger).flatMap(DropPopupTrigger.init) ?? .approaching
        self.dropPopupPlacement = defaults.string(forKey: Keys.dropPopupPlacement).flatMap(DropPopupPlacement.init) ?? .menuBarIcon
        self.dropPopupCursorSide = defaults.string(forKey: Keys.dropPopupCursorSide).flatMap(DropPopupCursorSide.init) ?? .right
        self.dropPopupNearMenuBarIcon = defaults.object(forKey: Keys.dropPopupNearMenuBarIcon) as? Bool ?? true
        self.dropPopupNearEdges = defaults.object(forKey: Keys.dropPopupNearEdges) as? Bool ?? true
        self.dropPopupCustomPosition = defaults.object(forKey: Keys.dropPopupCustomPosition) as? Bool ?? false
        self.dropPopupPosition = defaults.data(forKey: Keys.dropPopupPosition).flatMap {
            try? JSONDecoder().decode(DropPopupPosition.self, from: $0)
        } ?? DropPopupPosition()
        self.dropPopupShowsProgress = defaults.object(forKey: Keys.dropPopupShowsProgress) as? Bool ?? true
        self.lastStorageSummary = defaults.data(forKey: Keys.lastStorageSummary).flatMap {
            try? JSONDecoder().decode(StorageSummary.self, from: $0)
        }
        self.lastServerVersion = defaults.string(forKey: Keys.lastServerVersion)
        let savedCacheGB = defaults.double(forKey: Keys.maxDiskCacheGB)
        self.maxDiskCacheGB = savedCacheGB > 0 ? min(max(savedCacheGB, 1), 10) : 3
        let store = defaults
        func decoded<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
            store.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
        }
        if let saved = decoded([WatchedFolder].self, Keys.watchedFolders) {
            self.watchedFolders = saved
        } else if let bookmark = defaults.data(forKey: Keys.watchedFolderBookmark),
                  let path = defaults.string(forKey: Keys.watchedFolderDisplayPath) {
            // Earlier versions watched a single folder
            let folders = [WatchedFolder(id: UUID(), path: path, bookmark: bookmark)]
            self.watchedFolders = folders
            defaults.set(try? JSONEncoder().encode(folders), forKey: Keys.watchedFolders)
        } else {
            self.watchedFolders = []
        }
        self.checkWatchedFoldersOnStart = defaults.object(forKey: Keys.checkWatchedFoldersOnStart) as? Bool ?? true
        self.sidebarItems = SidebarItem.normalized(decoded([SidebarItem].self, Keys.sidebarItems) ?? [])
        self.groupTitles = defaults.dictionary(forKey: Keys.groupTitles) as? [String: String] ?? [:]
        self.showDateOnScrollbar = defaults.object(forKey: Keys.showDateOnScrollbar) as? Bool ?? true
        self.showServerStorage = defaults.object(forKey: Keys.showServerStorage) as? Bool ?? true
        self.selectionBars = decoded([String: SelectionBarLayout.Saved].self, Keys.selectionBars) ?? [:]
        self.defaultPage = defaults.string(forKey: Keys.defaultPage).flatMap(SidebarSection.init) ?? .library
        self.uploadAlbumMode = defaults.string(forKey: Keys.uploadAlbumMode).flatMap(UploadAlbumMode.init) ?? .off
        self.uploadAlbumId = defaults.string(forKey: Keys.uploadAlbumId)
        self.uploadAlbumName = defaults.string(forKey: Keys.uploadAlbumName) ?? Self.deviceName
        let savedLastSync = defaults.double(forKey: Keys.lastSyncedAt)
        self.lastSyncedAt = savedLastSync > 0 ? Date(timeIntervalSince1970: savedLastSync) : nil
    }
}
