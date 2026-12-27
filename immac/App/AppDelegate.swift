import Foundation
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var appState: AppState?
    var statusBarController: StatusBarController?
    private var systemEvents: SystemEvents?
    private var backgroundScheduler: BackgroundSyncScheduler?
    private var watchedFolders: WatchedFolders?
    private var windowCloseObserver: NSObjectProtocol?
    private var windowOpenObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var dropPopup: DropPopupController?
    private var appIcon: AppIconController?
    private var widget: WidgetUpdater?
    /// Clicked in the widget before the app was ready.
    private var pendingURL: URL?
    private var launchState: AppState?
    private var hasLaunched = false
    private var startsInMenuBar = false
    /// Files sent from Finder before the app was ready to upload them.
    private var pendingFinderURLs: [URL] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Handled here instead of by SwiftUI, which would open the main window for every link
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURL(_:reply:)), forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let url = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue.flatMap(URL.init(string:)) else { return }
        open(url)
    }

    /// Shows what was clicked in the widget.
    private func open(_ url: URL) {
        guard let statusBarController else { return pendingURL = url }
        widget?.widgetOpened()
        if url.host() == "status", let kind = Int(url.lastPathComponent).flatMap(MenuBarActivity.Kind.init) {
            statusBarController.openFromWidget(kind)
        } else {
            showMainWindow()
        }
    }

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
        if startsInMenuBar { state.isWindowOpen = false }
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
        guard let appState else { return }
        let needsSignIn = appState.credentials == nil && !appState.isCheckingSession
        // Without the menu bar icon, only the window can show the upload
        let isHidden = appState.settings.runInBackground && !appState.settings.showMenuBarIcon && !hasVisibleWindow
        if needsSignIn || isHidden { showMainWindow() }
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
        appState.showToast("Uploading \(urls.count) in background", icon: "arrow.up.circle", waits: true)
    }

    private func attach(appState: AppState) {
        guard self.appState == nil else { return }
        self.appState = appState

        appIcon = AppIconController(settings: appState.settings)
        statusBarController = StatusBarController(
            appState: appState,
            onOpenWindow: { [weak self] in self?.showMainWindow() },
            onOpenSettings: { [weak self] in self?.showSettings() }
        )
        statusBarController?.setVisible(appState.settings.isMenuBarIconShown)
        let updater = AppUpdater.shared
        updater.canWaitInMenuBar = { [weak self, weak appState] in
            guard let self, let appState else { return false }
            return appState.settings.isMenuBarIconShown && !self.hasVisibleWindow
        }
        updater.onWaitingVersionChanged = { [weak self] _ in self?.statusBarController?.updateUpdateItem() }
        updater.start()
        if let statusBarController { widget = WidgetUpdater(appState: appState, statusBar: statusBarController) }
        dropPopup = DropPopupController(
            appState: appState,
            menuBarIconFrame: { [weak self] in self?.statusBarController?.iconFrame },
            onOpenWindow: { [weak self] in self?.showMainWindow() }
        )

        backgroundScheduler = BackgroundSyncScheduler { [weak appState] in
            Task { @MainActor in
                await appState?.performDeltaSync(isCatchUp: true)
            }
        }
        watchedFolders = WatchedFolders { [weak appState] urls in
            appState?.uploadManager.enqueue(urls: urls, isAutomatic: true)
        } onMissingChanged: { [weak appState] missing in
            appState?.missingWatchedFolders = missing
        } onFolderChanged: { [weak appState] folder in
            guard let index = appState?.settings.watchedFolders.firstIndex(where: { $0.id == folder.id }) else { return }
            appState?.settings.watchedFolders[index] = folder
        }
        appState.uploadManager.onFileHandled = { [weak self] url in
            self?.watchedFolders?.markHandled(url)
        }

        let ws = ImmichWebSocketClient(
            api: appState.apiClient,
            onConnected: { [weak appState] in
                appState?.realtimeConnected()
            },
            onServerChanged: { [weak appState] in
                appState?.serverChanged()
            }
        )
        appState.realtime = ws
        systemEvents = SystemEvents { [weak self] event in self?.systemChanged(event) }

        appState.onCredentialsChanged = { [weak self] _ in
            self?.reconfigureServices()
            self?.appState?.updateFinderLocation()
        }
        appState.onSyncSettingsChanged = { [weak self] in
            self?.reconfigureServices()
        }
        appState.onBackgroundModeChanged = { [weak self] in
            guard let self, let state = self.appState else { return }
            self.statusBarController?.setVisible(state.settings.isMenuBarIconShown)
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
                    // The closing window still counts as visible until the close finishes
                    try? await Task.sleep(for: .milliseconds(200))
                    guard let self, let state = self.appState, state.settings.runInBackground else { return }
                    self.updateDockIcon()
                    guard let window = AppState.mainWindow, !window.isVisible, !window.isMiniaturized else { return }
                    state.closeWindowContents()
                }
            }
        }

        if activeObserver == nil {
            activeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.appState?.becameActive()
                    self?.widget?.lookForWidgets()
                    self?.appState?.finderLocation.appBecameActive()
                }
            }
        }

        if windowOpenObserver == nil {
            windowOpenObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeMainNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.updateDockIcon()
                    // For ways to open the window that don't go through here, such as the Window menu
                    if AppState.mainWindow?.isVisible == true { self?.appState?.openWindowContents() }
                }
            }
        }

        reconfigureServices()
        if let pendingURL {
            self.pendingURL = nil
            open(pendingURL)
        }
    }

    private func showMainWindow() {
        // Without a Dock icon the app has no menu bar of its own, so bring that back before showing the window
        NSApp.setActivationPolicy(.regular)
        DispatchQueue.main.async { [weak self] in
            self?.appState?.openWindowContents()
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

    /// Hides the Dock icon only while no window is open. Opening the app again from Finder or Spotlight brings it back.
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
        // The upload popup counts as a visible window for macOS, but doesn't show the app
        guard !(hasVisibleWindows && hasVisibleWindow), appState != nil else { return true }
        showMainWindow()
        return false
    }

    private var hasVisibleWindow: Bool {
        NSApp.windows.contains { $0.canBecomeMain && $0.isVisible }
    }

    private func systemChanged(_ event: SystemEvents.Event) {
        guard let appState else { return }
        appState.systemChanged(event)
        let isBackAtMac = event == .wake || event == .unlock
        if isBackAtMac || event == .volumesChanged {
            watchedFolders?.check(rescanning: isBackAtMac && appState.settings.checkWatchedFoldersOnStart)
        }
    }

    func reconfigureServices() {
        guard let state = appState else { return }
        if state.credentials != nil {
            state.updateRealtime()
            backgroundScheduler?.configure(
                intervalMinutes: state.settings.backgroundSyncMinutes,
                pauseOnLowPowerOrConstrained: state.settings.pauseOnLowPowerOrConstrained
            )
            watchedFolders?.update(state.settings.watchedFolders, catchUp: state.settings.checkWatchedFoldersOnStart)
        } else {
            backgroundScheduler?.stop()
            watchedFolders?.stopAll()
        }
        statusBarController?.setVisible(state.settings.isMenuBarIconShown)
        dropPopup?.update()
        uploadPendingFinderFiles()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(appState?.settings.runInBackground ?? false)
    }

    /// Asks before quitting would lose an unsaved photo edit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let warning = appState?.photoEditor?.quitWarning else {
            // An album that would be deleted in a moment stays
            appState?.dropWaitingDeletion()
            return .terminateNow
        }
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
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        appState?.dropWaitingDeletion()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        widget?.appWillQuit()
        if let obs = windowCloseObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = windowOpenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        watchedFolders?.stopAll()
        backgroundScheduler?.stop()
    }
}
