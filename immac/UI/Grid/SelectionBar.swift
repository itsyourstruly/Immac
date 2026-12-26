import SwiftUI

/// Something only one page can do with the selected photos, such as Unarchive.
struct SelectionBarExtra {
    let title: String
    let systemImage: String
    let action: ([String]) -> Void
}

extension View {
    /// Shows the bar for the selected photos at the bottom of a page.
    func selectionBar(
        _ appState: AppState, assets: [AssetRecord], isTrash: Bool = false, isLocked: Bool = false, extra: SelectionBarExtra? = nil
    ) -> some View {
        overlay(alignment: .bottom) {
            ZStack {
                if !appState.selectedAssetIds.isEmpty && !appState.isViewerVisible {
                    SelectionBar(appState: appState, assets: assets, isTrash: isTrash, isLocked: isLocked, extra: extra)
                        .padding(.bottom, 18)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.22, bounce: 0.0), value: appState.selectedAssetIds.isEmpty)
        }
    }
}

private struct SelectionBar: View {
    let appState: AppState
    let assets: [AssetRecord]
    let isTrash: Bool
    let isLocked: Bool
    let extra: SelectionBarExtra?

    private var ids: [String] { Array(appState.selectedAssetIds) }
    private var selected: [AssetRecord] { assets.filter { appState.selectedAssetIds.contains($0.id) } }

    var body: some View {
        MultiSelectActionBar(
            selectedCount: appState.selectedAssetIds.count,
            isTrashMode: isTrash,
            canDelete: appState.capabilities.canDelete,
            canUpdate: appState.capabilities.canUpdate,
            canDownload: appState.capabilities.canDownload,
            canAddToAlbum: appState.capabilities.canAddToAlbums && !isLocked,
            canTag: appState.capabilities.canTag && !isLocked,
            extra: extra,
            onExtra: { extra?.action(ids) },
            onFavorite: {
                let selected = selected
                Task { await appState.toggleFavorite(selected) }
            },
            onAddToAlbum: { appState.pickAlbums(for: appState.selectedAssetIds) },
            onTag: { appState.pickTags(for: appState.selectedAssetIds) },
            onDownloadArchive: {
                let ids = ids
                Task { await appState.downloadArchiveWithSavePanel(assetIds: ids) }
            },
            onDownloadOriginal: {
                let selected = selected
                Task { await appState.downloadOriginalsWithFolderPanel(assets: selected) }
            },
            onShare: { anchor in
                SharingHelper.shareAssets(selected, anchorView: anchor, apiClient: appState.apiClient, appState: appState)
            },
            onTrashOrRestore: {
                let ids = ids
                Task {
                    if isTrash {
                        await appState.restoreFromTrash(ids: ids)
                    } else {
                        await appState.moveToTrash(ids: ids)
                    }
                }
            },
            onClearSelection: { appState.selectedAssetIds.removeAll() }
        )
    }
}
