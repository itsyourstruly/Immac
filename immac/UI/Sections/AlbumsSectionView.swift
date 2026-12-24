import SwiftUI
import AppKit

struct AlbumsSectionView: View {
    @Bindable var appState: AppState
    @State private var selectedAlbum: AlbumDTO?
    @State private var albumAssets: [AssetRecord] = []
    @State private var isLoadingAssets = false
    @State private var showCreateSheet = false
    @State private var editingAlbum: AlbumDTO?
    @State private var newAlbumName = ""
    @State private var newAlbumDesc = ""
    @State private var scrollY: CGFloat = 0
    @State private var totalHeight: CGFloat = 1
    @State private var viewportHeight: CGFloat = 1
    @State private var isScrolling = false
    @State private var layout: JustifiedGridLayoutResult = .empty

    private let columns = [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 18)]

    var body: some View {
        Group {
            if let album = selectedAlbum {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Button {
                            selectedAlbum = nil
                            albumAssets = []
                            appState.selectedAssetIds.removeAll()
                        } label: {
                            Label("Albums", systemImage: "chevron.left")
                        }
                        .buttonStyle(.bordered)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(album.albumName)
                                .font(.headline)
                            if let desc = album.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        Button {
                            editingAlbum = album
                            newAlbumName = album.albumName
                            newAlbumDesc = album.description ?? ""
                        } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        .buttonStyle(.bordered)

                        if !appState.selectedAssetIds.isEmpty {
                            Button("Remove Selected", role: .destructive) {
                                Task { await removeSelectedFromAlbum(album) }
                            }
                            .buttonStyle(.bordered)
                        }

                        Button(role: .destructive) {
                            Task { await deleteAlbum(album) }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    Divider()

                    if isLoadingAssets {
                        ProgressView("Loading album…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if albumAssets.isEmpty {
                        ContentUnavailableView("Empty Album", systemImage: "rectangle.stack", description: Text("Select photos in your Library and choose Add to Album."))
                    } else {
                        ZStack {
                            PhotoGridCollectionView(
                                assets: albumAssets,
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
                                    appState.openViewer(assets: albumAssets, selectedAssetId: asset.id, sourceRect: rect)
                                },
                                onToggleStack: { _ in },
                                onToggleFavorite: { ids in Task { await appState.toggleFavorite(ids: ids) } },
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
                                dragExportProvider: { SharingHelper.makeFilePromiseProvider(for: $0, apiClient: appState.apiClient) }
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
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Text("Albums")
                                .font(.title2.weight(.semibold))
                            Spacer()
                            if appState.capabilities.canCreateAlbums {
                                Button {
                                    newAlbumName = ""
                                    newAlbumDesc = ""
                                    showCreateSheet = true
                                } label: {
                                    Label("New Album", systemImage: "plus")
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }

                        if appState.albums.isEmpty {
                            ContentUnavailableView("No Albums", systemImage: "rectangle.stack", description: Text("Create an album to organize your photos."))
                                .padding(.top, 60)
                        } else {
                            LazyVGrid(columns: columns, spacing: 20) {
                                ForEach(appState.albums) { album in
                                    AlbumCardView(album: album, imageCache: appState.imageCache)
                                        .onTapGesture {
                                            Task { await openAlbum(album) }
                                        }
                                }
                            }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .task {
            await reloadAlbums()
        }
        .sheet(isPresented: $showCreateSheet) {
            AlbumEditorSheet(
                title: "New Album",
                name: $newAlbumName,
                description: $newAlbumDesc,
                onSave: {
                    Task {
                        if let created = try? await appState.apiClient.createAlbum(
                            CreateAlbumRequest(albumName: newAlbumName, description: newAlbumDesc.isEmpty ? nil : newAlbumDesc)
                        ) {
                            appState.albums.insert(created, at: 0)
                            showCreateSheet = false
                            appState.showToast("Created \"\(created.albumName)\"")
                        }
                    }
                },
                onCancel: { showCreateSheet = false }
            )
        }
        .sheet(item: $editingAlbum) { album in
            AlbumEditorSheet(
                title: "Edit Album",
                name: $newAlbumName,
                description: $newAlbumDesc,
                onSave: {
                    Task {
                        if let updated = try? await appState.apiClient.updateAlbum(
                            id: album.id,
                            update: UpdateAlbumRequest(albumName: newAlbumName, description: newAlbumDesc)
                        ) {
                            selectedAlbum = updated
                            await reloadAlbums()
                            editingAlbum = nil
                            appState.showToast("Updated album")
                        }
                    }
                },
                onCancel: { editingAlbum = nil }
            )
        }
    }

    private func reloadAlbums() async {
        if let list = try? await appState.apiClient.fetchAlbums() {
            appState.albums = list
        }
    }

    private func openAlbum(_ album: AlbumDTO) async {
        selectedAlbum = album
        isLoadingAssets = true
        defer { isLoadingAssets = false }
        // Immich v3: fetches album assets via timeline buckets without isArchived/isTrashed
        if let dtos = try? await appState.apiClient.fetchAlbumAssets(albumId: album.id) {
            albumAssets = dtos.map { AssetRecord(from: $0) }.sorted { $0.localDateTime > $1.localDateTime }
        }
    }

    private func deleteAlbum(_ album: AlbumDTO) async {
        do {
            try await appState.apiClient.deleteAlbum(id: album.id)
            selectedAlbum = nil
            albumAssets = []
            await reloadAlbums()
            appState.showToast("Deleted album")
        } catch {
            appState.showToast("Delete failed: \(error.localizedDescription)")
        }
    }

    private func removeSelectedFromAlbum(_ album: AlbumDTO) async {
        let ids = Array(appState.selectedAssetIds)
        guard !ids.isEmpty else { return }
        do {
            _ = try await appState.apiClient.removeAssetsFromAlbum(albumId: album.id, assetIds: ids)
            albumAssets.removeAll { appState.selectedAssetIds.contains($0.id) }
            appState.selectedAssetIds.removeAll()
            appState.showToast("Removed \(ids.count) item(s)")
        } catch {
            appState.showToast("Remove failed: \(error.localizedDescription)")
        }
    }
}

struct AlbumCardView: View {
    let album: AlbumDTO
    let imageCache: ImageCacheManager
    @State private var cover: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.primary.opacity(0.08)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let cover {
                        Image(nsImage: cover)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "photo.on.rectangle")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            Text(album.albumName)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)

            HStack(spacing: 6) {
                Text("\(album.assetCount ?? 0) items")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if album.shared == true {
                    Image(systemName: "person.2.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .contentShape(Rectangle())
        .task(id: album.albumThumbnailAssetId) {
            guard let thumbId = album.albumThumbnailAssetId else { return }
            cover = try? await imageCache.loadImage(
                assetId: thumbId,
                variant: .thumbnail,
                thumbhash: nil,
                maxPixelSize: 480
            )
        }
    }
}

private struct AlbumEditorSheet: View {
    let title: String
    @Binding var name: String
    @Binding var description: String
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)
            TextField("Album name", text: $name)
                .textFieldStyle(.roundedBorder)
            TextField("Description (optional)", text: $description)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.bordered)
                Button("Save", action: onSave)
                    .buttonStyle(.borderedProminent)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

struct AddToAlbumPickerSheet: View {
    @Bindable var appState: AppState
    let assetIds: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add \(assetIds.count) item(s) to Album")
                .font(.headline)

            HStack {
                TextField("New album name…", text: $newName)
                    .textFieldStyle(.roundedBorder)
                Button("Create & Add") {
                    Task {
                        if let created = try? await appState.apiClient.createAlbum(
                            CreateAlbumRequest(albumName: newName, assetIds: assetIds)
                        ) {
                            appState.albums.insert(created, at: 0)
                            appState.showToast("Added to \"\(created.albumName)\"")
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            Divider()

            List(appState.albums) { album in
                Button {
                    Task {
                        _ = try? await appState.apiClient.addAssetsToAlbum(albumId: album.id, assetIds: assetIds)
                        appState.showToast("Added to \"\(album.albumName)\"")
                        dismiss()
                    }
                } label: {
                    HStack {
                        Image(systemName: "rectangle.stack")
                        Text(album.albumName)
                        Spacer()
                        Text("\(album.assetCount ?? 0)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
            .frame(height: 240)

            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(.bordered)
            }
        }
        .padding(20)
        .frame(width: 400)
        .task {
            if appState.albums.isEmpty, let list = try? await appState.apiClient.fetchAlbums() {
                appState.albums = list
            }
        }
    }
}
