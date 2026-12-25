import Foundation

/// When to sync for changes the server reports: right away for the first, and in batches while more keep coming.
struct SyncPace {
    /// Changes often come in twos and threes, so wait a moment for the rest.
    static let firstWait: TimeInterval = 0.3
    /// Time between the end of a sync and the next while changes keep coming. Without a window nobody is waiting to see them,
    /// and while this Mac uploads, most of them are its own photos.
    static func gap(isInHurry: Bool) -> TimeInterval { isInHurry ? 1.5 : 5 }

    private(set) var lastEnd = Date.distantPast

    /// A change made here is already on screen, so its event can wait for the ones that often follow.
    static let ownChangeWait: TimeInterval = 3

    func wait(at now: Date, isInHurry: Bool, lastOwnChange: Date = .distantPast) -> TimeInterval {
        max(
            Self.firstWait, Self.gap(isInHurry: isInHurry) - now.timeIntervalSince(lastEnd),
            min(Self.ownChangeWait, Self.ownChangeWait - now.timeIntervalSince(lastOwnChange))
        )
    }

    mutating func syncEnded(at now: Date) { lastEnd = now }
}

/// Longer and longer pauses between attempts to reach the server.
struct ReconnectDelay {
    private var next: TimeInterval = 2

    mutating func take() -> TimeInterval {
        defer { next = min(next * 2, 60) }
        return next
    }

    mutating func reset() { self = ReconnectDelay() }
}

/// Decides whether the library may have missed something, so that waking, unlocking and reconnecting shortly after
/// each other lead to one sync.
struct CatchUp {
    /// While the realtime connection holds, a sync that started this recently has everything.
    static let freshTime: TimeInterval = 30

    /// Changes up to here may be missing. `nil` when nothing is.
    private(set) var owedSince: Date?
    /// Start of the latest sync that worked, or is still running.
    private var lastStart: Date?
    private var connectedSince: Date?

    var isOwed: Bool { owedSince != nil }
    /// The latest sync started after the last time something could be missed.
    var isBeingFetched: Bool { if let owedSince, let lastStart { lastStart >= owedSince } else { false } }

    mutating func connected(at now: Date) { connectedSince = now }
    mutating func disconnected() { connectedSince = nil }

    /// Returns whether a sync is needed.
    mutating func ask(at now: Date) -> Bool {
        if let connectedSince, let lastStart, lastStart >= connectedSince, now.timeIntervalSince(lastStart) < Self.freshTime { return false }
        owedSince = now
        return true
    }

    mutating func syncStarted(at now: Date) { lastStart = now }

    mutating func syncEnded(startedAt start: Date, succeeded: Bool) {
        if succeeded {
            if let owedSince, start >= owedSince { self.owedSince = nil }
        } else {
            if lastStart == start { lastStart = nil }
            owedSince = owedSince ?? start
        }
    }

    /// A sync is needed in any case.
    mutating func owe(at now: Date) { owedSince = now }
}
