import Foundation
import Observation

@Observable
@MainActor
final class AppSettings {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard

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

    /// 0 = Off (Manual & Push only), up to 60 minutes.
    var backgroundSyncMinutes: Double {
        didSet { defaults.set(backgroundSyncMinutes, forKey: Keys.backgroundSyncMinutes) }
    }

    var pauseOnLowPowerOrConstrained: Bool {
        didSet { defaults.set(pauseOnLowPowerOrConstrained, forKey: Keys.pauseOnLowPowerOrConstrained) }
    }

    var runInBackground: Bool {
        didSet { defaults.set(runInBackground, forKey: Keys.runInBackground) }
    }

    var maxDiskCacheGB: Double {
        didSet { defaults.set(maxDiskCacheGB, forKey: Keys.maxDiskCacheGB) }
    }

    var watchedFolderBookmark: Data? {
        didSet {
            if let data = watchedFolderBookmark {
                defaults.set(data, forKey: Keys.watchedFolderBookmark)
            } else {
                defaults.removeObject(forKey: Keys.watchedFolderBookmark)
            }
        }
    }

    var watchedFolderDisplayPath: String? {
        didSet {
            if let path = watchedFolderDisplayPath {
                defaults.set(path, forKey: Keys.watchedFolderDisplayPath)
            } else {
                defaults.removeObject(forKey: Keys.watchedFolderDisplayPath)
            }
        }
    }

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
        static let backgroundSyncMinutes = "pref.backgroundSyncMinutes"
        static let pauseOnLowPowerOrConstrained = "pref.pauseOnLowPowerOrConstrained"
        static let runInBackground = "pref.runInBackground"
        static let maxDiskCacheGB = "pref.maxDiskCacheGB"
        static let watchedFolderBookmark = "pref.watchedFolderBookmark"
        static let watchedFolderDisplayPath = "pref.watchedFolderDisplayPath"
        static let lastSyncedAt = "pref.lastSyncedAt"
        static let deviceId = "pref.deviceId"
    }

    private init() {
        self.groupByMonth = defaults.object(forKey: Keys.groupByMonth) as? Bool ?? true
        let savedRowHeight = defaults.double(forKey: Keys.gridRowHeight)
        self.gridRowHeight = savedRowHeight > 0 ? min(max(savedRowHeight, 120), 360) : 210
        let savedCols = defaults.object(forKey: Keys.gridColumns) as? Int
        self.gridColumns = savedCols.map { min(max($0, Self.minGridColumns), Self.maxGridColumns) } ?? 5
        self.showImagesInLibrary = defaults.object(forKey: Keys.showImagesInLibrary) as? Bool ?? true
        self.showVideosInLibrary = defaults.object(forKey: Keys.showVideosInLibrary) as? Bool ?? true
        self.matchAspectRatio = defaults.object(forKey: Keys.matchAspectRatio) as? Bool ?? true
        self.realtimeWebSocketEnabled = defaults.object(forKey: Keys.realtimeWebSocketEnabled) as? Bool ?? true
        self.backgroundSyncMinutes = defaults.object(forKey: Keys.backgroundSyncMinutes) as? Double ?? 15
        self.pauseOnLowPowerOrConstrained = defaults.object(forKey: Keys.pauseOnLowPowerOrConstrained) as? Bool ?? true
        self.runInBackground = defaults.object(forKey: Keys.runInBackground) as? Bool ?? false
        let savedCacheGB = defaults.double(forKey: Keys.maxDiskCacheGB)
        self.maxDiskCacheGB = savedCacheGB > 0 ? min(max(savedCacheGB, 1), 10) : 3
        self.watchedFolderBookmark = defaults.data(forKey: Keys.watchedFolderBookmark)
        self.watchedFolderDisplayPath = defaults.string(forKey: Keys.watchedFolderDisplayPath)
        let savedLastSync = defaults.double(forKey: Keys.lastSyncedAt)
        self.lastSyncedAt = savedLastSync > 0 ? Date(timeIntervalSince1970: savedLastSync) : nil
    }
}
