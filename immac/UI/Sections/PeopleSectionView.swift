import SwiftUI

struct PeopleSectionView: View {
    @Bindable var appState: AppState
    @State private var selectedPerson: PersonDTO?
    @State private var personAssets: [AssetRecord] = []
    @State private var renameText = ""
    @State private var isMerging = false
    @State private var mergeSelection: Set<String> = []
    @State private var isLoading = false

    private let columns = [GridItem(.adaptive(minimum: 110, maximum: 140), spacing: 18)]

    var body: some View {
        Group {
            if let person = selectedPerson {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Button {
                            selectedPerson = nil
                            personAssets = []
                        } label: {
                            Label("People", systemImage: "chevron.left")
                        }
                        .buttonStyle(.bordered)

                        PersonThumbnailCircle(personId: person.id, imageCache: appState.imageCache, size: 36)

                        TextField("Name this person", text: $renameText)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 240)
                            .onSubmit {
                                Task { await renamePerson(person) }
                            }

                        Button("Save Name") {
                            Task { await renamePerson(person) }
                        }
                        .buttonStyle(.bordered)
                        Spacer()
                    }
                    .padding(14)
                    Divider()

                    if isLoading {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if personAssets.isEmpty {
                        ContentUnavailableView("No Photos Found", systemImage: "person.crop.circle")
                    } else {
                        PhotoGridCollectionView(
                            assets: personAssets,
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
                                appState.openViewer(assets: personAssets, selectedAssetId: asset.id, sourceRect: rect)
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
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Text("People")
                                .font(.title2.weight(.semibold))
                            Spacer()
                            if isMerging {
                                Button("Merge \(mergeSelection.count)") {
                                    Task { await performMerge() }
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(mergeSelection.count < 2)
                                Button("Cancel") {
                                    isMerging = false
                                    mergeSelection.removeAll()
                                }
                                .buttonStyle(.bordered)
                            } else {
                                Button("Merge Faces") {
                                    isMerging = true
                                }
                                .buttonStyle(.bordered)
                                .disabled(appState.people.count < 2)
                            }
                        }

                        if appState.people.isEmpty {
                            ContentUnavailableView("No People", systemImage: "person.crop.circle", description: Text("Recognized faces from your Immich server will appear here."))
                                .padding(.top, 60)
                        } else {
                            LazyVGrid(columns: columns, spacing: 20) {
                                ForEach(appState.people) { person in
                                    VStack(spacing: 8) {
                                        ZStack(alignment: .topTrailing) {
                                            PersonThumbnailCircle(personId: person.id, imageCache: appState.imageCache, size: 96)
                                                .overlay {
                                                    if isMerging && mergeSelection.contains(person.id) {
                                                        Circle().stroke(Color.accentColor, lineWidth: 3)
                                                    }
                                                }
                                            if isMerging && mergeSelection.contains(person.id) {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .foregroundStyle(Color.accentColor)
                                                    .background(Circle().fill(.white))
                                            }
                                        }
                                        Text(person.name.isEmpty ? "Unnamed" : person.name)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(person.name.isEmpty ? .secondary : .primary)
                                            .lineLimit(1)
                                    }
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        if isMerging {
                                            if mergeSelection.contains(person.id) {
                                                mergeSelection.remove(person.id)
                                            } else {
                                                mergeSelection.insert(person.id)
                                            }
                                        } else {
                                            Task { await openPerson(person) }
                                        }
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
            if let resp = try? await appState.apiClient.fetchPeople(withHidden: false) {
                appState.people = resp.people
            }
        }
    }

    private func openPerson(_ person: PersonDTO) async {
        selectedPerson = person
        renameText = person.name
        isLoading = true
        defer { isLoading = false }
        if let buckets = try? await appState.apiClient.fetchTimelineBuckets(size: "MONTH", personId: person.id) {
            var all: [AssetRecord] = []
            for bucket in buckets {
                if let payload = try? await appState.apiClient.fetchTimelineBucket(timeBucket: bucket.timeBucket, size: "MONTH", personId: person.id) {
                    all.append(contentsOf: payload.normalizedAssets(timeBucket: bucket.timeBucket).map { AssetRecord(from: $0) })
                }
            }
            personAssets = all.sorted { $0.localDateTime > $1.localDateTime }
        }
    }

    private func renamePerson(_ person: PersonDTO) async {
        do {
            let updated = try await appState.apiClient.updatePerson(id: person.id, update: PersonUpdateRequest(name: renameText))
            selectedPerson = updated
            if let idx = appState.people.firstIndex(where: { $0.id == person.id }) {
                appState.people[idx] = updated
            }
            appState.showToast("Updated name")
        } catch {
            appState.showToast("Rename failed: \(error.localizedDescription)")
        }
    }

    private func performMerge() async {
        let ids = Array(mergeSelection)
        guard ids.count >= 2 else { return }
        let target = ids[0]
        let sources = Array(ids.dropFirst())
        do {
            try await appState.apiClient.mergePeople(targetId: target, sourceIds: sources)
            if let resp = try? await appState.apiClient.fetchPeople(withHidden: false) {
                appState.people = resp.people
            }
            isMerging = false
            mergeSelection.removeAll()
            appState.showToast("Merged \(ids.count) people")
        } catch {
            appState.showToast("Merge failed: \(error.localizedDescription)")
        }
    }
}
