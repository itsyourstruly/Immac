import AppKit

/// Failed uploads the person hasn't seen in the upload list yet.
struct UploadFailures {
    private(set) var unseen: Set<UUID> = []
    private var known: Set<UUID> = []

    /// Returns whether an upload has failed since the last time.
    @discardableResult
    mutating func update(_ items: [UploadQueueItem], isListOpen: Bool) -> Bool {
        let failed = Set(items.filter(\.status.isFailed).map(\.id))
        let new = failed.subtracting(known)
        // One that is tried again leaves both, so failing again counts as new
        unseen = isListOpen ? [] : unseen.intersection(failed).union(new)
        known = failed
        return !new.isEmpty
    }
}

/// When the icon tells that a sync brought something from elsewhere: once for changes that arrive in a row.
struct LibraryNews {
    static let showTime: TimeInterval = 3
    /// Without a window, syncs that follow each other are more than five seconds apart.
    static let restTime: TimeInterval = 8

    private(set) var isShown = false
    /// False when a sync the person asked for found nothing new.
    private(set) var hasChanges = true
    private(set) var isAskedFor = false
    private var last = Date.distantPast

    /// `canShow` is false while the icon has something more important to tell.
    /// A sync the person asked for always shows, also without changes.
    mutating func arrive(at now: Date, canShow: Bool, isAskedFor: Bool = false, hasChanges: Bool = true) {
        self.hasChanges = hasChanges || (isShown && self.hasChanges)
        self.isAskedFor = isAskedFor || (isShown && self.isAskedFor)
        if isShown || isAskedFor || now >= last + Self.restTime { isShown = canShow }
        if hasChanges { last = now }
    }

    mutating func end() { isShown = false }
}

/// What the menu bar icon tells, the most important thing first.
enum MenuBarStatus: Equatable {
    struct Kinds: OptionSet {
        let rawValue: Int
        static let upload = Kinds(rawValue: 1), download = Kinds(rawValue: 2)
    }

    case disconnected
    case running(Kinds, Double)
    case failed(uploads: Int, downloads: Int)
    case done(Kinds)
    /// Names the missing watched folders.
    case missingFolder(String)
    /// A sync brought something from another device or person.
    case updated
    /// A sync the person asked for found nothing new.
    case upToDate
    case idle

    var label: String {
        switch self {
        case .disconnected: return "Can't reach the server"
        case .running(let kinds, let fraction):
            let name = kinds == .upload ? "Uploading" : kinds == .download ? "Downloading" : "Uploading and downloading"
            return "\(name), \(min(Int(fraction * 100), 99))%"
        case .failed(let uploads, let downloads):
            func count(_ number: Int, _ name: String) -> String { number == 1 ? "1 \(name)" : "\(number) \(name)s" }
            if downloads == 0 { return count(uploads, "upload") + " failed" }
            if uploads == 0 { return count(downloads, "download") + " failed" }
            return "\(count(uploads, "upload")) and \(count(downloads, "download")) failed"
        case .done(let kinds):
            return kinds == .upload ? "Upload complete" : kinds == .download ? "Download complete" : "Uploads and downloads complete"
        case .missingFolder(let text): return text
        case .updated: return "Library updated"
        case .upToDate: return "Up to date"
        case .idle: return "immac"
        }
    }
}

/// Draws the menu bar icon: the blades of the app icon, which fill one after another while uploading or downloading,
/// and tell the rest with their color.
struct MenuBarIcon: Equatable {
    typealias Look = BladeLook

    var look: Look
    /// The menu bar's appearance, for the pictures that have colors of their own.
    var isDark = false

    static let fillSteps = BladeLook.fillSteps
    /// Enough to see that an upload has started.
    private static let firstStep = 5
    static let size = NSSize(width: 20, height: 22)
    private static let bladeArea = NSRect(x: 1.5, y: 2.5, width: 17, height: 17)

    static func step(for fraction: Double) -> Int {
        min(max(Int(fraction * Double(fillSteps)), firstStep), fillSteps)
    }

    // The system may draw images on any thread, so nothing here belongs to the main one
    nonisolated func image() -> NSImage {
        let image = NSImage(size: Self.size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            look.draw(in: Self.bladeArea.offsetBy(dx: rect.minX, dy: rect.minY), context, isDark: isDark)
            return true
        }
        // A template follows the menu bar by itself, but would lose the colors
        image.isTemplate = look == .idle
        return image
    }
}
