import SwiftUI

extension View {
    /// Shows the bar for the selected photos at the bottom of a page. `onDelete` asks before deleting for good.
    /// Without `onRemoveFromAlbum`, photos can't be taken out of the album.
    func selectionBar(
        _ appState: AppState, page: SelectionBarPage, assets: [AssetRecord],
        onRemoveFromAlbum: (([String]) -> Void)? = nil, onDelete: @escaping ([String]) -> Void = { _ in }
    ) -> some View {
        overlay(alignment: .bottom) {
            ZStack {
                if !appState.selectedAssetIds.isEmpty && !appState.isViewerVisible {
                    SelectionBar(appState: appState, page: page, assets: assets, onRemoveFromAlbum: onRemoveFromAlbum, onDelete: onDelete)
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
    let page: SelectionBarPage
    let assets: [AssetRecord]
    let onRemoveFromAlbum: (([String]) -> Void)?
    let onDelete: ([String]) -> Void

    private var ids: [String] { Array(appState.selectedAssetIds) }
    private var selected: [AssetRecord] { assets.filter { appState.selectedAssetIds.contains($0.id) } }

    private var areAllFavorites: Bool {
        var waiting = appState.selectedAssetIds.count
        guard waiting > 0 else { return false }
        for asset in assets where appState.selectedAssetIds.contains(asset.id) {
            guard appState.isFavorite(asset) else { return false }
            waiting -= 1
            if waiting == 0 { break }
        }
        return waiting < appState.selectedAssetIds.count
    }

    var body: some View {
        let actions = appState.settings.selectionBar(of: page).shown.filter(isOffered)
        MultiSelectActionBar(
            selectedCount: appState.selectedAssetIds.count,
            actions: actions,
            isFavorite: actions.contains(.favorite) && areAllFavorites,
            isEnabled: isEnabled,
            perform: perform,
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
            onClearSelection: { appState.selectedAssetIds.removeAll() }
        )
    }

    /// What this sign-in can never do isn't shown.
    private func isOffered(_ action: SelectionBarAction) -> Bool {
        switch action {
        case .lock, .unlock, .unarchive: appState.capabilities.canUpdate
        case .removeFromAlbum: onRemoveFromAlbum != nil
        case .addToAlbum: appState.capabilities.canAddToAlbums
        case .tag: appState.capabilities.canTag
        default: true
        }
    }

    private func isEnabled(_ action: SelectionBarAction) -> Bool {
        switch action {
        case .download: appState.capabilities.canDownload
        case .favorite: appState.capabilities.canUpdate
        case .trash, .restore, .deletePermanently: appState.capabilities.canDelete
        default: true
        }
    }

    private func perform(_ action: SelectionBarAction) {
        let ids = ids
        switch action {
        case .lock: appState.moveHandler?(.locked, ids)
        case .unlock, .unarchive: appState.moveHandler?(.library, ids)
        case .removeFromAlbum: onRemoveFromAlbum?(ids)
        case .addToAlbum: appState.pickAlbums(for: appState.selectedAssetIds)
        case .tag: appState.pickTags(for: appState.selectedAssetIds)
        case .favorite:
            let selected = selected
            Task { await appState.toggleFavorite(selected) }
        case .trash: Task { await appState.moveToTrash(ids: ids) }
        case .restore: Task { await appState.restoreFromTrash(ids: ids) }
        case .deletePermanently: onDelete(ids)
        case .download, .share: break
        }
    }
}
