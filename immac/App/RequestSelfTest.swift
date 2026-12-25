import SwiftUI
import Synchronization

/// Counts what the app asks the server for, and checks that changes made on other devices still show.
extension AssetRemovalSelfTest {
    private struct InfoPanel: View {
        let app: AppState
        var body: some View {
            if let asset = app.currentViewerAsset { AssetInfoInspectorView(asset: asset, appState: app) }
        }
    }

    static func checkRequests(_ app: AppState, _ ids: [String], _ check: (Bool, String) -> Void) async {
        func pause(_ milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }
        func count(_ path: String) -> Int { StandInServer.count("GET", path) }
        func details(_ id: String, _ description: String, tags: [String] = [], rating: Int = 0) {
            let answer: [String: Any] = [
                "id": id, "ownerId": "me", "type": "IMAGE", "localDateTime": "2026-05-01T12:00:00.000Z", "visibility": "timeline",
                "exifInfo": ["description": description, "rating": rating],
                "people": [Any](), "tags": tags.map { ["id": $0, "name": $0, "value": $0] }
            ]
            let data = (try? JSONSerialization.data(withJSONObject: answer)) ?? Data()
            StandInServer.state.withLock { $0.details[id] = data }
        }
        func tell(_ type: String, _ data: [String: Any]) {
            let line = StandInServer.line(type, data)
            StandInServer.state.withLock { $0.syncLines.append(line) }
        }

        app.credentials = await app.apiClient.currentCredentials()
        await app.syncNow()
        await wait { count("/api/server/storage") == 1 }
        await pause(200)

        // Syncs
        var before = StandInServer.total
        await app.syncNow()
        await app.performDeltaSync(isCatchUp: true)
        await pause(300)
        check(StandInServer.total == before + 2, "A sync with nothing new is one request (\(StandInServer.total - before) for two)")

        before = StandInServer.total
        StandInServer.change(ids[1]) { $0.isFavorite = true }
        app.serverChanged()
        await wait { app.favoriteAssets.contains { $0.id == ids[1] } }
        await pause(300)
        check(app.favoriteAssets.contains { $0.id == ids[1] } && StandInServer.total == before + 2,
              "A favorite set elsewhere is there after two requests (\(StandInServer.total - before))")

        before = StandInServer.total
        tell("AssetExifV1", ["assetId": ids[2], "description": "Sunset", "rating": 4])
        tell("AssetV2", ["id": ids[3], "ownerId": "me", "type": "IMAGE", "localDateTime": "2020-02-03T12:00:00.000Z", "visibility": "timeline"])
        app.serverChanged()
        await wait { app.timelineAssets.contains { $0.id == ids[3] && $0.localDateTime.hasPrefix("2020") } }
        await pause(300)
        let described = app.timelineAssets.first { $0.id == ids[2] }
        check(described?.description == "Sunset" && described?.rating == 4 && app.timelineAssets.contains { $0.id == ids[3] && $0.localDateTime.hasPrefix("2020") }
            && StandInServer.total == before + 2, "So are a description, a rating and a date (\(StandInServer.total - before))")

        // Lists a sync only hints at
        app.selectedSection = .albums
        let albums = Page(AlbumsSectionView(appState: app))
        await wait { app.albums.first?.albumName == "Album" }
        await pause(300)
        before = StandInServer.total
        StandInServer.state.withLock { $0.albumName = "Trip" }
        tell("AlbumV2", ["id": "album", "ownerId": "me", "name": "Trip"])
        app.serverChanged()
        await wait(seconds: 5) { app.albums.first?.albumName == "Trip" }
        await pause(300)
        check(app.albums.first?.albumName == "Trip" && StandInServer.total == before + 3, "An album renamed elsewhere changes on the open page (\(StandInServer.total - before))")
        withExtendedLifetime(albums) {}

        app.selectedSection = .library
        before = StandInServer.total
        StandInServer.state.withLock { $0.personName = "Anna"; $0.albumName = "Trip 2" }
        tell("PersonV1", ["id": "ann", "ownerId": "me", "name": "Anna"])
        tell("AlbumV2", ["id": "album", "ownerId": "me", "name": "Trip 2"])
        await app.performDeltaSync()
        await pause(300)
        check(StandInServer.total == before + 2, "While another page is open, no list is loaded for them (\(StandInServer.total - before))")
        app.selectedSection = .people
        let people = Page(PeopleSectionView(appState: app))
        await wait { app.people.first?.name == "Anna" }
        app.selectedSection = .albums
        let again = Page(AlbumsSectionView(appState: app))
        await wait { app.albums.first?.albumName == "Trip 2" }
        check(app.people.first?.name == "Anna" && app.albums.first?.albumName == "Trip 2", "but they are up to date when their page opens")
        withExtendedLifetime((people, again)) {}

        // Tags leave no trace in a sync
        StandInServer.state.withLock { $0.tags.append("holiday") }
        details(ids[5], "Beach", tags: ["holiday"], rating: 3)
        app.selectedSection = .tags
        let tagLoads = count("/api/tags")
        let tags = Page(TagsSectionView(appState: app))
        await wait { app.tags.contains { $0.id == "holiday" } }
        await pause(200)
        check(app.tags.contains { $0.id == "holiday" } && count("/api/tags") == tagLoads + 1, "A tag made elsewhere is on the Tags page when it opens (\(count("/api/tags") - tagLoads))")
        StandInServer.state.withLock { $0.tags.append("later") }
        app.serverChanged()
        await wait(seconds: 5) { app.tags.contains { $0.id == "later" } }
        check(app.tags.contains { $0.id == "later" }, "and one made while the page is open follows the server's next report")
        withExtendedLifetime(tags) {}
        app.selectedSection = .library

        // The info panel
        for id in ids[6...12] { details(id, id) }
        app.openViewer(assets: app.timelineAssets.filter { ids[5...12].contains($0.id) }.sorted { $0.id < $1.id }, selectedAssetId: ids[5], sourceRect: nil)
        await pause(500)
        before = StandInServer.total
        let panel = Page(InfoPanel(app: app))
        await wait { app.currentViewerAsset?.description == "Beach" }
        await pause(300)
        check(app.currentViewerAsset?.description == "Beach" && app.currentViewerAsset?.rating == 3 && StandInServer.total == before + 1,
              "Opening the info panel is one request (\(StandInServer.total - before))")

        details(ids[5], "Beach at noon")
        app.serverChanged()
        await wait(seconds: 6) { app.currentViewerAsset?.description == "Beach at noon" }
        check(app.currentViewerAsset?.description == "Beach at noon", "An open panel follows the server's reports")

        await pause(1200)
        before = StandInServer.total
        for _ in 0..<5 {
            app.stepViewer(by: 1)
            await pause(80)
        }
        await wait { app.currentViewerAsset?.description == ids[10] }
        await pause(500)
        check(app.currentViewerAsset?.description == ids[10] && StandInServer.total == before + 1,
              "Flipping through photos asks only for the one it stops at (\(StandInServer.total - before))")
        withExtendedLifetime(panel) {}
        app.closeViewerImmediately()

        // Changes made here
        let syncs = StandInServer.count("POST", "/api/sync/stream")
        for id in ids[20..<30] {
            await app.toggleFavorite([StandInServer.record(id)])
            StandInServer.change(id) { $0.isFavorite = true }
            app.serverChanged()
            await pause(100)
        }
        await wait(seconds: 6) { StandInServer.count("POST", "/api/sync/stream") > syncs }
        await pause(500)
        check(StandInServer.count("POST", "/api/sync/stream") == syncs + 1, "Ten changes made here come back with one sync (\(StandInServer.count("POST", "/api/sync/stream") - syncs))")

        await checkThumbnails(app, check)
        app.credentials = nil
    }

    private static func checkThumbnails(_ app: AppState, _ check: (Bool, String) -> Void) async {
        let cache = app.imageCache
        func load(_ id: String) -> Task<Bool, Never> {
            Task { (try? await cache.loadImage(assetId: id, variant: .thumbnail, thumbhash: nil, maxPixelSize: 128)) != nil }
        }
        func requests(_ prefix: String) -> [Int] {
            StandInServer.state.withLock { $0.requests.filter { $0.key.hasPrefix("GET /api/assets/\(prefix)") && $0.key.hasSuffix("/thumbnail") }.map(\.value) }
        }
        // Scrolled past, except for the last ten
        let tiles = (0..<200).map { load("tile-\($0)") }
        try? await Task.sleep(for: .milliseconds(50))
        tiles.dropLast(10).forEach { $0.cancel() }
        var shown = 0
        for tile in tiles.suffix(10) where await tile.value { shown += 1 }
        let made = requests("tile-")
        check(shown == 10 && made.count <= 10 + ImageCacheManager.downloadsAtOnce && made.allSatisfy { $0 == 1 },
              "Tiles scrolled past aren't asked for (\(made.count) requests for 200)")
        check(StandInServer.state.withLock { $0.mostThumbnailsAtOnce } <= ImageCacheManager.downloadsAtOnce, "Only a few are asked for at once")

        let same = (0..<5).map { _ in load("same") }
        same[0].cancel()
        var loaded = 0
        for task in same.dropFirst() where await task.value { loaded += 1 }
        check(loaded == 4 && requests("same") == [1], "Everyone who wants a picture shares one request, also when one of them gives up")
    }
}
