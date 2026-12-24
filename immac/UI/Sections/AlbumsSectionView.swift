import SwiftUI
import AppKit

struct AlbumsSectionView: View {
    @Bindable var appState: AppState
    @State private var selectedAlbum: AlbumDTO?
    @State private var showCreateSheet = false
    @State private var newAlbumName = ""
    @State private var newAlbumDesc = ""

    private let columns = [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 18)]

    var body: some View {
        Group {
            if let album = selectedAlbum {
                AlbumDetailView(
                    appState: appState,
                    album: album,
                    backTitle: "Albums",
                    onBack: { selectedAlbum = nil },
                    onChanged: { await reloadAlbums() }
                )
                .id(album.id)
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
                            EmptyPageView("No Albums")
                                .padding(.top, 60)
                        } else {
                            LazyVGrid(columns: columns, spacing: 20) {
                                ForEach(appState.albums) { album in
                                    AlbumCardView(album: album, imageCache: appState.imageCache)
                                        .onTapGesture {
                                            appState.selectedAssetIds.removeAll()
                                            selectedAlbum = album
                                        }
                                }
                            }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .task(id: appState.albumContentsRevision) {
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
    }

    private func reloadAlbums() async {
        if let list = try? await appState.apiClient.fetchAlbums() {
            appState.albums = list
        }
    }
}

/// One album's photos, used for both your own albums and albums shared with you.
/// Editing controls follow the signed-in user's role in the album.
struct AlbumDetailView: View {
    @Bindable var appState: AppState
    let backTitle: String
    let onBack: () -> Void
    let onChanged: () async -> Void

    private let isOwner: Bool
    private let canEdit: Bool

    @State private var album: AlbumDTO
    @State private var loadedAssets: [AssetRecord] = []
    private var albumAssets: [AssetRecord] { appState.current(loadedAssets) }
    @State private var isLoadingAssets = true
    @State private var showEditSheet = false
    @State private var editName = ""
    @State private var editDescription = ""
    @State private var confirmDelete = false
    @State private var scrollY: CGFloat = 0
    @State private var totalHeight: CGFloat = 1
    @State private var viewportHeight: CGFloat = 1
    @State private var isScrolling = false
    @State private var layout: JustifiedGridLayoutResult = .empty

    init(
        appState: AppState,
        album: AlbumDTO,
        backTitle: String,
        onBack: @escaping () -> Void,
        onChanged: @escaping () async -> Void
    ) {
        self.appState = appState
        self.backTitle = backTitle
        self.onBack = onBack
        self.onChanged = onChanged
        let role = album.role(for: appState.currentUser?.id ?? appState.credentials?.userId)
        self.isOwner = role == "owner"
        self.canEdit = role == "owner" || role == "editor"
        self._album = State(initialValue: album)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    appState.selectedAssetIds.removeAll()
                    onBack()
                } label: {
                    Label(backTitle, systemImage: "chevron.left")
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

                if canEdit {
                    Button {
                        editName = album.albumName
                        editDescription = album.description ?? ""
                        showEditSheet = true
                    } label: {
                        Label("Edit", systemImage: "pencil")
                    }
                    .buttonStyle(.bordered)

                    if !appState.selectedAssetIds.isEmpty {
                        Button("Remove Selected", role: .destructive) {
                            Task { await removeSelected() }
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    Label("View Only", systemImage: "eye")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if isOwner {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .help("Delete Album")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if isLoadingAssets {
                ProgressView("Loading album…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if albumAssets.isEmpty {
                EmptyPageView("Album is Empty")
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
                        onSetAlbumCover: canEdit ? { id in Task { await setCover(assetId: id) } } : nil,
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
            await appState.loadAndFollow { changes in
                changes.albums.contains(album.id) || !changes.restored.isEmpty
                    || loadedAssets.contains { changes.updated.contains($0.id) }
            } load: { isQuiet in
                try await loadAssets(isQuiet: isQuiet)
            }
        }
        .sheet(isPresented: $showEditSheet) {
            AlbumEditorSheet(
                title: "Edit Album",
                name: $editName,
                description: $editDescription,
                onSave: { Task { await saveEdits() } },
                onCancel: { showEditSheet = false }
            )
        }
        .confirmationDialog(
            "Delete \"\(album.albumName)\"?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Album", role: .destructive) {
                Task { await deleteAlbum() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The photos and videos in it stay in your library.")
        }
    }

    private func loadAssets(isQuiet: Bool) async throws {
        defer { isLoadingAssets = false }
        do {
            // Immich v3: fetches album assets via timeline buckets without isArchived/isTrashed
            let dtos = try await appState.apiClient.fetchAlbumAssets(albumId: album.id)
            let assets = dtos.map { AssetRecord(from: $0) }.sorted { $0.localDateTime > $1.localDateTime }
            if assets != loadedAssets { loadedAssets = assets }
        } catch {
            if !isQuiet, !Task.isCancelled { appState.showToast("Couldn't open album: \(error.localizedDescription)") }
            throw error
        }
    }

    private func saveEdits() async {
        do {
            album = try await appState.apiClient.updateAlbum(
                id: album.id,
                update: UpdateAlbumRequest(albumName: editName, description: editDescription)
            )
            showEditSheet = false
            appState.showToast("Updated album")
            await onChanged()
        } catch {
            appState.showToast("Update failed: \(error.localizedDescription)")
        }
    }

    private func setCover(assetId: String) async {
        do {
            album = try await appState.apiClient.updateAlbum(
                id: album.id,
                update: UpdateAlbumRequest(albumThumbnailAssetId: assetId)
            )
            appState.showToast("Album cover updated")
            await onChanged()
        } catch {
            appState.showToast("Couldn't set album cover: \(error.localizedDescription)")
        }
    }

    private func deleteAlbum() async {
        do {
            try await appState.apiClient.deleteAlbum(id: album.id)
            appState.selectedAssetIds.removeAll()
            appState.showToast("Deleted album")
            await onChanged()
            onBack()
        } catch {
            appState.showToast("Delete failed: \(error.localizedDescription)")
        }
    }

    private func removeSelected() async {
        let removed = await appState.removeFromAlbum(id: album.id, assetIds: Array(appState.selectedAssetIds))
        if !removed.isEmpty { loadedAssets.removeAll { removed.contains($0.id) } }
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
                        appState.albumContentsChanged()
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
