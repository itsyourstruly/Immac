import AppKit
import AVFoundation
import Synchronization
import SwiftUI

/// Checks that photos leave the page on screen once the server has deleted or moved them, against a stand-in for
/// the server that answers inside the app. The library, sign-in and settings of this Mac aren't used.
@MainActor
enum AssetRemovalSelfTest {
    /// Independent of each other, so they can run at the same time in separate processes.
    enum Part: String, CaseIterable { case removal, sync, stacks, library, window, requests, updates, albums, undo, duplicates }

    static func run(_ part: Part, check: (Bool, String) -> Void) async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("immac-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let ids = (0..<100).map { String(format: "photo-%03d", $0) }
        StandInServer.state.withLock { $0 = StandInServer.State(photos: Dictionary(uniqueKeysWithValues: ids.map { ($0, .init()) })) }
        let api = ImmichAPIClient(
            credentials: StoredCredentials(serverURL: URL(string: "http://stand-in.test/api")!, authMode: .apiKey, secret: "none", userId: "me"),
            protocolClasses: [StandInServer.self]
        )
        guard let database = try? DatabaseManager(at: folder.appendingPathComponent("library.sqlite")),
              let album = try? await api.fetchAlbums().first else {
            return check(false, "The \(part.rawValue) checks could be set up")
        }
        let suite = "immac-selftest-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let app = AppState(settings: AppSettings(defaults: UserDefaults(suiteName: suite)!), api: api, database: database)
        app.imageCache = ImageCacheManager(api: api, directoryOverride: folder.appendingPathComponent("images", isDirectory: true))
        // Photo 99 stays unknown to the library, like photos in the Locked Folder or from someone else
        try? database.upsertAssets(ids.dropLast().map { StandInServer.record($0) })
        app.reloadFromDatabase()
        if part == .stacks { return await checkStacks(app, check) }
        if part == .library { return await checkLibrary(app, check) }
        if part == .window { return await checkWindow(app, ids, check) }
        if part == .requests { return await checkRequests(app, ids, check) }
        if part == .updates { return await checkUpdates(app, album, ids, in: folder, check) }
        if part == .albums { return await checkAlbums(app, album, ids, check) }
        if part == .duplicates { return await checkDuplicates(app, ids, check) }
        if part == .undo { return await checkUndo(app, album, ids, check) }

        let albumPage = Page(AlbumDetailView(appState: app, album: album, backTitle: "Albums", onBack: {}, onChanged: {}))
        await wait { albumPage.shownCount == 100 }
        if part == .sync {
            await checkSync(app, albumPage, ids, check)
        } else {
            await checkRemoval(app, album, albumPage, ids, check)
        }
    }

    private static func checkRemoval(_ app: AppState, _ album: AlbumDTO, _ albumPage: Page, _ ids: [String], _ check: (Bool, String) -> Void) async {
        let albumList = Page(AlbumsSectionView(appState: app))
        await wait { app.albums.first?.assetCount == 100 }
        check(albumPage.shownCount == 100 && app.albums.first?.assetCount == 100, "An album page shows the album's photos (\(albumPage.shownCount))")

        // Deleting, while the server takes its time to answer
        app.selectedAssetIds = [ids[0], ids[1], ids[5]]
        StandInServer.state.withLock { $0.delay = 1.2 }
        let deletion = Task { await app.moveToTrash(ids: [ids[0], ids[1]]) }
        try? await Task.sleep(for: .milliseconds(200))
        check(albumPage.shownCount == 100 && !albumPage.isDimmed(ids[0]), "Photos stay in place while the server is asked to delete them")
        let repeated = await app.moveToTrash(ids: [ids[0]])
        check(!repeated && StandInServer.count("DELETE", "/api/assets") == 1, "The same deletion isn't sent twice")
        try? await Task.sleep(for: .milliseconds(600))
        check(
            albumPage.shownCount == 100 && albumPage.isDimmed(ids[0]) && albumPage.isDimmed(ids[1]) && !albumPage.isDimmed(ids[5])
                && app.selectedAssetIds.count == 3 && app.albums.first?.assetCount == 100,
            "After half a second the waiting photos are dimmed, and the selection and count are unchanged"
        )
        _ = await deletion.value
        await wait { albumPage.shownCount == 98 && app.albums.first?.assetCount == 98 }
        check(albumPage.shownCount == 98 && app.timelineAssets.count == 97, "Photos leave the album page once the server confirms (\(albumPage.shownCount) of 98)")
        check(app.selectedAssetIds == [ids[5]] && app.albums.first?.assetCount == 98, "The selection and the album's count follow at that moment")

        // Refused, after a while
        StandInServer.state.withLock { $0.refuses = true }
        app.selectedAssetIds = [ids[2], ids[3]]
        var lowest = 98
        let refusal = Task { await app.moveToTrash(ids: [ids[2], ids[3]]) }
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(20))
            lowest = min(lowest, albumPage.shownCount)
        }
        let wasDimmed = albumPage.isDimmed(ids[2])
        _ = await refusal.value
        check(
            lowest == 98 && albumPage.shownCount == 98 && wasDimmed && !albumPage.isDimmed(ids[2]) && app.selectedAssetIds.count == 2
                && app.statusToast?.hasPrefix("Couldn't delete") == true,
            "Nothing moves when the server refuses, and the dimming ends"
        )
        await app.moveAssets(ids: [ids[2]], to: .archive)
        await app.toggleFavorite([StandInServer.record(ids[2])])
        let kept = await app.removeFromAlbum(id: "album", assetIds: [ids[2]])
        let restored = await app.restoreFromTrash(ids: [ids[0]])
        check(
            app.archivedAssets.isEmpty && app.favoriteAssets.isEmpty && kept.isEmpty && !restored
                && app.trashedAssets.count == 2 && albumPage.shownCount == 98,
            "Archiving, favorites, album removal and restoring change nothing either when refused"
        )
        StandInServer.state.withLock { $0.refuses = false }

        // From the viewer
        app.selectedAssetIds = []
        app.openViewer(assets: app.timelineAssets, selectedAssetId: ids[4], sourceRect: nil)
        StandInServer.state.withLock { $0.delay = 0.4 }
        let viewed = Task { await app.moveToTrash(ids: [ids[4]]) }
        try? await Task.sleep(for: .milliseconds(200))
        check(app.currentViewerAsset?.id == ids[4] && app.isBeingRemoved(ids[4]), "The viewer stays on a photo until its deletion is confirmed")
        _ = await viewed.value
        await wait { albumPage.shownCount == 97 }
        check(
            albumPage.shownCount == 97 && app.currentViewerAsset?.id == ids[5],
            "Then it shows the next photo and the album page behind it updates (\(albumPage.shownCount) of 97)"
        )
        let steppedAway = Task { await app.moveToTrash(ids: [ids[5]]) }
        try? await Task.sleep(for: .milliseconds(100))
        app.stepViewer(by: 1)
        _ = await steppedAway.value
        check(
            app.currentViewerAsset?.id == ids[6] && !app.viewerAssets.contains { $0.id == ids[5] },
            "Moving on before the answer keeps the photo that is open now"
        )
        app.closeViewerImmediately()
        StandInServer.state.withLock { $0.delay = 0 }
        await app.restoreFromTrash(ids: [ids[5]])
        await wait { albumPage.shownCount == 97 }

        // Hearts, for a photo in the middle, which the grid's quick comparison used to skip
        await app.toggleFavorite([StandInServer.record(ids[10])])
        await wait { albumPage.showsHeart(on: ids[10]) == true }
        check(albumPage.showsHeart(on: ids[10]) == true, "A new favorite gets its heart on the album page")
        app.selectedSection = .favorites
        StandInServer.state.withLock { $0.delay = 0.4 }
        let unfavorite = Task { await app.toggleFavorite(app.favoriteAssets) }
        try? await Task.sleep(for: .milliseconds(200))
        let stayed = app.activeDisplayedGridAssets.map(\.id) == [ids[10]]
        await unfavorite.value
        StandInServer.state.withLock { $0.delay = 0 }
        check(stayed && app.activeDisplayedGridAssets.isEmpty, "A photo leaves Favorites once the server confirms")
        await wait { albumPage.showsHeart(on: ids[10]) == false }
        check(albumPage.showsHeart(on: ids[10]) == false, "Removing a favorite removes its heart on the album page")
        app.selectedSection = .library

        // Photos the library doesn't know, from the page that shows them
        app.selectedAssetIds = [ids[99]]
        albumPage.pressFavorite()
        await wait { StandInServer.photo(ids[99]).isFavorite }
        check(StandInServer.photo(ids[99]).isFavorite, "F adds a photo that isn't in the library to Favorites instead of removing it")
        await wait { albumPage.showsHeart(on: ids[99]) != false }
        try? await Task.sleep(for: .milliseconds(100)) // Pressing it again counts once the first answer is in
        albumPage.pressFavorite()
        await wait { !StandInServer.photo(ids[99]).isFavorite }
        check(!StandInServer.photo(ids[99]).isFavorite, "Pressing F again removes it")
        app.selectedAssetIds = []
        StandInServer.state.withLock { state in
            for id in ["locked-1", "locked-2"] { state.photos[id] = .init(isFavorite: id == "locked-1", visibility: "locked", isInAlbum: false) }
        }
        let locked = ((try? await app.apiClient.fetchLockedAssets()) ?? []).map { AssetRecord(from: $0) }
        await app.toggleFavorite(locked)
        let mixedAdds = StandInServer.photo("locked-1").isFavorite && StandInServer.photo("locked-2").isFavorite
        await app.toggleFavorite(locked)
        check(
            locked.count == 2 && mixedAdds && !StandInServer.photo("locked-1").isFavorite && !StandInServer.photo("locked-2").isFavorite,
            "In the Locked Folder a mixed selection becomes all favorites first, then none"
        )

        // Moving and restoring
        await app.moveAssets(ids: [ids[6]], to: .archive)
        await wait { app.archivedAssets.count == 1 }
        check(albumPage.shownCount == 97 && app.archivedAssets.map(\.id) == [ids[6]], "Archived photos stay in their album")
        await app.moveAssets(ids: [ids[7]], to: .locked)
        await wait { albumPage.shownCount == 96 && app.albums.first?.assetCount == 96 }
        check(albumPage.shownCount == 96 && app.albums.first?.assetCount == 96, "Photos moved to the Locked Folder leave the album page and its count")
        await app.restoreFromTrash(ids: [ids[0]])
        await wait { albumPage.shownCount == 97 && app.albums.first?.assetCount == 97 }
        check(albumPage.shownCount == 97 && app.albums.first?.assetCount == 97, "A restored photo is back in its album and the count (\(albumPage.shownCount) of 97)")
        StandInServer.state.withLock { $0.refusedIds = [ids[12]] }
        let removed = await app.removeFromAlbum(id: "album", assetIds: [ids[11], ids[12]])
        check(removed == [ids[11]], "Of a partly refused album removal, only the confirmed photo leaves")
        StandInServer.state.withLock { $0.refusedIds = []; $0.photos[ids[11]]?.isInAlbum = true }

        // An album with its contents, one of which is someone else's
        app.credentials = await app.apiClient.currentCredentials()
        StandInServer.state.withLock { $0.photos[ids[20]]?.owner = "friend"; $0.isTrashOff = true }
        let permanent = try? await app.albumContents(of: "album")
        StandInServer.state.withLock { $0.isTrashOff = false; $0.deletions = []; $0.refuses = true }
        let contents = try? await app.albumContents(of: "album")
        let mine = contents?.ids ?? []
        check(
            permanent?.isPermanent == true && contents?.isPermanent == false && contents?.othersCount == 1 && mine.count > 90
                && !mine.contains(ids[20]) && !mine.contains(ids[7]),
            "Deleting an album with its contents takes only your own items (\(mine.count), \(contents?.othersCount ?? -1) of others)"
        )
        /// As when the pill's time is up. Returns whether the album is gone.
        func delete(_ contents: [String] = []) async -> Bool {
            app.deleteAlbum(album, movingToTrash: contents)
            app.endPill()
            await wait { app.pill != nil }
            return app.hiddenIds.contains("album")
        }
        let refusedAlbum = await delete(mine)
        check(
            !refusedAlbum && StandInServer.state.withLock { $0.deletions } == ["/api/assets"] && !StandInServer.photo(ids[30]).isTrashed
                && app.statusToast?.contains("was kept") == true,
            "The album is kept when its items can't be moved to the trash (\(app.statusToast ?? "-"))"
        )
        StandInServer.state.withLock { $0.refuses = false; $0.deletions = [] }
        let deletedAlbum = await delete(mine)
        check(
            deletedAlbum && StandInServer.state.withLock { $0.deletions } == ["/api/assets", "/api/albums/album"]
                && StandInServer.photo(ids[30]).isTrashed && !StandInServer.photo(ids[20]).isTrashed,
            "The items go to the trash in one request, then the album is deleted, and other people's items stay"
        )
        app.hiddenIds = []
        await app.restoreFromTrash(ids: mine)
        app.dropPill()
        StandInServer.state.withLock { $0.deletions = []; $0.refusesAlbums = true; $0.photos[ids[20]]?.owner = "me" }
        let onlyAlbum = await delete()
        check(!onlyAlbum && StandInServer.state.withLock { $0.deletions } == ["/api/albums/album"] && !StandInServer.photo(ids[30]).isTrashed,
              "Deleting only the album touches no items")
        StandInServer.state.withLock { $0.refusesAlbums = false }
        app.credentials = nil
        await wait { albumPage.shownCount == 97 }

        // The other pages use the same rule on the lists they loaded
        func shown(_ number: Int, _ places: Set<AssetChange.Place> = [.library, .archive]) -> Bool {
            !app.current([AssetRecord(id: ids[number], localDateTime: "")], in: places).isEmpty
        }
        check(
            !shown(1) && !shown(7) && shown(6) && shown(7, [.locked]) && !shown(1, [.locked]) && !shown(6, [.locked]),
            "People, Tags, Memories, Places and the Locked Folder leave out what went elsewhere"
        )
        await app.moveAssets(ids: [ids[6]], to: .library)
        check(!shown(6, [.archive]) && app.current(app.archivedAssets, in: [.archive]).isEmpty, "Unarchived photos leave the Archive")
        StandInServer.state.withLock { $0.delay = 0.4 }
        let trashed = app.trashedAssets.map(\.id)
        app.selectedSection = .trash
        let emptying = Task { await app.moveToTrash(ids: trashed, force: true) }
        try? await Task.sleep(for: .milliseconds(200))
        let waited = app.activeDisplayedGridAssets.count == trashed.count
        _ = await emptying.value
        StandInServer.state.withLock { $0.delay = 0 }
        check(!trashed.isEmpty && waited && app.activeDisplayedGridAssets.isEmpty, "Photos deleted for good leave the Trash once the server confirms")
        app.selectedSection = .library

        withExtendedLifetime(albumList) {}
    }

    /// Changes made on another device, which arrive with a sync.
    private static func checkSync(_ app: AppState, _ albumPage: Page, _ ids: [String], _ check: (Bool, String) -> Void) async {
        app.credentials = await app.apiClient.currentCredentials()
        await app.performDeltaSync()
        try? await Task.sleep(for: .milliseconds(1200))
        StandInServer.state.withLock { $0.isDown = true }
        await app.checkServer()
        await wait { app.isServerLost }
        let wasLost = app.isServerLost
        await app.checkServer()
        StandInServer.state.withLock { $0.isDown = false }
        let stayedLost = app.isServerLost
        await wait(seconds: 5) { !app.isServerLost }
        check(wasLost && stayedLost && !app.isServerLost, "The app notices when the server is gone, and when it is back")
        try? await Task.sleep(for: .milliseconds(1200))

        let before = albumPage.shownCount
        let bucketPath = "/api/timeline/bucket"
        func loads() -> Int { StandInServer.count("GET", bucketPath) }

        var loadsBefore = loads()
        await app.performDeltaSync()
        await app.performDeltaSync()
        try? await Task.sleep(for: .milliseconds(300))
        check(loads() == loadsBefore, "A sync that brings nothing doesn't load the open album again")

        albumPage.scroll(to: 300)
        app.selectedAssetIds = [ids[20], ids[21]]
        try? await Task.sleep(for: .milliseconds(400))
        loadsBefore = loads()
        StandInServer.change(ids[20]) { $0.isTrashed = true }
        await app.performDeltaSync()
        await wait(seconds: 1) { albumPage.shownCount == before - 1 }
        check(
            albumPage.shownCount == before - 1 && loads() == loadsBefore,
            "A photo deleted on another device leaves the open album with the sync, without loading it again (\(albumPage.shownCount) of \(before - 1))"
        )
        check(app.selectedAssetIds == [ids[21]] && abs(albumPage.scrollY - 300) < 1, "The other photo stays selected and the page stays where it was scrolled (\(albumPage.scrollY))")

        StandInServer.change(ids[20]) { $0.isTrashed = false }
        await app.performDeltaSync()
        await wait { albumPage.shownCount == before }
        check(albumPage.shownCount == before, "It comes back when it is restored there")

        // One goes and one comes, so the number stays the same
        StandInServer.change("new", inAlbum: true) { $0 = .init() }
        StandInServer.change(ids[30]) { $0.isTrashed = true }
        app.selectedAssetIds = []
        await app.performDeltaSync()
        await wait { albumPage.shows("new") && !albumPage.shows(ids[30]) }
        check(albumPage.shows("new") && !albumPage.shows(ids[30]) && albumPage.shownCount == before, "A photo added to the album elsewhere shows up, also when another one left")
        check(abs(albumPage.scrollY - 300) < 1, "Loading the album again keeps the scroll position (\(albumPage.scrollY))")

        StandInServer.change(ids[21]) { $0.isFavorite = true }
        await app.performDeltaSync()
        check(app.current([StandInServer.record(ids[21])]).first?.isFavorite == true, "A favorite set elsewhere shows on open pages")

        // This Mac's own change comes back with the next sync
        try? await Task.sleep(for: .milliseconds(1200))
        await app.moveToTrash(ids: [ids[31]])
        loadsBefore = loads()
        StandInServer.change(ids[31]) { $0.isTrashed = true }
        await app.performDeltaSync()
        try? await Task.sleep(for: .milliseconds(300))
        check(loads() == loadsBefore && albumPage.shownCount == before - 1, "Changes made here don't make the page load again")

        // The server sends a photo's old state, then the deletion is confirmed before that sync ends
        StandInServer.change(ids[32]) { $0.isFavorite = true }
        StandInServer.state.withLock { $0.syncDelay = 0.5 }
        let sync = Task { await app.performDeltaSync() }
        try? await Task.sleep(for: .milliseconds(200))
        await app.moveToTrash(ids: [ids[32]])
        await sync.value
        StandInServer.state.withLock { $0.syncDelay = 0 }
        check(!app.timelineAssets.contains { $0.id == ids[32] } && !albumPage.shows(ids[32]), "A sync that started before a deletion doesn't bring the photo back")

        // Other pages
        StandInServer.change("tagged-before") { $0 = .init(isInAlbum: false, isTagged: true) }
        await app.performDeltaSync()
        let memories = Page(MemoriesSectionView(appState: app)), places = Page(PlacesMapView(appState: app)), tags = Page(TagsSectionView(appState: app))
        func requests(_ path: String) -> Int { StandInServer.count("GET", path) }
        await wait { requests("/api/memories") == 1 && requests("/api/map/markers") == 1 && !app.tags.isEmpty }
        try? await Task.sleep(for: .milliseconds(100))
        tags.selectFirstRow()
        await wait { tags.shownCount == 1 }
        let tagWorked = tags.shownCount == 1
        await app.performDeltaSync()
        try? await Task.sleep(for: .milliseconds(200))
        let quiet = requests("/api/memories") == 1 && requests("/api/map/markers") == 1
        StandInServer.change("tagged") { $0 = .init(isInAlbum: false, isTagged: true) }
        StandInServer.state.withLock { $0.syncLines.append(StandInServer.line("MemoryToAssetV1", ["memoryId": "m", "assetId": ids[40]])) }
        await app.performDeltaSync()
        await wait { requests("/api/memories") == 2 && requests("/api/map/markers") == 2 && tags.shownCount == 2 }
        check(
            quiet && requests("/api/memories") == 2 && requests("/api/map/markers") == 2 && tagWorked && tags.shownCount == 2,
            "Memories, Places and an open tag load again after changes, and only then (tag: \(tags.shownCount) of 2)"
        )
        withExtendedLifetime((memories, places)) {}

        // Without the sync stream, as with restricted API keys, the app only learns that something changed
        try? await Task.sleep(for: .milliseconds(1200))
        StandInServer.state.withLock { $0.hasStream = false }
        await app.performDeltaSync()
        await wait { albumPage.shownCount > 0 }
        try? await Task.sleep(for: .milliseconds(1200))
        let count = albumPage.shownCount
        StandInServer.state.withLock { $0.photos[ids[41]]?.isTrashed = true }
        await app.performDeltaSync()
        await wait { albumPage.shownCount == count - 1 }
        check(albumPage.shownCount == count - 1, "Without the sync stream, open albums still follow (\(albumPage.shownCount) of \(count - 1))")
        StandInServer.state.withLock { $0.hasStream = true }
        app.credentials = nil
    }

    /// Closed stacks in the Library. Immich keeps a trashed cover as the stack's cover.
    /// Closing the window while the app goes on in the background, and opening it again.
    private static func checkWindow(_ app: AppState, _ ids: [String], _ check: (Bool, String) -> Void) async {
        app.credentials = await app.apiClient.currentCredentials()
        await app.performDeltaSync()
        let library = Page(LibraryGrid(app: app))
        await wait { library.shows(ids[3]) }
        app.selectedAssetIds = [ids[1]]
        app.openViewer(assets: app.activeDisplayedGridAssets, selectedAssetId: ids[3], sourceRect: nil)
        app.showInspector = true
        app.closeWindowContents()
        check(app.timelineAssets.isEmpty && app.viewerAssets.isEmpty && !app.isWindowOpen, "Closing the window lets go of the photos and the viewer")
        await wait { !library.shows(ids[0]) }
        check(!library.shows(ids[0]), "and the page")

        StandInServer.change("new-photo") { _ in }
        let lists = StandInServer.count("GET", "/api/albums")
        await app.syncNow()
        check(app.timelineAssets.isEmpty && StandInServer.count("GET", "/api/albums") == lists, "Syncing goes on without the window, and loads no lists for it")

        app.openWindowContents()
        check(app.timelineAssets.contains { $0.id == "new-photo" }, "Opening it shows what was synced meanwhile")
        check(app.currentViewerAsset?.id == ids[3] && app.heroPhase == .open && app.showInspector && app.selectedAssetIds.contains(ids[1]),
              "with the same photo open, and the same selection")
        let total = app.timelineAssets.count
        try? await Task.sleep(for: .milliseconds(300))
        check(StandInServer.count("GET", "/api/albums") == lists, "Opening it asks for no lists that the page doesn't show")
        app.selectedSection = .albums
        app.closeWindowContents()
        await app.syncNow()
        app.openWindowContents()
        await wait { StandInServer.count("GET", "/api/albums") > lists }
        check(StandInServer.count("GET", "/api/albums") == lists + 1, "and once for the one it does")
        app.selectedSection = .library

        for _ in 0..<6 {
            app.closeWindowContents()
            app.closeWindowContents()
            app.openWindowContents()
            app.openWindowContents()
        }
        try? await Task.sleep(for: .seconds(2.2))
        check(app.isWindowOpen && app.timelineAssets.count == total && app.currentViewerAsset?.id == ids[3], "Closing and opening it quickly many times ends the same (\(app.timelineAssets.count))")

        StandInServer.change(ids[3]) { $0.isTrashed = true }
        app.closeWindowContents()
        await app.syncNow()
        app.openWindowContents()
        check(!app.isViewerVisible && app.timelineAssets.count == total - 1, "A photo deleted meanwhile isn't opened again")

        await wait { app.albums.first != nil }
        app.pageMemory.album = app.albums.first
        app.closeWindowContents()
        app.openWindowContents()
        let albums = Page(AlbumsSectionView(appState: app))
        await wait { albums.shownCount > 0 }
        check(albums.shownCount > 0, "The album that was open is open again (\(albums.shownCount))")

        app.selectedSection = .lockedFolder
        app.openViewer(assets: [StandInServer.record("photo-099")], selectedAssetId: "photo-099", sourceRect: nil)
        app.closeWindowContents()
        app.openWindowContents()
        check(!app.isViewerVisible, "A photo from the Locked Folder isn't shown again without the PIN")

        // What this app still asks for must not count in the next checks
        app.closeWindowContents()
        app.credentials = nil
        withExtendedLifetime(albums) {}
        try? await Task.sleep(for: .milliseconds(1500))
    }

    private static func checkStacks(_ app: AppState, _ check: (Bool, String) -> Void) async {
        func stack(_ name: String, _ size: Int) -> [String] {
            let ids = (0..<size).map { "\(name)-\($0)" }
            for id in ids { StandInServer.state.withLock { $0.photos[id] = .init(isInAlbum: false) } }
            try? app.database?.upsertAssets(ids.map {
                var record = StandInServer.record($0)
                record.stackId = name
                return record
            })
            try? app.database?.upsertStacks([StackRecord(id: name, primaryAssetId: ids[0])])
            app.reloadFromDatabase()
            return ids
        }
        func shown(_ name: String) -> [String] { app.activeDisplayedGridAssets.filter { $0.stackId == name }.map(\.id) }

        let three = stack("three", 3)
        let library = Page(LibraryGrid(app: app))
        await wait { library.shows(three[0]) }
        StandInServer.state.withLock { $0.delay = 0.4 }
        let deletion = Task { await app.moveToTrash(ids: [three[0]]) }
        try? await Task.sleep(for: .milliseconds(200))
        let waited = shown("three") == [three[0]] && app.stackCounts["three"] == 3
        _ = await deletion.value
        check(waited && shown("three") == [three[1]] && app.stackCounts["three"] == 2, "Deleting a stack's cover brings out the next photo as the cover (\(shown("three")))")
        await wait { library.shows(three[1]) }
        check(library.shows(three[1]) && !library.shows(three[0]), "The grid shows the new cover")
        StandInServer.state.withLock { $0.refuses = true }
        await app.moveToTrash(ids: [three[1]])
        StandInServer.state.withLock { $0.refuses = false; $0.delay = 0 }
        check(shown("three") == [three[1]] && app.stackCounts["three"] == 2, "A refused deletion leaves the stack as it was")
        await app.moveToTrash(ids: [three[1]])
        check(shown("three") == [three[2]] && app.stackCounts["three"] == 1, "The last photo of a stack stays, without a stack badge")
        await app.restoreFromTrash(ids: [three[0], three[1]])
        check(shown("three") == [three[0]] && app.stackCounts["three"] == 3, "Restoring brings back the stack with its old cover")

        let two = stack("two", 2)
        app.openViewer(assets: app.activeDisplayedGridAssets, selectedAssetId: two[0], sourceRect: nil)
        await app.moveToTrash(ids: [two[0]])
        app.closeViewerImmediately()
        check(shown("two") == [two[1]], "Deleting the cover of a stack of two in the viewer leaves the other photo in the Library")
        let archived = stack("archived", 3), locked = stack("locked", 3)
        await app.moveAssets(ids: [archived[0]], to: .archive)
        await app.moveAssets(ids: [locked[0]], to: .locked)
        check(shown("archived") == [archived[1]] && shown("locked") == [locked[1]], "Archiving or locking a cover also brings out the next photo")
    }

    struct LibraryGrid: View {
        let app: AppState
        var groupByMonth = false
        @State private var selection: Set<String> = []

        var body: some View {
            PhotoGridCollectionView(
                assets: app.activeDisplayedGridAssets, groupByMonth: groupByMonth, targetRowHeight: 60, targetColumns: 12,
                stackCounts: app.stackCounts, expandedStackIds: app.expandedStackIds, imageCache: app.imageCache, apiClient: app.apiClient,
                bridge: GridGeometryBridge(), selectedAssetIds: $selection, isTrashMode: false,
                onOpenAsset: { _, _ in }, onToggleStack: { _ in }, onToggleFavorite: { _ in }, onDeleteOrTrash: { _ in },
                onRestore: { _ in }, onCopyAssets: { _ in }, onShareAssets: { _, _ in }, onDownloadOriginal: { _ in },
                onAddToAlbum: { _ in }, onTagAssets: { _ in }, onScrollChanged: { _, _, _, _ in }, onLayoutUpdated: { _ in }
            )
        }
    }

    static func wait(seconds: Double = 3, until isDone: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !isDone(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// A page in a window that is never put on screen.
    @MainActor struct Page {
        private let window: NSWindow

        init(_ content: some View) {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: content.frame(width: 900, height: 700))
            window.layoutIfNeeded()
        }

        private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
            (view as? T) ?? view?.subviews.lazy.compactMap { find(type, in: $0) }.first
        }

        private var grid: NSCollectionView? {
            window.layoutIfNeeded()
            return find(NSCollectionView.self, in: window.contentView)
        }

        private var coordinator: PhotoGridCollectionView.Coordinator? { grid?.delegate as? PhotoGridCollectionView.Coordinator }

        func shows(_ id: String) -> Bool { coordinator?.parent.assets.contains { $0.id == id } == true && gridIds.contains(id) }

        /// What the grid's own data source hands out, which is what is on screen.
        private var gridIds: Set<String> {
            guard let grid, let coordinator else { return [] }
            var ids: Set<String> = []
            for section in 0..<grid.numberOfSections {
                for item in 0..<grid.numberOfItems(inSection: section) {
                    let path = IndexPath(item: item, section: section)
                    if let id = (coordinator.layout?.layoutResult.asset(at: path))?.id { ids.insert(id) }
                }
            }
            return ids
        }

        /// What the grid shows, in order, or `nil` when its tiles, headers or selection don't match its own list.
        func consistentIds(selected: Set<String>) -> [String]? {
            guard let grid, let coordinator, let result = coordinator.layout?.layoutResult,
                  grid.numberOfSections == result.sections.count,
                  (0..<grid.numberOfSections).allSatisfy({ grid.numberOfItems(inSection: $0) == result.sections[$0].items.count }) else { return nil }
            for path in grid.indexPathsForVisibleItems() {
                guard let item = grid.item(at: path) as? PhotoGridItem, let asset = result.asset(at: path), item.assetId == asset.id,
                      item.showsHeart == asset.isFavorite, let frame = result.frame(for: path), abs(item.view.frame.minY - frame.minY) < 1,
                      abs(item.view.frame.minX - frame.minX) < 1, item.isSelected == selected.contains(asset.id) else { return nil }
            }
            guard Set(grid.selectionIndexPaths.compactMap { result.asset(at: $0)?.id }) == selected else { return nil }
            return result.sections.flatMap { $0.items.map(\.id) }
        }

        /// Where a tile is in the visible part.
        func position(of id: String) -> CGFloat? {
            grid?.visibleItems().compactMap { $0 as? PhotoGridItem }.first { $0.assetId == id }.map { $0.view.frame.minY - scrollY }
        }

        /// The tiles in view, from the top.
        var visibleIds: [String] {
            (grid?.visibleItems() ?? []).compactMap { $0 as? PhotoGridItem }.filter { $0.view.frame.maxY > scrollY + 1 }
                .sorted { ($0.view.frame.minY, $0.view.frame.minX) < ($1.view.frame.minY, $1.view.frame.minX) }.compactMap(\.assetId)
        }

        func isDimmed(_ id: String) -> Bool {
            grid?.visibleItems().compactMap { $0 as? PhotoGridItem }.first { $0.assetId == id }?.isDimmed == true
        }

        func layout() { window.layoutIfNeeded() }

        /// The players of the videos on this page.
        var players: [AVPlayer] {
            window.layoutIfNeeded()
            func all(_ view: NSView) -> [AVPlayer] {
                ((view as? PlayerContainerNSView)?.playerLayer.player).map { [$0] } ?? view.subviews.flatMap(all)
            }
            return window.contentView.map(all) ?? []
        }

        func isSelected(_ id: String) -> Bool {
            grid?.visibleItems().compactMap { $0 as? PhotoGridItem }.first { $0.assetId == id }?.isSelected == true
        }

        /// Right-clicks a photo in view and picks something from its menu.
        func choose(_ title: String, for id: String) -> Bool {
            guard let grid, let view = grid.visibleItems().compactMap({ $0 as? PhotoGridItem }).first(where: { $0.assetId == id })?.view,
                  let event = NSEvent.mouseEvent(
                      with: .rightMouseDown, location: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil), modifierFlags: [],
                      timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                  ), let menu = grid.menu(for: event), let item = menu.items.first(where: { $0.title == title }), let action = item.action
            else { return false }
            return NSApp.sendAction(action, to: item.target, from: item)
        }

        func pressFavorite() { coordinator?.triggerFavoriteSelected() }

        var scrollY: CGFloat { grid?.enclosingScrollView?.contentView.bounds.origin.y ?? -1 }

        var contentHeight: CGFloat { grid?.frame.height ?? 0 }

        func scroll(to y: CGFloat) { grid?.enclosingScrollView?.contentView.scroll(to: NSPoint(x: 0, y: y)) }

        func selectFirstRow() {
            window.layoutIfNeeded()
            guard let table = find(NSTableView.self, in: window.contentView) else { return }
            for row in 0..<table.numberOfRows { table.selectRowIndexes([row], byExtendingSelection: false) }
        }

        var shownCount: Int {
            guard let grid else { return 0 }
            return (0..<grid.numberOfSections).reduce(0) { $0 + grid.numberOfItems(inSection: $1) }
        }

        func showsHeart(on id: String) -> Bool? {
            grid?.visibleItems().compactMap { $0 as? PhotoGridItem }.first { $0.assetId == id }.map(\.showsHeart)
        }
    }
}

/// Answers the few requests these checks make, with one album that holds every photo.
final class StandInServer: URLProtocol, @unchecked Sendable {
    struct Photo {
        var isTrashed = false
        var isFavorite = false
        var visibility = "timeline"
        var isInAlbum = true
        var isTagged = false
        var owner = "me"
    }

    /// Details of a photo, as JSON.
    struct Exif: @unchecked Sendable {
        var values: [String: Any]
        init(_ values: [String: Any]) { self.values = values }
    }

    struct State {
        /// Gone for good. One of them makes the server refuse the whole request.
        var missingIds: Set<String> = []
        var albumCover: String?
        var albumDescription = ""
        var exif: [String: Exif] = [:]
        /// With a PIN, the Locked Folder has to be unlocked before its photos can be changed.
        var pin: String?
        var isUnlocked = false
        var photos: [String: Photo] = [:]
        var refuses = false
        var isDown = false
        var refusedIds: Set<String> = []
        var delay: Double = 0
        /// Sent by the next sync, as JSON.
        var syncLines: [String] = []
        var syncDelay: Double = 0
        var hasStream = true
        var requests: [String: Int] = [:]
        /// The deletions, in the order they came in.
        var deletions: [String] = []
        var isTrashOff = false
        /// Photos by the group they are duplicates in.
        var duplicates: [String: [String]] = [:]
        var refusesAlbums = false
        /// Files that can be downloaded, and how many bytes are sent every tenth of a second.
        var files: [String: Int] = [:]
        var bytesPerStep = 100_000
        var hidesSize = false
        var failure: (status: Int, message: String)?
        /// What other devices changed that a sync doesn't tell in full.
        var albumName = "Album"
        var tags = ["tag"]
        var personName = "Ann"
        var details: [String: Data] = [:]
        /// The format of photos edited in Immich, whose edited version is one byte larger than the original.
        var edited: [String: String] = [:]
        var isAlbumShared = false
        var albumChangedAt = "1"
        var archiveWasEdited: Bool?
        var runningThumbnails = 0
        var mostThumbnailsAtOnce = 0
    }

    static func count(_ method: String, _ path: String) -> Int { state.withLock { $0.requests["\(method) \(path)"] ?? 0 } }
    static func photo(_ id: String) -> Photo { state.withLock { $0.photos[id] ?? Photo() } }

    static func record(_ id: String) -> AssetRecord {
        AssetRecord(id: id, ownerId: "me", localDateTime: "2026-05-01T12:00:00.000Z", width: 100, height: 100)
    }

    /// Something done on another device, which the next sync reports.
    static func change(_ id: String, inAlbum: Bool = false, _ change: (inout Photo) -> Void) {
        state.withLock { state in
            var photo = state.photos[id] ?? Photo()
            change(&photo)
            state.photos[id] = photo
            state.syncLines.append(line("AssetV2", [
                "id": id, "ownerId": "me", "type": "IMAGE", "localDateTime": "2026-05-01T12:00:00.000Z", "width": 100, "height": 100,
                "isFavorite": photo.isFavorite, "visibility": photo.visibility,
                "deletedAt": photo.isTrashed ? "2026-12-24T00:00:00.000Z" : NSNull()
            ]))
            if inAlbum { state.syncLines.append(line("AlbumToAssetV1", ["albumId": "album", "assetId": id])) }
        }
    }

    static let state = Mutex(State())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let method = request.httpMethod ?? "GET", path = request.url!.path()
        if path.hasSuffix("/original") { 
            let id = path.split(separator: "/").dropLast().last.map(String.init) ?? ""
            return sendFile(id, isEdited: request.url!.query()?.contains("edited=true") == true)
        }
        if path.hasSuffix("/thumbnail") { return sendThumbnail(path) }
        let isStream = path == "/api/sync/stream"
        let delay = Self.state.withLock { state in
            state.requests["\(method) \(path)", default: 0] += 1
            return isStream ? state.syncDelay : method == "GET" || path.hasPrefix("/api/sync") ? 0 : state.delay
        }
        let status: Int, data: Data
        if isStream, let lines = Self.takeSyncLines() {
            status = 200
            data = Data(lines.joined(separator: "\n").utf8)
        } else {
            let answer = Self.answer(method, path, query: request.url!.query() ?? "", body: Self.body(of: request))
            status = answer.0
            data = (try? JSONSerialization.data(withJSONObject: answer.1)) ?? Data()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// Every request made so far.
    static var total: Int { state.withLock { $0.requests.values.reduce(0, +) } }

    private func sendThumbnail(_ path: String) {
        Self.state.withLock {
            $0.requests["GET \(path)", default: 0] += 1
            $0.runningThumbnails += 1
            $0.mostThumbnailsAtOnce = max($0.mostThumbnailsAtOnce, $0.runningThumbnails)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [self] in
            Self.state.withLock { $0.runningThumbnails -= 1 }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: SelfTestRunner.makeSyntheticPNGData(width: 40, height: 30) ?? Data())
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func sendFile(_ id: String, isEdited: Bool) {
        let format = isEdited ? Self.state.withLock { $0.edited[id] } : nil
        Self.state.withLock { $0.requests["\(request.httpMethod ?? "GET") file", default: 0] += 1 }
        let (size, step, hidesSize, failure) = Self.state.withLock { ($0.files[id], $0.bytesPerStep, $0.hidesSize, $0.failure) }
        let body = failure.map { Data("{\"message\":\"\($0.message)\"}".utf8) } ?? Data(count: (size ?? 0) + (format == nil ? 0 : 1))
        var headers = hidesSize ? [:] : ["Content-Length": "\(body.count)"]
        if let format { headers["Content-Disposition"] = "inline; filename*=UTF-8''\(id).\(format)" }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: failure?.status ?? 200, httpVersion: nil,
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        send(request.httpMethod == "HEAD" ? Data() : body, step: step)
    }

    private func send(_ rest: Data, step: Int) {
        guard !rest.isEmpty else { client?.urlProtocolDidFinishLoading(self); return }
        client?.urlProtocol(self, didLoad: Data(rest.prefix(step)))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [self] in send(rest.dropFirst(step), step: step) }
    }

    private static func takeSyncLines() -> [String]? {
        state.withLock { state in
            guard state.hasStream else { return nil }
            defer { state.syncLines = [] }
            return state.syncLines + [line("SyncCompleteV1", [:])]
        }
    }

    static func line(_ type: String, _ data: [String: Any]) -> String {
        let line: [String: Any] = ["type": type, "data": data, "ack": type]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: line)) ?? Data(), as: UTF8.self)
    }

    private static func body(of request: URLRequest) -> [String: Any] {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private static func answer(_ method: String, _ path: String, query: String, body: [String: Any]) -> (Int, Any) {
        state.withLock { state in
            if state.isDown { return (502, ["message": "Bad gateway"]) }
            if path == "/api/assets/bulk-upload-check" {
                let files = body["assets"] as? [[String: Any]] ?? []
                return (200, ["results": files.map { ["id": $0["id"] ?? "", "action": "accept"] }])
            }
            if method == "POST", path == "/api/assets" {
                if let failure = state.failure { return (failure.status, ["message": failure.message]) }
                return (201, ["id": UUID().uuidString, "status": "created"])
            }
            if method == "DELETE" { state.deletions.append(path) }
            if method != "GET", state.refuses { return (400, ["message": "Not found or no asset.delete access"]) }
            let ids = body["ids"] as? [String] ?? []
            if method != "GET", !path.hasSuffix("/album/assets"), !state.missingIds.isDisjoint(with: ids) { return (400, ["message": "Not found"]) }
            let inAlbum = state.photos.filter { $0.value.isInAlbum && !$0.value.isTrashed && $0.value.visibility != "locked" }.keys.sorted()
            let listed = state.photos.filter { _, photo in
                if query.contains("visibility=locked") { return photo.visibility == "locked" && !photo.isTrashed }
                guard !photo.isTrashed, photo.visibility != "locked" else { return false }
                if query.contains("tagId") { return photo.isTagged }
                return query.contains("albumId") ? photo.isInAlbum : photo.visibility == "timeline"
            }.keys.sorted()
            let album: [String: Any] = [
                "id": "album", "albumName": state.albumName, "ownerId": "me", "assetCount": inAlbum.count,
                "description": state.albumDescription, "albumThumbnailAssetId": state.albumCover ?? NSNull(), "shared": state.isAlbumShared, "lastModifiedAssetTimestamp": state.albumChangedAt
            ]
            func details(_ id: String) -> [String: Any] {
                ["id": id, "type": "IMAGE", "ownerId": "me", "localDateTime": "2026-05-01T12:00:00.000Z", "exifInfo": state.exif[id]?.values ?? [:]]
            }
            switch (method, path) {
            case ("PATCH", "/api/albums/album"):
                state.albumName = body["albumName"] as? String ?? state.albumName
                state.albumDescription = body["description"] as? String ?? state.albumDescription
                state.albumCover = body["albumThumbnailAssetId"] as? String ?? state.albumCover
                return (200, album.merging([
                    "albumName": state.albumName, "description": state.albumDescription, "albumThumbnailAssetId": state.albumCover ?? NSNull()
                ]) { $1 })
            case ("PUT", "/api/people/ann"):
                state.personName = body["name"] as? String ?? ""
                return (200, ["id": "ann", "name": state.personName])
            case ("PUT", "/api/tags/tag/assets"), ("DELETE", "/api/tags/tag/assets"):
                return (200, ids.map { id -> [String: Any] in
                    let changes = state.photos[id]?.isTagged != (method == "PUT")
                    state.photos[id]?.isTagged = method == "PUT"
                    return ["id": id, "success": changes, "error": changes ? NSNull() : method == "PUT" ? "duplicate" : "not_found"]
                })
            case ("GET", "/api/auth/status"):
                return (200, ["pinCode": state.pin != nil, "isElevated": state.isUnlocked])
            case ("POST", "/api/auth/session/unlock"):
                guard body["pinCode"] as? String == state.pin else { return (400, ["message": "Wrong PIN code"]) }
                state.isUnlocked = true
            case ("POST", "/api/auth/session/lock"):
                state.isUnlocked = false
            case ("GET", _) where state.exif[String(path.dropFirst("/api/assets/".count))] != nil:
                return (200, details(String(path.dropFirst("/api/assets/".count))))
            case ("PUT", _) where state.exif[String(path.dropFirst("/api/assets/".count))] != nil:
                let id = String(path.dropFirst("/api/assets/".count))
                state.exif[id]?.values.merge(body) { $1 }
                return (200, details(id))
            case ("GET", "/api/server/features"):
                return (200, ["trash": !state.isTrashOff])
            case ("GET", "/api/duplicates"):
                return (200, state.duplicates.sorted { $0.key < $1.key }.map { group, photos in
                    ["duplicateId": group, "assets": photos.filter { state.photos[$0]?.isTrashed == false }.map(details)]
                })
            case ("DELETE", "/api/duplicates"):
                for id in ids { state.duplicates[id] = nil }
            case ("DELETE", "/api/albums/album"):
                if state.refusesAlbums { return (400, ["message": "Not found or no album.delete access"]) }
            case ("GET", "/api/albums/album"):
                return (200, album)
            case ("POST", "/api/download/archive"):
                state.archiveWasEdited = body["edited"] as? Bool
            case ("GET", "/api/albums"):
                if let asset = query.split(separator: "&").first(where: { $0.hasPrefix("assetId=") })?.dropFirst("assetId=".count) {
                    return (200, inAlbum.contains(String(asset)) ? [album] : [])
                }
                return (200, [album])
            case ("PUT", "/api/albums/album/assets"):
                return (200, ids.map { id -> [String: Any] in
                    if state.refusedIds.contains(id) { return ["id": id, "success": false, "error": "no_permission"] }
                    if state.photos[id]?.isInAlbum == true { return ["id": id, "success": false, "error": "duplicate"] }
                    state.photos[id]?.isInAlbum = true
                    return ["id": id, "success": true]
                })
            case ("GET", "/api/timeline/buckets"):
                return (200, [["timeBucket": "2026-05-01", "count": listed.count]])
            case ("GET", "/api/timeline/bucket"):
                return (200, [
                    "id": listed,
                    "ownerId": listed.map { state.photos[$0]!.owner },
                    "fileCreatedAt": listed.map { _ in "2026-05-01T12:00:00.000Z" },
                    "isImage": listed.map { _ in true },
                    "thumbhash": listed.map { _ in NSNull() },
                    "ratio": listed.map { _ in 1.0 },
                    "isFavorite": listed.map { state.photos[$0]!.isFavorite },
                    "visibility": listed.map { state.photos[$0]!.visibility }
                ])
            case ("GET", "/api/tags"):
                return (200, state.tags.map { ["id": $0, "name": $0, "value": $0] })
            case (_, "/api/sync/ack"):
                break
            case ("GET", "/api/users/me"):
                return (200, ["id": "me", "email": "someone@stand-in.test", "name": "Someone"])
            case ("GET", "/api/server/storage"):
                return (200, ["diskSizeRaw": 1000, "diskUseRaw": 10])
            case ("GET", "/api/people"):
                return (200, ["people": [["id": "ann", "name": state.personName]], "total": 1])
            case ("GET", _) where state.details[String(path.dropFirst("/api/assets/".count))] != nil:
                return (200, (try? JSONSerialization.jsonObject(with: state.details[String(path.dropFirst("/api/assets/".count))]!)) ?? [:])
            case ("GET", "/api/memories"), ("GET", "/api/map/markers"), ("GET", "/api/stacks"):
                return (200, [Any]())
            case ("DELETE", "/api/albums/album/assets"):
                return (200, ids.map { id in
                    let isRefused = state.refusedIds.contains(id)
                    if !isRefused { state.photos[id]?.isInAlbum = false }
                    return ["id": id, "success": !isRefused]
                })
            case ("DELETE", "/api/assets"):
                for id in ids { state.photos[id]?.isTrashed = true }
            case ("POST", "/api/trash/restore/assets"):
                for id in ids { state.photos[id]?.isTrashed = false }
            case ("PUT", "/api/assets"):
                if state.pin != nil, !state.isUnlocked, ids.contains(where: { state.photos[$0]?.visibility == "locked" }) {
                    return (400, ["message": "Not found or no asset.update access"])
                }
                if let group = body["duplicateId"] as? String { state.duplicates[group] = ids }
                for id in ids {
                    if body["visibility"] as? String == "locked", state.pin != nil { state.photos[id]?.isInAlbum = false }
                    if let favorite = body["isFavorite"] as? Bool { state.photos[id]?.isFavorite = favorite }
                    if let visibility = body["visibility"] as? String { state.photos[id]?.visibility = visibility }
                }
            case ("PUT", _) where path.hasPrefix("/api/assets/"):
                let id = String(path.dropFirst("/api/assets/".count))
                let favorite = body["isFavorite"] as? Bool ?? false
                state.photos[id]?.isFavorite = favorite
                return (200, ["id": id, "type": "IMAGE", "isFavorite": favorite])
            default:
                return (path.hasPrefix("/api/sync/stream") ? 403 : 404, ["message": "Not part of this check"])
            }
            return (200, [String: Any]())
        }
    }
}
