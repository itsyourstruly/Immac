import SwiftUI

struct PeopleSectionView: View {
    @Bindable var appState: AppState
    @State private var selectedPerson: PersonDTO?
    @State private var loadedAssets: [AssetRecord] = []
    private var personAssets: [AssetRecord] { appState.current(loadedAssets) }
    @State private var renameText = ""
    @State private var isMerging = false
    @State private var mergeSelection: Set<String> = []
    @State private var isLoading = false

    private let columns = [GridItem(.adaptive(minimum: 110, maximum: 140), spacing: 18)]

    init(appState: AppState) {
        self.appState = appState
        _selectedPerson = State(initialValue: appState.remembered(\.person) ?? nil)
        _renameText = State(initialValue: appState.remembered(\.personName) ?? "")
    }

    var body: some View {
        Group {
            if let person = selectedPerson {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Button {
                            selectedPerson = nil
                            loadedAssets = []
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
                        EmptyPageView("No Photos")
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
                            onToggleFavorite: { assets in Task { await appState.toggleFavorite(assets) } },
                            onDeleteOrTrash: { ids in Task { await appState.moveToTrash(ids: ids) } },
                            onRestore: { _ in },
                            onCopyAssets: { SharingHelper.copyAssetsToPasteboard($0, apiClient: appState.apiClient, appState: appState) },
                            onShareAssets: { assets, anchor in SharingHelper.shareAssets(assets, anchorView: anchor, apiClient: appState.apiClient, appState: appState) },
                            onDownloadOriginal: { asset in Task { await appState.downloadOriginalWithSavePanel(asset: asset) } },
                            onAddToAlbum: { appState.pickAlbums(for: $0) },
                            onTagAssets: { appState.pickTags(for: $0) },
                            onScrollChanged: { _, _, _, _ in },
                            onLayoutUpdated: { _ in },
                            onMoveTo: appState.moveHandler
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
                            EmptyPageView("No People")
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
                                            openPerson(person)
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
        .onChange(of: selectedPerson, initial: true) { appState.pageMemory.person = selectedPerson }
        .onChange(of: renameText, initial: true) { appState.pageMemory.personName = renameText }
        .task(id: selectedPerson?.id) {
            guard let id = selectedPerson?.id else { return }
            await appState.loadAndFollow { changes in
                changes.hasPeople || !changes.added.isEmpty || !changes.restored.isEmpty
                    || loadedAssets.contains { changes.updated.contains($0.id) }
            } load: { isQuiet in
                try await loadAssets(ofPerson: id, isQuiet: isQuiet)
            }
        }
        .task {
            await appState.openList(.people)
        }
        .onChange(of: appState.people) { _, people in
            // Renamed on another device
            guard let person = selectedPerson, let latest = people.first(where: { $0.id == person.id }), latest != person else { return }
            if renameText == person.name { renameText = latest.name }
            selectedPerson = latest
        }
    }

    private func openPerson(_ person: PersonDTO) {
        selectedPerson = person
        renameText = person.name
        isLoading = true
    }

    private func loadAssets(ofPerson id: String, isQuiet: Bool) async throws {
        do {
            let assets = try await appState.apiClient.fetchAssets(personId: id)
                .map { AssetRecord(from: $0) }.sorted { $0.localDateTime > $1.localDateTime }
            guard selectedPerson?.id == id, !Task.isCancelled else { return }
            if assets != loadedAssets { loadedAssets = assets }
            isLoading = false
        } catch {
            if !Task.isCancelled {
                isLoading = false
                if !isQuiet { appState.showToast("Couldn't load photos: \(error.localizedDescription)") }
            }
            throw error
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
            await appState.loadList(.people)
            isMerging = false
            mergeSelection.removeAll()
            appState.showToast("Merged \(ids.count) people")
        } catch {
            appState.showToast("Merge failed: \(error.localizedDescription)")
        }
    }
}
