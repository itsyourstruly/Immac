import SwiftUI

struct TagsSectionView: View {
    @Bindable var appState: AppState
    @State private var selectedTag: TagDTO?
    @State private var tagAssets: [AssetRecord] = []
    @State private var newTagName = ""
    @State private var isLoading = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Tags")
                    .font(.headline)
                    .padding(.horizontal, 14)
                    .padding(.top, 14)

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

                List(appState.tags, selection: $selectedTag) { tag in
                    Label(tag.value, systemImage: "tag")
                        .tag(tag)
                }
                .listStyle(.sidebar)
            }
            .frame(width: 240)

            Divider()

            Group {
                if let tag = selectedTag {
                    if isLoading {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if tagAssets.isEmpty {
                        ContentUnavailableView("No Photos Tagged \"\(tag.value)\"", systemImage: "tag")
                    } else {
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
                            onToggleFavorite: { ids in Task { await appState.toggleFavorite(ids: ids) } },
                            onDeleteOrTrash: { ids in Task { await appState.moveToTrash(ids: ids) } },
                            onRestore: { _ in },
                            onCopyAssets: { SharingHelper.copyAssetsToPasteboard($0, apiClient: appState.apiClient, appState: appState) },
                            onShareAssets: { assets, anchor in SharingHelper.shareAssets(assets, anchorView: anchor, apiClient: appState.apiClient, appState: appState) },
                            onDownloadOriginal: { asset in Task { await appState.downloadOriginalWithSavePanel(asset: asset) } },
                            onAddToAlbum: { _ in appState.showAddToAlbumSheet = true },
                            onTagAssets: { _ in appState.showTagSheet = true },
                            onScrollChanged: { _, _, _, _ in },
                            onLayoutUpdated: { _ in }
                        )
                    }
                } else {
                    ContentUnavailableView("Select a Tag", systemImage: "tag", description: Text("Browse hierarchical tags on the left."))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task {
            if let list = try? await appState.apiClient.fetchTags() {
                appState.tags = list
            }
        }
        .onChange(of: selectedTag) { _, newTag in
            if let newTag {
                Task { await loadTagAssets(newTag) }
            }
        }
    }

    private func createTag() async {
        let name = newTagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if let created = try? await appState.apiClient.createTag(CreateTagRequest(name: name)) {
            appState.tags.append(created)
            newTagName = ""
            appState.showToast("Created tag \"\(created.value)\"")
        }
    }

    private func loadTagAssets(_ tag: TagDTO) async {
        isLoading = true
        defer { isLoading = false }
        if let buckets = try? await appState.apiClient.fetchTimelineBuckets(size: "MONTH", tagId: tag.id) {
            var all: [AssetRecord] = []
            for bucket in buckets {
                if let payload = try? await appState.apiClient.fetchTimelineBucket(timeBucket: bucket.timeBucket, size: "MONTH", tagId: tag.id) {
                    all.append(contentsOf: payload.normalizedAssets(timeBucket: bucket.timeBucket).map { AssetRecord(from: $0) })
                }
            }
            tagAssets = all.sorted { $0.localDateTime > $1.localDateTime }
        }
    }
}

struct TagPickerSheet: View {
    @Bindable var appState: AppState
    let assetIds: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tag \(assetIds.count) item(s)")
                .font(.headline)

            HStack {
                TextField("New tag…", text: $newName)
                    .textFieldStyle(.roundedBorder)
                Button("Create & Apply") {
                    Task {
                        if let tag = try? await appState.apiClient.createTag(CreateTagRequest(name: newName)) {
                            appState.tags.append(tag)
                            try? await appState.apiClient.tagAssets(tagId: tag.id, assetIds: assetIds)
                            appState.showToast("Tagged as \"\(tag.value)\"")
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            List(appState.tags) { tag in
                Button {
                    Task {
                        try? await appState.apiClient.tagAssets(tagId: tag.id, assetIds: assetIds)
                        appState.showToast("Tagged as \"\(tag.value)\"")
                        dismiss()
                    }
                } label: {
                    Label(tag.value, systemImage: "tag")
                }
                .buttonStyle(.plain)
            }
            .frame(height: 220)

            HStack {
                Spacer()
                Button("Close") { dismiss() }.buttonStyle(.bordered)
            }
        }
        .padding(20)
        .frame(width: 380)
        .task {
            if appState.tags.isEmpty, let list = try? await appState.apiClient.fetchTags() {
                appState.tags = list
            }
        }
    }
}
