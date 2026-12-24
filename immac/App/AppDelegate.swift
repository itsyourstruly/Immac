import Foundation
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var appState: AppState?
    var statusBarController: StatusBarController?
    private var webSocketClient: ImmichWebSocketClient?
    private var backgroundScheduler: BackgroundSyncScheduler?
    private var watchedFolders: WatchedFolders?
    private var windowCloseObserver: NSObjectProtocol?
    private var windowOpenObserver: NSObjectProtocol?
    private var dropPopup: DropPopupController?
    private var launchState: AppState?
    private var hasLaunched = false
    private var startsInMenuBar = false
    /// Files sent from Finder before the app was ready to upload them.
    private var pendingFinderURLs: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        let event = NSAppleEventManager.shared().currentAppleEvent
        let isLoginLaunch = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        hasLaunched = true
        startsInMenuBar = isLoginLaunch && AppSettings.shared.opensInMenuBarAtLogin
        if startsInMenuBar { NSApp.setActivationPolicy(.accessory) }
        startIfReady()
    }

    /// Hands over the app's state at launch. Everything runs from here, with or without a window.
    func start(with appState: AppState) {
        launchState = appState
        startIfReady()
    }

    private func startIfReady() {
        guard hasLaunched, let state = launchState else { return }
        launchState = nil
        attach(appState: state)
        Task { await state.bootstrapIfNeeded() }
        guard !startsInMenuBar else { return }
        // SwiftUI opens no window by itself when launched at login
        DispatchQueue.main.async {
            if !NSApp.windows.contains(where: { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }) {
                state.onOpenMainWindow?()
            }
        }
    }

    /// Handles "Immac Upload" in Finder's right-click menu, declared under NSServices in Info.plist.
    @objc func uploadFromFinder(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            error.pointee = "immac couldn't read the selected files."
            return
        }
        pendingFinderURLs.append(contentsOf: urls)
        uploadPendingFinderFiles()
        if let appState, appState.credentials == nil, !appState.isCheckingSession {
            // Ask them to sign in. The upload starts afterwards
            showMainWindow()
        }
    }

    private func uploadPendingFinderFiles() {
        guard !pendingFinderURLs.isEmpty, let appState, appState.credentials != nil else { return }
        let urls = pendingFinderURLs
        pendingFinderURLs = []
        guard appState.capabilities.canUpload else {
            appState.showToast("This API key can't upload")
            return
        }
        appState.uploadManager.enqueue(urls: urls)
        appState.showToast("Uploading \(urls.count) item(s) in background")
    }

    private func attach(appState: AppState) {
        guard self.appState == nil else { return }
        self.appState = appState

        statusBarController = StatusBarController(
            appState: appState,
            onOpenWindow: { [weak self] in self?.showMainWindow() },
            onOpenSettings: { [weak self] in self?.showSettings() }
        )
        statusBarController?.setVisible(appState.settings.runInBackground)
        dropPopup = DropPopupController(
            appState: appState,
            menuBarIconFrame: { [weak self] in self?.statusBarController?.iconFrame },
            onOpenWindow: { [weak self] in self?.showMainWindow() }
        )

        backgroundScheduler = BackgroundSyncScheduler { [weak appState] in
            Task { @MainActor in
                await appState?.performDeltaSync()
            }
        }
        watchedFolders = WatchedFolders { [weak appState] urls in
            appState?.uploadManager.enqueue(urls: urls)
        } onMissingChanged: { [weak appState] missing in
            appState?.missingWatchedFolders = missing
        } onMoved: { [weak appState] id, path in
            guard let index = appState?.settings.watchedFolders.firstIndex(where: { $0.id == id }) else { return }
            appState?.settings.watchedFolders[index].path = path
        }
        appState.uploadManager.onFileHandled = { [weak self] url in
            self?.watchedFolders?.markHandled(url)
        }

        let ws = ImmichWebSocketClient(
            api: appState.apiClient,
            onStatusChanged: { [weak appState] mode in
                appState?.realtimeStatusChanged(mode)
            },
            onServerChanged: { [weak appState] in
                appState?.serverChanged()
            }
        )
        self.webSocketClient = ws

        appState.onCredentialsChanged = { [weak self] _ in
            self?.reconfigureServices()
        }
        appState.onSyncSettingsChanged = { [weak self] in
            self?.reconfigureServices()
        }
        appState.onBackgroundModeChanged = { [weak self] in
            guard let self, let state = self.appState else { return }
            self.statusBarController?.setVisible(state.settings.runInBackground)
            self.updateDockIcon()
        }
        appState.onDropPopupChanged = { [weak self] in
            self?.dropPopup?.update()
        }
        appState.onWatchedFoldersChanged = { [weak self] uploadExisting in
            guard let self, let state = self.appState, state.credentials != nil else { return }
            self.watchedFolders?.update(
                state.settings.watchedFolders,
                catchUp: state.settings.checkWatchedFoldersOnStart,
                uploadExisting: uploadExisting
            )
        }

        if windowCloseObserver == nil {
            windowCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let state = self.appState, state.settings.runInBackground else { return }
                    defer {
                        Task {
                            // The closing window still counts as visible until the close finishes
                            try? await Task.sleep(for: .milliseconds(200))
                            self.updateDockIcon()
                        }
                    }
                    // Immediately purge decoded RAM image cache when closing main window into background mode
                    let visibleMainWindows = NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }
                    if visibleMainWindows.count <= 1 {
                        await state.imageCache.purgeMemoryCache()
                    }
                }
            }
        }

        if windowOpenObserver == nil {
            windowOpenObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeMainNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.updateDockIcon() }
            }
        }

        reconfigureServices()
    }

    private func showMainWindow() {
        // Without a Dock icon the app has no menu bar of its own, so bring that back before showing the window
        NSApp.setActivationPolicy(.regular)
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            if let existing = NSApp.windows.first(where: { $0.canBecomeMain && $0.identifier?.rawValue == "main" }) ??
                NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible && !Self.isSettings($0) }) {
                existing.makeKeyAndOrderFront(nil)
            } else {
                self?.appState?.onOpenMainWindow?()
                DispatchQueue.main.async {
                    for window in NSApp.windows where window.canBecomeMain && !Self.isSettings(window) {
                        window.makeKeyAndOrderFront(nil)
                        break
                    }
                }
            }
        }
    }

    private static func isSettings(_ window: NSWindow) -> Bool {
        window.identifier?.rawValue.contains("Settings") == true
    }

    private func showSettings() {
        NSApp.setActivationPolicy(.regular)
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.appState?.onOpenSettings?()
        }
    }

    /// Hides the Dock icon only while no window is open, and only if the menu bar icon is there to reopen the app.
    private func updateDockIcon() {
        guard let settings = appState?.settings else { return }
        let hasOpenWindow = NSApp.windows.contains {
            $0.canBecomeMain && !($0 is NSPanel) && ($0.isVisible || $0.isMiniaturized)
        }
        // Cmd-H hides windows without closing them, so leave the icon alone then
        let shouldHide = settings.runInBackground && settings.hideDockIcon && !hasOpenWindow && !NSApp.isHidden
        let policy: NSApplication.ActivationPolicy = shouldHide ? .accessory : .regular
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows, appState != nil else { return true }
        showMainWindow()
        return false
    }

    func reconfigureServices() {
        guard let state = appState else { return }
        if state.credentials != nil {
            if state.settings.realtimeWebSocketEnabled {
                Task { await webSocketClient?.start() }
            } else {
                Task { await webSocketClient?.stop() }
                if state.connectionMode == .websocketConnected { state.connectionMode = .polling }
            }
            backgroundScheduler?.configure(
                intervalMinutes: state.settings.backgroundSyncMinutes,
                pauseOnLowPowerOrConstrained: state.settings.pauseOnLowPowerOrConstrained
            )
            watchedFolders?.update(state.settings.watchedFolders, catchUp: state.settings.checkWatchedFoldersOnStart)
        } else {
            Task { await webSocketClient?.stop() }
            backgroundScheduler?.stop()
            watchedFolders?.stopAll()
        }
        statusBarController?.setVisible(state.settings.runInBackground)
        dropPopup?.update()
        uploadPendingFinderFiles()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(appState?.settings.runInBackground ?? false)
    }

    /// Asks before quitting would lose an unsaved photo edit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let warning = appState?.photoEditor?.quitWarning else { return .terminateNow }
        if let window = sender.windows.first(where: { $0.canBecomeMain && $0.identifier?.rawValue == "main" && $0.isVisible }) {
            // Shown right away, so it doesn't come forward over the question.
            sender.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            showMainWindow()
        }
        let alert = NSAlert()
        alert.messageText = warning
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = windowCloseObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = windowOpenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        watchedFolders?.stopAll()
        backgroundScheduler?.stop()
        Task { await webSocketClient?.stop() }
    }
}
