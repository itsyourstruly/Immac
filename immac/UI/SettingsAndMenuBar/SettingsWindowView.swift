import SwiftUI
import AppKit
import ServiceManagement
import UniformTypeIdentifiers

enum SettingsTab: Hashable, Sendable {
    case sync, uploads, folder, background, appearance, storage, account
}

struct SettingsWindowView: View {
    @Bindable var appState: AppState

    var body: some View {
        TabView(selection: $appState.settingsTab) {
            SyncSettingsTab(appState: appState)
                .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                .tag(SettingsTab.sync)

            UploadSettingsTab(appState: appState)
                .tabItem { Label("Uploads", systemImage: "arrow.up.circle") }
                .tag(SettingsTab.uploads)

            FolderSettingsTab(appState: appState)
                .tabItem { Label("Folder", systemImage: "folder") }
                .tag(SettingsTab.folder)

            BackgroundMenuBarSettingsTab(appState: appState)
                .tabItem { Label("Background", systemImage: "menubar.rectangle") }
                .tag(SettingsTab.background)

            AppearanceSettingsTab(appState: appState)
                .tabItem { Label("Appearance", systemImage: "square.grid.3x3") }
                .tag(SettingsTab.appearance)

            StorageCacheSettingsTab(appState: appState)
                .tabItem { Label("Storage", systemImage: "internaldrive") }
                .tag(SettingsTab.storage)

            AccountSettingsTab(appState: appState)
                .tabItem { Label("Account", systemImage: "person.circle") }
                .tag(SettingsTab.account)
        }
        // Appearance has more to show than the others
        .frame(width: 560, height: appState.settingsTab == .appearance ? 660 : 460)
        .padding(12)
    }
}

private struct SyncSettingsTab: View {
    @Bindable var appState: AppState

    var body: some View {
        Form {
            if appState.capabilities.canFollowChanges {
                Toggle(
                    "Real-Time Updates",
                    isOn: Binding(
                        get: { appState.settings.realtimeWebSocketEnabled },
                        set: {
                            appState.settings.realtimeWebSocketEnabled = $0
                            appState.onSyncSettingsChanged?()
                        }
                    )
                )
                Text("Immich tells this Mac when something changes, so new photos appear within seconds. It uses very little power, because nothing happens until there is a change.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle(
                "Catch Up Automatically",
                isOn: Binding(
                    get: { appState.settings.catchUpAutomatically },
                    set: { appState.settings.catchUpAutomatically = $0 }
                )
            )
            Text("Syncs once after your Mac wakes or is unlocked, or when the connection comes back.")
                .font(.caption)
                .foregroundStyle(.secondary)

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
                    in: 0...120,
                    step: 5
                ) {
                    Text("Background Sync Interval")
                }
                // Otherwise the form keeps half the row free for the label
                .labelsHidden()
                .frame(maxWidth: .infinity)
                HStack {
                    Text("Off")
                    ForEach([30, 60, 90, 120], id: \.self) { minutes in
                        Spacer()
                        Text("\(minutes)m")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }

            Text("A small extra for changes Immich doesn't announce, such as renamed albums. It is rarely needed for anything else.")
                .font(.caption)
                .foregroundStyle(.secondary)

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

            Text("Skips the background sync interval in Low Power Mode, in Low Data Mode and on a personal hotspot. Real-time updates keep running.")
                .font(.caption)
                .foregroundStyle(.secondary)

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
        return m == 0 ? "Off" : "Every \(m) min"
    }
}

private struct UploadSettingsTab: View {
    @Bindable var appState: AppState

    private var settings: AppSettings { appState.settings }

    private var editableAlbums: [AlbumDTO] {
        let userId = appState.currentUser?.id ?? appState.credentials?.userId
        return appState.albums.filter { ["owner", "editor"].contains($0.role(for: userId)) }
    }

    var body: some View {
        Form {
            Picker(
                "Add Uploads to Album",
                selection: Binding(
                    get: { settings.uploadAlbumMode },
                    set: { settings.uploadAlbumMode = $0 }
                )
            ) {
                ForEach(UploadAlbumMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            Text(modeDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            if settings.uploadAlbumMode != .off {
                Picker(
                    "Album",
                    selection: Binding(
                        get: { settings.uploadAlbumId },
                        set: { id in
                            settings.uploadAlbumId = id
                            settings.uploadAlbumName = editableAlbums.first { $0.id == id }?.albumName ?? AppSettings.deviceName
                        }
                    )
                ) {
                    Text("New Album").tag(String?.none)
                    Divider()
                    if let id = settings.uploadAlbumId, !editableAlbums.contains(where: { $0.id == id }) {
                        Text(settings.resolvedUploadAlbumName).tag(Optional(id))
                    }
                    ForEach(editableAlbums) { album in
                        Text(album.albumName).tag(Optional(album.id))
                    }
                }

                if settings.uploadAlbumId == nil {
                    TextField(
                        "Name",
                        text: Binding(
                            get: { settings.uploadAlbumName },
                            set: { settings.uploadAlbumName = $0 }
                        ),
                        prompt: Text(AppSettings.deviceName)
                    )
                    Text("Created with your first upload. If you already have an album with this name, that one is used.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .task {
            await appState.loadList(.albums)
        }
    }

    private var modeDescription: String {
        switch settings.uploadAlbumMode {
        case .off:
            return "Uploads go to your Library only."
        case .ask:
            return "Shows a button in the upload list to add finished uploads to the album, including those from Immac Upload in Finder."
        case .auto:
            return "Everything you upload from this Mac from now on is added, including watched folders, files dropped on the menu bar icon or the upload popup, and Immac Upload in Finder. Photos already in Immich are left as they are."
        }
    }
}

private struct UpdateSettingsSection: View {
    var body: some View {
        @Bindable var updater = AppUpdater.shared
        Section("Updates") {
            Toggle("Check for Updates Automatically", isOn: $updater.checksAutomatically)
                .disabled(!updater.isRunning)
            LabeledContent("Version \(AppUpdater.currentVersion)") {
                Button(updater.title) { updater.check() }
                    .disabled(!updater.canCheck)
            }
            Text(updater.isRunning
                ? "Asks GitHub once a day whether there is a new version, and asks you before installing it."
                : "Updates are off in copies run from Xcode.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct BackgroundMenuBarSettingsTab: View {
    @Bindable var appState: AppState
    @State private var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)
    @State private var loginError: String?
    @State private var placer = DropPopupPlacer()

    var body: some View {
        Form {
            Toggle(
                "Run in Background",
                isOn: Binding(
                    get: { appState.settings.runInBackground },
                    set: {
                        let isOn = $0
                        withAnimation { appState.settings.runInBackground = isOn }
                        appState.onBackgroundModeChanged?()
                    }
                )
            )
            Text("When closed, immac stays active \(appState.settings.showMenuBarIcon ? "in the menu bar " : "")and lets go of its photos and pages to use little memory. Opening it again shows the same page.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if appState.settings.runInBackground {
                Toggle(
                    "Show Menu Bar Icon",
                    isOn: Binding(
                        get: { appState.settings.showMenuBarIcon },
                        set: {
                            let isOn = $0
                            withAnimation { appState.settings.showMenuBarIcon = isOn }
                            appState.onBackgroundModeChanged?()
                        }
                    )
                )
                Text("Shows uploads and problems, and takes files you drop on it. Without it, immac keeps syncing and uploading, and shows these only in its window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(
                    "Hide Dock Icon",
                    isOn: Binding(
                        get: { appState.settings.hideDockIcon },
                        set: {
                            let isOn = $0
                            withAnimation { appState.settings.hideDockIcon = isOn }
                            appState.onBackgroundModeChanged?()
                        }
                    )
                )
                Text(appState.settings.showMenuBarIcon
                    ? "Closing the window leaves only the menu bar icon. The Dock icon returns when you open immac again. With Launch at Login, immac starts in the menu bar without opening its window."
                    : "The Dock icon goes when you close the window, and returns when you open immac again. With Launch at Login, immac starts without opening its window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if appState.settings.isInvisibleWhenClosed {
                    Label("immac is invisible while its window is closed. Open it from Applications or Spotlight. To quit it, press Command-Q while the window is open, or choose Quit in the immac menu.", systemImage: "eye.slash")
                        .font(.caption)
                }
            }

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

            UpdateSettingsSection()

            dropPopupSection

            Section("Finder") {
                Toggle(
                    "Show Library in Finder",
                    isOn: Binding(
                        get: { appState.settings.showInFinder },
                        set: {
                            appState.settings.showInFinder = $0
                            appState.updateFinderLocation()
                        }
                    )
                )
                finderStatus
                Text("Adds your Immich library to Finder's sidebar, under Locations. Files download when you open them. Drop photos or videos into Library, a year or month folder, or an album to upload them. Immich sorts by the date a photo was taken, so it may move to another year or month folder. It also works while immac is closed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if appState.settings.showInFinder {
                    Picker(
                        "Organize into Folders",
                        selection: Binding(
                            get: { appState.settings.finderFolders },
                            set: {
                                appState.settings.finderFolders = $0
                                appState.updateFinderLocation()
                            }
                        )
                    ) {
                        Text("None").tag(FinderFolders.oneList)
                        Text("Year + Month").tag(FinderFolders.months)
                        Text("Year").tag(FinderFolders.years)
                    }
                    Text("How photos are sorted in Library. Finder may be slow to show a folder with many thousands of photos.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle(
                        "Allow Deletion",
                        isOn: Binding(
                            get: { appState.settings.allowDeletionInFinder },
                            set: {
                                appState.settings.allowDeletionInFinder = $0
                                appState.updateFinderLocation()
                            }
                        )
                    )
                    Text("Deleting a photo in Library moves it to Immich's Trash. In an album or Favorites, it's only taken out of there. Folders can't be deleted.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Right-Click Menu") {
                    Button("Open System Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Services") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
                Text("Right-click photos or videos in Finder and choose Immac Upload, which may be under Services. To hide it, open System Settings here and turn off Immac Upload under Pictures.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var finderStatus: some View {
        let location = appState.finderLocation
        switch location.state {
        case .turningOn, .turningOff:
            LabeledContent(location.state == .turningOn ? "Adding to Finder…" : "Removing from Finder…") {
                ProgressView().controlSize(.small)
            }
        case .needsApproval:
            LabeledContent {
                Button("Open in Finder") { location.openInFinder() }
            } label: {
                Text("macOS needs your OK once. Open immac in Finder's sidebar and click Enable.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        case .failed(let problem):
            LabeledContent {
                Button("Try Again") { appState.updateFinderLocation() }
            } label: {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        case .off, .on:
            EmptyView()
        }
        if location.keptFiles != nil {
            LabeledContent("Some files you dropped in Finder weren't uploaded yet.") {
                Button("Show Files") { location.showKeptFiles() }
            }
        }
    }

    @ViewBuilder
    private var dropPopupSection: some View {
        @Bindable var settings = appState.settings
        Section("Drag to Upload") {
            Toggle("Show Upload Popup When Dragging Media", isOn: $settings.dropPopupEnabled)
                .onChange(of: settings.dropPopupEnabled) {
                    appState.onDropPopupChanged?()
                    placer.cancel()
                }
                .onChange(of: settings.dropPopupCustomPosition) { placer.cancel() }
                .onDisappear { placer.cancel() }
            Text("A small circle appears while you drag a photo or video. Drop it there to upload.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if settings.dropPopupEnabled {
                let isCustom = settings.dropPopupCustomPosition
                let hasNoIcon = settings.runInBackground && !settings.showMenuBarIcon
                Picker("Appears", selection: $settings.dropPopupTrigger) {
                    ForEach(DropPopupTrigger.allCases) { Text($0.label).tag($0) }
                }
                switch settings.dropPopupTrigger {
                case .approaching:
                    // One of the two has to stay on, or the popup would never appear
                    Toggle("Menu Bar Icon", isOn: $settings.dropPopupNearMenuBarIcon)
                        .disabled(isCustom || hasNoIcon || settings.dropPopupNearMenuBarIcon && !settings.dropPopupNearEdges)
                    Toggle("Screen Edges", isOn: $settings.dropPopupNearEdges)
                        .disabled(isCustom || settings.dropPopupNearEdges && !settings.dropPopupNearMenuBarIcon)
                case .immediately:
                    Picker("Position", selection: $settings.dropPopupPlacement) {
                        ForEach(DropPopupPlacement.allCases) {
                            Text($0.label).tag($0).selectionDisabled(hasNoIcon && $0 == .menuBarIcon)
                        }
                    }
                    .disabled(isCustom)
                    if settings.dropPopupPlacement == .cursor {
                        Picker("Side", selection: $settings.dropPopupCursorSide) {
                            ForEach(DropPopupCursorSide.allCases) { Text($0.label).tag($0) }
                        }
                        .disabled(isCustom)
                    }
                }
                if hasNoIcon, !isCustom, settings.dropPopupTrigger == .approaching ? settings.dropPopupNearMenuBarIcon : settings.dropPopupPlacement == .menuBarIcon {
                    Text("The menu bar icon is off, so the popup uses the top of the screen instead.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Custom Position", isOn: $settings.dropPopupCustomPosition.animation())
                if isCustom {
                    LabeledContent {
                        Button(placer.isPlacing ? "Save Position" : "Place Popup") {
                            if placer.isPlacing {
                                placer.save(to: &settings.dropPopupPosition)
                            } else {
                                placer.start(from: settings.dropPopupPosition)
                            }
                        }
                    } label: {
                        Text("Popup Position")
                        Text(placer.isPlacing
                            ? "Drag the circle to where you want it, then save."
                            : settings.dropPopupTrigger == .approaching
                                ? "Appears when you drag media near the spot you choose."
                                : "Appears at the spot you choose as soon as you drag media.")
                    }
                }
                Toggle("Show Upload Progress", isOn: $settings.dropPopupShowsProgress)
            }
        }
    }
}

private struct FolderSettingsTab: View {
    @Bindable var appState: AppState

    private var selection: Set<UUID> { appState.selectedWatchedFolders }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Watched Folders")
                .font(.headline)
            Text("New photos and videos in these folders are uploaded while immac is running.")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    List(selection: $appState.selectedWatchedFolders) {
                        ForEach(appState.settings.watchedFolders) { folder in
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text((folder.path as NSString).lastPathComponent)
                                    Text(folder.path)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                if appState.missingWatchedFolders.contains(folder.id) {
                                    Text("Missing")
                                        .font(.callout)
                                        .foregroundStyle(.red)
                                        .help("This folder was deleted or can't be reached. Watching starts again if it comes back.")
                                }
                            }
                            .padding(.vertical, 2)
                            .tag(folder.id)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .onDeleteCommand { removeSelected() }
                    // Selected from the sidebar, a folder may be further down the list
                    .onChange(of: selection, initial: true) { _, selection in
                        if let first = appState.settings.watchedFolders.first(where: { selection.contains($0.id) }) {
                            proxy.scrollTo(first.id)
                        }
                    }
                }

                ListEditBar(
                    addLabel: "Add Folder", removeLabel: "Remove Selected Folder",
                    canRemove: !selection.isEmpty, onAdd: addFolders, onRemove: removeSelected
                )
            }
            .editableListBox()

            Divider()

            Toggle(
                "Check for new media on app start and unlock",
                isOn: Binding(
                    get: { appState.settings.checkWatchedFoldersOnStart },
                    set: { appState.settings.checkWatchedFoldersOnStart = $0 }
                )
            )
            Text("Uploads anything added to these folders while immac was closed or your Mac was asleep or locked.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
    }

    private func removeSelected() {
        guard !selection.isEmpty else { return }
        appState.settings.watchedFolders.removeAll { selection.contains($0.id) }
        appState.selectedWatchedFolders = []
        appState.onWatchedFoldersChanged?([:])
    }

    private func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Watch"
        guard panel.runModal() == .OK else { return }

        // A folder inside a watched one is already covered, and would upload everything twice
        func overlaps(_ a: String, _ b: String) -> Bool {
            a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
        }
        var added: [WatchedFolder] = []
        var skipped: [String] = []
        for url in panel.urls {
            let watched = (appState.settings.watchedFolders + added).map(\.path)
            if watched.contains(where: { overlaps($0, url.path) }) {
                skipped.append(url.lastPathComponent)
            } else if let bookmark = try? url.bookmarkData(
                options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil
            ) {
                added.append(WatchedFolder(id: UUID(), path: url.path, bookmark: bookmark))
            }
        }
        if !skipped.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Already watching \(skipped.formatted())"
            alert.informativeText = "A folder can't be added when it is inside a watched folder, or contains one."
            alert.runModal()
        }
        guard !added.isEmpty else { return }

        let urls = added.map { URL(fileURLWithPath: $0.path) }
        Task {
            let existing = await Task.detached(priority: .userInitiated) {
                StreamingUploadBuilder.scanMediaURLs(from: urls).count
            }.value
            var uploadExisting = false
            if existing > 0 {
                let place = added.count == 1 ? "\"\(urls[0].lastPathComponent)\"" : "these folders"
                let alert = NSAlert()
                alert.messageText = "Upload the \(existing) item\(existing == 1 ? "" : "s") already in \(place)?"
                alert.informativeText = "Files already in Immich are skipped. New files are uploaded either way."
                alert.addButton(withTitle: "Upload")
                alert.addButton(withTitle: "Only New Files")
                alert.addButton(withTitle: "Cancel")
                let choice = alert.runModal()
                if choice == .alertThirdButtonReturn { return }
                uploadExisting = choice == .alertFirstButtonReturn
            }
            appState.settings.watchedFolders.append(contentsOf: added)
            appState.onWatchedFoldersChanged?(Dictionary(uniqueKeysWithValues: added.map { ($0.id, uploadExisting) }))
        }
    }
}

/// Lists every app icon as a picture with its name.
private struct AppIconPicker: View {
    @Binding var style: IconStyle
    /// Only read so the pictures are drawn again when the Mac turns light or dark.
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        _ = colorScheme
        let isDark = IconTheme.isDark
        return HStack(spacing: 8) {
            Text("App Icon")
            Menu {
                Picker("App Icon", selection: $style) {
                    ForEach(IconStyle.allCases) { style in
                        Label {
                            Text(style.label)
                        } icon: {
                            Image(nsImage: style.image(size: 32, isDark: isDark, isFullSize: true))
                        }
                        .tag(style)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Label {
                    Text(style.label)
                } icon: {
                    Image(nsImage: style.image(size: 16, isDark: isDark, isFullSize: true))
                }
            }
            .labelStyle(.titleAndIcon)
            .fixedSize()
        }
    }
}

private struct AppearanceSettingsTab: View {
    @Bindable var appState: AppState

    /// The group whose name is being changed.
    @State private var renamedGroup: SidebarGroup?
    @State private var groupName = ""
    @FocusState private var isNaming: Bool

    private var settings: AppSettings { appState.settings }

    var body: some View {
        @Bindable var settings = appState.settings
        VStack(alignment: .leading, spacing: 10) {
            AppIconPicker(style: $settings.iconStyle)
            Text("Shows in the Dock while immac is running. Otherwise, the Dock shows the blue icon.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()

            Text("Sidebar")
                .font(.headline)
            Text("Drag to reorder. Pages below \(settings.title(of: .explore)) or \(settings.title(of: .utilities)) are grouped under that heading. Double-click a heading to rename it.")
                .font(.caption)
                .foregroundStyle(.secondary)

            List {
                ForEach(shownItems) { item in
                    row(for: item)
                }
                .onMove { source, destination in
                    moveItems(from: source, to: destination)
                }
            }
            .listStyle(.bordered)

            Picker(
                "Default Page",
                selection: Binding(
                    get: { appState.firstPage },
                    set: { settings.defaultPage = $0 }
                )
            ) {
                ForEach(settings.enabledPages.filter(appState.isAvailable)) { page in
                    Label(page.title, systemImage: page.systemImage).tag(page)
                }
            }
            .fixedSize()
            Text("The page immac opens to.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Show Date on Scrollbar", isOn: $settings.showDateOnScrollbar)
            Toggle("Show Server Storage", isOn: $settings.showServerStorage)

            Divider()
            SelectionBarSettings(settings: settings)
        }
        .padding(16)
    }

    @ViewBuilder
    private func row(for item: SidebarItem) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
            if let page = item.section {
                Label(page.title, systemImage: page.systemImage)
                    .opacity(item.isEnabled ? 1 : 0.4)
                Spacer()
                Toggle(
                    page.title,
                    isOn: Binding(
                        get: { item.isEnabled },
                        set: { setEnabled($0, page: page) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                // The sidebar always needs at least one page
                .disabled(item.isEnabled && settings.enabledPages.filter(appState.isAvailable).count == 1)
            } else if let group = item.group {
                if renamedGroup == group {
                    TextField(group.title, text: $groupName)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: 200)
                        .focused($isNaming)
                        .onAppear { isNaming = true }
                        .onSubmit { finishRenaming() }
                        .onExitCommand { renamedGroup = nil }
                        .onChange(of: isNaming) { _, isFocused in
                            if !isFocused { finishRenaming() }
                        }
                } else {
                    Text(settings.title(of: group))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            groupName = settings.title(of: group)
                            renamedGroup = group
                        }
                        .help("Double-click to rename")
                }
                Spacer()
            }
        }
        .padding(.vertical, 2)
    }

    private func finishRenaming() {
        guard let group = renamedGroup else { return }
        settings.rename(group, to: groupName)
        renamedGroup = nil
    }

    /// Without the pages this sign-in can't open.
    private var shownItems: [SidebarItem] {
        settings.sidebarItems.filter { $0.section.map(appState.isAvailable) ?? true }
    }

    /// Pages that aren't shown keep their place.
    private func moveItems(from source: IndexSet, to destination: Int) {
        var shown = shownItems
        shown.move(fromOffsets: source, toOffset: destination)
        let ids = Set(shown.map(\.id))
        var next = shown.makeIterator()
        settings.sidebarItems = settings.sidebarItems.map { ids.contains($0.id) ? next.next() ?? $0 : $0 }
    }

    private func setEnabled(_ enabled: Bool, page: SidebarSection) {
        guard let index = settings.sidebarItems.firstIndex(where: { $0.section == page }) else { return }
        settings.sidebarItems[index].isEnabled = enabled
        if !enabled && appState.selectedSection == page {
            appState.selectedSection = appState.firstPage
        }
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
                    appState.showToast("Cleared image cache", icon: "checkmark.circle.fill")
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
                LabeledContent("Connection") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(appState.connectionMode.color)
                            .frame(width: 8, height: 8)
                        Text(appState.connectionMode.label)
                    }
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
        .task { await appState.loadServerVersion() }
    }
}
