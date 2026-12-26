import Foundation

/// Turns uploads, the syncs they cause and the server's events into one spin of the sync icon with one finish.
/// Knows no clock of its own: every change says when it happened, and `advance` moves on to a later moment.
struct SyncActivity {
    enum State: Equatable {
        case idle
        case spinning(since: Date)
        case finishing(since: Date, succeeded: Bool)

        var isSpinning: Bool { if case .spinning = self { true } else { false } }
    }

    /// What a finish has to tell.
    struct Outcome: Equatable {
        /// Sync Now was pressed.
        var isAsked: Bool
        /// A sync brought something from another device or person.
        var hasNews: Bool
    }

    /// How long nothing may happen before it counts as done. Immich keeps sending events for a while after an upload.
    static let quietTime: TimeInterval = 1.2
    static let quietTimeAfterUpload: TimeInterval = 2
    /// The longest that other people's and devices' changes keep it spinning.
    static let longestTail: TimeInterval = 20
    /// Background syncs that take longer than this are shown.
    static let noticeableTime: TimeInterval = 1
    /// After a finish, background syncs stay out of sight until there were none for this long.
    static let restTime: TimeInterval = 10

    private(set) var state = State.idle
    private var isUploading = false
    private var hasUploads = false
    private var hasFailedUploads = false
    private var syncStart: Date?
    private var hasSyncFailed = false
    private var isEventWaiting = false
    /// Sync Now was pressed.
    private(set) var isAsked = false
    private var isAskedSync = false
    /// A sync in the background brought something.
    private var hasNews = false
    private var hasNewsFromElsewhere = false
    private var outcome: Outcome?
    private var isResting = false
    private var restEnd = Date.distantPast
    private var lastWork = Date.distantPast
    /// The last moment there was an upload or a sync the person asked for.
    private var lastOwnWork = Date.distantPast

    private var isBusy: Bool { isUploading || syncStart != nil || isEventWaiting }

    // MARK: - What happens

    mutating func uploadsStarted(at now: Date) {
        advance(to: now)
        if state == .idle { hasSyncFailed = false }
        isUploading = true
        hasUploads = true
        advance(to: now)
    }

    mutating func uploadsEnded(hasFailures: Bool, at now: Date) {
        advance(to: now)
        isUploading = false
        if hasFailures { hasFailedUploads = true }
        advance(to: now)
    }

    /// The server reported a change, which a sync will fetch soon.
    mutating func eventArrived(at now: Date) {
        advance(to: now)
        noteBackgroundWork(at: now)
        isEventWaiting = true
        advance(to: now)
    }

    mutating func syncAsked(at now: Date) {
        advance(to: now)
        isAsked = true
        isAskedSync = true
        advance(to: now)
    }

    mutating func syncStarted(at now: Date) {
        advance(to: now)
        noteBackgroundWork(at: now)
        isEventWaiting = false
        syncStart = now
        advance(to: now)
    }

    mutating func syncEnded(succeeded: Bool, hasNews: Bool, isFromElsewhere: Bool = false, at now: Date) {
        advance(to: now)
        syncStart = nil
        isAskedSync = false
        hasSyncFailed = !succeeded
        if hasNews, !isResting { self.hasNews = true }
        if isFromElsewhere { hasNewsFromElsewhere = true }
        noteBackgroundWork(at: now)
        advance(to: now)
        // One that stays out of sight has no finish to wait for
        if !state.isSpinning, !isAsked { finish(succeeded: succeeded) }
    }

    private mutating func finish(succeeded: Bool) {
        if succeeded, isAsked || hasNewsFromElsewhere { outcome = Outcome(isAsked: isAsked, hasNews: hasNewsFromElsewhere) }
        hasNewsFromElsewhere = false
    }

    /// Once for each finish that has something to tell.
    mutating func takeOutcome() -> Outcome? {
        defer { outcome = nil }
        return outcome
    }

    /// The sync for the waiting events won't come, because the person signed out.
    mutating func eventsDropped(at now: Date) {
        advance(to: now)
        isEventWaiting = false
        advance(to: now)
    }

    private mutating func noteBackgroundWork(at now: Date) {
        guard !state.isSpinning else { return }
        if syncStart == nil, !isEventWaiting { isResting = now < restEnd }
        if isResting { restEnd = now + Self.restTime }
    }

    // MARK: - Time

    /// When `advance` has something to do next, if nothing happens before.
    var nextCheck: Date? {
        switch state {
        case .idle:
            guard let syncStart, !isResting else { return nil }
            return syncStart + Self.noticeableTime
        case .spinning:
            if isUploading || syncStart != nil { return nil }
            let end = lastOwnWork + Self.longestTail
            return isEventWaiting ? end : min(lastWork + quiet, end)
        case .finishing(let since, _):
            return since + SyncIcon.finishTime
        }
    }

    private var quiet: TimeInterval { hasUploads ? Self.quietTimeAfterUpload : Self.quietTime }

    mutating func advance(to now: Date) {
        if case .finishing(let since, _) = state, now >= since + SyncIcon.finishTime { state = .idle }
        switch state {
        case .idle:
            let isLong = syncStart.map { now >= $0 + Self.noticeableTime } ?? false
            guard isUploading || hasUploads || isAsked || (!isResting && (hasNews || isLong)) else { return }
            state = .spinning(since: now)
            (lastWork, lastOwnWork) = (now, now)
        case .spinning:
            if isUploading || isAskedSync { lastOwnWork = now }
            if isBusy { lastWork = now }
            guard !isUploading, syncStart == nil else { return }
            let isOverdue = now >= lastOwnWork + Self.longestTail
            guard isOverdue || (!isEventWaiting && now >= lastWork + quiet) else { return }
            let hasSucceeded = !hasSyncFailed && !hasFailedUploads
            state = .finishing(since: now, succeeded: hasSucceeded)
            finish(succeeded: hasSucceeded)
            (hasUploads, hasFailedUploads, hasSyncFailed, isAsked, hasNews) = (false, false, false, false, false)
            isResting = true
            restEnd = now + Self.restTime
        case .finishing:
            return // Whatever starts now waits for the arrows to come to rest
        }
    }
}
