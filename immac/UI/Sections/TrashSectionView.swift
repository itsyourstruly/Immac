import SwiftUI

struct TrashSectionView: View {
    @Bindable var appState: AppState
    @State private var confirmEmpty = false
    @State private var scrollY: CGFloat = 0
    @State private var totalHeight: CGFloat = 1
    @State private var viewportHeight: CGFloat = 1
    @State private var isScrolling = false
    @State private var layout: JustifiedGridLayoutResult = .empty

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(appState.trashedAssets.count) item(s) in Trash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                if !appState.selectedAssetIds.isEmpty {
                    Button("Restore Selected") {
                        Task { await appState.restoreFromTrash(ids: Array(appState.selectedAssetIds)) }
                    }
                    .buttonStyle(.borderedProminent)
                } else if !appState.trashedAssets.isEmpty {
                    Button("Restore All") {
                        Task { await appState.restoreAllTrash() }
                    }
                    .buttonStyle(.bordered)
                }
                if !appState.trashedAssets.isEmpty {
                    Button("Empty Trash", role: .destructive) {
                        confirmEmpty = true
                    }
                    .buttonStyle(.bordered)
                    .disabled(!appState.capabilities.canDelete)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if appState.trashedAssets.isEmpty {
                ContentUnavailableView(
                    "Trash is Empty",
                    systemImage: "trash",
                    description: Text("Deleted photos and videos appear here before permanent removal.")
                )
            } else {
                ZStack {
                    PhotoGridCollectionView(
                        assets: appState.trashedAssets,
                        groupByMonth: false,
                        targetRowHeight: CGFloat(appState.settings.gridRowHeight),
                        matchAspect: appState.settings.matchAspectRatio,
                        targetColumns: appState.settings.gridColumns,
                        stackCounts: [:],
                        expandedStackIds: [],
                        imageCache: appState.imageCache,
                        apiClient: appState.apiClient,
                        bridge: appState.gridBridge,
                        selectedAssetIds: $appState.selectedAssetIds,
                        isTrashMode: true,
                        onOpenAsset: { asset, rect in
                            appState.openViewer(assets: appState.trashedAssets, selectedAssetId: asset.id, sourceRect: rect)
                        },
                        onToggleStack: { _ in },
                        onToggleFavorite: { _ in },
                        onDeleteOrTrash: { ids in Task { await appState.moveToTrash(ids: ids, force: true) } },
                        onRestore: { ids in Task { await appState.restoreFromTrash(ids: ids) } },
                        onCopyAssets: { SharingHelper.copyAssetsToPasteboard($0, apiClient: appState.apiClient, appState: appState) },
                        onShareAssets: { assets, anchor in SharingHelper.shareAssets(assets, anchorView: anchor, apiClient: appState.apiClient, appState: appState) },
                        onDownloadOriginal: { asset in Task { await appState.downloadOriginalWithSavePanel(asset: asset) } },
                        onAddToAlbum: { _ in },
                        onTagAssets: { _ in },
                        onScrollChanged: { y, total, vp, scrolling in
                            scrollY = y; totalHeight = total; viewportHeight = vp; isScrolling = scrolling
                        },
                        onLayoutUpdated: { layout = $0; totalHeight = $0.totalHeight }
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
        .confirmationDialog(
            "Empty Trash?",
            isPresented: $confirmEmpty,
            titleVisibility: .visible
        ) {
            Button("Empty Trash Permanently", role: .destructive) {
                Task { await appState.emptyTrash() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently deletes all items in Trash from your Immich server.")
        }
        .task {
            await appState.refreshTrashFromServer()
        }
    }
}
