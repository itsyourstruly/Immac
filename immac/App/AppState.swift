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
    /// Shows something a sync doesn't tell about.
    let showsUnseen: Bool
    /// Shows photos of other people, whose changes the server doesn't announce.
    let showsOthers: Bool
    /// The last attempt didn't reach the server, so try again after the next sync that does.
    var needsRetry = false

    init(isAffected: @escaping (SyncChanges) -> Bool, showsUnseen: Bool, showsOthers: Bool, reload: AsyncStream<Void>.Continuation) {
        self.isAffected = isAffected
        self.showsUnseen = showsUnseen
        self.showsOthers = showsOthers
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
        case .polling: return "Connected, checking for changes"
        case .websocketConnected: return "Connected"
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
    var credentials: StoredCredentials? { didSet { accessChanged() } }
    var currentUser: UserResponseDTO?
    var capabilities: APIKeyCapabilities = .full { didSet { accessChanged() } }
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

    /// False while the app runs in the background without its window. Nothing for the window is kept or fetched then.
    var isWindowOpen = true
    @ObservationIgnored var windowMemory = WindowMemory()
    @ObservationIgnored var pageMemory = PageMemory() {
        didSet {
            let scope = currentPageScope
            // Text that was typed for another place isn't searched for here
            if !scope.isSamePlace(as: searchScope), !searchQueryOrFiltersEmpty { clearSearch() }
            searchScope = scope
        }
    }
    /// May have changed since they were loaded.
    @ObservationIgnored var staleLists: ServerLists = .exceptStacks
    @ObservationIgnored private var listLoads: [ServerLists: Task<(any Error)?, Never>] = [:]
    @ObservationIgnored private var listLoadedAt: [ServerLists: Date] = [:]
    /// False while the server doesn't let the app use the sync stream.
    @ObservationIgnored private(set) var syncsEverything = false
    /// Changes made here come back as events.
    @ObservationIgnored private var lastOwnChange = Date.distantPast
    /// Goes up when open panels should make sure that they are up to date.
    private(set) var lookAgainCount = 0
    @ObservationIgnored private var lastLook = Date.distantPast
    @ObservationIgnored private var windowOpenedAt = Date()

    // Navigation & Grid Data
    var selectedSection: SidebarSection = .library {
        didSet {
            guard selectedSection != oldValue else { return }
            // A search belongs to the page it was started on
            clearSearch()
            pageMemory = PageMemory()
        }
    }
    var expandedSidebarGroups: Set<SidebarGroup> = Set(SidebarGroup.allCases)
    var timelineAssets: [AssetRecord] = [] { didSet { libraryPage = nil } }
    var favoriteAssets: [AssetRecord] = []
    var trashedAssets: [AssetRecord] = []
    var archivedAssets: [AssetRecord] = []
    var searchResults: [AssetRecord] = []
    var expandedStackIds: Set<String> = [] { didSet { libraryPage = nil } }
    var stackPrimaryMap: [String: String] = [:] { didSet { libraryPage = nil } }
    @ObservationIgnored var viewerStart: ViewerStart?
    /// What the Library shows, kept because the window asks for it with every scrolled pixel.
    @ObservationIgnored private var libraryPage: (assets: [AssetRecord], showsImages: Bool, showsVideos: Bool)?
    /// How many photos of each stack the Library shows, without those that are gone or were moved.
    var stackCounts: [String: Int] {
        var counts: [String: Int] = [:]
        for asset in timelineAssets {
            if let stackId = asset.stackId, isCurrent(asset.id) { counts[stackId, default: 0] += 1 }
        }
        return counts
    }

    // Extended Feature Data
    /// Without ones that are being deleted.
    var albums: [AlbumDTO] {
        get { hiddenIds.isEmpty ? knownAlbums : knownAlbums.filter { !hiddenIds.contains($0.id) } }
        set { knownAlbums = newValue + knownAlbums.filter { hiddenIds.contains($0.id) } }
    }
    private var knownAlbums: [AlbumDTO] = []
    var people: [PersonDTO] = []
    /// Without ones that are being deleted.
    var tags: [TagDTO] {
        get { hiddenIds.isEmpty ? knownTags : knownTags.filter { !hiddenIds.contains($0.id) } }
        set { knownTags = newValue + knownTags.filter { hiddenIds.contains($0.id) } }
    }
    private var knownTags: [TagDTO] = []
    /// Albums, tags and shared links that are deleted, or will be once the pill is gone.
    var hiddenIds: Set<String> = []
    /// Shown by the Albums page as soon as it can.
    var albumToOpen: AlbumDTO?
    var cities: [String] = []

    // Selection & Alerts
    var selectedAssetIds: Set<String> = []
    /// The message at the bottom of the window, and what it needs. See `AppState+Pill`.
    var pill: Pill?
    @ObservationIgnored var pillTask: Task<Void, Never>?
    @ObservationIgnored var pillEnd = Date.distantPast
    @ObservationIgnored var isPillHovered = false
    @ObservationIgnored var waitingPills: [Pill] = []
    @ObservationIgnored var waitingDeletion: WaitingDeletion?
    /// Changes with the account, so that nothing from before is told or undone afterwards.
    @ObservationIgnored var accountRound = 0
    /// Undoes the last change, also after the pill is gone.
    var lastUndo: UndoStep?
    @ObservationIgnored var membershipChanges: [String: MembershipChange] = [:]
    var isAskingForPin = false
    @ObservationIgnored var pinAnswer: CheckedContinuation<String?, Never>?
    /// Goes up when a group of duplicates is back.
    var duplicatesRevision = 0
    @ObservationIgnored private var uploadsBefore: Set<String> = []
    /// Why the last sync failed, until one succeeds. Shown by the sync icon.
    private(set) var syncProblem: String?
    var isSyncing: Bool = false
    /// Uploads, syncs and server events as one activity, for the sync icon and the menu bar menu.
    private(set) var syncState = SyncActivity.State.idle
    @ObservationIgnored private var syncActivity = SyncActivity()
    @ObservationIgnored private var activityTask: Task<Void, Never>?
    @ObservationIgnored private var eventSyncTask: Task<Void, Never>?
    @ObservationIgnored private var hasWaitingEvents = false
    @ObservationIgnored private var syncPace = SyncPace()
    /// The items the "Add to Album" sheet is open for.
    var albumPicker: PickedItems? { didSet { if albumPicker == nil, oldValue != nil { pickerClosed() } } }
    var tagPicker: PickedItems? { didSet { if tagPicker == nil, oldValue != nil { pickerClosed() } } }
    var showUploadPopover: Bool = false
    /// The way back from the album or person on screen.
    var pageBack: PageBack?
    /// Goes up each time the person asks for a sync, for pages with something that a sync doesn't cover.
    private(set) var askedSyncs = 0
    var assetsRevision: Int = 0
    /// Photos waiting for the person to confirm moving them to the Locked Folder.
    var pendingLockIds: [String] = []
    /// Albums, people, tags and other pages load their own lists from the server, so changes made
    /// since then are kept here and applied by `current(_:in:)`.
    private var assetChanges: [String: AssetChange] = [:] { didSet { libraryPage = nil } }
    private var assetRequests: [AssetRequest: Set<String>] = [:]
    /// Trashed while a sync was running, which may have read their old state before that.
    @ObservationIgnored private var trashedDuringSync: Set<String> = []
    @ObservationIgnored private var pageListeners: [PageListener] = []
    /// Goes up when photos join or leave albums, so album lists load their item counts again.
    private(set) var albumContentsRevision = 0

    // Search State
    /// What is open. It stays as it is while results take the place of the page.
    private(set) var searchScope = SearchScope()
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
    /// Kept for a moment, so that changing an option doesn't ask for every album again.
    @ObservationIgnored private var idsInAnyAlbum: (ids: Set<String>, kind: SearchScope.Kind, revision: Int, loadedAt: Date)?
    @ObservationIgnored private var searchNextPage: Int?
    @ObservationIgnored private var searchRequest: Task<(records: [AssetRecord], nextPage: Int?), any Error>?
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
    var showInspector: Bool = false { didSet { hideSearchBesidesPanel() } }
    /// Set while the open photo is being edited.
    var photoEditor: PhotoEditSession? { didSet { hideSearchBesidesPanel() } }
    /// Deleted on another device while the open one had unsaved changes.
    @ObservationIgnored private var goneWhileEditing: Set<String> = []
    /// Changes when the open photo's own picture changes, so the viewer loads it again.
    var viewerContentRevision = 0
    /// While the open photo is pulled down, the page shows through behind it.
    var isViewerPulled = false
    /// The info panel and the editor share the sidebar on the right. While editing, the info panel takes the tools' place.
    var isSidePanelOpen: Bool { showInspector || photoEditor != nil }

    /// Right with the click, as the panel itself needs a moment before it moves.
    private func hideSearchBesidesPanel() {
        guard isSidePanelOpen, let window = gridBridge.overlayContainerView?.window else { return }
        SidePanelSlide.hideSearch(in: window)
    }

    // Callbacks registered by later phases (UploadManager, WebSocket, BackgroundScheduler)
    var onEnqueueUploads: (([URL]) -> Void)?
    var onOpenUploadPicker: (() -> Void)?
    var onCredentialsChanged: ((StoredCredentials?) -> Void)?
    var onSyncSettingsChanged: (() -> Void)?
    /// After a sync that brought something from another device or person. Set only while the menu bar icon is there to show it.
    @ObservationIgnored var onLibraryNews: (() -> Void)?
    /// The person asked for a sync.
    @ObservationIgnored var onSyncAsked: (() -> Void)?
    /// When that has finished, instead of `onLibraryNews`. Says whether it brought something from elsewhere.
    @ObservationIgnored var onAskedSyncDone: ((Bool) -> Void)?
    /// Until everything that belongs to the sync has finished, like the toolbar's icon.
    var isAskedSyncRunning: Bool { syncActivity.isAsked }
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

    /// Does nothing until the person turns it on.
    let finderLocation = FinderLocation()

    /// Set once the app's services run. Not used in the self-test.
    @ObservationIgnored var realtime: ImmichWebSocketClient?

    // Geometry Bridge owned by PhotoGridCollectionView
    let gridBridge = GridGeometryBridge()

    private var hasBootstrapped: Bool = false
    /// Holds the realtime connection, or waits for the server to come back.
    @ObservationIgnored private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var connectionPause: Task<Void, Never>?
    @ObservationIgnored private var reconnectDelay = ReconnectDelay()
    @ObservationIgnored private var catchUp = CatchUp()
    @ObservationIgnored private var catchUpTask: Task<Void, Never>?
    @ObservationIgnored private var syncAgainWhenDone = false
    @ObservationIgnored private var catchUpWhenDone = false
    /// The storage bar shows the figures saved from last time, or photos were added or deleted since.
    @ObservationIgnored private var isStorageStale = true
    @ObservationIgnored private var storageTask: Task<Void, Never>?
    @ObservationIgnored private var storageLoadedAt = Date.distantPast
    @ObservationIgnored private var hasFreshServerVersion = false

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
                self?.staleLists.insert(.albums)
                self?.refreshShownLists()
            }
        }
        self.uploadManager.onRunningChanged = { [weak self] isRunning, hasFailures in
            self?.tellUploads(isRunning: isRunning)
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
        searchScope = currentPageScope
    }

    var currentViewerAsset: AssetRecord? {
        guard viewerAssets.indices.contains(viewerCurrentIndex) else { return nil }
        return viewerAssets[viewerCurrentIndex]
    }

    /// What the open viewer began with. SwiftUI makes its view anew whenever the window changes, and only the first counts.
    struct ViewerStart {
        let images: ViewerImages
        let image: NSImage?
        let quality: Int
    }

    var isViewerVisible: Bool {
        heroPhase != .closed
    }

    var activeDisplayedGridAssets: [AssetRecord] {
        if isShowingResults {
            return switch searchScope.kind {
            case .trash: current(searchResults, in: [.trash])
            case .archive: current(searchResults, in: [.archive])
            case .favorites: current(searchResults).filter(\.isFavorite)
            default: current(searchResults)
            }
        }
        switch selectedSection {
        case .library:
            return libraryPageAssets
        case .favorites:
            return applyMediaTypeVisibilityFilter(current(favoriteAssets))
        case .archive:
            return current(archivedAssets, in: [.archive])
        case .trash:
            return current(trashedAssets, in: [.trash])
        default:
            return libraryPageAssets
        }
    }

    private var libraryPageAssets: [AssetRecord] {
        // Reading them also makes a view that shows the list follow them
        let all = timelineAssets, changes = assetChanges, expanded = expandedStackIds, covers = stackPrimaryMap
        let showsImages = settings.showImagesInLibrary, showsVideos = settings.showVideosInLibrary
        if let page = libraryPage, page.showsImages == showsImages, page.showsVideos == showsVideos { return page.assets }
        _ = (changes, expanded, covers)
        let assets = applyMediaTypeVisibilityFilter(filterCollapsedStacks(current(all)))
        libraryPage = (assets, showsImages, showsVideos)
        return assets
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

    func isFavorite(_ asset: AssetRecord) -> Bool { assetChanges[asset.id]?.isFavorite ?? asset.isFavorite }

    /// Whether a photo is still outside the Trash and the Locked Folder, as far as this app knows.
    func isCurrent(_ id: String) -> Bool {
        guard let place = assetChanges[id]?.place else { return true }
        return place == .library || place == .archive
    }

    func place(of id: String) -> AssetChange.Place? { assetChanges[id]?.place }

    /// For changes made here, which open pages otherwise take for ones they have already.
    func tellPages(updated ids: Set<String>) {
        var changes = SyncChanges()
        changes.updated = ids
        changes.hasDetails = true
        for listener in pageListeners where listener.isAffected(changes) { listener.reload.yield() }
    }

    /// Tells how many files were uploaded once all of them are.
    private func tellUploads(isRunning: Bool) {
        let finished = Set(uploadManager.items.filter { $0.status == .completed }.compactMap(\.uploadedAssetId))
        guard !isRunning else { return uploadsBefore = finished }
        let new = finished.subtracting(uploadsBefore)
        guard isWindowOpen, !new.isEmpty else { return }
        showToast("Uploaded \(new.count)", icon: "arrow.up.circle", actions: [showPhotoAction(new.sorted())], waits: true)
    }

    /// With an album, an open page of it loads its photos again.
    func albumContentsChanged(in albumId: String? = nil) {
        staleLists.insert(.albums)
        albumContentsRevision += 1
        guard let albumId else { return }
        var changes = SyncChanges()
        changes.albums = [albumId]
        for listener in pageListeners where listener.isAffected(changes) { listener.reload.yield() }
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

    /// Search results take the place of the page. The People page only filters its list by name.
    var isShowingResults: Bool { isSearchActive && !searchQueryOrFiltersEmpty && searchScope.kind != .people }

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
        // Without a copy where there is nothing to leave out
        guard counts.contains(where: { $1 > 1 && !expandedStackIds.contains($0) }) else { return assets }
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
        serverVersion = settings.lastServerVersion
        reloadFromDatabase()
        credentials = stored
        catchUp.owe(at: Date())
        keepConnected(verifying: true)
    }

    /// Checks the saved sign-in if needed, then holds the realtime connection. While the server can't be reached,
    /// which is common just after the Mac wakes or joins a network, it keeps trying with longer and longer pauses.
    private func keepConnected(verifying: Bool, afterPause: Bool = false) {
        connectionTask?.cancel()
        reconnectDelay.reset()
        connectionTask = Task {
            var isVerified = !verifying
            if afterPause { await pauseBeforeReconnecting() }
            while !Task.isCancelled, let stored = credentials {
                do {
                    if !isVerified {
                        try await verifySession(stored)
                    } else if let error = await serverError() {
                        throw error
                    }
                    guard !Task.isCancelled else { return }
                } catch {
                    guard !Task.isCancelled else { return }
                    isTryingServerAgain = false
                    if !isVerified, case ImmichAPIError.unauthorized = error {
                        await signInWasRejected()
                        return
                    }
                    serverProblem = ServerProblem(error)
                    connectionMode = .disconnected
                    await pauseBeforeReconnecting()
                    continue
                }

                isTryingServerAgain = false
                if connectionMode == .disconnected {
                    connectionMode = .polling
                    if settings.catchUpAutomatically { _ = catchUp.ask(at: Date()) }
                }
                if !isVerified {
                    isVerified = true
                    onCredentialsChanged?(stored)
                    Task { await refreshStorageIfStale() }
                }
                guard usesRealtime, let realtime else {
                    connectionTask = nil
                    if catchUp.isOwed { catchUpSoon(after: 0) }
                    return
                }
                // Usually connects at once and syncs then, so that no change slips in between
                if catchUp.isOwed { catchUpSoon(after: 2) }
                let start = ContinuousClock.now
                await realtime.run()
                guard !Task.isCancelled else { return }
                catchUp.disconnected()
                if connectionMode == .websocketConnected { connectionMode = .polling }
                if ContinuousClock.now - start > .seconds(30) {
                    reconnectDelay.reset()
                } else if usesRealtime {
                    await pauseBeforeReconnecting()
                }
            }
        }
    }

    private var usesRealtime: Bool { realtime != nil && settings.realtimeWebSocketEnabled && capabilities.canFollowChanges }

    private func pauseBeforeReconnecting() async {
        let delay = reconnectDelay.take()
        let pause = Task { _ = try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(delay / 10)) }
        connectionPause = pause
        await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
    }

    private func signInWasRejected() async {
        stopConnection()
        try? KeychainManager.shared.delete()
        await apiClient.setCredentials(nil)
        credentials = nil
        isRejectedByServer = true
        onCredentialsChanged?(nil)
    }

    private func stopConnection() {
        connectionTask?.cancel()
        connectionTask = nil
        catchUpTask?.cancel()
        catchUpTask = nil
        catchUp = CatchUp()
    }

    /// Starts or ends the realtime connection, to match the settings and sign-in.
    func updateRealtime() {
        guard credentials != nil else { return }
        if usesRealtime {
            if connectionTask == nil { keepConnected(verifying: false) }
        } else {
            Task { await realtime?.close() }
            if connectionMode == .websocketConnected { connectionMode = .polling }
        }
    }

    /// Checks the sign-in and connects without waiting for the next attempt. If the server
    /// no longer accepts the sign-in, this leads to the sign-in page.
    func tryServerAgain() {
        guard credentials != nil else { return }
        isTryingServerAgain = true
        catchUp.owe(at: Date())
        keepConnected(verifying: true)
    }

    private func verifySession(_ stored: StoredCredentials) async throws {
        switch stored.authMode {
        case .sessionToken:
            // Also tells whether the server still accepts the sign-in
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

    /// Finds out whether the server can be reached. If not, keeps trying with longer and longer pauses until it can.
    func checkServer() async {
        guard credentials != nil, connectionMode != .disconnected, let error = await serverError() else { return }
        guard credentials != nil, connectionMode == .polling else {
            // The realtime connection may be dead without knowing it
            _ = await realtime?.check()
            return
        }
        serverProblem = ServerProblem(error)
        connectionMode = .disconnected
        if connectionTask == nil { keepConnected(verifying: false, afterPause: true) }
    }

    /// What keeps the app from reaching the server, or `nil` if it answers.
    private func serverError() async -> (any Error)? {
        do {
            updateServerVersion(try await apiClient.fetchServerAbout().version)
            return nil
        } catch ImmichAPIError.httpError(let status, let message) where status >= 500 {
            // The proxy in front of it answers, but the server doesn't
            return ImmichAPIError.httpError(statusCode: status, message: message)
        } catch {
            if case ImmichAPIError.unreachable = error { return error }
            return nil
        }
    }

    // MARK: Catching up

    /// A new connection only reports what happens from now on, so fetch what was missed before.
    func realtimeConnected() {
        guard credentials != nil else { return }
        connectionMode = .websocketConnected
        catchUp.connected(at: Date())
        if settings.catchUpAutomatically { _ = catchUp.ask(at: Date()) }
        if catchUp.isOwed { catchUpSoon(after: 0.3) }
    }

    /// Reconnects without waiting, and catches up after the Mac was asleep, locked or without a network.
    func systemChanged(_ event: SystemEvents.Event) {
        guard credentials != nil, event != .volumesChanged else { return }
        reconnectDelay.reset()
        connectionPause?.cancel()
        // Whatever ended the realtime connection leads to a sync when it is back
        let needsSync = settings.catchUpAutomatically && (event != .networkChanged || !usesRealtime) && catchUp.ask(at: Date())
        Task {
            let isConnected = await realtime?.check() ?? false
            if needsSync { catchUpSoon(after: !usesRealtime ? 2 : isConnected ? 0.5 : 5) }
        }
    }

    /// Syncs once for everything that asked for it until then.
    private func catchUpSoon(after delay: TimeInterval) {
        catchUpTask?.cancel()
        catchUpTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            // While the server is lost, this waits until it is back
            guard !Task.isCancelled, catchUp.isOwed, !(isSyncing && catchUp.isBeingFetched),
                  credentials != nil, connectionMode != .disconnected, !isRejectedByServer else { return }
            catchUpTask = nil
            await performDeltaSync(isCatchUp: true)
        }
    }

    func handleAuthenticated(
        credentials: StoredCredentials,
        user: UserResponseDTO,
        capabilities: APIKeyCapabilities,
        storage: StorageSummary?
    ) async {
        stopConnection()
        isRejectedByServer = false
        isTryingServerAgain = false
        await apiClient.setCredentials(credentials)
        await syncEngine?.signInChanged()
        self.credentials = credentials
        self.currentUser = user
        self.capabilities = capabilities
        if let storage { updateStorage(storage) }
        isStorageStale = storage == nil
        self.connectionMode = .polling
        onCredentialsChanged?(credentials)
        reloadFromDatabase()
        await refreshStorageIfStale()
        await performDeltaSync(isCatchUp: true)
    }

    func signOut() async {
        dropPill()
        stopConnection()
        isRejectedByServer = false
        isTryingServerAgain = false
        eventSyncTask?.cancel()
        eventSyncTask = nil
        hasWaitingEvents = false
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
        settings.lastServerVersion = nil
        serverVersion = nil
        hasFreshServerVersion = false
        storageTask?.cancel()
        storageTask = nil
        isStorageStale = true
        storageLoadedAt = .distantPast
        staleLists = .exceptStacks
        clearLists()
        assetChanges = [:]
        clearSearch()
        // Something may have finished meanwhile
        dropPill()
        syncProblem = nil
        idsInAnyAlbum = nil
        pageMemory = PageMemory()
        selectedAssetIds = []
        albums = []
        people = []
        tags = []
        cities = []
        closeViewerImmediately()
        connectionMode = .disconnected
        onCredentialsChanged?(nil)
    }

    /// Matches the location in Finder to the setting and the sign-in.
    func updateFinderLocation() {
        guard settings.showInFinder else { return finderLocation.update(nil) }
        guard let credentials else {
            // A sign-in that ran out leaves the location waiting for the next one, and only signing out removes it
            if !isRejectedByServer { finderLocation.update(nil) }
            return
        }
        var known = credentials
        known.userId = known.userId ?? currentUser?.id
        let deletes = settings.allowDeletionInFinder
        finderLocation.update(FinderAccount(credentials: known, deviceId: settings.deviceId, abilities: FinderAbilities(
            canUpload: capabilities.canUpload, canAddToAlbums: capabilities.canAddToAlbums, canTrash: deletes && capabilities.canDelete,
            canRemoveFromAlbums: deletes && capabilities.can("albumAsset.delete"), canUnfavorite: deletes && capabilities.canUpdate,
            folders: settings.finderFolders
        )))
    }

    /// Asks for the storage figures once uploads and deletions have settled, and once for all of them.
    func storageChanged() {
        isStorageStale = true
        guard isWindowOpen, storageTask == nil else { return }
        storageTask = Task {
            // The server also needs a moment to delete files
            for _ in 0..<6 {
                try? await Task.sleep(for: .seconds(10), tolerance: .seconds(1))
                guard !Task.isCancelled else { return }
                if !uploadManager.isProcessing { break }
            }
            storageTask = nil
            await refreshStorageIfStale()
        }
    }

    /// Without the window nobody sees the figures, so they wait for it.
    func refreshStorageIfStale() async {
        guard isStorageStale, isWindowOpen, !isLoadingStorage, credentials != nil else { return }
        isStorageStale = false
        isLoadingStorage = true
        defer { isLoadingStorage = false }
        do {
            // An account with a limit of its own shows that instead of the server's disk
            if currentUser == nil || StorageSummary.quota(of: currentUser) != nil { currentUser = try await apiClient.fetchCurrentUser() }
            if let quota = StorageSummary.quota(of: currentUser) {
                updateStorage(quota)
            } else {
                updateStorage(StorageSummary.fromServer(try await apiClient.fetchServerStorage()))
            }
        } catch {
            isStorageStale = true
        }
    }

    /// For the places that show the version. Connecting again after the server was gone also brings it.
    func loadServerVersion() async {
        guard credentials != nil, connectionMode != .disconnected, !hasFreshServerVersion,
              let about = try? await apiClient.fetchServerAbout() else { return }
        updateServerVersion(about.version)
    }

    private func updateServerVersion(_ version: String?) {
        hasFreshServerVersion = true
        if serverVersion != version { serverVersion = version }
        if settings.lastServerVersion != version { settings.lastServerVersion = version }
    }

    private func updateStorage(_ summary: StorageSummary) {
        storageSummary = summary
        settings.lastStorageSummary = summary
        storageLoadedAt = Date()
    }

    // MARK: Sync activity

    /// For Sync Now, which always shows that it did something.
    func syncNow() async {
        guard credentials != nil else { return }
        askedSyncs += 1
        onSyncAsked?()
        noteActivity { $0.syncAsked(at: $1) }
        await performDeltaSync(isCatchUp: true, isAskedFor: true)
    }

    /// The server reported a change. Several in a row are fetched together: the first ones right away,
    /// and those that keep coming with a pause in between.
    func serverChanged() {
        guard credentials != nil else { return }
        noteActivity { $0.eventArrived(at: $1) }
        hasWaitingEvents = true
        if eventSyncTask == nil { scheduleEventSync() }
    }

    private func scheduleEventSync() {
        eventSyncTask?.cancel()
        eventSyncTask = nil
        // A running sync may already have read past the change, so this comes again when that ends
        guard hasWaitingEvents, !isSyncing else { return }
        let wait = syncPace.wait(at: Date(), isInHurry: isWindowOpen && !uploadManager.isProcessing, lastOwnChange: lastOwnChange)
        eventSyncTask = Task {
            try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(wait / 10))
            guard !Task.isCancelled else { return }
            eventSyncTask = nil
            await performDeltaSync(forEvents: true)
        }
    }

    private func noteActivity(_ change: (inout SyncActivity, Date) -> Void) {
        change(&syncActivity, Date())
        followActivity()
    }

    private func followActivity() {
        if syncState != syncActivity.state { syncState = syncActivity.state }
        if let outcome = syncActivity.takeOutcome() {
            if outcome.isAsked { onAskedSyncDone?(outcome.hasNews) } else { onLibraryNews?() }
        }
        activityTask?.cancel()
        guard let next = syncActivity.nextCheck else { return activityTask = nil }
        activityTask = Task {
            try? await Task.sleep(for: .seconds(max(next.timeIntervalSinceNow, 0.01)))
            guard !Task.isCancelled else { return }
            noteActivity { $0.advance(to: $1) }
        }
    }

    /// `forEvents` is for a sync that only follows what the server reported, `isCatchUp` for one after which nothing
    /// from the time before may be missing. Without a window it takes its time, unless someone asked for it.
    func performDeltaSync(
        reset: Bool = false, forEvents: Bool = false, isCatchUp: Bool = false, isAskedFor: Bool = false
    ) async {
        guard credentials != nil, let syncEngine else { return }
        guard !isSyncing else {
            // Something changed during a sync that may already have read past it, so sync once more afterwards
            syncAgainWhenDone = true
            if isCatchUp { catchUpWhenDone = true }
            return
        }
        let start = Date(), hadEvents = hasWaitingEvents
        hasWaitingEvents = false
        eventSyncTask?.cancel()
        eventSyncTask = nil
        catchUp.syncStarted(at: start)
        isSyncing = true
        var hasSucceeded = false, hasNews = false, isNews = false
        noteActivity { $0.syncStarted(at: $1) }
        defer {
            isSyncing = false
            catchUp.syncEnded(startedAt: start, succeeded: hasSucceeded)
            if hadEvents { syncPace.syncEnded(at: Date()) }
            noteActivity { $0.syncEnded(succeeded: hasSucceeded, hasNews: hasNews, isFromElsewhere: isNews, at: $1) }
            trashedDuringSync = []
            if syncAgainWhenDone {
                syncAgainWhenDone = false
                let isCatchUp = catchUpWhenDone
                catchUpWhenDone = false
                Task { await performDeltaSync(isCatchUp: isCatchUp) }
            } else {
                scheduleEventSync()
            }
        }

        let looksForNews = onLibraryNews != nil
        do {
            let result = if isWindowOpen || isAskedFor {
                try await syncEngine.performSync(reset: reset, lookingForNews: looksForNews)
            } else {
                try await atLowPriority { try await syncEngine.performSync(reset: reset, lookingForNews: looksForNews) }
            }
            settings.lastSyncedAt = result.syncedAt
            isRejectedByServer = false
            syncProblem = nil
            hasSucceeded = true
            hasNews = !result.changes.isEmpty
            if hasNews || isCatchUp { finderLocation.libraryChanged() }
            isNews = result.isNews
            let hasNewRows = result.changes.hasNewRows || result.changes.isUnknown || !trashedDuringSync.isEmpty
            if !trashedDuringSync.isEmpty { try? database?.markAssetsTrashed(ids: Array(trashedDuringSync), trashed: true) }
            syncsEverything = !result.usedFallback
            staleLists.formUnion(.affected(by: result.changes))
            if isCatchUp { staleLists.formUnion(.unseenBySync) }
            // Then the sync says little about what changed
            if result.usedFallback, !forEvents || result.changes.isUnknown { staleLists.formUnion([.exceptStacks, .stacks]) }
            if result.changes.changesStorage { storageChanged() }
            guard isWindowOpen else {
                // Nobody is looking, so the rest waits for the window
                followChanges(result.changes)
                return
            }
            apply(result.changes, reloading: hasNewRows)
            if forEvents { staleLists.insert(.tags) }
            refreshShownLists()
            if forEvents || isCatchUp { lookAgain() }
            // Others may use the same disk
            if isCatchUp, Date().timeIntervalSince(storageLoadedAt) > 3600 {
                isStorageStale = true
                Task { await refreshStorageIfStale() }
            }
        } catch {
            // One that was still running at sign-out doesn't matter anymore
            if credentials != nil { syncProblem = error.localizedDescription }
            if case ImmichAPIError.unauthorized = error { isRejectedByServer = true } else { Task { await checkServer() } }
        }
    }

    func reloadFromDatabase() {
        guard isWindowOpen, let db = database else { return }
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
        followSyncedChanges(in: timelineAssets)
        followSyncedChanges(in: archivedAssets)
        assetsRevision += 1
    }

    /// Like `reloadFromDatabase`, for when only these photos and stacks are different.
    func updateFromDatabase(_ ids: Set<String>, stacks: Set<String> = []) {
        guard isWindowOpen, let database else { return }
        guard ids.count <= SyncChanges.mostRows, let records = try? database.fetchAssets(ids: ids),
              let covers = try? database.fetchStackCovers(ids: stacks) else { return reloadFromDatabase() }
        func update(_ list: ReferenceWritableKeyPath<AppState, [AssetRecord]>, _ belongs: (AssetRecord) -> Bool) {
            if let updated = LibraryList.updated(self[keyPath: list], replacing: ids, with: records.filter(belongs)) { self[keyPath: list] = updated }
        }
        update(\.timelineAssets) { !$0.isTrashed && $0.visibility.lowercased() == "timeline" }
        update(\.favoriteAssets) { !$0.isTrashed && $0.isFavorite && !["locked", "hidden"].contains($0.visibility.lowercased()) }
        update(\.archivedAssets) { !$0.isTrashed && $0.visibility.lowercased() == "archive" }
        update(\.trashedAssets) { $0.isTrashed && $0.visibility.lowercased() != "hidden" }
        if !stacks.isEmpty {
            var map = stackPrimaryMap
            for id in stacks { map[id] = covers[id] }
            if map != stackPrimaryMap { stackPrimaryMap = map }
        }
        followSyncedChanges(in: records)
        assetsRevision += 1
    }

    /// A photo changed here may since have been restored, moved or marked as favorite on another device.
    private func followSyncedChanges(in assets: [AssetRecord]) {
        guard !assetChanges.isEmpty else { return }
        var changes = assetChanges
        for asset in assets where changes[asset.id] != nil && !asset.isTrashed {
            switch asset.visibility.lowercased() {
            case "timeline": changes[asset.id] = AssetChange(place: .library, isFavorite: asset.isFavorite)
            case "archive": changes[asset.id] = AssetChange(place: .archive, isFavorite: asset.isFavorite)
            default: break
            }
        }
        if changes != assetChanges { assetChanges = changes }
    }

    private func followChanges(_ changes: SyncChanges) {
        var updated = assetChanges
        for (id, change) in changes.assets where !trashedDuringSync.contains(id) { updated[id] = change }
        for id in changes.othersUpdated where updated[id]?.place == .trash { updated[id]?.place = nil }
        if updated != assetChanges { assetChanges = updated }
    }

    func clearLists() {
        timelineAssets = []
        favoriteAssets = []
        trashedAssets = []
        archivedAssets = []
    }

    /// Fetches what waited for the window.
    func windowContentsOpened() {
        windowOpenedAt = Date()
        // Changes that were in no hurry are now
        if hasWaitingEvents { scheduleEventSync() }
        refreshShownLists()
        if Date().timeIntervalSince(storageLoadedAt) > 3600 { isStorageStale = true }
        Task { await refreshStorageIfStale() }
    }

    /// Brings every page up to date with what a sync found: gone photos leave at once, and an open page
    /// that loads its own list loads it again if this concerns it.
    private func apply(_ changes: SyncChanges, reloading hasNewRows: Bool) {
        followChanges(changes)
        // Without details, what the server no longer lists is found by comparing
        let known = changes.isUnknown && isViewerVisible ? libraryIds : []
        defer {
            var gone = Set(changes.assets.keys).union(trashedDuringSync).filter(isGoneFromViewer)
            if !known.isEmpty { gone.formUnion(known.subtracting(libraryIds)) }
            leaveInViewer(gone)
        }
        if hasNewRows {
            if let rows = changes.rows, !changes.isUnknown {
                updateFromDatabase(rows.assets.union(trashedDuringSync), stacks: rows.stacks)
            } else {
                reloadFromDatabase()
            }
        }

        let shownPlaces: Set<AssetChange.Place> = switch isSearchActive && ![.archive, .trash].contains(selectedSection) ? .favorites : selectedSection {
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
    /// `load` gets `true` when it should do so without showing progress. With `showsUnseen`, it also runs after each sync
    /// for something the server reported, and when the app becomes active again. With `showsOthers`, changes to other
    /// people's photos are looked for when the app becomes active, and with every sync.
    func loadAndFollow(
        showsUnseen: Bool = false, showsOthers: Bool = false,
        isAffected: @escaping (SyncChanges) -> Bool, load: (_ isQuiet: Bool) async throws -> Void
    ) async {
        // Changes that arrive while a load is running add up to a single one afterwards
        let (reloads, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let listener = PageListener(isAffected: isAffected, showsUnseen: showsUnseen, showsOthers: showsOthers, reload: continuation)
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

    // MARK: Lists from the server

    /// The lists on screen right now. The others are loaded when they are opened.
    private var shownLists: ServerLists {
        guard isWindowOpen else { return [] }
        var shown: ServerLists = .stacks
        switch selectedSection {
        case .albums: shown.insert(.albums)
        case .people: shown.insert(.people)
        case .tags: shown.insert(.tags)
        default: break
        }
        if albumPicker != nil { shown.insert(.albums) }
        if tagPicker != nil { shown.insert(.tags) }
        if isSearchActive { shown.formUnion([.people, .places]) }
        return shown
    }

    /// Loads the lists on screen that may have changed since they were loaded.
    func refreshShownLists() {
        for list in ServerLists.each where staleLists.contains(list) && shownLists.contains(list) {
            Task { await loadList(list) }
        }
    }

    /// Refreshes what is on screen and could be out of date without a sync noticing, such as tags.
    func becameActive() {
        guard isWindowOpen, credentials != nil, connectionMode != .disconnected,
              Date().timeIntervalSince(max(lastLook, windowOpenedAt)) > 3 else { return }
        staleLists.formUnion(.unseenBySync)
        refreshShownLists()
        lookAgain()
        if syncsEverything, pageListeners.contains(where: \.showsOthers) { Task { await performDeltaSync() } }
    }

    func lookAgain() {
        lastLook = Date()
        lookAgainCount += 1
        for listener in pageListeners where listener.showsUnseen || (listener.showsOthers && !syncsEverything) { listener.reload.yield() }
    }

    /// For a page that shows a list. What is known is shown at once, and is asked for again if it may have changed.
    func openList(_ list: ServerLists) async {
        let isKnown = !staleLists.contains(list) && connectionMode == .websocketConnected && syncsEverything
            && Date().timeIntervalSince(listLoadedAt[list] ?? .distantPast) < 300
        if !isKnown { await loadList(list) }
    }

    /// Asked for again while it loads, a list is loaded once more afterwards. Returns what went wrong.
    @discardableResult
    func loadList(_ list: ServerLists) async -> (any Error)? {
        staleLists.insert(list)
        if let running = listLoads[list] { return await running.value }
        let load = Task { () -> (any Error)? in
            var problem: (any Error)?
            while staleLists.contains(list) {
                staleLists.remove(list)
                do {
                    try await fetchList(list)
                    listLoadedAt[list] = Date()
                } catch {
                    staleLists.insert(list)
                    problem = error
                    break
                }
            }
            listLoads[list] = nil
            return problem
        }
        listLoads[list] = load
        return await load.value
    }

    private func fetchList(_ list: ServerLists) async throws {
        switch list {
        case .albums: knownAlbums = try await apiClient.fetchAlbums()
        case .people: people = try await apiClient.fetchPeople()
        case .tags: knownTags = try await apiClient.fetchTags()
        case .places: cities = try await apiClient.fetchSearchCities()
        default:
            let stacks = try await apiClient.fetchStacks()
            stackPrimaryMap = Dictionary(stacks.map { ($0.id, $0.primaryAssetId) }) { $1 }
            try? database?.upsertStacks(stacks.map { StackRecord(id: $0.id, ownerId: nil, primaryAssetId: $0.primaryAssetId) })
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
            showToast("Couldn't load Trash: \(error.localizedDescription)", waits: true)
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
            showToast("Couldn't load Archive: \(error.localizedDescription)", waits: true)
        }
    }

    // MARK: - Search

    /// The running search, kept so later pages repeat exactly the same question.
    private struct ActiveSearch {
        enum Request {
            case smart(SmartSearchRequest)
            case metadata(MetadataSearchRequest)
        }

        var request: Request
        /// Only these may show, where the server can't narrow the search down by itself.
        var ids: Set<String>?
    }

    private func resetSearchPaging() {
        searchToken = UUID()
        searchRequest?.cancel()
        searchRequest = nil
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
        guard let search = activeSearch, !isLoadingMoreResults else { return }
        let token = searchToken
        isLoadingMoreResults = true
        defer { isLoadingMoreResults = false }
        do {
            var known = Set(searchResults.map(\.id))
            let enough = known.count + searchPageSize / 3
            // A page can have little or nothing left once it is narrowed down
            while known.count < enough, let page = searchNextPage {
                let (records, nextPage) = try await fetchSearchPage(search, page: page)
                // A newer search has started, so these results no longer belong on screen
                guard token == searchToken else { return }
                searchNextPage = nextPage
                searchResults.append(contentsOf: records.filter { known.insert($0.id).inserted })
            }
        } catch {
            guard token == searchToken else { return }
            showToast("Couldn't load more results: \(error.localizedDescription)", waits: true)
            // Scrolling asks again, so pause to avoid repeating a failing request
            try? await Task.sleep(for: .seconds(3))
        }
    }

    private func fetchSearchPage(_ search: ActiveSearch, page: Int) async throws -> (records: [AssetRecord], nextPage: Int?) {
        let assets: SearchAssetsSectionDTO
        switch search.request {
        case .smart(var request):
            request.page = page
            assets = try await apiClient.searchSmart(request).assets
        case .metadata(var request):
            request.page = page
            assets = try await apiClient.searchMetadata(request).assets
        }
        // While the Locked Folder is open, Immich also finds what is in it
        let records = assets.items.map { AssetRecord(from: $0) }
            .filter { $0.visibility != AssetDestination.locked.rawValue && search.ids?.contains($0.id) != false }
        // The database feeds the Library, so photos other people shared must stay out of it.
        let myId = currentUser?.id ?? credentials?.userId
        try? database?.upsertAssets(records.filter { $0.ownerId == nil || myId == nil || $0.ownerId == myId })
        return (records, assets.nextPage.flatMap(Int.init))
    }

    func performSearch() async {
        let scope = searchScope
        guard scope.kind != .people else { return }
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
        let favFilter: Bool? = searchFavoritesOnly || scope.kind == .favorites ? true : nil
        // Immich looks for photos with all of them
        let people = Set([searchPersonId, scope.kind == .person ? scope.id : nil].compactMap(\.self))
        let pIds: [String]? = people.isEmpty ? nil : Array(people)
        let albumIds = scope.kind == .album ? scope.id.map { [$0] } : nil
        let tagIds = scope.kind == .tag ? scope.id.map { [$0] } : nil
        let visibility = scope.kind == .archive ? AssetDestination.archive.rawValue : nil
        // Any date, as it is what makes Immich search the Trash and nothing else
        let trashedAfter = scope.kind == .trash ? "1970-01-01T00:00:00.000Z" : nil
        let isInAnyAlbum = scope.kind == .albums || scope.kind == .shared
        let pageSize = isInAnyAlbum ? 500 : searchPageSize
        let afterStr = searchDateAfter.map { MediaFormatting.isoStandard.string(from: $0) }
        let beforeStr = searchDateBefore.map { MediaFormatting.isoStandard.string(from: $0) }

        do {
            let query: ActiveSearch.Request
            let isRanked = searchMode == .smart && !trimmed.isEmpty
            if searchMode == .smart && !trimmed.isEmpty {
                let req = SmartSearchRequest(
                    query: trimmed,
                    page: 1,
                    size: pageSize,
                    withExif: true,
                    type: typeFilter,
                    isFavorite: favFilter,
                    personIds: pIds,
                    tagIds: tagIds,
                    albumIds: albumIds,
                    city: searchCity,
                    takenAfter: afterStr,
                    takenBefore: beforeStr,
                    trashedAfter: trashedAfter,
                    visibility: visibility
                )
                query = .smart(req)
            } else {
                var req = MetadataSearchRequest(
                    type: typeFilter,
                    isFavorite: favFilter,
                    personIds: pIds,
                    tagIds: tagIds,
                    albumIds: albumIds,
                    takenAfter: afterStr,
                    takenBefore: beforeStr,
                    trashedAfter: trashedAfter,
                    visibility: visibility
                )
                req.city = searchCity
                req.size = pageSize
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
                query = .metadata(req)
            }
            var search = ActiveSearch(request: query)
            if isInAnyAlbum {
                if let known = idsInAnyAlbum, known.kind == scope.kind, known.revision == albumContentsRevision, known.loadedAt.timeIntervalSinceNow > -60 {
                    search.ids = known.ids
                } else {
                    let revision = albumContentsRevision
                    let ids = try await idsInAlbums(shared: scope.kind == .shared)
                    guard token == searchToken else { return }
                    idsInAnyAlbum = (ids, scope.kind, revision, Date())
                    search.ids = ids
                }
            }
            let request = Task { [search] in try await fetchSearchPage(search, page: 1) }
            searchRequest = request
            let (records, nextPage) = try await request.value
            guard token == searchToken else { return }
            activeSearch = search
            searchNextPage = nextPage
            searchResultsAreRanked = isRanked
            searchResults = records
            gridBridge.jumpToY(0)
            if search.ids != nil, records.count < searchPageSize { await loadMoreSearchResults() }
        } catch {
            guard token == searchToken else { return }
            showToast("Couldn't search: \(error.localizedDescription)", waits: true)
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
        defer { lastOwnChange = Date() }
        lastOwnChange = Date()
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
        // A mixed selection has some that stay as they are
        let changed = assets.filter { (assetChanges[$0.id]?.isFavorite ?? $0.isFavorite) != targetFavorite }.map(\.id)
        do {
            try await setFavorite(ids, targetFavorite)
            let what = ids.count == 1 ? "" : " \(changed.count)"
            showToast(
                targetFavorite ? "Added\(what) to Favorites" : "Removed\(what) from Favorites",
                icon: targetFavorite ? "heart.fill" : "heart.slash",
                undo: UndoStep(title: targetFavorite ? "Add to Favorites" : "Remove from Favorites") { [self] in
                    let ids = changed.filter { (assetChanges[$0]?.isFavorite ?? targetFavorite) == targetFavorite }
                    let done = try await Self.withoutRefused(ids) { try await setFavorite($0, !targetFavorite) }
                    return try Self.undone(done.count, of: changed.count) {
                        targetFavorite ? "Removed \($0) from Favorites" : "Brought \($0) back to favorites"
                    }
                }
            )
        } catch {
            showToast("Couldn't update favorites: \(error.localizedDescription)", actions: [.tryAgain { await self.toggleFavorite(assets) }])
        }
    }

    private func setFavorite(_ ids: [String], _ isFavorite: Bool) async throws {
        try await whileWaiting(for: ids, kind: .favorite) {
            if ids.count == 1, let single = ids.first {
                _ = try await apiClient.updateAsset(id: single, update: AssetUpdateRequest(isFavorite: isFavorite))
            } else {
                try await apiClient.bulkUpdateAssets(BulkAssetUpdateRequest(ids: ids, isFavorite: isFavorite))
            }
        }
        try? database?.setAssetsFavorite(ids: ids, isFavorite: isFavorite)
        applyLocalFavorite(ids: Set(ids), value: isFavorite)
        if selectedSection == .favorites, !isFavorite { selectedAssetIds.subtract(ids) }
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
    /// - Parameters:
    ///   - alsoUndo: What else to put back once the photos are.
    ///   - retry: What to try again when it fails, instead of only this.
    @discardableResult
    func moveToTrash(
        ids: [String], force: Bool = false, message: String? = nil,
        alsoUndo: (@MainActor () async -> Void)? = nil, retry: (@MainActor () async -> Void)? = nil
    ) async -> Bool {
        let ids = ids.filter { !isBeingRemoved($0) }
        guard !ids.isEmpty else { return false }
        do {
            // Without a trash on the server, there is nothing to bring them back from
            async let hasTrash = force ? false : (try? await apiClient.isTrashEnabled()) ?? true
            try await delete(ids, force: force)
            if await hasTrash {
                showToast(message ?? "Moved \(ids.count) to Trash", icon: "trash", undo: UndoStep(title: "Move to Trash") { [self] in
                    let trashed = ids.filter { place(of: $0) == nil || place(of: $0) == .trash }
                    let done = try await Self.withoutRefused(trashed) { try await restore($0) }
                    let text = try Self.undone(done.count, of: ids.count) { "Restored \($0)" }
                    await alsoUndo?()
                    return text
                })
            } else {
                lastUndo = nil
                showToast("Deleted \(ids.count) permanently", icon: "trash")
            }
            return true
        } catch {
            // Deleting for good is asked about each time
            let again = PillAction.tryAgain { if let retry { await retry() } else { await self.moveToTrash(ids: ids) } }
            showToast("Couldn't delete: \(error.localizedDescription)", actions: force ? [] : [again])
            return false
        }
    }

    func delete(_ ids: [String], force: Bool) async throws {
        let idSet = Set(ids)
        try await whileWaiting(for: ids) { try await apiClient.deleteAssets(ids: ids, force: force) }
        if force {
            try? database?.deleteAssets(ids: ids, recordTombstone: true)
        } else {
            try? database?.markAssetsTrashed(ids: ids, trashed: true)
            if isSyncing { trashedDuringSync.formUnion(idSet) }
        }
        setPlace(force ? .deleted : .trash, of: ids)
        selectedAssetIds.subtract(idSet)
        updateFromDatabase(idSet)
        albumContentsChanged()
        searchResults.removeAll { idSet.contains($0.id) }
        removeFromViewer(idSet)
        if force { storageChanged() }
    }

    /// Asks the server what is in an album now. Photos of other people are only counted, and so are ones of an unknown owner.
    func albumContents(of albumId: String) async throws -> AlbumContents {
        async let isTrashEnabled = apiClient.isTrashEnabled()
        let assets = try await apiClient.fetchAlbumAssets(albumId: albumId).filter { $0.isTrashed != true }
        let myId = currentUser?.id ?? credentials?.userId
        let own = assets.filter { $0.ownerId != nil && $0.ownerId == myId }
        return AlbumContents(ids: own.map(\.id), othersCount: assets.count - own.count, isPermanent: try await !isTrashEnabled)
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

    private var libraryIds: Set<String> {
        Set(timelineAssets.map(\.id)).union(archivedAssets.map(\.id)).union(trashedAssets.map(\.id))
    }

    /// Whether a photo was deleted or locked away since the viewer opened with it.
    private func isGoneFromViewer(_ id: String) -> Bool {
        switch assetChanges[id]?.place {
        case .deleted: true
        case .trash: selectedSection != .trash
        case .locked: isSearchActive || selectedSection != .lockedFolder
        default: false
        }
    }

    /// Photos deleted on another device leave the viewer like ones deleted here. An open edit isn't lost:
    /// the viewer moves on once it was saved or dropped.
    private func leaveInViewer(_ ids: Set<String>) {
        guard isViewerVisible, heroPhase != .dismissing, !ids.isEmpty else { return }
        let gone = ids.intersection(viewerAssets.map(\.id))
        guard !gone.isEmpty else { return }
        if let session = photoEditor, gone.contains(session.asset.id) {
            guard session.quitWarning == nil else {
                goneWhileEditing.formUnion(gone)
                let kind = session.asset.isVideo ? "video" : "photo"
                showToast("This \(kind) was deleted on another device. Your edit is still here. Save it as a copy to keep it.", duration: 10)
                return
            }
            photoEditor = nil
        }
        removeFromViewer(gone)
    }

    /// Moves on from a photo that was deleted while it was being edited.
    func photoEditEnded() {
        let gone = goneWhileEditing
        goneWhileEditing = []
        leaveInViewer(gone)
    }

    @discardableResult
    func restoreFromTrash(ids: [String]) async -> Bool {
        let ids = ids.filter { !isBeingRemoved($0) }
        guard !ids.isEmpty else { return false }
        do {
            try await restore(ids)
            showToast("Restored \(ids.count)", icon: "arrow.up.bin", undo: undoRestoring(ids))
            return true
        } catch {
            showToast("Couldn't restore: \(error.localizedDescription)", actions: [.tryAgain { await self.restoreFromTrash(ids: ids) }])
            return false
        }
    }

    private func restore(_ ids: [String]) async throws {
        try await whileWaiting(for: ids) { try await apiClient.restoreTrashAssets(ids: ids) }
        didRestore(ids)
    }

    private func undoRestoring(_ ids: [String]) -> UndoStep {
        UndoStep(title: "Restore") { [self] in
            guard try await apiClient.isTrashEnabled() else {
                throw UndoProblem(errorDescription: "The server's trash is off, so this would delete them for good.")
            }
            let restored = ids.filter { ![.trash, .deleted, .locked].contains(place(of: $0)) }
            let done = try await Self.withoutRefused(restored) { try await delete($0, force: false) }
            return try Self.undone(done.count, of: ids.count) { "Moved \($0) back to Trash" }
        }
    }

    private func didRestore(_ ids: [String]) {
        try? database?.markAssetsTrashed(ids: ids, trashed: false)
        trashedDuringSync.subtract(ids)
        selectedAssetIds.subtract(ids)
        if searchScope.kind == .trash { searchResults.removeAll { ids.contains($0.id) } }
        setPlace(nil, of: ids)
        updateFromDatabase(Set(ids))
        albumContentsChanged()
        // The page may have loaded its photos while these were in the Trash
        for listener in pageListeners { listener.reload.yield() }
    }

    func restoreAllTrash() async {
        let ids = trashedAssets.map(\.id)
        guard !ids.contains(where: isBeingRemoved) else { return }
        do {
            try await whileWaiting(for: ids) { try await apiClient.restoreAllTrash(ids) }
            didRestore(ids)
            await performDeltaSync()
            showToast("Restored \(ids.count) from Trash", icon: "arrow.up.bin", undo: ids.isEmpty ? nil : undoRestoring(ids))
        } catch {
            showToast("Couldn't restore everything: \(error.localizedDescription)", actions: [.tryAgain { await self.restoreAllTrash() }])
        }
    }

    func emptyTrash() async {
        let ids = trashedAssets.map(\.id)
        guard !ids.contains(where: isBeingRemoved) else { return }
        do {
            try await whileWaiting(for: ids) { try await apiClient.emptyTrash(ids) }
            try? database?.deleteAssets(ids: ids, recordTombstone: true)
            setPlace(.deleted, of: ids)
            selectedAssetIds.subtract(ids)
            updateFromDatabase(Set(ids))
            storageChanged()
            lastUndo = nil
            showToast("Emptied the Trash", icon: "trash.slash")
        } catch {
            showToast("Couldn't empty Trash: \(error.localizedDescription)")
        }
    }

    /// Returns the photos the server took out of the album, which can be fewer than asked for.
    func removeFromAlbum(id: String, assetIds: [String]) async -> Set<String> {
        let ids = assetIds.filter { !isBeingRemoved($0) }
        guard !ids.isEmpty else { return [] }
        let album = albums.first { $0.id == id } ?? pageMemory.sharedAlbum.flatMap { $0.id == id ? $0 : nil }
        do {
            let results = try await whileWaiting(for: ids) {
                try await apiClient.removeAssetsFromAlbum(albumId: id, assetIds: ids)
            }
            let removed = Set(results.filter(\.success).map(\.id))
            selectedAssetIds.subtract(removed)
            if searchScope.id == id { searchResults.removeAll { removed.contains($0.id) } }
            if !removed.isEmpty { albumContentsChanged() }
            let change = MembershipChange(kind: .album, id: id, name: album?.albumName ?? "the album", removed: removed, cover: album?.albumThumbnailAssetId)
            showToast(
                removed.count == ids.count ? change.text : "Removed \(removed.count) of \(ids.count). Immich refused the others.",
                icon: SystemSymbol.removeFromAlbum, undo: removed.isEmpty ? nil : undoStep("Remove from Album", for: [change])
            )
            return removed
        } catch {
            showToast("Couldn't remove: \(error.localizedDescription)", actions: [.tryAgain { [self] in
                if !(await removeFromAlbum(id: id, assetIds: ids)).isEmpty { albumContentsChanged(in: id) }
            }])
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

    /// Saves the version that is shown: Immich's edited one if there is one, otherwise the untouched original.
    func downloadOriginal(_ asset: AssetRecord, to destURL: URL) async {
        let id = downloads.add([DownloadFile(size: asset.fileSizeInByte, folder: destURL.deletingLastPathComponent())])[0]
        do {
            let file = try await downloads.run(id) { [apiClient] in
                try await apiClient.downloadOriginalToFile(assetId: asset.id, destinationURL: destURL, edited: !asset.isVideo, probe: $0)
            }
            showToast("Downloaded \(file.lastPathComponent)", duration: 5.0, revealFileURL: file)
        } catch {
            showToast("Couldn't download: \(error.localizedDescription)", actions: [.tryAgain { await self.downloadOriginal(asset, to: destURL) }])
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
            showToast("Downloading \(assets.count)…", icon: "arrow.down.circle")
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
                    try await apiClient.downloadOriginalToFile(assetId: asset.id, destinationURL: dest, edited: !asset.isVideo, probe: $0)
                }
            }
            showToast("Downloaded \(assets.count)", duration: 5.0, revealFileURL: lastSavedURL ?? folderURL)
        } catch {
            downloads.failWaiting(ids, error)
            showToast("Couldn't download: \(error.localizedDescription)", actions: [.tryAgain { await self.downloadOriginals(assets, to: folderURL) }])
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
            showToast("Preparing archive…", icon: "arrow.down.circle")
            _ = try await downloads.run(id) { [apiClient] in
                try await apiClient.downloadArchive(assetIds: assetIds, destinationURL: destURL, probe: $0)
            }
            showToast("Downloaded \(destURL.lastPathComponent)", duration: 5.0, revealFileURL: destURL)
        } catch {
            showToast("Couldn't download the archive: \(error.localizedDescription)")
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
            updateFromDatabase([record.id])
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
        let old = places(of: ids).filter { $0.value != destination }
        do {
            // Immich takes locked photos out of every album. Only a session can be unlocked again, not an API key.
            var albums: [MembershipChange]? = []
            if destination == .locked { albums = credentials?.authMode == .apiKey ? nil : try await whileWaiting(for: ids) { await albumsLosing(ids) } }
            try await setVisibility(of: ids, to: destination)
            lastUndo = nil
            showToast(
                "Moved \(ids.count) to \(destination.title)", icon: destination == .library ? "tray.and.arrow.up" : destination.systemImage,
                undo: old.isEmpty ? nil : albums.map { undoMove(from: destination, to: old, albums: $0) }
            )
            // Covers photos this Mac had no record of, such as ones coming out of the Locked Folder
            await performDeltaSync()
        } catch {
            showToast("Couldn't move: \(error.localizedDescription)", actions: [.tryAgain { await self.moveAssets(ids: ids, to: destination) }])
        }
    }

    func setVisibility(of ids: [String], to destination: AssetDestination) async throws {
        let idSet = Set(ids)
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
        updateFromDatabase(idSet)
        if destination == .locked { albumContentsChanged() }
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
                showToast("This is in the Trash")
            } else if record.visibility == AssetDestination.archive.rawValue {
                await refreshArchiveFromServer()
                selectedSection = .archive
                showToast("This is in the Archive")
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
        viewerStart = nil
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
        viewerStart = nil
        photoEditor = nil
        goneWhileEditing = []
        viewerAssets = []
        viewerCurrentIndex = 0
        showInspector = false
    }
}

@Observable
@MainActor
final class GridGeometryBridge {
    /// The sidebar on the right, which lies over the page.
    @ObservationIgnored weak var sidePanelView: NSView?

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
    @ObservationIgnored var scrollYProvider: (() -> CGFloat?)?
    @ObservationIgnored var selectAllProvider: (() -> Void)?
    @ObservationIgnored var hiddenAssetProvider: ((String?) -> Void)?
    @ObservationIgnored var suppressMomentumProvider: (() -> Void)?
    /// The thumbnail a photo's tile is showing, unless that is still a blurred placeholder.
    @ObservationIgnored var thumbnailProvider: ((AssetRecord) -> NSImage?)?
    /// Gives a tile that is still loading its thumbnail a picture to show until then.
    @ObservationIgnored var stopgapProvider: ((AssetRecord, NSImage) -> Void)?
    /// What the sign-in allows, which decides what a photo's menu offers.
    @ObservationIgnored var access = GridAccess()
    @ObservationIgnored private var swiftUITileAnchors: [String: WeakViewBox] = [:]

    /// Where a grid that is just appearing should be scrolled to.
    @ObservationIgnored var initialScrollY: CGFloat? { didSet { didApplyInitialScroll = false } }
    @ObservationIgnored var didApplyInitialScroll = false

    /// Observed by SwiftUI tile views (Memories, Places, etc.) to hide the active source tile during hero transitions.
    var hiddenHeroAssetId: String?

    /// Photos the server is taking a while to answer about.
    @ObservationIgnored var dimmedAssetIds: Set<String> = [] {
        didSet { if dimmedAssetIds != oldValue { dimmedAssetsProvider?() } }
    }
    @ObservationIgnored var dimmedAssetsProvider: (() -> Void)?

    /// Forgets the page that was on screen.
    func releaseViews() {
        rectProvider = nil
        scrollProvider = nil
        jumpToYProvider = nil
        scrollYProvider = nil
        selectAllProvider = nil
        hiddenAssetProvider = nil
        suppressMomentumProvider = nil
        thumbnailProvider = nil
        stopgapProvider = nil
        dimmedAssetsProvider = nil
        swiftUITileAnchors = [:]
        hiddenHeroAssetId = nil
    }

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
