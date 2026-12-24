import SwiftUI
import AppKit
import ServiceManagement
import UniformTypeIdentifiers

struct SettingsWindowView: View {
    @Bindable var appState: AppState

    var body: some View {
        TabView {
            SyncSettingsTab(appState: appState)
                .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }

            BackgroundMenuBarSettingsTab(appState: appState)
                .tabItem { Label("Background", systemImage: "menubar.rectangle") }

            AppearanceSettingsTab(appState: appState)
                .tabItem { Label("Appearance", systemImage: "square.grid.3x3") }

            StorageCacheSettingsTab(appState: appState)
                .tabItem { Label("Storage", systemImage: "internaldrive") }

            AccountSettingsTab(appState: appState)
                .tabItem { Label("Account", systemImage: "person.circle") }
        }
        .frame(width: 520, height: 360)
        .padding(12)
    }
}

private struct SyncSettingsTab: View {
    @Bindable var appState: AppState

    var body: some View {
        Form {
            Toggle(
                "Real-Time Auto-Refresh (WebSocket)",
                isOn: Binding(
                    get: { appState.settings.realtimeWebSocketEnabled },
                    set: {
                        appState.settings.realtimeWebSocketEnabled = $0
                        appState.onSyncSettingsChanged?()
                    }
                )
            )
            Text("Connects to Immich's Socket.IO endpoint for instant updates when other devices upload or edit media.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Background Sync Interval")
                    Spacer()
                    Text(intervalLabel)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { appState.settings.backgroundSyncMinutes },
                        set: {
                            appState.settings.backgroundSyncMinutes = $0
                            appState.onSyncSettingsChanged?()
                        }
                    ),
                    in: 0...60,
                    step: 5
                )
                HStack {
                    Text("Off").font(.caption2).foregroundStyle(.tertiary)
                    Spacer()
                    Text("15m").font(.caption2).foregroundStyle(.tertiary)
                    Spacer()
                    Text("30m").font(.caption2).foregroundStyle(.tertiary)
                    Spacer()
                    Text("60m").font(.caption2).foregroundStyle(.tertiary)
                }
            }

            Toggle(
                "Pause Sync on Low Power / Constrained Network",
                isOn: Binding(
                    get: { appState.settings.pauseOnLowPowerOrConstrained },
                    set: {
                        appState.settings.pauseOnLowPowerOrConstrained = $0
                        appState.onSyncSettingsChanged?()
                    }
                )
            )

            if let last = appState.settings.lastSyncedAt {
                LabeledContent("Last Synced") {
                    Text(last, style: .relative)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var intervalLabel: String {
        let m = Int(appState.settings.backgroundSyncMinutes.rounded())
        return m == 0 ? "Off (Manual & Push)" : "Every \(m) min"
    }
}

private struct BackgroundMenuBarSettingsTab: View {
    @Bindable var appState: AppState
    @State private var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)
    @State private var loginError: String?

    var body: some View {
        Form {
            Toggle(
                "Run in Background",
                isOn: Binding(
                    get: { appState.settings.runInBackground },
                    set: {
                        appState.settings.runInBackground = $0
                        appState.onBackgroundModeChanged?()
                    }
                )
            )
            Text("When closed, immac stays active in the menu bar and immediately purges its in-memory image cache to minimize idle RAM. You can drop media directly onto the menu bar icon to upload.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Launch at Login", isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { _, enabled in
                    loginError = nil
                    do {
                        if enabled {
                            try SMAppService.mainApp.register()
                        } else {
                            try SMAppService.mainApp.unregister()
                        }
                    } catch {
                        loginError = error.localizedDescription
                        launchAtLogin = (SMAppService.mainApp.status == .enabled)
                    }
                }
            if let loginError {
                Text(loginError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Divider()

            LabeledContent("Watched Folder") {
                HStack {
                    Text(appState.settings.watchedFolderDisplayPath ?? "None")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Choose…") {
                        pickWatchedFolder()
                    }
                    if appState.settings.watchedFolderBookmark != nil {
                        Button("Clear") {
                            appState.settings.watchedFolderBookmark = nil
                            appState.settings.watchedFolderDisplayPath = nil
                            appState.onWatchedFolderChanged?()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func pickWatchedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Watch Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let bookmark = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
            appState.settings.watchedFolderBookmark = bookmark
            appState.settings.watchedFolderDisplayPath = url.path
            appState.onWatchedFolderChanged?()
        }
    }
}

private struct AppearanceSettingsTab: View {
    @Bindable var appState: AppState

    var body: some View {
        Form {
            Toggle(
                "Group by Month",
                isOn: Binding(
                    get: { appState.settings.groupByMonth },
                    set: { appState.settings.groupByMonth = $0 }
                )
            )
            Text("Show sticky Month Year section headers using Immich's timezone-agnostic capture date, or switch to a continuous photo wall.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle(
                "Match Aspect Ratio",
                isOn: Binding(
                    get: { appState.settings.matchAspectRatio },
                    set: { appState.settings.matchAspectRatio = $0 }
                )
            )
            Text("Display photos and videos at their native aspect ratio, or turn off for a uniform 1:1 square grid.")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Grid Columns")
                    Spacer()
                    Text("\(appState.settings.gridColumns) per row")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { Double(appState.settings.gridColumns) },
                        set: { appState.settings.gridColumns = Int($0.rounded()) }
                    ),
                    in: Double(AppSettings.minGridColumns)...Double(AppSettings.maxGridColumns),
                    step: 1
                )
            }
        }
        .formStyle(.grouped)
    }
}

private struct StorageCacheSettingsTab: View {
    @Bindable var appState: AppState
    @State private var diskUsageBytes: Int64 = 0

    var body: some View {
        Form {
            LabeledContent("Disk Cache Usage") {
                Text(ByteCountFormatter.string(fromByteCount: diskUsageBytes, countStyle: .file))
                    .monospacedDigit()
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Maximum Disk Cache")
                    Spacer()
                    Text(String(format: "%.0f GB", appState.settings.maxDiskCacheGB))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { appState.settings.maxDiskCacheGB },
                        set: { newVal in
                            appState.settings.maxDiskCacheGB = newVal
                            Task {
                                await appState.imageCache.setMaxDiskCacheGB(newVal)
                                await appState.imageCache.enforceDiskQuotaIfNeeded()
                                diskUsageBytes = await appState.imageCache.diskUsageBytes()
                            }
                        }
                    ),
                    in: 1...10,
                    step: 1
                )
            }

            Button("Clear Image Cache", role: .destructive) {
                Task {
                    await appState.imageCache.clearAllCaches()
                    diskUsageBytes = await appState.imageCache.diskUsageBytes()
                    appState.showToast("Cleared image cache")
                }
            }
        }
        .formStyle(.grouped)
        .task {
            diskUsageBytes = await appState.imageCache.diskUsageBytes()
        }
    }
}

private struct AccountSettingsTab: View {
    @Bindable var appState: AppState

    var body: some View {
        Form {
            if let creds = appState.credentials {
                LabeledContent("Server") {
                    Text(ImmichAPIClient.displayServerURL(from: creds.serverURL))
                        .textSelection(.enabled)
                }
                LabeledContent("Account") {
                    Text(appState.currentUser?.email ?? creds.userEmail ?? "—")
                }
                LabeledContent("Auth Mode") {
                    Text(creds.authMode.displayName)
                }
                if let version = appState.serverVersion {
                    LabeledContent("Server Version") {
                        Text(version)
                    }
                }
                if creds.authMode == .apiKey {
                    LabeledContent("API Permissions") {
                        Text(appState.capabilities.isRestricted ? Array(appState.capabilities.permissions).sorted().joined(separator: ", ") : "Full Access (all)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Divider()
                Button("Sign Out & Switch Account", role: .destructive) {
                    Task { await appState.signOut() }
                }
            } else {
                Text("Not signed in.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
