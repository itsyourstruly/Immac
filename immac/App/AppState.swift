import Foundation
import Observation
import CoreGraphics
import SwiftUI
import AppKit

enum SidebarSection: String, Codable, Hashable, Sendable, Identifiable {
    case library
    case albums
    case favorites
    case shared
    case archive
    case trash
    case people
    case places
    case memories
    case tags
    case duplicates
    case lockedFolder

    var id: Self { self }

    var title: String {
        switch self {
        case .library: return "Library"
        case .albums: return "Albums"
        case .favorites: return "Favorites"
        case .shared: return "Shared"
        case .archive: return "Archive"
        case .trash: return "Trash"
        case .people: return "People"
        case .places: return "Places"
        case .memories: return "Memories"
        case .tags: return "Tags"
        case .duplicates: return "Duplicates"
        case .lockedFolder: return "Locked Folder"
        }
    }

    var systemImage: String {
        switch self {
        case .library: return "photo.on.rectangle.angled"
        case .albums: return "rectangle.stack"
        case .favorites: return "heart"
        case .shared: return "person.2"
        case .archive: return "archivebox"
        case .trash: return "trash"
        case .people: return "person.crop.circle"
        case .places: return "map"
        case .memories: return "clock.arrow.circlepath"
        case .tags: return "tag"
        case .duplicates: return "square.on.square"
        case .lockedFolder: return "lock.rectangle"
        }
    }
}

/// Where "Move to" can send a photo. Raw values are Immich's visibility names.
enum AssetDestination: String, CaseIterable, Sendable {
    case library = "timeline"
    case archive
    case locked

    var title: String {
        switch self {
        case .library: return "Library"
        case .archive: return "Archive"
        case .locked: return "Locked Folder"
        }
    }

    var systemImage: String {
        switch self {
        case .library: return SidebarSection.library.systemImage
        case .archive: return SidebarSection.archive.systemImage
        case .locked: return SidebarSection.lockedFolder.systemImage
        }
    }
}

/// What changed about a photo since the lists on screen were loaded.
struct AssetChange: Equatable, Sendable {
    enum Place: Sendable {
        case library, archive, locked, trash, deleted

        init(_ destination: AssetDestination) {
            switch destination {
            case .library: self = .library
            case .archive: self = .archive
            case .locked: self = .locked
            }
        }
    }

    var place: Place?
    var isFavorite: Bool?
}

/// What the server is being asked to do with a photo.
private enum AssetRequest { case removal, favorite }

/// Why the server is lost.
struct ServerProblem: Equatable {
    var reason: String?
    /// Trying again won't help: the address or its certificate is wrong.
    var needsNewAddress = false

    init(_ error: any Error) {
        switch error {
        case ImmichAPIError.unreachable(_, let code):
            reason = code.flatMap(ShortReason.of)
            needsNewAddress = reason == "Address not found" || reason == "Certificate problem"
        case ImmichAPIError.httpError:
            reason = ShortReason.of(error)
        default:
            break
        }
    }
}

/// A page that loads its own list and wants to hear when it changed on the server.
@MainActor
private final class PageListener {
    let isAffected: (SyncChanges) -> Bool
    let reload: AsyncStream<Void>.Continuation
    /// The last attempt didn't reach the server, so try again after the next sync that does.
    var needsRetry = false

    init(isAffected: @escaping (SyncChanges) -> Bool, reload: AsyncStream<Void>.Continuation) {
        self.isAffected = isAffected
        self.reload = reload
    }
}

enum HeroViewerPhase: Equatable, Sendable {
    case closed
    case opening
    case open
    case dismissing
}

enum ConnectionMode: Equatable, Sendable {
    case disconnected
    case polling
    case websocketConnected

    var label: String {
        switch self {
        case .disconnected: return "Offline"
        case .polling: return "Polling"
        case .websocketConnected: return "Live (WebSocket)"
        }
    }

    var color: Color {
        switch self {
        case .disconnected: return .secondary
        case .polling: return .orange
        case .websocketConnected: return .green
        }
    }
}

enum SearchModeChip: String, CaseIterable, Identifiable, Sendable {
    case smart = "AI Smart"
    case ocr = "Text (OCR)"
    case filename = "Filename"

    var id: String { rawValue }
}

@Observable
@MainActor
final class WindowDropState {
    var isTargeted: Bool = false
}

@Observable
@MainActor
final class AppState {
    // Dependencies
    let settings: AppSettings
    let apiClient: ImmichAPIClient
    var database: DatabaseManager?
    var syncEngine: SyncEngine?
    var imageCache: ImageCacheManager
    var uploadManager: UploadManager!
    let dropState = WindowDropState()
    let downloads = DownloadTracker()

    // Auth & Server State
    var isCheckingSession: Bool = true
    var credentials: StoredCredentials?
    var currentUser: UserResponseDTO?
    var capabilities: APIKeyCapabilities = .full
    var serverVersion: String?
    var storageSummary: StorageSummary?
    var isLoadingStorage: Bool = false
    var connectionMode: ConnectionMode = .polling
    /// The server ended the session or no longer accepts the API key.
    private(set) var isRejectedByServer = false
    /// Known while the server can't be reached.
    private(set) var serverProblem: ServerProblem?
    /// The person asked to try the lost server again.
    private(set) var isTryingServerAgain = false
    /// Signed in, but the server can't be reached or doesn't accept the sign-in.
    var isServerLost: Bool { isRejectedByServer || (credentials != nil && connectionMode == .disconnected) }

    // Navigation & Grid Data
    var selectedSection: SidebarSection = .library
    var expandedSidebarGroups: Set<SidebarGroup> = Set(SidebarGroup.allCases)
    var timelineAssets: [AssetRecord] = []
    var favoriteAssets: [AssetRecord] = []
    var trashedAssets: [AssetRecord] = []
    var archivedAssets: [AssetRecord] = []
    var searchResults: [AssetRecord] = []
    var expandedStackIds: Set<String> = []
    var stackPrimaryMap: [String: String] = [:]
    /// How many photos of each stack the Library shows, without those that are gone or were moved.
    var stackCounts: [String: Int] {
        var counts: [String: Int] = [:]
        for asset in timelineAssets {
            if let stackId = asset.stackId, isCurrent(asset.id) { counts[stackId, default: 0] += 1 }
        }
        return counts
    }

    // Extended Feature Data
    var albums: [AlbumDTO] = []
    var people: [PersonDTO] = []
    var tags: [TagDTO] = []
    var cities: [String] = []

    // Selection & Alerts
    var selectedAssetIds: Set<String> = []
    var statusToast: String?
    var statusToastFileURL: URL?
    var lastError: String?
    var isSyncing: Bool = false
    /// Uploads, syncs and server events as one activity, for the sync icon and the menu bar menu.
    private(set) var syncState = SyncActivity.State.idle
    @ObservationIgnored private var syncActivity = SyncActivity()
    @ObservationIgnored private var activityTask: Task<Void, Never>?
    @ObservationIgnored private var eventSyncTask: Task<Void, Never>?
    @ObservationIgnored private var lastEventSync = Date.distantPast
    var showAddToAlbumSheet: Bool = false
    var showTagSheet: Bool = false
    var showUploadPopover: Bool = false
    var showAccountPopover: Bool = false
    var assetsRevision: Int = 0
    /// Photos waiting for the person to confirm moving them to the Locked Folder.
    var pendingLockIds: [String] = []
    /// Albums, people, tags and other pages load their own lists from the server, so changes made
    /// since then are kept here and applied by `current(_:in:)`.
    private var assetChanges: [String: AssetChange] = [:]
    private var assetRequests: [AssetRequest: Set<String>] = [:]
    /// Trashed while a sync was running, which may have read their old state before that.
    @ObservationIgnored private var trashedDuringSync: Set<String> = []
    @ObservationIgnored private var pageListeners: [PageListener] = []
    /// Goes up when photos join or leave albums, so album lists load their item counts again.
    private(set) var albumContentsRevision = 0

    // Search State
    var isSearchActive: Bool = false
    var searchQuery: String = ""
    var searchMode: SearchModeChip = .smart
    var searchVideosOnly: Bool = false
    var searchFavoritesOnly: Bool = false
    var searchPersonId: String?
    var searchCity: String?
    var searchDateAfter: Date?
    var searchDateBefore: Date?
    var isSearching: Bool = false
    /// Smart search orders by best match, so its results are shown without month headers.
    private(set) var searchResultsAreRanked: Bool = false
    @ObservationIgnored private var activeSearch: ActiveSearch?
    @ObservationIgnored private var searchNextPage: Int?
    @ObservationIgnored private var isLoadingMoreResults = false
    /// Changes with every new search, so answers to an older one can be dropped.
    @ObservationIgnored private var searchToken = UUID()
    var focusSearchTrigger: Int = 0

    // Hero Viewer State
    var viewerAssets: [AssetRecord] = []
    var viewerCurrentIndex: Int = 0
    var heroPhase: HeroViewerPhase = .closed
    var viewerGeneration: UUID = UUID()
    var heroSourceRect: CGRect = .zero
    var showInspector: Bool = false
    /// Set while the open photo is being edited.
    var photoEditor: PhotoEditSession?
    /// Changes when the open photo's own picture changes, so the viewer loads it again.
    var viewerContentRevision = 0
    /// The info panel and the editor share the space on the right.
    var isSidePanelOpen: Bool { showInspector || photoEditor != nil }

    // Callbacks registered by later phases (UploadManager, WebSocket, BackgroundScheduler)
    var onEnqueueUploads: (([URL]) -> Void)?
    var onOpenUploadPicker: (() -> Void)?
    var onCredentialsChanged: ((StoredCredentials?) -> Void)?
    var onSyncSettingsChanged: (() -> Void)?
    var onBackgroundModeChanged: (() -> Void)?
    var onDropPopupChanged: (() -> Void)?
    /// For folders just added, says whether the files already in them should be uploaded.
    var onWatchedFoldersChanged: (([UUID: Bool]) -> Void)?
    /// Watched folders that were deleted or can't be reached.
    var missingWatchedFolders: Set<UUID> = []
    /// The Settings tab in front, and the folders selected in its Folder tab.
    var settingsTab: SettingsTab = .sync
    var selectedWatchedFolders: Set<UUID> = []
    var onOpenMainWindow: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onSelectAllRequested: (() -> Void)?

    // Geometry Bridge owned by PhotoGridCollectionView
    let gridBridge = GridGeometryBridge()

    private var hasBootstrapped: Bool = false
    private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var sessionTask: Task<Void, Never>?
    @ObservationIgnored private var syncAgainWhenDone = false
    @ObservationIgnored private var serverCheck: Task<Void, Never>?
    /// False while the storage bar shows the figures saved from last time.
    @ObservationIgnored private var hasFreshStorage = false

    init(settings: AppSettings = .shared, api: ImmichAPIClient = ImmichAPIClient(), database: DatabaseManager? = nil) {
        self.settings = settings
        self.selectedSection = settings.resolvedDefaultPage
        self.apiClient = api
        self.imageCache = ImageCacheManager(api: api, maxDiskGB: settings.maxDiskCacheGB)
        if let db = try? database ?? DatabaseManager() {
            self.database = db
            self.syncEngine = SyncEngine(api: api, db: db)
        }
        self.uploadManager = UploadManager(
            apiClient: api,
            deviceId: settings.deviceId,
            settings: settings
        ) { [weak self] in
            Task { @MainActor in
                await self?.performDeltaSync()
            }
        }
        self.uploadManager.onAlbumsChanged = { [weak self] in
            Task { @MainActor in
                guard let self, let list = try? await self.apiClient.fetchAlbums() else { return }
                self.albums = list
            }
        }
        self.uploadManager.onRunningChanged = { [weak self] isRunning, hasFailures in
            self?.noteActivity {
                if isRunning { $0.uploadsStarted(at: $1) } else { $0.uploadsEnded(hasFailures: hasFailures, at: $1) }
            }
        }
        self.onEnqueueUploads = { [weak self] urls in
            self?.uploadManager.enqueue(urls: urls)
        }
        self.onOpenUploadPicker = { [weak self] in
            self?.uploadManager.openUploadPanel()
        }
    }

    var currentViewerAsset: AssetRecord? {
        guard viewerAssets.indices.contains(viewerCurrentIndex) else { return nil }
        return viewerAssets[viewerCurrentIndex]
    }

    var isViewerVisible: Bool {
        heroPhase != .closed
    }

    var activeDisplayedGridAssets: [AssetRecord] {
        if isSearchActive && !searchQueryOrFiltersEmpty {
            return current(searchResults)
        }
        switch selectedSection {
        case .library:
            return applyMediaTypeVisibilityFilter(filterCollapsedStacks(current(timelineAssets)))
        case .favorites:
            return applyMediaTypeVisibilityFilter(current(favoriteAssets))
        case .archive:
            return current(archivedAssets, in: [.archive])
        case .trash:
            return current(trashedAssets, in: [.trash])
        default:
            return applyMediaTypeVisibilityFilter(filterCollapsedStacks(current(timelineAssets)))
        }
    }

    /// A page's list without the photos that have since gone to a place it doesn't show, and with up-to-date hearts.
    func current(_ assets: [AssetRecord], in places: Set<AssetChange.Place> = [.library, .archive]) -> [AssetRecord] {
        guard !assetChanges.isEmpty else { return assets }
        return assets.compactMap { asset in
            guard let change = assetChanges[asset.id] else { return asset }
            if let place = change.place, !places.contains(place) { return nil }
            guard let isFavorite = change.isFavorite, isFavorite != asset.isFavorite else { return asset }
            var updated = asset
            updated.isFavorite = isFavorite
            return updated
        }
    }

    /// Whether a photo is still outside the Trash and the Locked Folder, as far as this app knows.
    func isCurrent(_ id: String) -> Bool {
        guard let place = assetChanges[id]?.place else { return true }
        return place == .library || place == .archive
    }

    func albumContentsChanged() {
        albumContentsRevision += 1
    }

    private func setPlace(_ place: AssetChange.Place?, of ids: some Sequence<String>) {
        var changes = assetChanges
        for id in ids { changes[id, default: AssetChange()].place = place }
        assetChanges = changes
    }

    func applyMediaTypeVisibilityFilter(_ assets: [AssetRecord]) -> [AssetRecord] {
        let showImages = settings.showImagesInLibrary
        let showVideos = settings.showVideosInLibrary
        if showImages && showVideos { return assets }
        return assets.filter { asset in
            asset.isVideo ? showVideos : showImages
        }
    }

    var searchQueryOrFiltersEmpty: Bool {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !searchVideosOnly && !searchFavoritesOnly &&
        searchPersonId == nil && searchCity == nil &&
        searchDateAfter == nil && searchDateBefore == nil
    }

    private func filterCollapsedStacks(_ assets: [AssetRecord]) -> [AssetRecord] {
        var counts: [String: Int] = [:]
        var shownCovers = Set<String>()
        for a in assets {
            if let s = a.stackId {
                counts[s, default: 0] += 1
                if stackPrimaryMap[s] == a.id { shownCovers.insert(s) }
            }
        }
        var seenStacks = Set<String>()
        var result: [AssetRecord] = []
        result.reserveCapacity(assets.count)
        for asset in assets {
            guard let stackId = asset.stackId, (counts[stackId] ?? 0) > 1 else {
                result.append(asset)
                continue
            }
            if expandedStackIds.contains(stackId) {
                result.append(asset)
                continue
            }
            // Immich keeps a cover that went to the Trash as the cover, so the next photo stands in for it
            let isCover = shownCovers.contains(stackId) ? stackPrimaryMap[stackId] == asset.id : !seenStacks.contains(stackId)
            if isCover {
                result.append(asset)
                seenStacks.insert(stackId)
            }
        }
        return result
    }

    func toggleStackExpanded(_ stackId: String) {
        if expandedStackIds.contains(stackId) {
            expandedStackIds.remove(stackId)
        } else {
            expandedStackIds.insert(stackId)
        }
        assetsRevision += 1
    }

    // MARK: - Session & Sync

    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        await restoreSession()
    }

    /// Opens the saved library right away, then connects in the background.
    func restoreSession() async {
        defer { isCheckingSession = false }
        guard let stored = try? KeychainManager.shared.load() else { return }
        await apiClient.setCredentials(stored)
        storageSummary = settings.lastStorageSummary
        reloadFromDatabase()
        credentials = stored
        connect(with: stored)
    }

    /// Checks the saved sign-in, then syncs. If the server can't be reached, which is common just after
    /// the Mac wakes or joins a network, it keeps trying with longer and longer pauses.
    private func connect(with stored: StoredCredentials) {
        sessionTask?.cancel()
        sessionTask = Task {
            var retryDelay = 2.0
            while !Task.isCancelled {
                do {
                    try await verifySession(stored)
                    guard !Task.isCancelled else { return }
                    isTryingServerAgain = false
                    if connectionMode == .disconnected { connectionMode = .polling }
                    onCredentialsChanged?(stored)
                    await performDeltaSync()
                    // A sync refreshes storage too, unless it failed
                    if !hasFreshStorage { await refreshStorageAndServerInfo() }
                    return
                } catch ImmichAPIError.unauthorized {
                    guard !Task.isCancelled else { return }
                    isTryingServerAgain = false
                    try? KeychainManager.shared.delete()
                    await apiClient.setCredentials(nil)
                    credentials = nil
                    isRejectedByServer = true
                    onCredentialsChanged?(nil)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    isTryingServerAgain = false
                    serverProblem = ServerProblem(error)
                    connectionMode = .disconnected
                    try? await Task.sleep(for: .seconds(retryDelay))
                    retryDelay = min(retryDelay * 2, 60)
                }
            }
        }
    }

    /// Checks the sign-in and connects without waiting for the next attempt. If the server
    /// no longer accepts the sign-in, this leads to the sign-in page.
    func tryServerAgain() {
        guard let credentials else { return }
        serverCheck?.cancel()
        isTryingServerAgain = true
        connect(with: credentials)
    }

    private func verifySession(_ stored: StoredCredentials) async throws {
        switch stored.authMode {
        case .sessionToken:
            guard try await apiClient.validateToken() else { throw ImmichAPIError.unauthorized("Session expired") }
            currentUser = try await apiClient.fetchCurrentUser()
            capabilities = .full
        case .apiKey:
            currentUser = try await apiClient.fetchCurrentUser()
            if let keyInfo = try? await apiClient.fetchAPIKeyMe() {
                capabilities = APIKeyCapabilities(
                    isRestricted: !keyInfo.permissions.contains("all"),
                    permissions: Set(keyInfo.permissions)
                )
            }
        }
    }

    func realtimeStatusChanged(_ mode: ConnectionMode) {
        guard mode != .websocketConnected else {
            connectionMode = mode
            Task { await realtimeConnected() }
            return
        }
        // While the server is lost, `checkServer` finds out when it is back
        guard connectionMode != .disconnected else { return }
        connectionMode = .polling
        if credentials != nil, settings.realtimeWebSocketEnabled { Task { await checkServer() } }
    }

    /// Finds out whether the server can be reached. If not, keeps trying with longer and longer pauses until it can.
    func checkServer() async {
        guard serverCheck == nil, credentials != nil, connectionMode != .disconnected,
              let error = await serverError() else { return }
        guard serverCheck == nil, credentials != nil, connectionMode != .websocketConnected else { return }
        serverProblem = ServerProblem(error)
        connectionMode = .disconnected
        serverCheck = Task {
            defer { serverCheck = nil }
            var retryDelay = 2.0
            while true {
                try? await Task.sleep(for: .seconds(retryDelay))
                retryDelay = min(retryDelay * 2, 60)
                guard !Task.isCancelled, credentials != nil, connectionMode == .disconnected else { return }
                guard let error = await serverError() else { break }
                guard !Task.isCancelled else { return }
                serverProblem = ServerProblem(error)
            }
            guard !Task.isCancelled, connectionMode == .disconnected else { return }
            connectionMode = .polling
            await performDeltaSync()
        }
    }

    /// What keeps the app from reaching the server, or `nil` if it answers.
    private func serverError() async -> (any Error)? {
        do {
            _ = try await apiClient.fetchServerAbout()
            return nil
        } catch ImmichAPIError.httpError(let status, let message) where status >= 500 {
            // The proxy in front of it answers, but the server doesn't
            return ImmichAPIError.httpError(statusCode: status, message: message)
        } catch {
            if case ImmichAPIError.unreachable = error { return error }
            return nil
        }
    }

    /// Catches up on anything missed while the realtime connection was down.
    func realtimeConnected() async {
        if let last = settings.lastSyncedAt, Date().timeIntervalSince(last) < 60 { return }
        guard !isSyncing else { return }
        await performDeltaSync()
    }

    func handleAuthenticated(
        credentials: StoredCredentials,
        user: UserResponseDTO,
        capabilities: APIKeyCapabilities,
        storage: StorageSummary?
    ) async {
        sessionTask?.cancel()
        serverCheck?.cancel()
        isRejectedByServer = false
        isTryingServerAgain = false
        await apiClient.setCredentials(credentials)
        self.credentials = credentials
        self.currentUser = user
        self.capabilities = capabilities
        self.storageSummary = storage
        self.connectionMode = .polling
        onCredentialsChanged?(credentials)
        reloadFromDatabase()
        await refreshStorageAndServerInfo()
        await performDeltaSync()
    }

    func signOut() async {
        sessionTask?.cancel()
        serverCheck?.cancel()
        isRejectedByServer = false
        isTryingServerAgain = false
        eventSyncTask?.cancel()
        eventSyncTask = nil
        noteActivity { $0.eventsDropped(at: $1) }
        try? await apiClient.logout()
        try? KeychainManager.shared.delete()
        await apiClient.setCredentials(nil)
        await imageCache.clearAllCaches()
        try? database?.clearAllData()
        credentials = nil
        currentUser = nil
        capabilities = .full
        storageSummary = nil
        settings.lastStorageSummary = nil
        hasFreshStorage = false
        timelineAssets = []
        favoriteAssets = []
        trashedAssets = []
        archivedAssets = []
        assetChanges = [:]
        resetSearchResults()
        selectedAssetIds = []
        albums = []
        people = []
        tags = []
        cities = []
        closeViewerImmediately()
        connectionMode = .disconnected
        onCredentialsChanged?(nil)
    }

    func refreshStorageAndServerInfo() async {
        isLoadingStorage = true
        defer { isLoadingStorage = false }
        if let user = try? await apiClient.fetchCurrentUser() {
            self.currentUser = user
            if let used = user.quotaUsageInBytes, let total = user.quotaSizeInBytes, total > 0 {
                updateStorage(StorageSummary.fromQuota(used: used, total: total))
            } else if let s = try? await apiClient.fetchServerStorage() {
                updateStorage(StorageSummary.fromServer(s))
            }
        } else if let s = try? await apiClient.fetchServerStorage() {
            updateStorage(StorageSummary.fromServer(s))
        }
        if let about = try? await apiClient.fetchServerAbout() {
            self.serverVersion = about.version
        }
    }

    private func updateStorage(_ summary: StorageSummary) {
        storageSummary = summary
        settings.lastStorageSummary = summary
        hasFreshStorage = true
    }

    // MARK: Sync activity

    /// For Sync Now, which always shows that it did something.
    func syncNow() async {
        guard credentials != nil else { return }
        noteActivity { $0.syncAsked(at: $1) }
        await performDeltaSync()
    }

    /// The server reported a change. Several in a row are fetched together: the first ones right away,
    /// and those that keep coming with a pause in between.
    func serverChanged() {
        guard credentials != nil else { return }
        noteActivity { $0.eventArrived(at: $1) }
        guard eventSyncTask == nil else { return }
        let wait = max(0.3, 1.5 - Date().timeIntervalSince(lastEventSync))
        eventSyncTask = Task {
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            eventSyncTask = nil
            await performDeltaSync()
            lastEventSync = Date()
        }
    }

    private func noteActivity(_ change: (inout SyncActivity, Date) -> Void) {
        change(&syncActivity, Date())
        followActivity()
    }

    private func followActivity() {
        if syncState != syncActivity.state { syncState = syncActivity.state }
        activityTask?.cancel()
        guard let next = syncActivity.nextCheck else { return activityTask = nil }
        activityTask = Task {
            try? await Task.sleep(for: .seconds(max(next.timeIntervalSinceNow, 0.01)))
            guard !Task.isCancelled else { return }
            noteActivity { $0.advance(to: $1) }
        }
    }

    func performDeltaSync(reset: Bool = false) async {
        guard credentials != nil, let syncEngine else { return }
        guard !isSyncing else {
            // Something changed during a sync that may already have read past it, so sync once more afterwards
            syncAgainWhenDone = true
            return
        }
        isSyncing = true
        var hasSucceeded = false, hasNews = false
        noteActivity { $0.syncStarted(at: $1) }
        defer {
            isSyncing = false
            noteActivity { $0.syncEnded(succeeded: hasSucceeded, hasNews: hasNews, at: $1) }
            trashedDuringSync = []
            if syncAgainWhenDone {
                syncAgainWhenDone = false
                Task { await performDeltaSync() }
            }
        }

        do {
            let result = try await syncEngine.performSync(reset: reset)
            settings.lastSyncedAt = result.syncedAt
            isRejectedByServer = false
            hasSucceeded = true
            hasNews = !result.changes.isEmpty
            apply(result.changes)
            await refreshSupplementaryMetadata()
            await refreshStorageAndServerInfo()
            if result.assetsProcessed > 0 {
                showToast("Synced \(result.assetsProcessed) item\(result.assetsProcessed == 1 ? "" : "s")")
            }
        } catch {
            lastError = error.localizedDescription
            if case ImmichAPIError.unauthorized = error { isRejectedByServer = true } else { Task { await checkServer() } }
            showToast("Sync error: \(error.localizedDescription)")
        }
    }

    func reloadFromDatabase() {
        guard let db = database else { return }
        if let timeline = try? db.fetchTimelineAssets(favoritesOnly: false) {
            self.timelineAssets = timeline
        }
        if let favs = try? db.fetchTimelineAssets(favoritesOnly: true) {
            self.favoriteAssets = favs
        }
        if let trashed = try? db.fetchTrashedAssets() {
            self.trashedAssets = trashed
        }
        if let archived = try? db.fetchArchivedAssets() {
            self.archivedAssets = archived
        }
        if let map = try? db.fetchStackPrimaryMap() {
            self.stackPrimaryMap = map
        }
        followSyncedChanges()
        assetsRevision += 1
    }

    /// A photo changed here may since have been restored, moved or marked as favorite on another device.
    private func followSyncedChanges() {
        guard !assetChanges.isEmpty else { return }
        var changes = assetChanges
        for (assets, place) in [(timelineAssets, AssetChange.Place.library), (archivedAssets, .archive)] {
            for asset in assets where changes[asset.id] != nil {
                changes[asset.id] = AssetChange(place: place, isFavorite: asset.isFavorite)
            }
        }
        if changes != assetChanges { assetChanges = changes }
    }

    /// Brings every page up to date with what a sync found: gone photos leave at once, and an open page
    /// that loads its own list loads it again if this concerns it.
    private func apply(_ changes: SyncChanges) {
        try? database?.markAssetsTrashed(ids: Array(trashedDuringSync), trashed: true)
        var updated = assetChanges
        for (id, change) in changes.assets where !trashedDuringSync.contains(id) { updated[id] = change }
        if updated != assetChanges { assetChanges = updated }
        reloadFromDatabase()

        let shownPlaces: Set<AssetChange.Place> = switch isSearchActive ? .favorites : selectedSection {
        case .library: [.library]
        case .archive: [.archive]
        case .trash: [.trash]
        case .lockedFolder: [.locked]
        default: [.library, .archive]
        }
        let gone = selectedAssetIds.filter { id in
            guard changes.assets[id] != nil, let place = assetChanges[id]?.place else { return false }
            return !shownPlaces.contains(place)
        }
        if !gone.isEmpty { selectedAssetIds.subtract(gone) }

        for listener in pageListeners where listener.needsRetry || (!changes.isEmpty && (changes.isUnknown || listener.isAffected(changes))) {
            listener.reload.yield()
        }
    }

    /// Loads a page's own list, then again whenever a sync brings changes that affect it, until the page closes.
    /// `load` gets `true` when it should do so without showing progress.
    func loadAndFollow(isAffected: @escaping (SyncChanges) -> Bool, load: (_ isQuiet: Bool) async throws -> Void) async {
        // Changes that arrive while a load is running add up to a single one afterwards
        let (reloads, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let listener = PageListener(isAffected: isAffected, reload: continuation)
        pageListeners.append(listener)
        defer { pageListeners.removeAll { $0 === listener } }

        func attempt(isQuiet: Bool) async {
            do {
                try await load(isQuiet)
                listener.needsRetry = false
            } catch ImmichAPIError.unreachable {
                listener.needsRetry = true
            } catch {
                listener.needsRetry = false
            }
        }
        await attempt(isQuiet: false)
        for await _ in reloads {
            await attempt(isQuiet: true)
            // During a large upload elsewhere, every sync brings something
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func refreshSupplementaryMetadata() async {
        async let albumsTask = try? apiClient.fetchAlbums()
        async let peopleTask = try? apiClient.fetchPeople(withHidden: false)
        async let tagsTask = try? apiClient.fetchTags()
        async let citiesTask = try? apiClient.fetchSearchCities()
        async let stacksTask = try? apiClient.fetchStacks()

        let (fetchedAlbums, fetchedPeople, fetchedTags, fetchedCities, fetchedStacks) = await (
            albumsTask, peopleTask, tagsTask, citiesTask, stacksTask
        )
        if let fetchedAlbums { self.albums = fetchedAlbums }
        if let fetchedPeople { self.people = fetchedPeople.people }
        if let fetchedTags { self.tags = fetchedTags }
        if let fetchedCities { self.cities = fetchedCities }
        if let fetchedStacks {
            var map: [String: String] = [:]
            for st in fetchedStacks {
                map[st.id] = st.primaryAssetId
            }
            self.stackPrimaryMap = map
            try? database?.upsertStacks(fetchedStacks.map { StackRecord(id: $0.id, ownerId: nil, primaryAssetId: $0.primaryAssetId) })
        }
    }

    func refreshTrashFromServer() async {
        do {
            let buckets = try await apiClient.fetchTimelineBuckets(size: "MONTH", isTrashed: true)
            var collected: [AssetRecord] = []
            for bucket in buckets {
                let payload = try await apiClient.fetchTimelineBucket(timeBucket: bucket.timeBucket, size: "MONTH", isTrashed: true)
                collected.append(contentsOf: payload.normalizedAssets(timeBucket: bucket.timeBucket).map { AssetRecord(from: $0) })
            }
            self.trashedAssets = collected.sorted { $0.localDateTime > $1.localDateTime }
            try? database?.upsertAssets(self.trashedAssets)
        } catch {
            showToast("Failed to load trash: \(error.localizedDescription)")
        }
    }

    func refreshArchiveFromServer() async {
        do {
            let buckets = try await apiClient.fetchTimelineBuckets(size: "MONTH", visibility: "archive")
            var collected: [AssetRecord] = []
            for bucket in buckets {
                let payload = try await apiClient.fetchTimelineBucket(timeBucket: bucket.timeBucket, size: "MONTH", visibility: "archive")
                collected.append(contentsOf: payload.normalizedAssets(timeBucket: bucket.timeBucket).map {
                    var record = AssetRecord(from: $0)
                    record.visibility = AssetDestination.archive.rawValue
                    return record
                })
            }
            // Timeline buckets leave out details such as file names, so keep fuller records already stored here
            var changed: [AssetRecord] = []
            let known = Dictionary(archivedAssets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let merged = collected.map { record -> AssetRecord in
                if let stored = known[record.id] { return stored }
                var updated = (try? database?.fetchAsset(id: record.id)) ?? record
                updated.visibility = record.visibility
                changed.append(updated)
                return updated
            }
            self.archivedAssets = merged.sorted { $0.localDateTime > $1.localDateTime }
            try? database?.upsertAssets(changed)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            showToast("Failed to load archive: \(error.localizedDescription)")
        }
    }

    // MARK: - Search

    /// The running search, kept so later pages repeat exactly the same question.
    private enum ActiveSearch {
        case smart(SmartSearchRequest)
        case metadata(MetadataSearchRequest)
    }

    private func resetSearchPaging() {
        searchToken = UUID()
        activeSearch = nil
        searchNextPage = nil
        isSearching = false
    }

    func resetSearchResults() {
        resetSearchPaging()
        searchResults = []
    }

    /// Enough results to fill the window and about two more screens.
    private var searchPageSize: Int {
        let size = gridBridge.overlayContainerView?.bounds.size ?? .zero
        guard size.width > 0, size.height > 0 else { return 100 }
        let columns = CGFloat(settings.gridColumns)
        let rowHeight = size.width / (columns * (settings.matchAspectRatio ? 1.18 : 1))
        let visible = (size.height / rowHeight).rounded(.up) * columns
        return min(max(Int(visible) * 3, 30), 250)
    }

    /// Called as the results scroll. Fetches the next page before the end comes into view.
    func searchResultsScrolled(y: CGFloat, total: CGFloat, viewport: CGFloat) {
        guard searchNextPage != nil, !isLoadingMoreResults, total - (y + viewport) < viewport * 2 else { return }
        Task { await loadMoreSearchResults() }
    }

    private func loadMoreSearchResults() async {
        guard let page = searchNextPage, let search = activeSearch, !isLoadingMoreResults else { return }
        let token = searchToken
        isLoadingMoreResults = true
        defer { isLoadingMoreResults = false }
        do {
            let (records, nextPage) = try await fetchSearchPage(search, page: page)
            // A newer search has started, so these results no longer belong on screen
            guard token == searchToken else { return }
            let known = Set(searchResults.map(\.id))
            searchNextPage = nextPage
            searchResults.append(contentsOf: records.filter { !known.contains($0.id) })
        } catch {
            guard token == searchToken else { return }
            showToast("Couldn't load more results: \(error.localizedDescription)")
            // Scrolling asks again, so pause to avoid repeating a failing request
            try? await Task.sleep(for: .seconds(3))
        }
    }

    private func fetchSearchPage(_ search: ActiveSearch, page: Int) async throws -> (records: [AssetRecord], nextPage: Int?) {
        let assets: SearchAssetsSectionDTO
        switch search {
        case .smart(var request):
            request.page = page
            assets = try await apiClient.searchSmart(request).assets
        case .metadata(var request):
            request.page = page
            assets = try await apiClient.searchMetadata(request).assets
        }
        let records = assets.items.map { AssetRecord(from: $0) }
        // The database feeds the Library, so photos other people shared must stay out of it.
        let myId = currentUser?.id ?? credentials?.userId
        try? database?.upsertAssets(records.filter { $0.ownerId == nil || myId == nil || $0.ownerId == myId })
        return (records, assets.nextPage.flatMap(Int.init))
    }

    func performSearch() async {
        resetSearchPaging()
        guard !searchQueryOrFiltersEmpty else {
            searchResults = []
            return
        }
        let token = searchToken
        isSearching = true
        defer { if token == searchToken { isSearching = false } }

        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let typeFilter: String? = searchVideosOnly ? "VIDEO" : nil
        let favFilter: Bool? = searchFavoritesOnly ? true : nil
        let pIds: [String]? = searchPersonId.map { [$0] }
        let afterStr = searchDateAfter.map { MediaFormatting.isoStandard.string(from: $0) }
        let beforeStr = searchDateBefore.map { MediaFormatting.isoStandard.string(from: $0) }

        do {
            let search: ActiveSearch
            let isRanked = searchMode == .smart && !trimmed.isEmpty
            if searchMode == .smart && !trimmed.isEmpty {
                let req = SmartSearchRequest(
                    query: trimmed,
                    page: 1,
                    size: searchPageSize,
                    withExif: true,
                    type: typeFilter,
                    isFavorite: favFilter,
                    personIds: pIds,
                    city: searchCity,
                    takenAfter: afterStr,
                    takenBefore: beforeStr
                )
                search = .smart(req)
            } else {
                var req = MetadataSearchRequest(
                    type: typeFilter,
                    isFavorite: favFilter,
                    personIds: pIds,
                    takenAfter: afterStr,
                    takenBefore: beforeStr
                )
                req.city = searchCity
                req.size = searchPageSize
                if !trimmed.isEmpty {
                    switch searchMode {
                    case .ocr:
                        req.ocr = trimmed
                    case .filename:
                        req.originalFileName = trimmed
                    case .smart:
                        req.description = trimmed
                    }
                }
                search = .metadata(req)
            }
            let (records, nextPage) = try await fetchSearchPage(search, page: 1)
            guard token == searchToken else { return }
            activeSearch = search
            searchNextPage = nextPage
            searchResultsAreRanked = isRanked
            searchResults = records
            gridBridge.jumpToY(0)
        } catch {
            guard token == searchToken else { return }
            showToast("Search failed: \(error.localizedDescription)")
        }
    }

    func clearSearch() {
        searchQuery = ""
        searchVideosOnly = false
        searchFavoritesOnly = false
        searchPersonId = nil
        searchCity = nil
        searchDateAfter = nil
        searchDateBefore = nil
        resetSearchResults()
        isSearchActive = false
    }

    // MARK: - Asset Mutations

    /// Runs one request at a time for each photo. If the server takes a while to answer, the photos are dimmed.
    private func whileWaiting<T>(
        for ids: [String], kind: AssetRequest = .removal, _ request: () async throws -> T
    ) async throws -> T {
        assetRequests[kind, default: []].formUnion(ids)
        let dimming = Task {
            try await Task.sleep(for: .milliseconds(500))
            gridBridge.dimmedAssetIds.formUnion(ids)
        }
        defer {
            dimming.cancel()
            assetRequests[kind]?.subtract(ids)
            gridBridge.dimmedAssetIds.formIntersection(Set(assetRequests.values.joined()))
        }
        return try await request()
    }

    /// Whether the server still has to answer a request that takes this photo off a page.
    func isBeingRemoved(_ id: String) -> Bool {
        assetRequests[.removal]?.contains(id) == true
    }

    /// Adds the photos to Favorites, or removes them if all of them are favorites already. Takes the photos as
    /// shown on the page, since not every page's photos are in the library.
    func toggleFavorite(_ assets: [AssetRecord]) async {
        let assets = assets.filter { assetRequests[.favorite]?.contains($0.id) != true }
        guard !assets.isEmpty else { return }
        let ids = assets.map(\.id)
        let targetFavorite = !assets.allSatisfy { assetChanges[$0.id]?.isFavorite ?? $0.isFavorite }
        do {
            try await whileWaiting(for: ids, kind: .favorite) {
                if ids.count == 1, let single = ids.first {
                    _ = try await apiClient.updateAsset(id: single, update: AssetUpdateRequest(isFavorite: targetFavorite))
                } else {
                    try await apiClient.bulkUpdateAssets(BulkAssetUpdateRequest(ids: ids, isFavorite: targetFavorite))
                }
            }
            try? database?.setAssetsFavorite(ids: ids, isFavorite: targetFavorite)
            applyLocalFavorite(ids: Set(ids), value: targetFavorite)
            if selectedSection == .favorites, !targetFavorite, !isSearchActive { selectedAssetIds.subtract(ids) }
            showToast(targetFavorite ? "Added to Favorites" : "Removed from Favorites")
        } catch {
            showToast("Favorite update failed: \(error.localizedDescription)")
        }
    }

    private func applyLocalFavorite(ids: Set<String>, value: Bool) {
        var changes = assetChanges
        for id in ids { changes[id, default: AssetChange()].isFavorite = value }
        assetChanges = changes
        for i in archivedAssets.indices where ids.contains(archivedAssets[i].id) {
            archivedAssets[i].isFavorite = value
        }
        for i in timelineAssets.indices where ids.contains(timelineAssets[i].id) {
            timelineAssets[i].isFavorite = value
        }
        for i in searchResults.indices where ids.contains(searchResults[i].id) {
            searchResults[i].isFavorite = value
        }
        for i in viewerAssets.indices where ids.contains(viewerAssets[i].id) {
            viewerAssets[i].isFavorite = value
        }
        favoriteAssets = (timelineAssets + archivedAssets)
            .filter { $0.isFavorite && !$0.isTrashed }
            .sorted { ($1.localDateTime, $0.id) < ($0.localDateTime, $1.id) }
        assetsRevision += 1
    }

    /// The photos leave every page once the server has confirmed it.
    @discardableResult
    func moveToTrash(ids: [String], force: Bool = false) async -> Bool {
        let ids = ids.filter { !isBeingRemoved($0) }
        guard !ids.isEmpty else { return false }
        let idSet = Set(ids)
        do {
            try await whileWaiting(for: ids) { try await apiClient.deleteAssets(ids: ids, force: force) }
            if force {
                try? database?.deleteAssets(ids: ids, recordTombstone: true)
            } else {
                try? database?.markAssetsTrashed(ids: ids, trashed: true)
                if isSyncing { trashedDuringSync.formUnion(idSet) }
            }
            setPlace(force ? .deleted : .trash, of: ids)
            selectedAssetIds.subtract(idSet)
            reloadFromDatabase()
            albumContentsChanged()
            searchResults.removeAll { idSet.contains($0.id) }
            removeFromViewer(idSet)
            showToast(force ? "Deleted permanently" : "Moved \(ids.count) item\(ids.count == 1 ? "" : "s") to Trash")
            return true
        } catch {
            showToast("Delete failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Shows the next photo if the open one is gone, otherwise stays on it.
    private func removeFromViewer(_ ids: Set<String>) {
        guard let current = currentViewerAsset, viewerAssets.contains(where: { ids.contains($0.id) }) else { return }
        let index = viewerAssets[..<viewerCurrentIndex].count { !ids.contains($0.id) }
        let remaining = viewerAssets.filter { !ids.contains($0.id) }
        if remaining.isEmpty {
            closeViewerImmediately()
        } else {
            viewerAssets = remaining
            viewerCurrentIndex = min(index, remaining.count - 1)
            if ids.contains(current.id), let next = currentViewerAsset { gridBridge.setHiddenAsset(next.id) }
        }
    }

    @discardableResult
    func restoreFromTrash(ids: [String]) async -> Bool {
        let ids = ids.filter { !isBeingRemoved($0) }
        guard !ids.isEmpty else { return false }
        do {
            try await whileWaiting(for: ids) { try await apiClient.restoreTrashAssets(ids: ids) }
            didRestore(ids)
            showToast("Restored \(ids.count) item\(ids.count == 1 ? "" : "s")")
            return true
        } catch {
            showToast("Restore failed: \(error.localizedDescription)")
            return false
        }
    }

    private func didRestore(_ ids: [String]) {
        try? database?.markAssetsTrashed(ids: ids, trashed: false)
        trashedDuringSync.subtract(ids)
        selectedAssetIds.subtract(ids)
        setPlace(nil, of: ids)
        reloadFromDatabase()
        albumContentsChanged()
        // The page may have loaded its photos while these were in the Trash
        for listener in pageListeners { listener.reload.yield() }
    }

    func restoreAllTrash() async {
        let ids = trashedAssets.map(\.id)
        guard !ids.contains(where: isBeingRemoved) else { return }
        do {
            try await whileWaiting(for: ids) { try await apiClient.restoreAllTrash() }
            didRestore(ids)
            await performDeltaSync()
            showToast("Restored all items from Trash")
        } catch {
            showToast("Restore all failed: \(error.localizedDescription)")
        }
    }

    func emptyTrash() async {
        let ids = trashedAssets.map(\.id)
        guard !ids.contains(where: isBeingRemoved) else { return }
        do {
            try await whileWaiting(for: ids) { try await apiClient.emptyTrash() }
            try? database?.deleteAssets(ids: ids, recordTombstone: true)
            setPlace(.deleted, of: ids)
            selectedAssetIds.subtract(ids)
            reloadFromDatabase()
            showToast("Trash emptied")
        } catch {
            showToast("Empty trash failed: \(error.localizedDescription)")
        }
    }

    /// Returns the photos the server took out of the album, which can be fewer than asked for.
    func removeFromAlbum(id: String, assetIds: [String]) async -> Set<String> {
        let ids = assetIds.filter { !isBeingRemoved($0) }
        guard !ids.isEmpty else { return [] }
        do {
            let results = try await whileWaiting(for: ids) {
                try await apiClient.removeAssetsFromAlbum(albumId: id, assetIds: ids)
            }
            let removed = Set(results.filter(\.success).map(\.id))
            selectedAssetIds.subtract(removed)
            if !removed.isEmpty { albumContentsChanged() }
            showToast(removed.count == ids.count
                ? "Removed \(ids.count) item(s)" : "Removed \(removed.count) of \(ids.count) items. Immich refused the others.")
            return removed
        } catch {
            showToast("Remove failed: \(error.localizedDescription)")
            return []
        }
    }

    func downloadOriginalWithSavePanel(asset: AssetRecord) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = asset.originalFileName ?? "\(asset.id).\(asset.isVideo ? "mp4" : "jpg")"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        await downloadOriginal(asset, to: destURL)
    }

    func downloadOriginal(_ asset: AssetRecord, to destURL: URL) async {
        let id = downloads.add([DownloadFile(size: asset.fileSizeInByte, folder: destURL.deletingLastPathComponent())])[0]
        do {
            _ = try await downloads.run(id) { [apiClient] in
                try await apiClient.downloadOriginalToFile(assetId: asset.id, destinationURL: destURL, probe: $0)
            }
            showToast("Downloaded \(destURL.lastPathComponent)", duration: 5.0, revealFileURL: destURL)
        } catch {
            showToast("Download failed: \(error.localizedDescription)")
        }
    }

    func downloadOriginalsWithFolderPanel(assets: [AssetRecord]) async {
        guard !assets.isEmpty else { return }
        if assets.count == 1, let single = assets.first {
            await downloadOriginalWithSavePanel(asset: single)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Download Here"
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }
        await downloadOriginals(assets, to: folderURL)
    }

    func downloadOriginals(_ assets: [AssetRecord], to folderURL: URL) async {
        let ids = downloads.add(assets.map { DownloadFile(size: $0.fileSizeInByte, folder: folderURL) })
        do {
            showToast("Downloading \(assets.count) originals…")
            var lastSavedURL: URL?
            let fm = FileManager.default
            for (asset, id) in zip(assets, ids) {
                let rawName = asset.originalFileName ?? "\(asset.id).\(asset.isVideo ? "mp4" : "jpg")"
                var dest = folderURL.appendingPathComponent(rawName)
                if fm.fileExists(atPath: dest.path) {
                    let ext = dest.pathExtension
                    let stem = dest.deletingPathExtension().lastPathComponent
                    dest = folderURL.appendingPathComponent("\(stem)-\(asset.id.prefix(6)).\(ext)")
                }
                lastSavedURL = try await downloads.run(id) { [apiClient, dest] in
                    try await apiClient.downloadOriginalToFile(assetId: asset.id, destinationURL: dest, probe: $0)
                }
            }
            showToast("Downloaded \(assets.count) originals", duration: 5.0, revealFileURL: lastSavedURL ?? folderURL)
        } catch {
            downloads.failWaiting(ids, error)
            showToast("Download failed: \(error.localizedDescription)")
        }
    }

    func downloadArchiveWithSavePanel(assetIds: [String]) async {
        guard !assetIds.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "immich-export-\(assetIds.count).zip"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        let sizes = archiveSizes(of: Set(assetIds))
        let id = downloads.add([DownloadFile(
            size: sizes.count == assetIds.count ? sizes.reduce(0, +) : nil, folder: destURL.deletingLastPathComponent()
        )])[0]
        if sizes.count < assetIds.count {
            Task {
                if let info = try? await apiClient.fetchDownloadInfo(assetIds: assetIds) { downloads.setExpected(id, info.totalSize) }
            }
        }
        do {
            showToast("Preparing archive…")
            _ = try await downloads.run(id) { [apiClient] in
                try await apiClient.downloadArchive(assetIds: assetIds, destinationURL: destURL, probe: $0)
            }
            showToast("Downloaded \(destURL.lastPathComponent)", duration: 5.0, revealFileURL: destURL)
        } catch {
            showToast("Archive download failed: \(error.localizedDescription)")
        }
    }

    /// Immich makes archives while sending them, without saying how large they get. Their files aren't compressed.
    private func archiveSizes(of ids: Set<String>) -> [Int64] {
        (timelineAssets + archivedAssets + trashedAssets).filter { ids.contains($0.id) }.compactMap(\.fileSizeInByte)
    }

    // MARK: - Opening from the menu bar

    private var hasMainWindow: Bool {
        NSApp.windows.contains { $0.identifier?.rawValue == "main" && $0.isVisible && !$0.isMiniaturized }
    }

    func waitForMainWindow() async {
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            if hasMainWindow { return }
        }
    }

    /// Shows the upload list, in a window that may only just be opening.
    func openUploadList() async {
        if !hasMainWindow { showUploadPopover = false }
        // The dropdown needs its toolbar button on screen
        await waitForMainWindow()
        guard photoEditor == nil else { return }
        if isViewerVisible {
            closeViewerImmediately()
            try? await Task.sleep(for: .milliseconds(150))
        }
        showUploadPopover = true
    }

    func updateAssetRecordLocally(_ record: AssetRecord) {
        // The database feeds the Library, so photos other people shared must stay out of it.
        let myId = currentUser?.id ?? credentials?.userId
        if record.ownerId == nil || myId == nil || record.ownerId == myId {
            try? database?.upsertAssets([record])
        }
        if let idx = timelineAssets.firstIndex(where: { $0.id == record.id }) {
            timelineAssets[idx] = record
        }
        if let idx = favoriteAssets.firstIndex(where: { $0.id == record.id }) {
            if record.isFavorite { favoriteAssets[idx] = record } else { favoriteAssets.remove(at: idx) }
        } else if record.isFavorite && !record.isTrashed {
            favoriteAssets.insert(record, at: 0)
        }
        if let idx = searchResults.firstIndex(where: { $0.id == record.id }) {
            searchResults[idx] = record
        }
        if let idx = viewerAssets.firstIndex(where: { $0.id == record.id }) {
            viewerAssets[idx] = record
        }
        assetsRevision += 1
    }

    // MARK: - Move to Archive, Locked Folder or Library

    /// Handler for the grid's "Move to" menu, or `nil` when the account can't change photos.
    var moveHandler: ((AssetDestination, [String]) -> Void)? {
        guard capabilities.canUpdate else { return nil }
        return { [weak self] destination, ids in
            Task { await self?.requestMove(ids: ids, to: destination) }
        }
    }

    /// Moves right away, except into the Locked Folder, which needs a PIN and a confirmation first.
    private func requestMove(ids: [String], to destination: AssetDestination) async {
        guard destination == .locked else {
            await moveAssets(ids: ids, to: destination)
            return
        }
        if let status = try? await apiClient.fetchAuthStatus(), status.pinCode == false {
            showToast("Set a PIN code in Immich's Account Settings to use the Locked Folder", duration: 5)
            return
        }
        pendingLockIds = ids
    }

    func moveAssets(ids: [String], to destination: AssetDestination) async {
        let ids = ids.filter { !isBeingRemoved($0) }
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        do {
            try await whileWaiting(for: ids) {
                try await apiClient.bulkUpdateAssets(BulkAssetUpdateRequest(ids: ids, visibility: destination.rawValue))
            }
            try? database?.setAssetsVisibility(ids: ids, visibility: destination.rawValue)
            selectedAssetIds.subtract(idSet)
            if destination == .locked {
                searchResults.removeAll { idSet.contains($0.id) }
            } else {
                for i in searchResults.indices where idSet.contains(searchResults[i].id) {
                    searchResults[i].visibility = destination.rawValue
                }
            }
            setPlace(AssetChange.Place(destination), of: ids)
            reloadFromDatabase()
            // Immich takes locked photos out of every album
            if destination == .locked { albumContentsChanged() }
            showToast("Moved \(ids.count) item\(ids.count == 1 ? "" : "s") to \(destination.title)")
            // Covers photos this Mac had no record of, such as ones coming out of the Locked Folder
            await performDeltaSync()
        } catch {
            showToast("Move failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Skipped uploads

    /// Restores the trashed photo that made an upload a duplicate.
    func restoreSkippedUpload(itemId: UUID, assetId: String) async {
        guard await restoreFromTrash(ids: [assetId]) else { return }
        uploadManager.markRestored(id: itemId)
        await performDeltaSync()
    }

    /// Goes to the Library, or the Archive if it's there, scrolls to the item and selects it.
    /// Items a filter hides from the grid open in the viewer instead.
    func showInLibrary(assetId: String) async {
        showUploadPopover = false
        if isViewerVisible { closeViewerImmediately() }
        clearSearch()
        selectedSection = .library

        if activeDisplayedGridAssets.contains(where: { $0.id == assetId }) {
            await revealInGrid(assetId: assetId, section: .library)
            return
        }

        do {
            let record = AssetRecord(from: try await apiClient.fetchAsset(id: assetId))
            if record.isTrashed {
                selectedSection = .trash
                showToast("This item is in the Trash")
            } else if record.visibility == AssetDestination.archive.rawValue {
                await refreshArchiveFromServer()
                selectedSection = .archive
                showToast("This item is in the Archive")
                await revealInGrid(assetId: assetId, section: .archive)
            } else {
                openViewer(assets: [record], selectedAssetId: assetId, sourceRect: nil)
            }
        } catch {
            showToast("Couldn't find this item: \(error.localizedDescription)")
        }
    }

    /// Selects finished uploads in the Library and scrolls to the first one shown.
    func showUploadsInLibrary(assetIds: [String]) async {
        guard let first = assetIds.first else { return }
        showUploadPopover = false
        if isViewerVisible { closeViewerImmediately() }
        clearSearch()
        selectedSection = .library

        // Fresh uploads only join the grid once a sync has fetched them
        let wanted = Set(assetIds)
        var shown: [String] = []
        for attempt in 0..<20 {
            shown = activeDisplayedGridAssets.map(\.id).filter(wanted.contains)
            if shown.count == wanted.count { break }
            if !isSyncing, attempt % 5 == 0 { await performDeltaSync() }
            try? await Task.sleep(for: .milliseconds(250))
            guard selectedSection == .library, !isSearchActive else { return }
        }
        if let target = shown.first {
            await revealInGrid(assetId: target, section: .library)
            if selectedSection == .library { selectedAssetIds = Set(shown) }
        } else {
            await showInLibrary(assetId: first)
        }
    }

    private func revealInGrid(assetId: String, section: SidebarSection) async {
        // The grid may still be appearing after the section change, which also clears the selection.
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(100))
            gridBridge.scrollAssetIntoViewIfNeeded(assetId)
            if gridBridge.rectForAsset(assetId) != nil { break }
        }
        guard selectedSection == section else { return }
        selectedAssetIds = [assetId]
    }

    // MARK: - Hero Viewer Coordination

    func openViewer(assets: [AssetRecord], selectedAssetId: String, sourceRect: CGRect?) {
        guard let index = assets.firstIndex(where: { $0.id == selectedAssetId }) else { return }
        viewerGeneration = UUID()
        viewerAssets = assets
        viewerCurrentIndex = index
        heroSourceRect = gridBridge.rectForAsset(selectedAssetId) ?? sourceRect ?? .zero
        gridBridge.setHiddenAsset(selectedAssetId)
        heroPhase = .opening
    }

    func stepViewer(by delta: Int) {
        // A swipe still finishing when the editor opens must not change the photo behind it.
        guard isViewerVisible, !viewerAssets.isEmpty, photoEditor == nil else { return }
        let next = viewerCurrentIndex + delta
        guard viewerAssets.indices.contains(next) else { return }
        viewerCurrentIndex = next
        let id = viewerAssets[next].id
        gridBridge.scrollAssetIntoViewIfNeeded(id)
        gridBridge.setHiddenAsset(id)
        if let updatedRect = gridBridge.rectForAsset(id) {
            heroSourceRect = updatedRect
        }
    }

    func dismissViewer() {
        guard heroPhase == .opening || heroPhase == .open else { return }
        if photoEditor != nil {
            cancelPhotoEdit(closingViewer: true)
            return
        }
        if let asset = currentViewerAsset {
            selectedAssetIds.remove(asset.id)
            gridBridge.scrollAssetIntoViewIfNeeded(asset.id)
            gridBridge.setHiddenAsset(asset.id)
            if let rect = gridBridge.rectForAsset(asset.id, includeSelectionZoom: false) {
                heroSourceRect = rect
            }
        }
        showInspector = false
        heroPhase = .dismissing
    }

    func closeViewerImmediately() {
        if let asset = currentViewerAsset {
            selectedAssetIds.remove(asset.id)
        }
        gridBridge.setHiddenAsset(nil)
        viewerGeneration = UUID()
        heroPhase = .closed
        photoEditor = nil
        viewerAssets = []
        viewerCurrentIndex = 0
        showInspector = false
    }

    // MARK: - Toasts

    func showToast(_ message: String, duration: TimeInterval = 3.0, revealFileURL: URL? = nil) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) {
            statusToast = message
            statusToastFileURL = revealFileURL
        }
        toastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(duration))
            if !Task.isCancelled {
                withAnimation(.easeIn(duration: 0.2)) {
                    self.statusToast = nil
                    self.statusToastFileURL = nil
                }
            }
        }
    }
}

@Observable
@MainActor
final class GridGeometryBridge {
    private final class WeakViewBox {
        weak var view: NSView?
        init(view: NSView) { self.view = view }
    }

    @ObservationIgnored weak var hostView: NSView?
    /// Flipped anchor view matching the exact coordinate space of `HeroMediaViewerOverlay`.
    @ObservationIgnored weak var overlayContainerView: NSView?
    @ObservationIgnored var rectProvider: ((String, Bool) -> CGRect?)?
    @ObservationIgnored var scrollProvider: ((String) -> Void)?
    @ObservationIgnored var jumpToYProvider: ((CGFloat) -> Void)?
    @ObservationIgnored var selectAllProvider: (() -> Void)?
    @ObservationIgnored var hiddenAssetProvider: ((String?) -> Void)?
    @ObservationIgnored var suppressMomentumProvider: (() -> Void)?
    @ObservationIgnored private var swiftUITileAnchors: [String: WeakViewBox] = [:]

    /// Observed by SwiftUI tile views (Memories, Places, etc.) to hide the active source tile during hero transitions.
    var hiddenHeroAssetId: String?

    /// Photos the server is taking a while to answer about.
    @ObservationIgnored var dimmedAssetIds: Set<String> = [] {
        didSet { if dimmedAssetIds != oldValue { dimmedAssetsProvider?() } }
    }
    @ObservationIgnored var dimmedAssetsProvider: (() -> Void)?

    func registerSwiftUITile(_ view: NSView, for assetId: String) {
        swiftUITileAnchors[assetId] = WeakViewBox(view: view)
    }

    func unregisterSwiftUITile(_ view: NSView, for assetId: String) {
        if swiftUITileAnchors[assetId]?.view === view || swiftUITileAnchors[assetId]?.view == nil {
            swiftUITileAnchors.removeValue(forKey: assetId)
        }
    }

    func rectForAsset(_ assetId: String, includeSelectionZoom: Bool = true) -> CGRect? {
        if let gridRect = rectProvider?(assetId, includeSelectionZoom) {
            return gridRect
        }
        if let tileView = swiftUITileAnchors[assetId]?.view,
           tileView.window != nil,
           let overlayView = overlayContainerView,
           overlayView.window === tileView.window {
            return tileView.convert(tileView.bounds, to: overlayView)
        }
        return nil
    }

    func scrollAssetIntoViewIfNeeded(_ assetId: String) {
        scrollProvider?(assetId)
    }

    func jumpToY(_ y: CGFloat) {
        jumpToYProvider?(y)
    }

    func selectAll() {
        selectAllProvider?()
    }

    func setHiddenAsset(_ assetId: String?) {
        hiddenHeroAssetId = assetId
        hiddenAssetProvider?(assetId)
    }

    func suppressPostDismissScrollMomentum() {
        suppressMomentumProvider?()
    }
}
