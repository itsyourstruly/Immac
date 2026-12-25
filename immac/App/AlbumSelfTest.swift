import SwiftUI
import Synchronization

/// Checks that a photo picked in a grid's menu really ends up in the album, and that a refusal is told.
extension AssetRemovalSelfTest {
    private struct SelectingGrid: View {
        @Bindable var app: AppState

        var body: some View {
            PhotoGridCollectionView(
                assets: app.activeDisplayedGridAssets, groupByMonth: false, targetRowHeight: 60, targetColumns: 12,
                stackCounts: [:], expandedStackIds: [], imageCache: app.imageCache, apiClient: app.apiClient,
                bridge: GridGeometryBridge(), selectedAssetIds: $app.selectedAssetIds, isTrashMode: false,
                onOpenAsset: { _, _ in }, onToggleStack: { _ in }, onToggleFavorite: { _ in }, onDeleteOrTrash: { _ in },
                onRestore: { _ in }, onCopyAssets: { _ in }, onShareAssets: { _, _ in }, onDownloadOriginal: { _ in },
                onAddToAlbum: { app.pickAlbums(for: $0) }, onTagAssets: { app.pickTags(for: $0) },
                onScrollChanged: { _, _, _, _ in }, onLayoutUpdated: { _ in }
            )
        }
    }

    static func checkAlbums(_ app: AppState, _ album: AlbumDTO, _ ids: [String], _ check: (Bool, String) -> Void) async {
        StandInServer.state.withLock { state in for id in ids[0..<4] { state.photos[id]?.isInAlbum = false } }
        let albumPage = Page(AlbumDetailView(appState: app, album: album, backTitle: "Albums", onBack: {}, onChanged: {}))
        let library = Page(SelectingGrid(app: app))
        await wait { albumPage.shownCount == 96 && library.shows(ids[3]) }

        // Right-clicking a photo that isn't selected used to leave the sheet without any photo
        app.selectedAssetIds = [ids[1]]
        await wait { library.isSelected(ids[1]) }
        let choseAlbum = library.choose("Add to Album…", for: ids[3])
        check(choseAlbum && app.albumPicker?.assetIds == [ids[3]] && app.selectedAssetIds == [ids[3]],
              "\"Add to Album\" in a photo's menu is for that photo (\(app.albumPicker?.assetIds ?? []), selected \(app.selectedAssetIds))")
        app.albumPicker = nil
        let choseTags = library.choose("Tags", for: ids[2])
        check(choseTags && app.tagPicker?.assetIds == [ids[2]], "and so is \"Tags\"")
        app.tagPicker = nil

        func change(_ picked: [String], adds: Bool, before: Set<String> = []) async -> ChecklistResult? {
            try? await app.changeAlbum(id: "album", name: "Album", adds: adds, assetIds: picked, before: before)
        }
        let added = await change([ids[3], ids[10]], adds: true, before: [ids[10]])
        await wait { albumPage.shows(ids[3]) }
        check(added == ChecklistResult(members: [ids[3], ids[10]]) && StandInServer.photo(ids[3]).isInAlbum && albumPage.shows(ids[3]),
              "Adding puts it in the album and on the album's open page, and one that was in it already is fine")

        StandInServer.state.withLock { $0.refusedIds = [ids[1]] }
        let partly = await change([ids[0], ids[1]], adds: true)
        StandInServer.state.withLock { $0.refusedIds = [] }
        check(partly?.members == [ids[0]] && partly?.problem?.contains("permission") == true,
              "What Immich refuses isn't checked, and the reason is told (\(partly?.problem ?? "-"))")

        let few = try? await app.albumMemberships(of: [ids[0], ids[1]])
        await app.loadList(.albums)
        let many = try? await app.albumMemberships(of: ids)
        check(few == ["album": [ids[0]]] && many?["album"]?.count == 98, "The sheet knows what is in an album already (\(many?["album"]?.count ?? -1) of 98)")

        StandInServer.state.withLock { $0.deletions = [] }
        let removed = await change([ids[3]], adds: false, before: [ids[3]])
        await wait { !albumPage.shows(ids[3]) }
        check(removed == ChecklistResult(members: []) && !albumPage.shows(ids[3]) && !StandInServer.photo(ids[3]).isTrashed
                && StandInServer.state.withLock { $0.deletions } == ["/api/albums/album/assets"],
              "Removing takes it out of the album only, and it stays in the library")
        withExtendedLifetime((albumPage, library)) {}
    }
}
