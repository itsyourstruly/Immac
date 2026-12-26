import SwiftUI

struct ArchiveSectionView: View {
    @Bindable var appState: AppState
    private var archivedAssets: [AssetRecord] { appState.current(appState.archivedAssets, in: [.archive]) }
    @State private var scrollY: CGFloat = 0
    @State private var totalHeight: CGFloat = 1
    @State private var viewportHeight: CGFloat = 1
    @State private var isScrolling = false
    @State private var monthMarkers: [LayoutMonthMarker] = []

    var body: some View {
        Group {
            if archivedAssets.isEmpty {
                EmptyPageView("Archive is Empty")
            } else {
                ZStack {
                    PhotoGridCollectionView(
                        assets: archivedAssets,
                        groupByMonth: appState.settings.groupByMonth,
                        targetRowHeight: CGFloat(appState.settings.gridRowHeight),
                        matchAspect: appState.settings.matchAspectRatio,
                        targetColumns: appState.settings.gridColumns,
                        stackCounts: [:],
                        expandedStackIds: [],
                        imageCache: appState.imageCache,
                        apiClient: appState.apiClient,
                        bridge: appState.gridBridge,
                        selectedAssetIds: $appState.selectedAssetIds,
                        isTrashMode: false,
                        onOpenAsset: { asset, rect in
                            appState.openViewer(assets: archivedAssets, selectedAssetId: asset.id, sourceRect: rect)
                        },
                        onToggleStack: { _ in },
                        onToggleFavorite: { assets in Task { await appState.toggleFavorite(assets) } },
                        onDeleteOrTrash: { ids in Task { await appState.moveToTrash(ids: ids) } },
                        onRestore: { _ in },
                        onCopyAssets: { SharingHelper.copyAssetsToPasteboard($0, apiClient: appState.apiClient, appState: appState) },
                        onShareAssets: { assets, anchor in SharingHelper.shareAssets(assets, anchorView: anchor, apiClient: appState.apiClient, appState: appState) },
                        onDownloadOriginal: { asset in Task { await appState.downloadOriginalWithSavePanel(asset: asset) } },
                        onAddToAlbum: { appState.pickAlbums(for: $0) },
                        onTagAssets: { appState.pickTags(for: $0) },
                        onScrollChanged: { y, total, vp, scrolling in
                            scrollY = y; totalHeight = total; viewportHeight = vp; isScrolling = scrolling
                        },
                        onLayoutUpdated: { monthMarkers = $0.monthMarkers; totalHeight = $0.totalHeight },
                        dragExportProvider: { SharingHelper.makeFilePromiseProvider(for: $0, appState: appState) },
                        onMoveTo: appState.moveHandler
                    )

                    DateScrollbarOverlay(
                        monthMarkers: monthMarkers,
                        totalHeight: totalHeight,
                        viewportHeight: viewportHeight,
                        currentScrollY: $scrollY,
                        isScrolling: isScrolling,
                        onJumpToY: { appState.gridBridge.jumpToY($0) }
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .selectionBar(appState, assets: archivedAssets, extra: appState.capabilities.canUpdate ? SelectionBarExtra(
            title: "Unarchive", systemImage: "tray.and.arrow.up"
        ) { ids in Task { await appState.moveAssets(ids: ids, to: .library) } } : nil)
        .task {
            await appState.refreshArchiveFromServer()
        }
    }
}
