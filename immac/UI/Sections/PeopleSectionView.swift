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
    @State private var isRenaming = false
    @State private var isChoosingName = false
    @State private var scrollY: CGFloat = 0
    @State private var totalHeight: CGFloat = 1
    @State private var viewportHeight: CGFloat = 1
    @State private var isScrolling = false
    @State private var monthMarkers: [LayoutMonthMarker] = []

    private let columns = [GridItem(.adaptive(minimum: 110, maximum: 140), spacing: 18)]

    init(appState: AppState) {
        self.appState = appState
        _selectedPerson = State(initialValue: appState.remembered(\.person))
        _isLoading = State(initialValue: appState.remembered(\.person) != nil)
        _renameText = State(initialValue: appState.remembered(\.personName))
    }

    /// The search field filters the people by name.
    private var shownPeople: [PersonDTO] {
        let name = appState.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard appState.isSearchActive, !name.isEmpty else { return appState.people }
        return appState.people.filter { $0.name.localizedStandardContains(name) }
    }

    var body: some View {
        Group {
            if let person = selectedPerson {
                Group {
                    if isLoading {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if personAssets.isEmpty {
                        EmptyPageView("No Photos")
                    } else {
                        ZStack {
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
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .selectionBar(appState, page: .peopleAndTags, assets: personAssets)
                .pageBack(to: "People", in: appState) { [selectedPerson = $selectedPerson] in selectedPerson.wrappedValue = nil }
                .toolbar {
                    if !appState.isViewerVisible {
                        ToolbarItem(placement: .principal) {
                            Button { [name = $renameText, isRenaming = $isRenaming] in
                                name.wrappedValue = person.name
                                isRenaming.wrappedValue = true
                            } label: {
                                PageName(name: person.name.isEmpty ? "Unnamed" : person.name)
                                    .foregroundStyle(person.name.isEmpty ? .secondary : .primary)
                            }
                            .buttonStyle(.plain)
                            .help("Rename")
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
                }
                .alert("Name This Person", isPresented: $isRenaming) {
                    TextField("Name", text: $renameText)
                    Button("Save") { Task { await renamePerson(person) } }
                    Button("Cancel", role: .cancel) { renameText = person.name }
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if shownPeople.isEmpty {
                            EmptyPageView(appState.people.isEmpty ? "No People" : "No Results")
                                .padding(.top, 60)
                        } else {
                            LazyVGrid(columns: columns, spacing: 20) {
                                ForEach(shownPeople) { person in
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
                .toolbar {
                    if !appState.isViewerVisible {
                        if isMerging {
                            ToolbarItem(placement: .primaryAction) {
                                Button { stopMerging() } label: {
                                    Image(systemName: "xmark")
                                }
                                .help("Cancel")
                            }
                            .sharedBackgroundVisibility(.hidden)

                            ToolbarItem(placement: .primaryAction) {
                                Button { isChoosingName = true } label: {
                                    Image(systemName: "checkmark")
                                }
                                .help(mergeSelection.count < 2 ? "Pick two or more people" : "Merge \(mergeSelection.count) People")
                                .disabled(mergeSelection.count < 2)
                            }
                            .sharedBackgroundVisibility(.hidden)
                        } else {
                            ToolbarItem(placement: .primaryAction) {
                                Button { isMerging = true } label: {
                                    Image(systemName: "arrow.trianglehead.merge")
                                }
                                .help("Merge People")
                                .disabled(appState.people.count < 2)
                            }
                            .sharedBackgroundVisibility(.hidden)
                        }
                    }
                }
                .sheet(isPresented: $isChoosingName) {
                    MergePeopleSheet(
                        people: appState.people.filter { mergeSelection.contains($0.id) },
                        imageCache: appState.imageCache,
                        onMerge: { await merge(into: $0) },
                        onCancel: { isChoosingName = false }
                    )
                }
            }
        }
        .onChange(of: selectedPerson, initial: true) { appState.pageMemory.person = selectedPerson }
        .onChange(of: renameText, initial: true) { appState.pageMemory.personName = renameText }
        .onChange(of: selectedPerson?.id) {
            appState.selectedAssetIds.removeAll()
            loadedAssets = []
        }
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
                if !isQuiet { appState.showToast("Couldn't load photos: \(error.localizedDescription)", waits: true) }
            }
            throw error
        }
    }

    private func renamePerson(_ person: PersonDTO) async {
        do {
            selectedPerson = try await appState.rename(person, to: renameText)
        } catch {
            appState.showToast("Couldn't rename: \(error.localizedDescription)", actions: [.tryAgain { await renamePerson(person) }])
        }
    }

    private func stopMerging() {
        isMerging = false
        mergeSelection.removeAll()
    }

    /// The others become part of `target`, which keeps its name and photo.
    private func merge(into target: String) async {
        let sources = mergeSelection.filter { $0 != target }
        do {
            try await appState.apiClient.mergePeople(targetId: target, sourceIds: Array(sources))
            isChoosingName = false
            stopMerging()
            appState.lastUndo = nil
            appState.showToast("Merged \(sources.count + 1) people", icon: "person.2")
            await appState.loadList(.people)
        } catch {
            isChoosingName = false
            appState.showToast("Couldn't merge: \(error.localizedDescription)")
        }
    }
}

/// Asks whose name and photo to keep when people are merged.
private struct MergePeopleSheet: View {
    let people: [PersonDTO]
    let imageCache: ImageCacheManager
    let onMerge: (String) async -> Void
    let onCancel: () -> Void

    @State private var chosenId: String?
    @State private var isBusy = false

    /// Someone with a name, until another one is picked.
    private var keptId: String? { chosenId ?? (people.first { !$0.name.isEmpty } ?? people.first)?.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Merge \(people.count) People")
                .font(.headline)
            Text("Select the name and photo to keep. This can't be undone.")
                .font(.callout)
                .foregroundStyle(.secondary)

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 14)], spacing: 14) {
                    ForEach(people) { person in
                        Button { chosenId = person.id } label: {
                            VStack(spacing: 8) {
                                PersonThumbnailCircle(personId: person.id, imageCache: imageCache, size: 84)
                                    .overlay {
                                        if keptId == person.id { Circle().stroke(Color.accentColor, lineWidth: 3) }
                                    }
                                    .overlay(alignment: .topTrailing) {
                                        if keptId == person.id {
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
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(keptId == person.id ? .isSelected : [])
                    }
                }
                .padding(4)
            }
            .frame(height: people.count > 3 ? 260 : 130)

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Merge") {
                    guard let keptId else { return }
                    isBusy = true
                    Task {
                        await onMerge(keptId)
                        isBusy = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isBusy)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}
