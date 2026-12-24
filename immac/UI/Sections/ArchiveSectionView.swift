import SwiftUI

struct ArchiveSectionView: View {
    @Bindable var appState: AppState
    private var archivedAssets: [AssetRecord] { appState.current(appState.archivedAssets, in: [.archive]) }
    @State private var scrollY: CGFloat = 0
    @State private var totalHeight: CGFloat = 1
    @State private var viewportHeight: CGFloat = 1
    @State private var isScrolling = false
    @State private var layout: JustifiedGridLayoutResult = .empty

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(archivedAssets.count) item\(archivedAssets.count == 1 ? "" : "s") in Archive")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                if !appState.selectedAssetIds.isEmpty {
                    Button("Unarchive") {
                        Task { await appState.moveAssets(ids: Array(appState.selectedAssetIds), to: .library) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!appState.capabilities.canUpdate)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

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
                        onAddToAlbum: { _ in appState.showAddToAlbumSheet = true },
                        onTagAssets: { _ in appState.showTagSheet = true },
                        onScrollChanged: { y, total, vp, scrolling in
                            scrollY = y; totalHeight = total; viewportHeight = vp; isScrolling = scrolling
                        },
                        onLayoutUpdated: { layout = $0; totalHeight = $0.totalHeight },
                        dragExportProvider: { SharingHelper.makeFilePromiseProvider(for: $0, appState: appState) },
                        onMoveTo: appState.moveHandler
                    )

                    DateScrollbarOverlay(
                        monthMarkers: layout.monthMarkers,
                        totalHeight: totalHeight,
                        viewportHeight: viewportHeight,
                        currentScrollY: $scrollY,
                        isScrolling: isScrolling,
                        onJumpToY: { appState.gridBridge.jumpToY($0) }
                    )
                }
            }
        }
        .task {
            await appState.refreshArchiveFromServer()
        }
    }
}
