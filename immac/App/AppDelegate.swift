import Foundation
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var appState: AppState?
    var statusBarController: StatusBarController?
    private var webSocketClient: ImmichWebSocketClient?
    private var backgroundScheduler: BackgroundSyncScheduler?
    private var watchedFolderMonitor: WatchedFolderMonitor?
    private var windowCloseObserver: NSObjectProtocol?

    func attach(appState: AppState) {
        guard self.appState == nil else { return }
        self.appState = appState

        statusBarController = StatusBarController(appState: appState) { [weak appState] in
            NSApp.activate(ignoringOtherApps: true)
            if let existing = NSApp.windows.first(where: { $0.canBecomeMain && $0.identifier?.rawValue == "main" }) ??
                NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible }) {
                existing.makeKeyAndOrderFront(nil)
            } else {
                appState?.onOpenMainWindow?()
                DispatchQueue.main.async {
                    for window in NSApp.windows where window.canBecomeMain {
                        window.makeKeyAndOrderFront(nil)
                        break
                    }
                }
            }
        }
        statusBarController?.setVisible(appState.settings.runInBackground)

        backgroundScheduler = BackgroundSyncScheduler { [weak appState] in
            Task { @MainActor in
                await appState?.performDeltaSync()
            }
        }
        watchedFolderMonitor = WatchedFolderMonitor { [weak appState] urls in
            appState?.uploadManager.enqueue(urls: urls)
        }

        let ws = ImmichWebSocketClient(
            api: appState.apiClient,
            onStatusChanged: { [weak appState] mode in
                appState?.connectionMode = mode
            },
            onDebouncedSyncEvent: { [weak appState] in
                Task { @MainActor in
                    await appState?.performDeltaSync()
                }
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
        }
        appState.onWatchedFolderChanged = { [weak self] in
            guard let self, let state = self.appState else { return }
            self.watchedFolderMonitor?.startMonitoring(bookmarkData: state.settings.watchedFolderBookmark)
        }

        if windowCloseObserver == nil {
            windowCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let state = self.appState, state.settings.runInBackground else { return }
                    // Immediately purge decoded RAM image cache when closing main window into background mode
                    let visibleMainWindows = NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }
                    if visibleMainWindows.count <= 1 {
                        await state.imageCache.purgeMemoryCache()
                    }
                }
            }
        }

        reconfigureServices()
    }

    func reconfigureServices() {
        guard let state = appState else { return }
        if state.credentials != nil {
            if state.settings.realtimeWebSocketEnabled {
                Task { await webSocketClient?.start() }
            } else {
                Task { await webSocketClient?.stop() }
                state.connectionMode = .polling
            }
            backgroundScheduler?.configure(
                intervalMinutes: state.settings.backgroundSyncMinutes,
                pauseOnLowPowerOrConstrained: state.settings.pauseOnLowPowerOrConstrained
            )
            watchedFolderMonitor?.startMonitoring(bookmarkData: state.settings.watchedFolderBookmark)
        } else {
            Task { await webSocketClient?.stop() }
            backgroundScheduler?.stop()
            watchedFolderMonitor?.stop()
        }
        statusBarController?.setVisible(state.settings.runInBackground)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(appState?.settings.runInBackground ?? false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = windowCloseObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        watchedFolderMonitor?.stop()
        backgroundScheduler?.stop()
        Task { await webSocketClient?.stop() }
    }
}
