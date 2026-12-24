import Foundation
import Observation
import CoreGraphics
import SwiftUI
import AppKit

enum SidebarSection: Hashable, Sendable, Identifiable {
    case library
    case albums
    case favorites
    case shared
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

    // Auth & Server State
    var isCheckingSession: Bool = true
    var credentials: StoredCredentials?
    var currentUser: UserResponseDTO?
    var capabilities: APIKeyCapabilities = .full
    var serverVersion: String?
    var storageSummary: StorageSummary?
    var isLoadingStorage: Bool = false
    var connectionMode: ConnectionMode = .polling

    // Navigation & Grid Data
    var selectedSection: SidebarSection = .library
    var utilitiesExpanded: Bool = true
    var timelineAssets: [AssetRecord] = []
    var favoriteAssets: [AssetRecord] = []
    var trashedAssets: [AssetRecord] = []
    var searchResults: [AssetRecord] = []
    var expandedStackIds: Set<String> = []
    var stackPrimaryMap: [String: String] = [:]
    var stackCounts: [String: Int] = [:]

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
    var showAddToAlbumSheet: Bool = false
    var showTagSheet: Bool = false
    var showUploadPopover: Bool = false
    var showAccountPopover: Bool = false
    var assetsRevision: Int = 0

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
    var focusSearchTrigger: Int = 0

    // Hero Viewer State
    var viewerAssets: [AssetRecord] = []
    var viewerCurrentIndex: Int = 0
    var heroPhase: HeroViewerPhase = .closed
    var viewerGeneration: UUID = UUID()
    var heroSourceRect: CGRect = .zero
    var showInspector: Bool = false

    // Callbacks registered by later phases (UploadManager, WebSocket, BackgroundScheduler)
    var onEnqueueUploads: (([URL]) -> Void)?
    var onOpenUploadPicker: (() -> Void)?
    var onCredentialsChanged: ((StoredCredentials?) -> Void)?
    var onSyncSettingsChanged: (() -> Void)?
    var onBackgroundModeChanged: (() -> Void)?
    var onWatchedFolderChanged: (() -> Void)?
    var onOpenMainWindow: (() -> Void)?
    var onSelectAllRequested: (() -> Void)?

    // Geometry Bridge owned by PhotoGridCollectionView
    let gridBridge = GridGeometryBridge()

    private var hasBootstrapped: Bool = false
    private var toastTask: Task<Void, Never>?

    init(settings: AppSettings = .shared) {
        self.settings = settings
        let api = ImmichAPIClient()
        self.apiClient = api
        self.imageCache = ImageCacheManager(api: api, maxDiskGB: settings.maxDiskCacheGB)
        if let db = try? DatabaseManager() {
            self.database = db
            self.syncEngine = SyncEngine(api: api, db: db)
        }
        self.uploadManager = UploadManager(
            apiClient: api,
            deviceId: settings.deviceId
        ) { [weak self] in
            Task { @MainActor in
                await self?.performDeltaSync()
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
            return searchResults
        }
        switch selectedSection {
        case .library:
            return applyMediaTypeVisibilityFilter(filterCollapsedStacks(timelineAssets))
        case .favorites:
            return applyMediaTypeVisibilityFilter(favoriteAssets)
        case .trash:
            return trashedAssets
        default:
            return applyMediaTypeVisibilityFilter(filterCollapsedStacks(timelineAssets))
        }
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
        for a in assets {
            if let s = a.stackId {
                counts[s, default: 0] += 1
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
            let primaryId = stackPrimaryMap[stackId]
            if primaryId == asset.id {
                result.append(asset)
                seenStacks.insert(stackId)
            } else if primaryId == nil && !seenStacks.contains(stackId) {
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

    func restoreSession() async {
        defer { isCheckingSession = false }
        guard let stored = try? KeychainManager.shared.load() else { return }
        await apiClient.setCredentials(stored)
        reloadFromDatabase()

        do {
            switch stored.authMode {
            case .sessionToken:
                let valid = try await apiClient.validateToken()
                guard valid else {
                    try? KeychainManager.shared.delete()
                    await apiClient.setCredentials(nil)
                    return
                }
                self.currentUser = try await apiClient.fetchCurrentUser()
                self.capabilities = .full
            case .apiKey:
                self.currentUser = try await apiClient.fetchCurrentUser()
                if let keyInfo = try? await apiClient.fetchAPIKeyMe() {
                    self.capabilities = APIKeyCapabilities(
                        isRestricted: !keyInfo.permissions.contains("all"),
                        permissions: Set(keyInfo.permissions)
                    )
                }
            }
            self.credentials = stored
            onCredentialsChanged?(stored)
            await refreshStorageAndServerInfo()
            await performDeltaSync()
        } catch ImmichAPIError.unauthorized {
            try? KeychainManager.shared.delete()
            await apiClient.setCredentials(nil)
            self.credentials = nil
        } catch {
            // Remain signed in offline with cached GRDB index
            self.credentials = stored
            self.connectionMode = .disconnected
            onCredentialsChanged?(stored)
        }
    }

    func handleAuthenticated(
        credentials: StoredCredentials,
        user: UserResponseDTO,
        capabilities: APIKeyCapabilities,
        storage: StorageSummary?
    ) async {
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
        try? await apiClient.logout()
        try? KeychainManager.shared.delete()
        await apiClient.setCredentials(nil)
        await imageCache.clearAllCaches()
        try? database?.clearAllData()
        credentials = nil
        currentUser = nil
        capabilities = .full
        storageSummary = nil
        timelineAssets = []
        favoriteAssets = []
        trashedAssets = []
        searchResults = []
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
                self.storageSummary = StorageSummary.fromQuota(used: used, total: total)
            } else if let s = try? await apiClient.fetchServerStorage() {
                self.storageSummary = StorageSummary.fromServer(s)
            }
        } else if let s = try? await apiClient.fetchServerStorage() {
            self.storageSummary = StorageSummary.fromServer(s)
        }
        if let about = try? await apiClient.fetchServerAbout() {
            self.serverVersion = about.version
        }
    }

    func performDeltaSync(reset: Bool = false) async {
        guard credentials != nil, let syncEngine, !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        do {
            let result = try await syncEngine.performSync(reset: reset)
            settings.lastSyncedAt = result.syncedAt
            reloadFromDatabase()
            await refreshSupplementaryMetadata()
            await refreshStorageAndServerInfo()
            if result.assetsProcessed > 0 {
                showToast("Synced \(result.assetsProcessed) item\(result.assetsProcessed == 1 ? "" : "s")")
            }
        } catch {
            lastError = error.localizedDescription
            showToast("Sync error: \(error.localizedDescription)")
        }
    }

    func reloadFromDatabase() {
        guard let db = database else { return }
        if let timeline = try? db.fetchTimelineAssets(favoritesOnly: false) {
            self.timelineAssets = timeline
            var counts: [String: Int] = [:]
            for a in timeline {
                if let s = a.stackId { counts[s, default: 0] += 1 }
            }
            self.stackCounts = counts
        }
        if let favs = try? db.fetchTimelineAssets(favoritesOnly: true) {
            self.favoriteAssets = favs
        }
        if let trashed = try? db.fetchTrashedAssets() {
            self.trashedAssets = trashed
        }
        if let map = try? db.fetchStackPrimaryMap() {
            self.stackPrimaryMap = map
        }
        assetsRevision += 1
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

    // MARK: - Search

    func performSearch() async {
        guard !searchQueryOrFiltersEmpty else {
            searchResults = []
            return
        }
        isSearching = true
        defer { isSearching = false }

        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let typeFilter: String? = searchVideosOnly ? "VIDEO" : nil
        let favFilter: Bool? = searchFavoritesOnly ? true : nil
        let pIds: [String]? = searchPersonId.map { [$0] }
        let afterStr = searchDateAfter.map { MediaFormatting.isoStandard.string(from: $0) }
        let beforeStr = searchDateBefore.map { MediaFormatting.isoStandard.string(from: $0) }

        do {
            let resp: SearchResponseDTO
            if searchMode == .smart && !trimmed.isEmpty {
                let req = SmartSearchRequest(
                    query: trimmed,
                    page: 1,
                    size: 120,
                    withExif: true,
                    type: typeFilter,
                    isFavorite: favFilter,
                    personIds: pIds,
                    city: searchCity,
                    takenAfter: afterStr,
                    takenBefore: beforeStr
                )
                resp = try await apiClient.searchSmart(req)
            } else {
                var req = MetadataSearchRequest(
                    type: typeFilter,
                    isFavorite: favFilter,
                    personIds: pIds,
                    takenAfter: afterStr,
                    takenBefore: beforeStr
                )
                req.city = searchCity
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
                resp = try await apiClient.searchMetadata(req)
            }
            let records = resp.assets.items.map { AssetRecord(from: $0) }
            self.searchResults = records
            try? database?.upsertAssets(records)
        } catch {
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
        searchResults = []
        isSearchActive = false
    }

    // MARK: - Asset Mutations

    func toggleFavorite(ids: [String]) async {
        guard !ids.isEmpty else { return }
        let lookup = Set(ids)
        let currentStates = (timelineAssets + favoriteAssets + searchResults + viewerAssets)
            .filter { lookup.contains($0.id) }
        let targetFavorite = !currentStates.allSatisfy(\.isFavorite)

        // Optimistic local update
        applyLocalFavorite(ids: lookup, value: targetFavorite)
        try? database?.setAssetsFavorite(ids: ids, isFavorite: targetFavorite)

        do {
            if ids.count == 1, let single = ids.first {
                _ = try await apiClient.updateAsset(id: single, update: AssetUpdateRequest(isFavorite: targetFavorite))
            } else {
                try await apiClient.bulkUpdateAssets(BulkAssetUpdateRequest(ids: ids, isFavorite: targetFavorite))
            }
            showToast(targetFavorite ? "Added to Favorites" : "Removed from Favorites")
        } catch {
            applyLocalFavorite(ids: lookup, value: !targetFavorite)
            try? database?.setAssetsFavorite(ids: ids, isFavorite: !targetFavorite)
            showToast("Favorite update failed: \(error.localizedDescription)")
        }
    }

    private func applyLocalFavorite(ids: Set<String>, value: Bool) {
        for i in timelineAssets.indices where ids.contains(timelineAssets[i].id) {
            timelineAssets[i].isFavorite = value
        }
        for i in searchResults.indices where ids.contains(searchResults[i].id) {
            searchResults[i].isFavorite = value
        }
        for i in viewerAssets.indices where ids.contains(viewerAssets[i].id) {
            viewerAssets[i].isFavorite = value
        }
        favoriteAssets = timelineAssets.filter { $0.isFavorite && !$0.isTrashed }
        assetsRevision += 1
    }

    func moveToTrash(ids: [String], force: Bool = false) async {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        do {
            try await apiClient.deleteAssets(ids: ids, force: force)
            if force {
                try? database?.deleteAssets(ids: ids, recordTombstone: true)
            } else {
                try? database?.markAssetsTrashed(ids: ids, trashed: true)
            }
            selectedAssetIds.subtract(idSet)
            reloadFromDatabase()
            searchResults.removeAll { idSet.contains($0.id) }
            if let current = currentViewerAsset, idSet.contains(current.id) {
                viewerAssets.removeAll { idSet.contains($0.id) }
                if viewerAssets.isEmpty {
                    closeViewerImmediately()
                } else {
                    viewerCurrentIndex = min(viewerCurrentIndex, viewerAssets.count - 1)
                }
            }
            showToast(force ? "Deleted permanently" : "Moved \(ids.count) item\(ids.count == 1 ? "" : "s") to Trash")
        } catch {
            showToast("Delete failed: \(error.localizedDescription)")
        }
    }

    func restoreFromTrash(ids: [String]) async {
        guard !ids.isEmpty else { return }
        do {
            try await apiClient.restoreTrashAssets(ids: ids)
            try? database?.markAssetsTrashed(ids: ids, trashed: false)
            selectedAssetIds.subtract(ids)
            reloadFromDatabase()
            showToast("Restored \(ids.count) item\(ids.count == 1 ? "" : "s")")
        } catch {
            showToast("Restore failed: \(error.localizedDescription)")
        }
    }

    func restoreAllTrash() async {
        do {
            try await apiClient.restoreAllTrash()
            let allIds = trashedAssets.map(\.id)
            try? database?.markAssetsTrashed(ids: allIds, trashed: false)
            selectedAssetIds.removeAll()
            reloadFromDatabase()
            await performDeltaSync()
            showToast("Restored all items from Trash")
        } catch {
            showToast("Restore all failed: \(error.localizedDescription)")
        }
    }

    func emptyTrash() async {
        do {
            let ids = trashedAssets.map(\.id)
            try await apiClient.emptyTrash()
            try? database?.deleteAssets(ids: ids, recordTombstone: true)
            selectedAssetIds.removeAll()
            reloadFromDatabase()
            showToast("Trash emptied")
        } catch {
            showToast("Empty trash failed: \(error.localizedDescription)")
        }
    }

    func downloadOriginalWithSavePanel(asset: AssetRecord) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = asset.originalFileName ?? "\(asset.id).\(asset.isVideo ? "mp4" : "jpg")"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        do {
            _ = try await apiClient.downloadOriginalToFile(assetId: asset.id, destinationURL: destURL)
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
        do {
            showToast("Downloading \(assets.count) originals…")
            var lastSavedURL: URL?
            let fm = FileManager.default
            for asset in assets {
                let rawName = asset.originalFileName ?? "\(asset.id).\(asset.isVideo ? "mp4" : "jpg")"
                var dest = folderURL.appendingPathComponent(rawName)
                if fm.fileExists(atPath: dest.path) {
                    let ext = dest.pathExtension
                    let stem = dest.deletingPathExtension().lastPathComponent
                    dest = folderURL.appendingPathComponent("\(stem)-\(asset.id.prefix(6)).\(ext)")
                }
                _ = try await apiClient.downloadOriginalToFile(assetId: asset.id, destinationURL: dest)
                lastSavedURL = dest
            }
            showToast("Downloaded \(assets.count) originals", duration: 5.0, revealFileURL: lastSavedURL ?? folderURL)
        } catch {
            showToast("Download failed: \(error.localizedDescription)")
        }
    }

    func downloadArchiveWithSavePanel(assetIds: [String]) async {
        guard !assetIds.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "immich-export-\(assetIds.count).zip"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        do {
            showToast("Preparing archive…")
            _ = try await apiClient.downloadArchive(assetIds: assetIds, destinationURL: destURL)
            showToast("Downloaded \(destURL.lastPathComponent)", duration: 5.0, revealFileURL: destURL)
        } catch {
            showToast("Archive download failed: \(error.localizedDescription)")
        }
    }

    func updateAssetRecordLocally(_ record: AssetRecord) {
        try? database?.upsertAssets([record])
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
        guard isViewerVisible, !viewerAssets.isEmpty else { return }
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
