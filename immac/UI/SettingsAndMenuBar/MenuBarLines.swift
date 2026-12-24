import AppKit

/// What the app is doing or needs, as lines for the menu bar menu.
struct MenuBarActivity {
    enum Kind: Int, CaseIterable {
        // The most important first
        case server, uploading, downloading, uploadFailed, downloadFailed, missingFolder, syncing
    }

    struct Line: Equatable {
        let kind: Kind
        let text: String
    }

    struct Transfer: Equatable {
        var current: Int
        var total: Int
        var fraction: Double
        var bitsPerSecond: Double?
    }

    enum Server: Equatable {
        case fine, signedOut, connecting
        case lost(reason: String?)
    }

    static let maxLines = 4

    var server = Server.fine
    var upload: Transfer?
    var download: Transfer?
    /// The reasons, one for each failed file.
    var uploadFailures: [String] = []
    var downloadFailures: [String] = []
    var missingFolders: [String] = []
    var isSyncing = false

    var lines: [Line] {
        Array(Kind.allCases.compactMap { kind in text(for: kind).map { Line(kind: kind, text: $0) } }.prefix(Self.maxLines))
    }

    private func text(for kind: Kind) -> String? {
        switch kind {
        case .server:
            switch server {
            case .fine: return nil
            case .signedOut: return "Signed out"
            case .connecting: return "Connecting to the server…"
            case .lost(let reason): return "Can't reach the server" + (reason.map { ": \($0)" } ?? "")
            }
        case .uploading: return upload.map { Self.text("Uploading", $0) }
        case .downloading: return download.map { Self.text("Downloading", $0) }
        case .uploadFailed: return Self.text("upload", failures: uploadFailures)
        case .downloadFailed: return Self.text("download", failures: downloadFailures)
        case .missingFolder: return Self.missingText(missingFolders)
        // The transfer lines already say so
        case .syncing: return isSyncing && upload == nil ? "Syncing…" : nil
        }
    }

    /// Digits of the percentage keep their place, so the text doesn't shift.
    static func text(_ name: String, _ transfer: Transfer) -> String {
        let percent = min(Int(transfer.fraction * 100), 99) // Still running
        let padded = percent < 10 ? "\u{2007}\(percent)" : "\(percent)"
        let speed = transfer.bitsPerSecond.flatMap(SpeedMeter.text).map { "  \($0)" } ?? ""
        return "\(name) \(transfer.current)/\(transfer.total)  \(padded)%\(speed)"
    }

    private static func text(_ name: String, failures: [String]) -> String? {
        guard let reason = failures.first else { return nil }
        let count = failures.count == 1 ? "1 \(name) failed" : "\(failures.count) \(name)s failed"
        return count + (failures.allSatisfy { $0 == reason } ? ": \(reason)" : " for different reasons")
    }

    static func missingText(_ names: [String]) -> String? {
        guard let name = names.first else { return nil }
        return names.count == 1 ? "\(name) missing" : "\(names.count) folders missing"
    }

    // MARK: - Fitting

    private static let maxWidth: CGFloat = 320

    static var font: NSFont { .monospacedDigitSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular) }

    static func width(of text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }

    /// Takes out the middle of a text that is too long, and line breaks a server may have sent.
    static func fitted(_ text: String) -> String {
        let text = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard width(of: text) > maxWidth else { return text }
        var kept = min(text.count, 200)
        while kept > 10 {
            let short = text.prefix((kept + 1) / 2) + "…" + text.suffix(kept / 2)
            if width(of: String(short)) <= maxWidth { return String(short) }
            kept -= 1
        }
        return String(text.prefix(10)) + "…"
    }
}
