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
    private var last = Date.distantPast

    /// `canShow` is false while the icon has something more important to tell.
    mutating func arrive(at now: Date, canShow: Bool) {
        if isShown || now >= last + Self.restTime { isShown = canShow }
        last = now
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
        case .idle: return "immac"
        }
    }
}

/// Draws the menu bar icon: the blades of the app icon, which fill one after another while uploading or downloading,
/// and tell the rest with their color.
struct MenuBarIcon: Equatable {
    enum Look: Equatable {
        case idle
        /// Files are held over the icon.
        case dropTarget
        /// Out of `fillSteps`.
        case filling(Int)
        case done, failed, disconnected, missingFolder, updated
    }

    var look: Look
    /// The menu bar's appearance, for the pictures that have colors of their own.
    var isDark = false

    private static let stepsPerBlade = 10
    static let fillSteps = IconBlades.count * stepsPerBlade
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
            draw(in: Self.bladeArea.offsetBy(dx: rect.minX, dy: rect.minY), context)
            return true
        }
        // A template follows the menu bar by itself, but would lose the colors
        image.isTemplate = look == .idle
        return image
    }

    private nonisolated func draw(in rect: NSRect, _ context: CGContext) {
        let blue = CGColor.hex(0x0a84ff), green = CGColor.hex(0x30b454)
        let solid = CGColor.hex(look == .idle || !isDark ? 0x000000 : 0xffffff)
        let dimmed = solid.copy(alpha: 0.3) ?? solid
        switch look {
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
            IconBlades.draw(in: rect, context) { $0 == 0 ? green : solid }
        }
    }
}
