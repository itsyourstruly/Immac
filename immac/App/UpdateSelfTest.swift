import AppKit
import AVFoundation
import SwiftUI
import Synchronization

/// Checks what is saved for edited photos, how the viewer and shared albums follow other people and devices,
/// what an API key hides, and that players go when their video does.
extension AssetRemovalSelfTest {
    private struct Viewer: View {
        let app: AppState
        @Namespace private var namespace

        var body: some View {
            if app.isViewerVisible { HeroMediaViewerOverlay(appState: app, namespace: namespace) }
        }
    }

    static func checkUpdates(_ app: AppState, _ album: AlbumDTO, _ ids: [String], in folder: URL, _ check: (Bool, String) -> Void) async {
        await checkDownloads(app, ids, in: folder.appendingPathComponent("downloads", isDirectory: true), check)
        app.credentials = await app.apiClient.currentCredentials()
        await app.performDeltaSync()
        await checkViewer(app, ids, check)
        await checkSharedAlbum(app, album, ids, check)
        await checkAccess(app, check)
        await checkPlayers(app, check)
        await checkPriority(app, check)
        await checkNews(app, ids, check)
        let environment = Bundle.main.object(forInfoDictionaryKey: "LSEnvironment") as? [String: String]
        check(environment?["MallocSpaceEfficient"] == "1", "macOS is asked to give freed memory back")
        app.credentials = nil
        await pause(300)
    }

    private static func pause(_ milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    // MARK: - Downloads

    private static func checkDownloads(_ app: AppState, _ ids: [String], in folder: URL, _ check: (Bool, String) -> Void) async {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func asset(_ index: Int, _ name: String, type: String = "IMAGE") -> AssetRecord {
            AssetRecord(id: ids[index], ownerId: "me", type: type, originalFileName: name, localDateTime: "2026-05-01T12:00:00.000Z")
        }
        func files() -> [String: Int] {
            let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            defer { for url in urls { try? FileManager.default.removeItem(at: url) } }
            return Dictionary(uniqueKeysWithValues: urls.map { ($0.lastPathComponent, (try? Data(contentsOf: $0).count) ?? -1) })
        }
        StandInServer.state.withLock { state in
            for id in ids[0..<4] { state.files[id] = 100 }
            state.edited = [ids[1]: "jpg", ids[2]: "jpg"]
        }
        let plain = asset(0, "Plain.heic"), edited = asset(1, "Edited.heic"), other = asset(2, "Other.JPG"), video = asset(3, "Clip.mov", type: "VIDEO")

        await app.downloadOriginal(plain, to: folder.appendingPathComponent("Plain.heic"))
        await app.downloadOriginal(edited, to: folder.appendingPathComponent("Edited.heic"))
        let single = files()
        check(single == ["Plain.heic": 100, "Edited.jpg": 101], "A download gives the edited version with its own ending, or the untouched original (\(single.sorted { $0.key < $1.key }))")
        try? Data(count: 7).write(to: folder.appendingPathComponent("Edited.jpg"))
        await app.downloadOriginals([plain, edited, other, video], to: folder)
        let several = files()
        check(several == ["Plain.heic": 100, "Edited.jpg": 7, "Edited 2.jpg": 101, "Other.JPG": 101, "Clip.mov": 100],
              "So do several, without replacing a file that is there (\(several.sorted { $0.key < $1.key }))")
        _ = try? await app.apiClient.downloadArchive(assetIds: ids, destinationURL: folder.appendingPathComponent("a.zip"))
        _ = files()
        check(StandInServer.state.withLock { $0.archiveWasEdited } == true, "An archive is asked for with edited versions")

        // Dragged out, where the name must be known before the file is
        let heads = StandInServer.count("HEAD", "file")
        let clash = AssetRecord(id: ids[0], ownerId: "me", originalFileName: "Edited.jpg", localDateTime: "2026-05-01T12:00:00.000Z")
        let providers = [plain, edited, other, video, clash].map { SharingHelper.makeFilePromiseProvider(for: $0, appState: app) }
        SharingHelper.prepareToDragTogether(providers.map { NSDraggingItem(pasteboardWriter: $0) })
        await wait { StandInServer.count("HEAD", "file") == heads + 2 }
        await pause(200)
        let written = WrittenCount()
        for provider in providers {
            guard let delegate = provider.delegate as? AssetFilePromiseDelegate else { continue }
            let url = folder.appendingPathComponent(delegate.filePromiseProvider(provider, fileNameForType: provider.fileType))
            let promise = UncheckedBox(value: (delegate, provider))
            DispatchQueue.global().async {
                promise.value.0.filePromiseProvider(promise.value.1, writePromiseTo: url) { _ in written.value.withLock { $0 += 1 } }
            }
        }
        await wait(seconds: 5) { written.value.withLock { $0 } == 5 }
        let dragged = files()
        check(dragged == ["Plain.heic": 100, "Edited edited.jpg": 101, "Other.JPG": 101, "Clip.mov": 100, "Edited.jpg": 100],
              "Dragging out gives the same, with names that don't collide (\(dragged.sorted { $0.key < $1.key }))")
        check(StandInServer.count("HEAD", "file") == heads + 2, "and asks only about photos that could change their ending (\(StandInServer.count("HEAD", "file") - heads))")
    }

    private final class WrittenCount: Sendable { let value = Mutex(0) }
    private struct UncheckedBox<Value>: @unchecked Sendable { let value: Value }

    // MARK: - Deleted on another device

    private static func checkViewer(_ app: AppState, _ ids: [String], _ check: (Bool, String) -> Void) async {
        func deleteElsewhere(_ deleted: [String]) async {
            for id in deleted { StandInServer.change(id) { $0.isTrashed = true } }
            await app.performDeltaSync()
        }
        let photos = ids[40...45].map { StandInServer.record($0) }
        app.openViewer(assets: photos, selectedAssetId: ids[42], sourceRect: nil)
        app.heroPhase = .open
        await deleteElsewhere([ids[42]])
        check(app.currentViewerAsset?.id == ids[43] && app.viewerAssets.count == 5, "The viewer goes to the next photo when the open one is deleted elsewhere")
        await deleteElsewhere([ids[40]])
        check(app.currentViewerAsset?.id == ids[43] && app.viewerAssets.count == 4, "It stays when another one is")
        app.stepViewer(by: 2)
        await deleteElsewhere([ids[45]])
        check(app.currentViewerAsset?.id == ids[44], "After the last one it goes to the one before")

        // An edit isn't lost
        let session = PhotoEditSession(asset: StandInServer.record(ids[44]))
        app.photoEditor = session
        session.update { $0.flip() }
        await deleteElsewhere([ids[44]])
        check(app.photoEditor === session && session.hasChanges && app.currentViewerAsset?.id == ids[44] && app.statusToast?.contains("deleted on another device") == true,
              "Unsaved changes stay open, and a message says that the photo was deleted (\(session.hasChanges), \(app.photoEditor != nil), \(app.statusToast ?? "-"))")
        app.discardPhotoEdit()
        check(app.photoEditor == nil && app.currentViewerAsset?.id == ids[43], "The viewer moves on once they are dropped")
        app.photoEditor = PhotoEditSession(asset: StandInServer.record(ids[43]))
        await deleteElsewhere([ids[43]])
        check(app.photoEditor == nil && app.currentViewerAsset?.id == ids[41], "An editor without changes closes")
        await deleteElsewhere([ids[41]])
        check(!app.isViewerVisible && app.viewerAssets.isEmpty, "Without another photo the viewer closes")

        // Without the sync stream, only what is listed tells
        StandInServer.state.withLock { $0.hasStream = false }
        await app.performDeltaSync()
        app.openViewer(assets: ids[50...52].map { StandInServer.record($0) }, selectedAssetId: ids[51], sourceRect: nil)
        app.heroPhase = .open
        StandInServer.state.withLock { $0.photos[ids[51]]?.isTrashed = true }
        await app.performDeltaSync()
        check(app.currentViewerAsset?.id == ids[52], "The same goes for a server without the sync stream")
        app.closeViewerImmediately()
        StandInServer.state.withLock { $0.hasStream = true }
        await app.syncEngine?.signInChanged()
        await app.performDeltaSync()
    }

    // MARK: - Shared albums

    private static func checkSharedAlbum(_ app: AppState, _ album: AlbumDTO, _ ids: [String], _ check: (Bool, String) -> Void) async {
        let theirs = ids[70..<74]
        StandInServer.state.withLock { state in
            state.isAlbumShared = true
            for id in theirs { state.photos[id]?.owner = "friend" }
        }
        guard let shared = try? await app.apiClient.fetchAlbum(id: album.id) else { return check(false, "The shared album loads") }
        let expected = StandInServer.state.withLock { $0.photos.values.count { $0.isInAlbum && !$0.isTrashed } }
        let page = Page(AlbumDetailView(appState: app, album: shared, backTitle: "Shared", onBack: {}, onChanged: {}))
        await wait { page.shownCount == expected }
        // The app looks for changes only when that is a while ago
        await pause(3200)

        func tell(_ id: String, isTrashed: Bool) {
            StandInServer.state.withLock { state in
                state.photos[id]?.isTrashed = isTrashed
                state.syncLines.append(StandInServer.line("AlbumAssetUpdateV2", [
                    "id": id, "ownerId": "friend", "type": "IMAGE", "localDateTime": "2026-05-01T12:00:00.000Z",
                    "deletedAt": isTrashed ? "2026-12-24T00:00:00.000Z" : NSNull()
                ]))
            }
        }
        var before = StandInServer.total
        app.openViewer(assets: [StandInServer.record(ids[70]), StandInServer.record(ids[60])], selectedAssetId: ids[70], sourceRect: nil)
        app.heroPhase = .open
        tell(ids[70], isTrashed: true)
        app.becameActive()
        await wait { page.shownCount == expected - 1 }
        await pause(300)
        check(page.shownCount == expected - 1 && StandInServer.total == before + 2,
              "A photo that someone else trashed leaves the open shared album when the app becomes active (\(StandInServer.total - before) requests)")
        check(app.currentViewerAsset?.id == ids[60], "The viewer moves on from it as well")
        app.closeViewerImmediately()
        check(!app.trashedAssets.contains { $0.id == ids[70] }, "It isn't in this library's Trash")
        await pause(1200)
        tell(ids[70], isTrashed: false)
        await app.performDeltaSync()
        await wait { page.shownCount == expected }
        check(page.shownCount == expected, "It is back when they restore it (\(page.shownCount) of \(expected))")

        // With an API key there is no stream, so the album itself is asked
        await pause(3200)
        StandInServer.state.withLock { $0.hasStream = false }
        await app.performDeltaSync(isCatchUp: true)
        await pause(1500)
        app.lookAgain()
        await pause(1300)
        before = StandInServer.total
        app.lookAgain()
        await pause(500)
        check(StandInServer.total == before + 1, "With an API key, looking for changes is one request (\(StandInServer.total - before))")
        await pause(1000)
        StandInServer.state.withLock { $0.photos[ids[71]]?.isTrashed = true; $0.albumChangedAt = "2" }
        app.lookAgain()
        await wait { page.shownCount == expected - 1 }
        check(page.shownCount == expected - 1, "and the album is loaded again when something is different")
        withExtendedLifetime(page) {}
        StandInServer.state.withLock { $0.hasStream = true; $0.isAlbumShared = false }
        await app.syncEngine?.signInChanged()
        await app.performDeltaSync()
    }

    // MARK: - API keys

    private static func checkAccess(_ app: AppState, _ check: (Bool, String) -> Void) async {
        let all: [SidebarSection] = [.library, .albums, .favorites, .shared, .archive, .trash, .people, .places, .memories, .tags, .duplicates, .lockedFolder]
        let key = app.credentials
        app.capabilities = .full
        let withFullKey = all.filter { !app.isAvailable($0) }, canLock = app.gridBridge.access.canLock
        app.selectedSection = .people
        app.capabilities = APIKeyCapabilities(isRestricted: true, permissions: ["asset.read", "asset.view", "album.read"])
        let withSmallKey = all.filter(app.isAvailable), page = app.selectedSection, access = app.gridBridge.access
        check(withFullKey == [.lockedFolder] && !canLock, "A key that may do everything hides only the Locked Folder (\(withFullKey.map(\.rawValue)))")
        check(withSmallKey == [.library, .albums, .favorites, .shared, .archive, .trash] && page == .library && !app.capabilities.canFollowChanges
            && access == GridAccess(canDownload: false, canUpdate: false, canDelete: false, canAddToAlbums: false, canTag: false, canLock: false),
              "A small key hides the pages and menu items it has no permission for (\(withSmallKey.map(\.rawValue)))")
        app.capabilities = .full
        app.credentials = key.map { StoredCredentials(serverURL: $0.serverURL, authMode: .sessionToken, secret: $0.secret, userId: $0.userId) }
        check(all.allSatisfy(app.isAvailable) && app.gridBridge.access == GridAccess(), "A password sign-in hides nothing")
        app.credentials = key
        app.selectedSection = .library
    }

    // MARK: - Players

    private static func checkPlayers(_ app: AppState, _ check: (Bool, String) -> Void) async {
        final class Seen { weak var player: AVPlayer?; init(_ player: AVPlayer) { self.player = player } }
        let videos = (0..<5).map { AssetRecord(id: "video-\($0)", ownerId: "me", type: "VIDEO", originalFileName: "v.mov", localDateTime: "2026-05-01T12:00:00.000Z") }
        app.openViewer(assets: videos, selectedAssetId: "video-0", sourceRect: nil)
        let page = Page(Viewer(app: app))
        var seen: [Seen] = [], sections = 0
        for index in videos.indices {
            if index > 0 { app.stepViewer(by: 1) }
            await wait(seconds: 4) { page.players.contains { player in !seen.contains { $0.player === player } } }
            let players = page.players
            sections = max(sections, players.count)
            for player in players where !seen.contains(where: { $0.player === player }) { seen.append(Seen(player)) }
        }
        let made = seen.count, held = seen.count { $0.player?.currentItem != nil }
        check(made >= 5 && held <= 1 && sections <= 1, "Stepping through videos keeps one player (\(made) made, \(held) with a video)")
        // The window makes the viewer's view again with every change of its own
        app.heroPhase = .open
        let start = app.viewerStart?.images
        _ = HeroMediaViewerOverlay(appState: app, namespace: Namespace().wrappedValue)
        check(start != nil && app.viewerStart?.images === start, "The open photo isn't loaded again when the window is drawn again")
        app.closeViewerImmediately()
        page.layout()
        await wait { seen.allSatisfy { $0.player?.currentItem == nil } }
        await pause(500)
        check(seen.allSatisfy { $0.player?.currentItem == nil } && page.players.isEmpty, "Closing the viewer lets go of the last one (\(seen.count { $0.player != nil }) objects left)")
        withExtendedLifetime(page) {}
    }

    // MARK: - News from elsewhere

    private static func checkNews(_ app: AppState, _ ids: [String], _ check: (Bool, String) -> Void) async {
        let own = OwnChanges(), now = Date()
        func after(_ seconds: Double) -> Date { now + seconds }
        own.note(["photo"], at: now)
        own.note(["upload"], settlingFor: OwnChanges.processingTime, at: now)
        let waits = own.explain("photo", at: after(5000)) && !own.explain("other", at: now)
        own.synced(since: after(-1), at: after(5000))
        let stillWaits = own.explain("photo", at: after(5000))
        own.synced(since: after(1), at: after(2))
        check(waits && stillWaits && own.explain("photo", at: after(5)) && !own.explain("photo", at: after(20)) && own.explain("photo", onlyDetails: true, at: after(20)),
              "A change made here is expected back with the next sync, however late, and its details a little longer")
        own.synced(since: after(200), at: after(201))
        check(!own.explain("photo", onlyDetails: true, at: after(201)) && own.explain("upload", onlyDetails: true, at: after(201)) && !own.explain("upload", at: after(201)),
              "Immich may take an hour to process an upload, but moving it elsewhere is news")

        var news = 0
        app.onLibraryNews = { news += 1 }
        defer { app.onLibraryNews = nil }
        /// Whether a sync that brings this counts as news.
        func isNews(_ lines: [(String, [String: Any])] = [], reset: Bool = false) async -> Bool {
            StandInServer.state.withLock { $0.syncLines += lines.map { StandInServer.line($0.0, $0.1) } }
            let before = news
            await app.performDeltaSync(reset: reset)
            while app.syncState.isSpinning { try? await Task.sleep(for: .milliseconds(50)) }
            return news > before
        }
        func change(_ id: String, _ change: (inout StandInServer.Photo) -> Void) async -> Bool {
            StandInServer.change(id, change)
            return await isNews()
        }
        func person(_ id: String, _ name: String) -> (String, [String: Any]) { ("PersonV1", ["id": id, "ownerId": "me", "name": name]) }
        func album(_ id: String, _ name: String) -> (String, [String: Any]) { ("AlbumV1", ["id": id, "ownerId": "me", "name": name]) }

        let quiet = await isNews()
        // The checks before this one left it with another size
        _ = await change(ids[10]) { _ in }
        let same = await change(ids[10]) { _ in }
        check(!quiet && !same, "A sync that finds nothing new isn't news (\(quiet), \(same))")
        var found: [String: Bool] = [:]
        found["new"] = await change("elsewhere") { _ in }
        found["favorite"] = await change(ids[10]) { $0.isFavorite = true }
        found["trashed"] = await change(ids[11]) { $0.isTrashed = true }
        found["archived"] = await change(ids[12]) { $0.visibility = "archive" }
        found["details"] = await isNews([("AssetExifV1", ["assetId": ids[13], "description": "Beach"])])
        found["deleted"] = await isNews([("AssetDeleteV1", ["assetId": ids[14]])])
        found["album"] = await isNews([album("trip", "Trip")])
        found["in album"] = await isNews([("AlbumToAssetV1", ["albumId": "trip", "assetId": ids[15]])])
        found["person"] = await isNews([person("bea", "Bea")])
        check(found.values.allSatisfy { $0 }, "Changes from another device are news (not: \(found.filter { !$0.value }.keys.sorted()))")

        found = [:]
        found["album again"] = await isNews([album("trip", "Trip"), ("AlbumToAssetV1", ["albumId": "trip", "assetId": ids[15]])])
        found["face"] = await isNews([person("unknown", "")])
        found["video part"] = await change("motion") { $0.visibility = "hidden" }
        found["video part gone"] = await isNews([("AssetDeleteV1", ["assetId": "motion"])])
        found["deleted twice"] = await isNews([("AssetDeleteV1", ["assetId": ids[14]])])
        StandInServer.change(ids[16]) { $0.isFavorite = true }
        found["first sync"] = await isNews(reset: true)
        check(!found.values.contains(true), "What is known already, what Immich does by itself and the first sync aren't (\(found.filter(\.value).keys.sorted()))")

        found = [:]
        await app.toggleFavorite([StandInServer.record(ids[20])])
        found["favorite"] = await change(ids[20]) { $0.isFavorite = true }
        await app.moveToTrash(ids: [ids[21]])
        found["trashed"] = await change(ids[21]) { $0.isTrashed = true }
        await app.moveToTrash(ids: [ids[22]], force: true)
        found["deleted"] = await isNews([("AssetDeleteV1", ["assetId": ids[22]])])
        _ = try? await app.apiClient.updateAsset(id: ids[23], update: AssetUpdateRequest(rating: 3))
        found["details"] = await isNews([("AssetExifV1", ["assetId": ids[23], "rating": 3])])
        _ = try? await app.apiClient.addAssetsToAlbum(albumId: "trip", assetIds: [ids[24]])
        found["album"] = await isNews([album("trip", "Trip"), ("AlbumToAssetV1", ["albumId": "trip", "assetId": ids[24]])])
        _ = try? await app.apiClient.updatePerson(id: "bea", update: PersonUpdateRequest(name: "Beatrice"))
        found["person"] = await isNews([person("bea", "Beatrice")])
        if let upload = try? await app.uploadManager.uploadEditedPhoto(Data(count: 10), fileName: "a.jpg", createdAt: now, visibility: "timeline") {
            found["upload"] = await change(upload) { _ in }
            found["processed"] = await isNews([("AssetExifV1", ["assetId": upload, "city": "Rome"]), person("new face", "")])
        }
        check(found.count == 8 && !found.values.contains(true), "This Mac's own changes and uploads that come back aren't (\(found.count), \(found.filter(\.value).keys.sorted()))")
        StandInServer.change(ids[25]) { $0.isFavorite = true }
        let mixed = await change(ids[20]) { $0.isFavorite = true }
        check(mixed, "Together with something from elsewhere they are")

        StandInServer.state.withLock { $0.hasStream = false }
        await app.performDeltaSync()
        let counted = await isNews()
        StandInServer.state.withLock { $0.photos["listed"] = .init() }
        let listed = await isNews()
        await app.syncEngine?.signInChanged()
        await app.moveToTrash(ids: [ids[26]])
        let trashedHere = await isNews()
        check(!counted && listed && !trashedHere, "The same goes for a server without the sync stream (\(counted), \(listed), \(trashedHere))")
        StandInServer.state.withLock { $0.hasStream = true }
        await app.syncEngine?.signInChanged()
        app.onLibraryNews = nil
        StandInServer.change(ids[27]) { $0.isFavorite = true }
        let unasked = try? await app.syncEngine?.performSync()
        check(unasked?.changes.assets[ids[27]] != nil && unasked?.isNews == false, "Without the menu bar icon nothing is compared")
    }

    // MARK: - Priority

    /// How long this process has computed at normal and high priority, and at the low ones, in seconds.
    private static var computed: (high: Double, low: Double) {
        var info = rusage_info_v4()
        withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        func seconds(_ ticks: UInt64) -> Double { Double(ticks) * Double(base.numer) / Double(base.denom) / 1e9 }
        return (seconds(info.ri_cpu_time_qos_user_initiated + info.ri_cpu_time_qos_user_interactive + info.ri_cpu_time_qos_default + info.ri_cpu_time_qos_legacy),
                seconds(info.ri_cpu_time_qos_utility + info.ri_cpu_time_qos_background + info.ri_cpu_time_qos_maintenance))
    }

    private static func checkPriority(_ app: AppState, _ check: (Bool, String) -> Void) async {
        func sync() async -> (high: Double, low: Double) {
            StandInServer.state.withLock { state in
                state.syncLines += (0..<6000).map { StandInServer.line("AssetV2", [
                    "id": "many-\($0)", "ownerId": "me", "type": "IMAGE", "localDateTime": "2025-05-01T12:00:00.000Z",
                    "thumbhash": UUID().uuidString, "visibility": "timeline"
                ]) }
            }
            let before = computed
            await app.performDeltaSync()
            let after = computed
            return (after.high - before.high, after.low - before.low)
        }
        let open = await sync()
        app.isWindowOpen = false
        let closed = await sync()
        app.isWindowOpen = true
        func text(_ time: (high: Double, low: Double)) -> String { String(format: "%.2f s high, %.2f s low", time.high, time.low) }
        check(closed.low > closed.high && closed.low > 0.05, "Without a window a sync runs at low priority (open: \(text(open)); closed: \(text(closed)))")
    }
}
