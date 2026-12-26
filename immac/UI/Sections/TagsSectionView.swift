import SwiftUI

struct TagsSectionView: View {
    @Bindable var appState: AppState
    @State private var selectedTag: TagDTO?
    @State private var loadedAssets: [AssetRecord] = []
    private var tagAssets: [AssetRecord] { appState.current(loadedAssets) }
    @State private var newTagName = ""
    @State private var isLoading = false
    @State private var scrollY: CGFloat = 0
    @State private var totalHeight: CGFloat = 1
    @State private var viewportHeight: CGFloat = 1
    @State private var isScrolling = false
    @State private var monthMarkers: [LayoutMonthMarker] = []

    init(appState: AppState) {
        self.appState = appState
        _selectedTag = State(initialValue: appState.remembered(\.tag))
        _isLoading = State(initialValue: appState.remembered(\.tag) != nil)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    TextField("New tag…", text: $newTagName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await createTag() } }
                    Button {
                        Task { await createTag() }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.bordered)
                    .disabled(newTagName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal, 14)
                .padding(.top, 14)

                List(appState.tags, selection: $selectedTag) { tag in
                    Label(tag.value, systemImage: "tag")
                        .tag(tag)
                }
                .listStyle(.sidebar)
            }
            .frame(width: 240)

            Divider()

            Group {
                if selectedTag != nil {
                    if isLoading {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if tagAssets.isEmpty {
                        EmptyPageView("No Photos")
                    } else {
                        ZStack {
                            PhotoGridCollectionView(
                                assets: tagAssets,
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
                                    appState.openViewer(assets: tagAssets, selectedAssetId: asset.id, sourceRect: rect)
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
                } else {
                    EmptyPageView("Select a Tag")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .selectionBar(appState, page: .peopleAndTags, assets: tagAssets)
        }
        .onChange(of: selectedTag, initial: true) { appState.pageMemory.tag = selectedTag }
        .task(id: selectedTag?.id) {
            guard let id = selectedTag?.id else { return }
            await appState.loadAndFollow(showsUnseen: true) { changes in
                changes.hasDetails || !changes.added.isEmpty || !changes.restored.isEmpty
                    || loadedAssets.contains { changes.updated.contains($0.id) }
            } load: { isQuiet in
                try await loadAssets(ofTag: id, isQuiet: isQuiet)
            }
        }
        .task {
            await appState.loadList(.tags)
        }
        .onChange(of: appState.tags) { _, tags in
            // Renamed or deleted on another device
            guard let tag = selectedTag else { return }
            selectedTag = tags.first { $0.id == tag.id }
        }
        .onChange(of: appState.tagPicker != nil) { _, isShown in
            // Tags may have been changed or deleted in the sheet
            guard !isShown, let tag = selectedTag else { return }
            if appState.tags.contains(where: { $0.id == tag.id }) {
                Task { try? await loadAssets(ofTag: tag.id, isQuiet: true) }
            } else {
                selectedTag = nil
            }
        }
        .onChange(of: selectedTag?.id) { _, newTag in
            appState.selectedAssetIds.removeAll()
            if newTag != nil { isLoading = true }
        }
    }

    private func createTag() async {
        let name = newTagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            let created = try await appState.apiClient.createTag(CreateTagRequest(name: name))
            appState.tags.append(created)
            newTagName = ""
            appState.showToast("Created the tag \(AppState.quoted(created.value))", icon: "tag")
        } catch {
            appState.showToast("Couldn't create the tag \(AppState.quoted(name)): \(error.localizedDescription)")
        }
    }

    private func loadAssets(ofTag id: String, isQuiet: Bool) async throws {
        do {
            let assets = try await appState.apiClient.fetchAssets(tagId: id)
                .map { AssetRecord(from: $0) }.sorted { $0.localDateTime > $1.localDateTime }
            guard selectedTag?.id == id, !Task.isCancelled else { return }
            if assets != loadedAssets { loadedAssets = assets }
            isLoading = false
        } catch {
            if !Task.isCancelled {
                isLoading = false
                if !isQuiet { appState.showToast("Couldn't load photos: \(error.localizedDescription)", waits: true) }
            }
            throw error
        }
    }
}
