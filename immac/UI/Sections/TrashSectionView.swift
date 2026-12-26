import SwiftUI

struct TrashSectionView: View {
    @Bindable var appState: AppState
    private var trashedAssets: [AssetRecord] { appState.current(appState.trashedAssets, in: [.trash]) }
    @State private var confirmEmpty = false
    @State private var confirmRestore = false
    /// Photos waiting for the person to confirm deleting them for good.
    @State private var pendingDeletion: [String] = []
    @State private var scrollY: CGFloat = 0
    @State private var totalHeight: CGFloat = 1
    @State private var viewportHeight: CGFloat = 1
    @State private var isScrolling = false
    @State private var monthMarkers: [LayoutMonthMarker] = []

    var body: some View {
        Group {
            if trashedAssets.isEmpty {
                EmptyPageView("Trash is Empty")
            } else {
                ZStack {
                    PhotoGridCollectionView(
                        assets: trashedAssets,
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
                            appState.openViewer(assets: trashedAssets, selectedAssetId: asset.id, sourceRect: rect)
                        },
                        onToggleStack: { _ in },
                        onToggleFavorite: { _ in },
                        onDeleteOrTrash: { pendingDeletion = $0 },
                        onRestore: { ids in Task { await appState.restoreFromTrash(ids: ids) } },
                        onCopyAssets: { SharingHelper.copyAssetsToPasteboard($0, apiClient: appState.apiClient, appState: appState) },
                        onShareAssets: { assets, anchor in SharingHelper.shareAssets(assets, anchorView: anchor, apiClient: appState.apiClient, appState: appState) },
                        onDownloadOriginal: { asset in Task { await appState.downloadOriginalWithSavePanel(asset: asset) } },
                        onAddToAlbum: { _ in },
                        onTagAssets: { _ in },
                        onScrollChanged: { y, total, vp, scrolling in
                            scrollY = y; totalHeight = total; viewportHeight = vp; isScrolling = scrolling
                        },
                        onLayoutUpdated: { monthMarkers = $0.monthMarkers; totalHeight = $0.totalHeight }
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
        .selectionBar(appState, page: .trash, assets: trashedAssets) { pendingDeletion = $0 }
        .toolbar {
            if !appState.isViewerVisible, !trashedAssets.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button { [isShown = $confirmRestore] in
                        isShown.wrappedValue = true
                    } label: {
                        Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    }
                    .help("Restore All")
                    .disabled(!appState.capabilities.canDelete)
                }
                .sharedBackgroundVisibility(.hidden)

                ToolbarItem(placement: .primaryAction) {
                    Button(role: .destructive) { [isShown = $confirmEmpty] in
                        isShown.wrappedValue = true
                    } label: {
                        HStack(spacing: 4) {
                            Text("(\(trashedAssets.count.formatted()))")
                                .monospacedDigit()
                            Image(systemName: "trash")
                        }
                        .toolbarIconColor(.red)
                    }
                    .help("Empty Trash")
                    .disabled(!appState.capabilities.canDelete)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .confirmsDeletion(of: $pendingDeletion, in: appState)
        .background {
            // On a view of its own, because one view shows only one dialog reliably
            Color.clear
                .confirmationDialog(
                    trashedAssets.count == 1 ? "Restore 1 item?" : "Restore all \(trashedAssets.count.formatted()) items?",
                    isPresented: $confirmRestore,
                    titleVisibility: .visible
                ) {
                    Button("Restore All") {
                        Task { await appState.restoreAllTrash() }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Everything in Trash goes back to where it was.")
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

extension View {
    /// Asks before photos are deleted for good.
    func confirmsDeletion(of pending: Binding<[String]>, in appState: AppState) -> some View {
        // On a view of its own, because one view shows only one dialog reliably
        background {
            Color.clear
                .confirmationDialog(
                    "Permanently delete \(pending.wrappedValue.count) item\(pending.wrappedValue.count == 1 ? "" : "s")?",
                    isPresented: Binding(get: { !pending.wrappedValue.isEmpty }, set: { if !$0 { pending.wrappedValue = [] } }),
                    titleVisibility: .visible,
                    presenting: pending.wrappedValue
                ) { ids in
                    Button("Delete Permanently", role: .destructive) {
                        Task { await appState.moveToTrash(ids: ids, force: true) }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("This can't be undone.")
                }
        }
    }
}
