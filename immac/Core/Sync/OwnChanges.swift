import Foundation
import Synchronization

/// What this Mac changed on the server lately, so that a sync that brings it back isn't mistaken for news from elsewhere.
final class OwnChanges: Sendable {
    private struct Entry {
        var lastRequest: Date
        /// Until then the server may still change details by itself, such as the preview.
        var settled: Date
        /// A sync has started since the request.
        var isSynced = false
    }

    /// Where a photo is comes back at once, so later changes to that are someone else's.
    static let placeTime: TimeInterval = 10
    static let detailTime: TimeInterval = 120
    /// Immich reads a new file, makes its previews and looks for faces when it gets to it.
    static let processingTime: TimeInterval = 3600

    private let entries = Mutex<[String: Entry]>([:])

    /// For photos, albums and people.
    func note(_ ids: some Sequence<String>, settlingFor time: TimeInterval = detailTime, at now: Date = Date()) {
        entries.withLock { entries in
            for id in ids {
                entries[id] = Entry(lastRequest: now, settled: max(entries[id]?.settled ?? .distantPast, now + time))
            }
        }
    }

    /// Forgets what a finished sync has brought back, however long ago that was changed.
    func synced(since start: Date, at now: Date = Date()) {
        entries.withLock { entries in
            guard !entries.isEmpty else { return }
            for (id, entry) in entries where entry.lastRequest <= start {
                if entry.settled < now { entries[id] = nil } else { entries[id]?.isSynced = true }
            }
        }
    }

    /// Whether this Mac made a change that a sync brought: to where something is, or only to its details.
    func explain(_ id: String, onlyDetails: Bool = false, at now: Date = Date()) -> Bool {
        guard let entry = entries.withLock({ $0[id] }) else { return false }
        return onlyDetails || !entry.isSynced || now < entry.lastRequest + Self.placeTime
    }
}
