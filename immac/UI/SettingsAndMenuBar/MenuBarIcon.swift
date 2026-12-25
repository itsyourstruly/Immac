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

/// Draws the menu bar icon: a photo that fills up while uploading or downloading, or carries a badge.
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

    /// Half a point each, the smallest step a Retina display can show.
    static let fillSteps = 27
    /// Enough to see that an upload has started.
    private static let firstStep = 4
    /// The same for every state, so the photo stays where it is. The badges need the room on the right,
    /// and the missing folder's triangle also needs some above.
    static let size = NSSize(width: 24, height: 22)
    /// Where the photo is centered.
    private static let photoArea = NSRect(x: 0, y: 2, width: 23, height: 18)

    static func step(for fraction: Double) -> Int {
        min(max(Int(fraction * Double(fillSteps)), firstStep), fillSteps)
    }

    // The system may draw images on any thread, so nothing here belongs to the main one
    nonisolated func image() -> NSImage {
        let image = NSImage(size: Self.size, flipped: false) { rect in
            draw(in: Self.photoArea.offsetBy(dx: rect.minX, dy: rect.minY))
            return true
        }
        // A template follows the menu bar by itself, but would lose the colors
        image.isTemplate = look == .idle
        return image
    }

    private nonisolated func draw(in rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let color: NSColor = look == .idle || !isDark ? .black : .white
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        switch look {
        case .idle:
            Self.symbol("photo", color)?.drawCentered(in: rect)
        case .dropTarget:
            Self.symbol("photo", .systemBlue)?.drawCentered(in: rect)
        case .filling(let step):
            drawFilling(step, color, in: rect, context)
        case .done:
            Self.symbol("photo", color)?.drawCentered(in: rect)
            drawBadge("checkmark", .systemGreen, in: rect)
        case .failed:
            Self.symbol("photo", color)?.drawCentered(in: rect)
            drawBadge("exclamationmark", .systemRed, in: rect)
        case .disconnected:
            Self.symbol("photo", color)?.drawCentered(in: rect, opacity: 0.45)
            drawBadge("questionmark", .systemGray, in: rect)
        case .missingFolder:
            // The photo in this symbol starts at the same corner as the one without the triangle
            guard let photo = Self.symbol("photo", color),
                  let missing = Self.symbol("photo.trianglebadge.exclamationmark", .systemYellow, color) else { break }
            missing.draw(in: NSRect(origin: photo.centered(in: rect).origin, size: missing.size))
        case .updated:
            // The photo sits higher in this symbol, to leave room for the badge
            guard let photo = Self.symbol("photo", color),
                  let updated = Self.symbol("photo.badge.arrow.down", .systemGreen, color) else { break }
            var place = NSRect(origin: photo.centered(in: rect).origin, size: updated.size)
            place.origin.y += photo.alignmentRect.minY - updated.alignmentRect.minY
            // The arrow is a hole in the badge
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: place.minX + 16, y: place.minY + 3, width: 6, height: 6)).fill()
            updated.draw(in: place)
        }
        context.endTransparencyLayer()
    }

    private nonisolated func drawFilling(_ step: Int, _ color: NSColor, in rect: NSRect, _ context: CGContext) {
        guard let empty = Self.symbol("photo", color), let full = Self.symbol("photo.fill", .systemBlue) else { return }
        let photo = Self.visiblePart(of: full.centered(in: rect))
        let level = photo.minY + photo.height * Double(step) / Double(Self.fillSteps)
        context.saveGState()
        context.clip(to: CGRect(x: rect.minX, y: level, width: rect.width, height: rect.maxY - level))
        empty.drawCentered(in: rect, opacity: 0.35)
        context.restoreGState()
        context.saveGState()
        context.clip(to: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: level - rect.minY))
        // Shows through the holes in the filled symbol as the mountains and the sun
        NSColor.white.setFill()
        NSBezierPath(roundedRect: photo.insetBy(dx: 1, dy: 1), xRadius: 1.5, yRadius: 1.5).fill()
        full.drawCentered(in: rect)
        context.restoreGState()
    }

    /// The symbol without the empty margins around it, as measured at this size.
    private nonisolated static func visiblePart(of symbol: NSRect) -> NSRect {
        NSRect(x: symbol.minX + 1.9, y: symbol.minY + 1.5, width: symbol.width - 4.8, height: symbol.height - 3.5)
    }

    /// At the bottom right, with a gap around it that lets any background through.
    private nonisolated func drawBadge(_ name: String, _ color: NSColor, in rect: NSRect) {
        let side: CGFloat = 10
        let badge = NSRect(x: rect.maxX - side, y: rect.minY, width: side, height: side)
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        NSColor.black.setFill()
        NSBezierPath(ovalIn: badge.insetBy(dx: -1.5, dy: -1.5)).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        color.setFill()
        NSBezierPath(ovalIn: badge).fill()
        Self.symbol(name, .white, pointSize: 7, weight: .heavy)?.drawCentered(in: badge)
    }

    private nonisolated static func symbol(
        _ name: String, _ colors: NSColor..., pointSize: CGFloat = 15, weight: NSFont.Weight = .regular
    ) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
                .applying(NSImage.SymbolConfiguration(paletteColors: colors))
        )
    }
}

private extension NSImage {
    nonisolated func centered(in rect: NSRect) -> NSRect {
        NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
    }

    nonisolated func drawCentered(in rect: NSRect, opacity: CGFloat = 1) {
        draw(in: centered(in: rect), from: .zero, operation: .sourceOver, fraction: opacity)
    }
}
