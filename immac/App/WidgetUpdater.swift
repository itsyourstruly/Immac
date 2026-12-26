import AppKit
import WidgetKit

/// Keeps the widget up to date. macOS allows a widget only some dozens of updates a day while the app isn't in front,
/// so the app writes down everything, but asks for an update only when it matters.
@MainActor
final class WidgetUpdater {
    private static let newsTime: TimeInterval = 10
    /// Between updates while transferring, in front and in the background.
    private static let progressRest: TimeInterval = 10, backgroundProgressRest: TimeInterval = 30
    /// Between updates that only tell about new photos, times or figures.
    private static let figuresRest: TimeInterval = 15 * 60

    private let appState: AppState
    private let statusBar: StatusBarController
    private let drops: WidgetDropController
    private var last = WidgetSnapshot.load()
    private var reloadedAt = Date.distantPast
    private var reloaded: WidgetSnapshot?
    private var updateTask: Task<Void, Never>?
    private var updateAt = Date.distantPast
    private var countsTask: Task<Void, Never>?
    private var counts: (photos: Int, videos: Int)?
    private var countedAt = Date.distantPast
    private var answeredAt: Date?
    private var hasWidget = false
    private var observers: [NSObjectProtocol] = []

    init(appState: AppState, statusBar: StatusBarController) {
        self.appState = appState
        self.statusBar = statusBar
        drops = WidgetDropController(appState: appState)
        statusBar.onStatusChanged = { [weak self] in self?.schedule() }
        for (name, action) in [
            (WidgetLink.syncRequested, { @MainActor @Sendable (updater: WidgetUpdater) in updater.syncRequested() }),
            (WidgetLink.shown, { @MainActor @Sendable (updater: WidgetUpdater) in updater.lookForWidgets() })
        ] as [(Notification.Name, @MainActor @Sendable (WidgetUpdater) -> Void)] {
            observers.append(DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            })
        }
        followSettings()
        lookForWidgets()
    }

    /// Nothing is done as long as there is no widget.
    func lookForWidgets() {
        WidgetCenter.shared.getCurrentConfigurations { [weak self] result in
            let families = ((try? result.get()) ?? []).filter { $0.kind == WidgetLink.kind }.map(\.family)
            Task { @MainActor in self?.found(families) }
        }
    }

    private func found(_ families: [WidgetFamily]) {
        drops.families = families
        guard hasWidget != !families.isEmpty else { return }
        hasWidget = !families.isEmpty
        statusBar.isNeededByWidget = hasWidget
        if hasWidget { schedule() }
    }

    private func followSettings() {
        withObservationTracking {
            _ = (appState.settings.iconStyle, appState.settings.lastSyncedAt, appState.settings.lastStorageSummary, appState.credentials, appState.syncProblem)
        } onChange: { [weak self] in
            Task { @MainActor in self?.followSettings() }
        }
        schedule()
    }

    /// Waits a moment, as changes come in groups.
    private func schedule(after seconds: Double = 1) {
        let date = Date() + seconds
        // Something new doesn't wait for the end of the news
        guard hasWidget, updateTask == nil || date < updateAt else { return }
        updateTask?.cancel()
        updateAt = date
        updateTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(seconds / 5))
            guard !Task.isCancelled, let self else { return }
            self.updateTask = nil
            self.update()
        }
    }

    private func update(isAnswer: Bool = false) {
        guard hasWidget else { return }
        let now = Date(), new = snapshot(at: now, isAnswer: isAnswer)
        // The widget goes back to normal by itself after news
        if !isAnswer, let end = last?.endsAt, end > now, new.look == .idle {
            return schedule(after: end.timeIntervalSince(now) + 0.5)
        }
        if new != last {
            new.save()
            last = new
        }
        refreshCounts()
        // The widget is shown anew when its request is answered
        if isAnswer { return remember(new, at: now) }
        guard let reloaded else { return reload(new, at: now) }
        let since = now.timeIntervalSince(reloadedAt)
        if isImportant(new, after: reloaded, since: since) {
            reload(new, at: now)
        } else if case .filling(let step) = new.look, case .filling(let shown) = reloaded.look, step != shown {
            let isNewBlade = step / BladeLook.stepsPerBlade != shown / BladeLook.stepsPerBlade
            if NSApp.isActive ? since >= Self.progressRest : isNewBlade && since >= Self.backgroundProgressRest { reload(new, at: now) }
        } else if new != reloaded, since >= (NSApp.isActive ? Self.progressRest : Self.figuresRest) {
            reload(new, at: now)
        }
    }

    private func isImportant(_ new: WidgetSnapshot, after old: WidgetSnapshot, since: TimeInterval) -> Bool {
        if new.iconStyle != old.iconStyle || new.isAppOpen != old.isAppOpen { return true }
        // Others may add photos all day, but a sync the person asked for always shows
        if [.updated, .upToDate].contains(new.look) {
            return (old.look != new.look || old.endsAt != new.endsAt) && (statusBar.isAskedSyncShown || NSApp.isActive || since >= Self.figuresRest)
        }
        // It has done that by itself
        if new.look == .idle, new.lines.isEmpty, old.endsAt != nil { return false }
        if case .filling = new.look, case .filling = old.look { return other(new) != other(old) }
        return new.look != old.look || other(new) != other(old)
    }

    /// The lines whose text doesn't change all the time.
    private func other(_ snapshot: WidgetSnapshot) -> [WidgetSnapshot.Line] {
        let transfers = [MenuBarActivity.Kind.uploading, .downloading].map(\.rawValue)
        return snapshot.lines.filter { !transfers.contains($0.kind) }
    }

    private func reload(_ snapshot: WidgetSnapshot, at date: Date) {
        remember(snapshot, at: date)
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetLink.kind)
    }

    private func remember(_ snapshot: WidgetSnapshot, at date: Date) { (reloaded, reloadedAt) = (snapshot, date) }

    // MARK: - What it shows

    private func snapshot(at now: Date, isAnswer: Bool) -> WidgetSnapshot {
        let status = statusBar.status
        var step = 0
        if case .running(_, let fraction) = status { step = MenuBarIcon.step(for: fraction) }
        var activity = statusBar.activity
        // Would be out of date right away
        activity.upload?.bitsPerSecond = nil
        activity.download?.bitsPerSecond = nil
        activity.isSyncing = false

        var snapshot = WidgetSnapshot()
        snapshot.look = StatusBarController.look(for: status, step: step)
        snapshot.lines = activity.lines.map { .init(kind: $0.kind.rawValue, text: $0.text) }
        // Otherwise it would say "Up to date"
        if status == .idle, snapshot.lines.isEmpty, appState.syncProblem != nil {
            snapshot.lines = [.init(kind: MenuBarActivity.Kind.syncing.rawValue, text: "Couldn't sync")]
        }
        switch status {
        case .done(let kinds):
            let kind = kinds == .download ? MenuBarActivity.Kind.downloading : .uploading
            snapshot.lines.insert(.init(kind: kind.rawValue, text: status.label), at: 0)
        case .updated:
            snapshot.lines.insert(.init(kind: MenuBarActivity.Kind.syncing.rawValue, text: status.label), at: 0)
        default: break
        }
        if [.updated, .upToDate, .done].contains(snapshot.look) {
            // A missing folder still has to be told after the news. Without a line the widget says "Up to date" by itself
            if snapshot.lines.count == (status == .upToDate ? 0 : 1) {
                snapshot.endsAt = last?.look == snapshot.look && !isAnswer ? last?.endsAt : now + Self.newsTime
            }
        }
        snapshot.lastSyncedAt = appState.settings.lastSyncedAt
        snapshot.answeredAt = answeredAt
        snapshot.iconStyle = appState.settings.iconStyle.rawValue
        if appState.credentials != nil {
            snapshot.photos = counts?.photos
            snapshot.videos = counts?.videos
            snapshot.storageLabel = appState.settings.lastStorageSummary?.label
            snapshot.storageFraction = appState.settings.lastStorageSummary?.fraction
        }
        return snapshot
    }

    /// Counts again after a sync, once a minute at most.
    private func refreshCounts() {
        guard countsTask == nil, let database = appState.database, Date().timeIntervalSince(countedAt) >= 60,
              counts == nil || (appState.settings.lastSyncedAt ?? .distantPast) > countedAt else { return }
        countedAt = Date()
        countsTask = Task { [weak self] in
            let counted = await Task.detached(priority: .utility) { try? database.mediaCounts() }.value
            guard let self else { return }
            self.countsTask = nil
            if let counted, self.counts == nil || self.counts! != counted {
                self.counts = counted
                self.schedule()
            }
        }
    }

    // MARK: - What it asks for

    private func syncRequested() {
        drops.widgetClicked()
        // Without knowing about the widget the app wouldn't answer, and it would keep blinking
        if !hasWidget { lookForWidgets() }
        let start = Date()
        Task {
            await appState.syncNow()
            // What belongs to it may go on for a moment
            while appState.isAskedSyncRunning { try? await Task.sleep(for: .milliseconds(100)) }
            answeredAt = Date()
            update(isAnswer: true)
            // The widget has stopped waiting, so it wouldn't show the answer by itself
            if Date().timeIntervalSince(start) >= WidgetLink.patience - 1 { WidgetCenter.shared.reloadTimelines(ofKind: WidgetLink.kind) }
        }
    }

    func widgetOpened() { drops.widgetClicked() }

    func appWillQuit() {
        guard hasWidget, var snapshot = last else { return }
        snapshot.isAppOpen = false
        (snapshot.look, snapshot.lines, snapshot.endsAt) = (.idle, [], nil)
        snapshot.save()
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetLink.kind)
    }
}
