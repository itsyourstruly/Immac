import SwiftUI
import AppKit

struct AlbumsSectionView: View {
    @Bindable var appState: AppState
    @State private var selectedAlbum: AlbumDTO?
    @State private var showCreateSheet = false
    @State private var newAlbumName = ""
    @State private var newAlbumDesc = ""

    private let columns = [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 18)]

    init(appState: AppState) {
        self.appState = appState
        _selectedAlbum = State(initialValue: appState.remembered(\.album))
    }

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
                .toolbar {
                    if !appState.isViewerVisible, appState.capabilities.canCreateAlbums {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                newAlbumName = ""
                                newAlbumDesc = ""
                                showCreateSheet = true
                            } label: {
                                Image(systemName: "plus")
                                    .toolbarIconColor(.blue)
                            }
                            .help("New Album")
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
                }
            }
        }
        .onChange(of: selectedAlbum, initial: true) { appState.pageMemory.album = selectedAlbum }
        .onChange(of: appState.albumToOpen, initial: true) {
            guard let album = appState.albumToOpen else { return }
            appState.albumToOpen = nil
            selectedAlbum = album
        }
        .onChange(of: appState.albums) { _, albums in
            guard let album = selectedAlbum, let latest = albums.first(where: { $0.id == album.id }) else { return }
            selectedAlbum = latest
        }
        .task(id: appState.albumContentsRevision) {
            await appState.openList(.albums)
        }
        .sheet(isPresented: $showCreateSheet) {
            AlbumEditorSheet(
                title: "New Album",
                name: $newAlbumName,
                description: $newAlbumDesc,
                onSave: {
                    Task {
                        do {
                            let created = try await appState.apiClient.createAlbum(
                                CreateAlbumRequest(albumName: newAlbumName, description: newAlbumDesc.isEmpty ? nil : newAlbumDesc)
                            )
                            appState.albums.insert(created, at: 0)
                            showCreateSheet = false
                            appState.showToast(
                                "Created \(AppState.quoted(created.albumName))", icon: "rectangle.stack.badge.plus",
                                actions: [appState.showAlbumAction(created.id)]
                            )
                        } catch {
                            appState.showToast("Couldn't create \"\(newAlbumName)\": \(error.localizedDescription)")
                        }
                    }
                },
                onCancel: { showCreateSheet = false }
            )
        }
    }

    private func reloadAlbums() async {
        await appState.loadList(.albums)
    }
}

/// One album's photos, used for both your own albums and albums shared with you.
/// Editing controls follow the signed-in user's role in the album.
struct AlbumDetailView: View {
    @Bindable var appState: AppState
    let backTitle: String
    let onBack: () -> Void
    let onChanged: () async -> Void

    /// Tells whether an album's photos are still the ones that were loaded.
    private struct LoadedState: Equatable {
        var count: Int?, updatedAt, lastChange: String?

        init(_ album: AlbumDTO) {
            (count, updatedAt, lastChange) = (album.assetCount, album.updatedAt, album.lastModifiedAssetTimestamp)
        }
    }

    private let isOwner: Bool
    private let canEdit: Bool

    /// Changes when the album is renamed on another device.
    private let latest: AlbumDTO
    @State private var album: AlbumDTO
    @State private var loadedAssets: [AssetRecord] = []
    private var albumAssets: [AssetRecord] { appState.current(loadedAssets) }
    @State private var loadedState: LoadedState?
    @State private var isLoadingAssets = true
    @State private var showEditSheet = false
    @State private var editName = ""
    @State private var editDescription = ""
    @State private var confirmDelete = false
    @State private var scrollY: CGFloat = 0
    @State private var totalHeight: CGFloat = 1
    @State private var viewportHeight: CGFloat = 1
    @State private var isScrolling = false
    @State private var monthMarkers: [LayoutMonthMarker] = []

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
        self.latest = album
        self._album = State(initialValue: album)
    }

    var body: some View {
        Group {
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
                        onAddToAlbum: { appState.pickAlbums(for: $0) },
                        onTagAssets: { appState.pickTags(for: $0) },
                        onScrollChanged: { y, total, vp, scrolling in
                            scrollY = y; totalHeight = total; viewportHeight = vp; isScrolling = scrolling
                        },
                        onLayoutUpdated: { monthMarkers = $0.monthMarkers; totalHeight = $0.totalHeight },
                        dragExportProvider: { SharingHelper.makeFilePromiseProvider(for: $0, appState: appState) },
                        onSetAlbumCover: canEdit ? { id in Task { await setCover(assetId: id) } } : nil,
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
        .selectionBar(appState, assets: albumAssets, extra: canEdit ? SelectionBarExtra(
            title: "Remove from Album", systemImage: "rectangle.stack.badge.minus"
        ) { ids in Task { await remove(ids) } } : nil)
        .pageBack(to: backTitle, in: appState, onBack: onBack)
        .toolbar {
            if !appState.isViewerVisible {
                ToolbarItem(placement: .principal) {
                    PageName(name: album.albumName)
                        .help(album.description.flatMap { $0.isEmpty ? nil : $0 } ?? album.albumName)
                }
                .sharedBackgroundVisibility(.hidden)

                if canEdit {
                    ToolbarItem(placement: .primaryAction) {
                        // The toolbar can hold on to its buttons, so they don't hold on to the album's photos
                        Button { [album, name = $editName, description = $editDescription, isShown = $showEditSheet] in
                            name.wrappedValue = album.albumName
                            description.wrappedValue = album.description ?? ""
                            isShown.wrappedValue = true
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .help("Edit Album")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }

                if isOwner {
                    ToolbarItem(placement: .primaryAction) {
                        Button(role: .destructive) { [isShown = $confirmDelete] in
                            isShown.wrappedValue = true
                        } label: {
                            Image(systemName: "trash")
                                .toolbarIconColor(.red)
                        }
                        .help("Delete Album")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
        }
        .task {
            await appState.loadAndFollow(showsOthers: album.isSharedWithPeople) { changes in
                changes.albums.contains(album.id) || !changes.restored.isEmpty || !changes.othersUpdated.isEmpty
                    || loadedAssets.contains { changes.updated.contains($0.id) }
            } load: { isQuiet in
                try await loadAssets(isQuiet: isQuiet)
            }
        }
        .onChange(of: latest) { album = latest }
        .onChange(of: appState.albums) { old, new in
            // Deleted in the "Add to Album" sheet or on another device
            if old.contains(where: { $0.id == album.id }), !new.contains(where: { $0.id == album.id }) { onBack() }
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
        .modifier(AlbumDeletePrompt(
            appState: appState, isPresented: $confirmDelete, album: album, offersContents: hasContentsToDelete
        ) { _, contents in
            appState.deleteAlbum(album, movingToTrash: contents)
            onBack()
        })
    }

    private func loadAssets(isQuiet: Bool) async throws {
        defer { isLoadingAssets = false }
        do {
            // Without the sync stream, one small request tells whether there is anything to load
            var state: LoadedState?
            if isQuiet, album.isSharedWithPeople, !appState.syncsEverything {
                state = LoadedState(try await appState.apiClient.fetchAlbum(id: album.id))
                guard state != loadedState ?? LoadedState(album) else { return }
            }
            // Immich v3: fetches album assets via timeline buckets without isArchived/isTrashed
            let dtos = try await appState.apiClient.fetchAlbumAssets(albumId: album.id)
            let assets = dtos.map { AssetRecord(from: $0) }.sorted { $0.localDateTime > $1.localDateTime }
            if assets != loadedAssets { loadedAssets = assets }
            if let state { loadedState = state }
        } catch {
            if !isQuiet, !Task.isCancelled { appState.showToast("Couldn't open album: \(error.localizedDescription)", waits: true) }
            throw error
        }
    }

    private func saveEdits() async {
        do {
            album = try await appState.changeAlbum(
                album, UpdateAlbumRequest(albumName: editName, description: editDescription), message: "Changed \(AppState.quoted(editName))"
            )
            showEditSheet = false
            await onChanged()
        } catch {
            appState.showToast("Couldn't update the album: \(error.localizedDescription)")
        }
    }

    private func setCover(assetId: String) async {
        do {
            album = try await appState.changeAlbum(
                album, UpdateAlbumRequest(albumThumbnailAssetId: assetId), message: "Changed the album's cover"
            )
            await onChanged()
        } catch {
            appState.showToast("Couldn't set album cover: \(error.localizedDescription)", actions: [.tryAgain { await setCover(assetId: assetId) }])
        }
    }

    private var hasContentsToDelete: Bool {
        appState.capabilities.canDelete && (isLoadingAssets ? (album.assetCount ?? 0) > 0 : !albumAssets.isEmpty)
    }

    private func remove(_ ids: [String]) async {
        let removed = await appState.removeFromAlbum(id: album.id, assetIds: ids)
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
                Text("\(album.assetCount ?? 0) item\(album.assetCount == 1 ? "" : "s")")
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
