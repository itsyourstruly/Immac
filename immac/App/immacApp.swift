import SwiftUI
import AppKit

@main
enum Launch {
    /// Decided before the app or any of its windows and icons exist.
    @MainActor static func main() {
        if CommandLine.arguments.contains("--self-test") { SelfTestRunner.runAndExit() }
        immacApp.main()
    }
}

struct immacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var appState = AppState()
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Scene {
        Window("immac", id: "main") {
            RootBootstrapView(appState: appState)
        }
        .windowToolbarStyle(.unified(showsTitle: false))
        // Otherwise macOS would bring back a window that was open at the last quit, also when launched at login
        .restorationBehavior(appState.settings.opensInMenuBarAtLogin ? .disabled : .automatic)
        // Runs once at launch, before any window appears, because there may not be one
        .onChange(of: 0, initial: true) {
            appState.onOpenMainWindow = { openWindow(id: "main") }
            appState.onOpenSettings = { openSettings() }
            appDelegate.start(with: appState)
        }
        Settings {
            SettingsWindowView(appState: appState)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button(AppUpdater.shared.title) { AppUpdater.shared.check() }
                    .disabled(!AppUpdater.shared.canCheck)
            }
            CommandGroup(after: .undoRedo) {
                if let step = appState.lastUndo {
                    Button("Undo \(step.title)") { appState.undoLastChange() }
                        .disabled(appState.photoEditor != nil || appState.albumPicker != nil || appState.tagPicker != nil)
                }
            }
            CommandMenu("View") {
                Toggle(
                    "Show Months",
                    isOn: Binding(
                        get: { appState.settings.groupByMonth },
                        set: { appState.settings.groupByMonth = $0 }
                    )
                )
                .keyboardShortcut("g", modifiers: [.command, .option])
            }
            CommandMenu("Library") {
                Button("Sync Now") {
                    Task { await appState.syncNow() }
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Select Media to Upload…") {
                    appState.onOpenUploadPicker?()
                }
                .keyboardShortcut("u", modifiers: .command)
                .disabled(!appState.capabilities.canUpload)

                Button("Search") {
                    appState.focusSearchTrigger += 1
                }
                .keyboardShortcut("f", modifiers: .command)

                Divider()

                Button("Select All") {
                    appState.selectAll()
                }
                .keyboardShortcut("a", modifiers: .command)
            }
        }
    }
}

private struct RootBootstrapView: View {
    @Bindable var appState: AppState

    var body: some View {
        Group {
            if appState.isCheckingSession {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Connecting to Immich…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(minWidth: 560, minHeight: 500)
            } else if appState.credentials != nil {
                MainWindowView(appState: appState)
            } else {
                OnboardingLoginView { creds, user, caps, storage in
                    Task {
                        await appState.handleAuthenticated(
                            credentials: creds,
                            user: user,
                            capabilities: caps,
                            storage: storage
                        )
                    }
                }
            }
        }
    }
}
