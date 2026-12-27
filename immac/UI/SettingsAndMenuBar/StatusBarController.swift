import Foundation
import AppKit
import UniformTypeIdentifiers

/// Overlay that accepts photos, videos and folders dropped onto it.
class MediaDropView: NSView {
    var onFilesDropped: (([URL]) -> Void)?
    var onDragHoverChanged: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
            return []
        }
        onDragHoverChanged?(true)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onDragHoverChanged?(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onDragHoverChanged?(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onDragHoverChanged?(false)
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            return false
        }
        onFilesDropped?(urls)
        return true
    }
}

/// Drop target on the menu bar icon. Lets clicks through, so the menu still opens.
final class StatusItemDropView: MediaDropView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    let menu = NSMenu()
    private let appState: AppState
    private let onOpenWindow: () -> Void
    private let onOpenSettings: () -> Void
    private let showInFinder: (URL) -> Void
    private var isFollowing = false
    private var uploadRun = TransferRun()
    private var downloadRun = TransferRun()
    /// Both together, which is what the icon shows.
    private var combinedRun = TransferRun()
    private var uploadSpeed = SpeedMeter()
    private var downloadSpeed = SpeedMeter()
    private var failures = UploadFailures()
    private var knownFailedDownloads = 0
    private var isDisconnected = false
    /// How far the blades are filled, which follows the transfers in small steps.
    private var fillStep = 0
    private var isDropTarget = false
    private var news = LibraryNews()
    private var shownIcon: MenuBarIcon?
    private var followTask: Task<Void, Never>?
    private var doneTask: Task<Void, Never>?
    private var disconnectTask: Task<Void, Never>?
    private var fillTask: Task<Void, Never>?
    private var speedTask: Task<Void, Never>?
    private var newsTask: Task<Void, Never>?
    private var appearanceObserver: NSKeyValueObservation?

    private let syncMenuItem = NSMenuItem(title: "Sync Now", action: #selector(handleSyncNow), keyEquivalent: "")
    private let lastSyncedItem = NSMenuItem(title: "Last synced: Never", action: nil, keyEquivalent: "")
    private let linesSeparator = NSMenuItem.separator()
    private let updateItem = NSMenuItem(title: "", action: #selector(handleUpdate), keyEquivalent: "")
    /// One for each kind, so a line that changes while the menu is open still does what it says.
    private var lineItems: [MenuBarActivity.Kind: NSMenuItem] = [:]
    private var refreshTimer: Timer?
    private var isMenuOpen = false
    /// Lines that have ended since the menu was opened. They stay, so the others don't move.
    private var endedLines: [MenuBarActivity.Kind: String] = [:]

    init(
        appState: AppState, onOpenWindow: @escaping () -> Void, onOpenSettings: @escaping () -> Void,
        showInFinder: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    ) {
        self.appState = appState
        self.onOpenWindow = onOpenWindow
        self.onOpenSettings = onOpenSettings
        self.showInFinder = showInFinder
        super.init()
        menu.delegate = self
        setupMenu()
    }

    /// Where the icon is on screen, or `nil` when it isn't shown.
    var iconFrame: NSRect? {
        statusItem?.button?.window?.frame
    }

    func setVisible(_ visible: Bool) {
        if visible {
            if statusItem == nil {
                installStatusItem()
            }
        } else {
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
            if !isNeededByWidget { stopFollowing() }
            appearanceObserver = nil
            shownIcon = nil
            isDropTarget = false
        }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = item.button else { return }

        let dropView = StatusItemDropView(frame: button.bounds)
        dropView.autoresizingMask = [.width, .height]
        dropView.onFilesDropped = { [weak self] urls in
            guard let self else { return }
            self.appState.uploadManager.enqueue(urls: urls)
            self.appState.showToast("Uploading \(urls.count) in background", icon: "arrow.up.circle", waits: true)
        }
        dropView.onDragHoverChanged = { [weak self] hovering in
            self?.isDropTarget = hovering
            self?.updateIcon()
        }
        button.addSubview(dropView)
        item.menu = self.menu
        self.statusItem = item
        // Changes with the wallpaper too, not only with light and dark mode
        appearanceObserver = button.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.updateIcon() }
        }
        if isFollowing { updateIcon() } else { startFollowing() }
    }

    // MARK: - Widget

    /// Tells the widget when the status may have changed, which can be many times a second.
    var onStatusChanged: (() -> Void)?
    /// The icon tells about a sync the person asked for.
    var isAskedSyncShown: Bool { news.isShown && news.isAskedFor }
    /// The widget shows the status also while the icon is turned off.
    var isNeededByWidget = false {
        didSet {
            guard isNeededByWidget != oldValue else { return }
            if isNeededByWidget {
                if !isFollowing { startFollowing() }
            } else if statusItem == nil {
                stopFollowing()
            }
        }
    }

    /// What a click on a status in the widget opens. Unlike the menu, it always shows something.
    func openFromWidget(_ kind: MenuBarActivity.Kind) {
        let needsWindow = kind == .downloadFailed || (kind == .server && appState.serverProblem?.needsNewAddress != true)
        open(kind)
        if needsWindow { onOpenWindow() }
    }

    // MARK: - Following the app

    func startFollowing() {
        isFollowing = true
        let uploads = appState.uploadManager.parts, downloads = appState.downloads.parts
        (uploadRun, downloadRun, combinedRun) = (TransferRun(uploads), TransferRun(downloads), TransferRun(uploads + downloads))
        appState.onLibraryNews = { [weak self] in self?.showNews() }
        appState.onSyncAsked = { [weak self] in self?.endNews() }
        appState.onAskedSyncDone = { [weak self] in self?.showNews(isAskedFor: true, hasChanges: $0) }
        follow()
    }

    func stopFollowing() {
        isFollowing = false
        for task in [followTask, doneTask, disconnectTask, fillTask, speedTask, newsTask] { task?.cancel() }
        (followTask, doneTask, disconnectTask, fillTask, speedTask, newsTask) = (nil, nil, nil, nil, nil, nil)
        appState.onLibraryNews = nil
        appState.onSyncAsked = nil
        appState.onAskedSyncDone = nil
        news = LibraryNews()
        isDisconnected = false
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    /// Updates the icon when the transfers, the connection or the folders change, a few times a second at most.
    private func follow() {
        withObservationTracking {
            followTransfers(isListOpen: appState.showUploadPopover)
            followConnection(isLost: appState.isServerLost)
            _ = missingFolders
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleFollow() }
        }
        updateIcon()
        measureSpeed()

        if combinedRun.state != .done {
            doneTask?.cancel()
            doneTask = nil
        } else if doneTask == nil {
            doneTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self else { return }
                self.doneTask = nil
                self.uploadRun.acknowledge()
                self.downloadRun.acknowledge()
                self.combinedRun.acknowledge()
                self.updateIcon()
            }
        }
    }

    private func followTransfers(isListOpen: Bool) {
        let items = appState.uploadManager.items
        let uploads = appState.uploadManager.parts, downloads = appState.downloads.parts
        uploadRun.update(uploads)
        downloadRun.update(downloads)
        combinedRun.update(uploads + downloads)
        let failedDownloads = appState.downloads.failures.count
        defer { knownFailedDownloads = failedDownloads }
        if failures.update(items, isListOpen: isListOpen) || failedDownloads > knownFailedDownloads {
            // Perhaps the server is gone
            Task { await appState.checkServer() }
        }
    }

    /// Short interruptions aren't worth showing.
    private func followConnection(isLost: Bool) {
        if !isLost {
            disconnectTask?.cancel()
            disconnectTask = nil
            isDisconnected = false
        } else if !isDisconnected, disconnectTask == nil {
            disconnectTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { return }
                self.disconnectTask = nil
                self.isDisconnected = true
                self.updateIcon()
            }
        }
    }

    /// More of it while it shows keeps it there.
    private func showNews(isAskedFor: Bool = false, hasChanges: Bool = true) {
        news.arrive(at: Date(), canShow: [.idle, .updated, .upToDate].contains(status), isAskedFor: isAskedFor, hasChanges: hasChanges)
        guard news.isShown else { return }
        updateIcon()
        newsTask?.cancel()
        newsTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LibraryNews.showTime))
            guard !Task.isCancelled else { return }
            self?.endNews()
        }
    }

    /// Also when the person asks for a sync, or the last one's green would look like the new one has finished.
    private func endNews() {
        newsTask?.cancel()
        newsTask = nil
        news.end()
        updateIcon()
    }

    private func scheduleFollow() {
        guard isFollowing, followTask == nil else { return }
        followTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.followTask = nil
            self.follow()
        }
    }

    /// Runs only while something is being transferred.
    private func measureSpeed() {
        guard speedTask == nil, uploadRun.fraction != nil || downloadRun.fraction != nil else { return }
        uploadSpeed.reset()
        downloadSpeed.reset()
        speedTask = Task { [weak self] in
            while !Task.isCancelled, let self, self.uploadRun.fraction != nil || self.downloadRun.fraction != nil {
                self.sampleSpeed()
                try? await Task.sleep(for: .milliseconds(500))
            }
            if !Task.isCancelled { self?.speedTask = nil }
        }
    }

    private func sampleSpeed() {
        let now = ProcessInfo.processInfo.systemUptime
        uploadSpeed.add(appState.uploadManager.bytesSent, at: now)
        downloadSpeed.add(appState.downloads.bytesReceived, at: now)
    }

    private var missingFolders: [WatchedFolder] {
        appState.settings.watchedFolders.filter { appState.missingWatchedFolders.contains($0.id) }
    }

    private static func names(of folders: [WatchedFolder]) -> [String] {
        folders.map { ($0.path as NSString).lastPathComponent }
    }

    // MARK: - Icon

    var status: MenuBarStatus {
        if isDisconnected { return .disconnected }
        if let fraction = combinedRun.fraction {
            var kinds: MenuBarStatus.Kinds = []
            if uploadRun.fraction != nil { kinds.insert(.upload) }
            if downloadRun.fraction != nil { kinds.insert(.download) }
            return .running(kinds, fraction)
        }
        let failedDownloads = appState.downloads.failures.count
        if !failures.unseen.isEmpty || failedDownloads > 0 {
            return .failed(uploads: failures.unseen.count, downloads: failedDownloads)
        }
        if combinedRun.state == .done {
            var kinds: MenuBarStatus.Kinds = []
            if uploadRun.state == .done { kinds.insert(.upload) }
            if downloadRun.state == .done { kinds.insert(.download) }
            return .done(kinds)
        }
        if let text = MenuBarActivity.missingText(Self.names(of: missingFolders)) { return .missingFolder(text) }
        return !news.isShown ? .idle : news.hasChanges ? .updated : .upToDate
    }

    private func updateIcon() {
        onStatusChanged?()
        guard let button = statusItem?.button else { return }
        let status = self.status
        if button.toolTip != status.label {
            button.toolTip = status.label
            button.setAccessibilityLabel(status.label)
        }

        if case .running(_, let fraction) = status {
            fill(to: MenuBarIcon.step(for: fraction))
        } else if combinedRun.fraction == nil {
            fillStep = 0
        }
        let look = Self.look(for: status, step: fillStep)
        let isDark = button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let icon = MenuBarIcon(look: isDropTarget ? .dropTarget : look, isDark: isDark)
        guard icon != shownIcon else { return }
        shownIcon = icon
        button.image = icon.image()
    }

    static func look(for status: MenuBarStatus, step: Int) -> BladeLook {
        switch status {
        case .running: return .filling(step)
        case .failed: return .failed
        case .disconnected: return .disconnected
        case .done: return .done
        case .missingFolder: return .missingFolder
        case .updated: return .updated
        case .upToDate: return .upToDate
        case .idle: return .idle
        }
    }

    /// Rises one small step at a time, also when a file finishes at once.
    private func fill(to target: Int) {
        if fillStep == 0 { fillStep = MenuBarIcon.step(for: 0) }
        guard fillStep < target, fillTask == nil else { return }
        fillTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(20))
            guard !Task.isCancelled, let self else { return }
            self.fillTask = nil
            if self.fillStep > 0 { self.fillStep += 1 }
            self.updateIcon()
        }
    }

    private func setupMenu() {
        menu.autoenablesItems = false

        let openItem = NSMenuItem(title: "Open", action: #selector(handleOpen), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let uploadItem = NSMenuItem(title: "Upload…", action: #selector(handleUpload), keyEquivalent: "")
        uploadItem.target = self
        menu.addItem(uploadItem)

        menu.addItem(.separator())

        syncMenuItem.target = self
        menu.addItem(syncMenuItem)

        // Subtle secondary line directly underneath "Sync Now"
        lastSyncedItem.isEnabled = false
        menu.addItem(lastSyncedItem)

        linesSeparator.isHidden = true
        menu.addItem(linesSeparator)
        for kind in MenuBarActivity.Kind.allCases {
            let item = NSMenuItem(title: "", action: #selector(handleLine(_:)), keyEquivalent: "")
            item.target = self
            item.tag = kind.rawValue
            item.isHidden = true
            menu.addItem(item)
            lineItems[kind] = item
        }

        menu.addItem(.separator())

        updateItem.target = self
        menu.addItem(updateItem)
        updateUpdateItem()

        let quitItem = NSMenuItem(title: "Quit", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    /// Shown only while a new version waits.
    func updateUpdateItem() {
        updateItem.isHidden = AppUpdater.shared.waitingVersion == nil
        updateItem.title = AppUpdater.shared.title
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        endedLines = [:]
        updateMenuItems()
        // Room for the widest text the transfers can get, so the menu keeps its width
        let widest = [uploadRun, downloadRun].filter { $0.fraction != nil }.map { run in
            MenuBarActivity.width(of: MenuBarActivity.text(
                run == downloadRun ? "Downloading" : "Uploading",
                .init(current: run.total, total: run.total, fraction: 0.99, bitsPerSecond: 888_000_000)
            ))
        }.max()
        menu.minimumWidth = widest.map { $0 + 44 } ?? 0
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshOpenMenu() }
        }
        // An open menu keeps the run loop in a mode of its own
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    private func refreshOpenMenu() {
        followTransfers(isListOpen: appState.showUploadPopover)
        if speedTask != nil { sampleSpeed() }
        updateMenuItems()
    }

    private func updateMenuItems() {
        syncMenuItem.isEnabled = !appState.isSyncing && appState.credentials != nil

        let text = Self.relativeLastSyncString(from: appState.settings.lastSyncedAt)
        if lastSyncedItem.title != text {
            lastSyncedItem.title = text
            lastSyncedItem.attributedTitle = NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            )
        }
        updateLines()
    }

    // MARK: - What the app is doing

    var activity: MenuBarActivity {
        func transfer(_ run: TransferRun, _ speed: SpeedMeter) -> MenuBarActivity.Transfer? {
            run.fraction.map { .init(current: run.current, total: run.total, fraction: $0, bitsPerSecond: speed.bitsPerSecond) }
        }
        var activity = MenuBarActivity()
        if appState.isTryingServerAgain {
            activity.server = .connecting
        } else if appState.isRejectedByServer || (appState.credentials == nil && !appState.isCheckingSession) {
            activity.server = .signedOut
        } else if isDisconnected {
            activity.server = .lost(reason: appState.serverProblem?.reason)
        }
        activity.upload = transfer(uploadRun, uploadSpeed)
        activity.download = transfer(downloadRun, downloadSpeed)
        activity.uploadFailures = appState.uploadManager.items.filter { failures.unseen.contains($0.id) }
            .map { $0.failureReason ?? $0.status.label }
        activity.downloadFailures = appState.downloads.failures
        activity.missingFolders = Self.names(of: missingFolders)
        activity.isSyncing = appState.syncState.isSpinning && !appState.uploadManager.isProcessing
        return activity
    }

    private func updateLines() {
        let lines = activity.lines
        var texts = Dictionary(uniqueKeysWithValues: lines.map { ($0.kind, $0.text) })
        if isMenuOpen {
            for (kind, item) in lineItems where !item.isHidden && texts[kind] == nil {
                endedLines[kind] = endedText(for: kind)
            }
            for (kind, text) in endedLines where texts[kind] == nil { texts[kind] = text }
        }
        for (kind, item) in lineItems {
            if let text = texts[kind].map(MenuBarActivity.fitted), item.title != text {
                item.title = text
                item.attributedTitle = NSAttributedString(string: text, attributes: [.font: MenuBarActivity.font])
                item.toolTip = texts[kind] == text ? nil : texts[kind]
            }
            if item.isHidden != (texts[kind] == nil) { item.isHidden = texts[kind] == nil }
        }
        if linesSeparator.isHidden != texts.isEmpty { linesSeparator.isHidden = texts.isEmpty }
    }

    private func endedText(for kind: MenuBarActivity.Kind) -> String? {
        switch kind {
        case .uploading: return uploadRun.state == .done ? "Upload complete" : nil
        case .downloading: return downloadRun.state == .done ? "Download complete" : nil
        case .syncing:
            if case .finishing(_, true) = appState.syncState { return "Sync complete" }
            return nil
        default: return nil
        }
    }

    /// Goes to where the person can see or solve it.
    @objc private func handleLine(_ item: NSMenuItem) {
        if let kind = MenuBarActivity.Kind(rawValue: item.tag) { open(kind) }
    }

    private func open(_ kind: MenuBarActivity.Kind) {
        switch kind {
        case .server:
            if appState.isServerLost, !appState.isRejectedByServer, appState.serverProblem?.needsNewAddress == true {
                appState.settingsTab = .account
                onOpenSettings()
            } else {
                appState.tryServerAgain()
                if appState.isRejectedByServer || appState.credentials == nil { onOpenWindow() }
            }
        case .uploading, .uploadFailed:
            onOpenWindow()
            Task { await appState.openUploadList() }
        case .downloading:
            if let place = appState.downloads.placeInFinder { showInFinder(place) } else { onOpenWindow() }
        case .downloadFailed:
            appState.downloads.dismissFailures()
        case .missingFolder:
            appState.settingsTab = .folder
            appState.selectedWatchedFolders = Set(missingFolders.map(\.id))
            onOpenSettings()
        case .syncing:
            onOpenWindow()
        }
    }

    static func relativeLastSyncString(from date: Date?) -> String {
        guard let date else { return "Last synced: Never" }
        let seconds = Date().timeIntervalSince(date)
        if seconds < 45 {
            return "Last synced: Just now"
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Last synced: \(formatter.localizedString(for: date, relativeTo: Date()))"
    }

    @objc private func handleOpen() {
        onOpenWindow()
    }

    @objc private func handleUpload() {
        NSApp.activate(ignoringOtherApps: true)
        appState.uploadManager.openUploadPanel()
    }

    @objc private func handleSyncNow() {
        Task { @MainActor in
            await appState.syncNow()
        }
    }

    @objc private func handleUpdate() {
        AppUpdater.shared.check()
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
