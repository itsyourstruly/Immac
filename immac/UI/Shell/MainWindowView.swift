import SwiftUI
import AppKit
import CoreGraphics
import UniformTypeIdentifiers

struct MainWindowView: View {
    @Bindable var appState: AppState
    @Namespace private var viewerNamespace

    @State private var scrollY: CGFloat = 0
    @State private var totalContentHeight: CGFloat = 1
    @State private var viewportHeight: CGFloat = 1
    @State private var isGridScrolling: Bool = false
    /// Not the whole layout: the toolbar's buttons hold on to what this view had, and with it to every photo.
    @State private var monthMarkers: [LayoutMonthMarker] = []
    @State private var viewerShareAnchor: NSView?
    @State private var showViewOptionsPopover: Bool = false
    @State private var uploadProgress = UploadProgress()
    @State private var nameRoom = PageNameRoom()
    @State private var showViewerDownloadPopover: Bool = false
    /// Photos found in the Trash, waiting for the person to confirm deleting them for good.
    @State private var pendingDeletion: [String] = []

    /// Whether the left sidebar shows when nothing is open on the right. Only the person changes this.
    @AppStorage(Self.sidebarKey) private var wantsSidebar = true
    @State private var columns: NavigationSplitViewVisibility = UserDefaults.standard.object(forKey: Self.sidebarKey) as? Bool == false ? .detailOnly : .all
    @State private var hasSettled = false

    @State private var slide = SidePanelSlide()
    /// Follows `isSidePanelOpen`, together with the left sidebar, so both move in one animation.
    @State private var isPanelOpen = false
    @State private var isPanelMoving = false
    /// The left sidebar makes room for the panel by moving out of the window as it is, without being closed. Nothing has to
    /// be laid out again that way, least of all the page with all its photos.
    @State private var isSidebarAway = false
    @State private var sidebarWidth: CGFloat = 240
    /// The panel lies over the page. The open photo keeps clear of it.
    @State private var viewerInset: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let sidebarKey = "showsLeftSidebar"
    /// All buttons of an open photo or album fit, also next to the widest sidebar.
    private static let minWindowWidth: CGFloat = 680

    var body: some View {
        ZStack {
            NavigationSplitView(columnVisibility: sidebarVisibility) {
                SidebarView(appState: appState)
                    .disabled(appState.photoEditor != nil)
                    .accessibilityHidden(isSidebarAway)
            } detail: {
                ZStack(alignment: .top) {
                    VStack(spacing: 0) {
                        if appState.isSearchActive, appState.searchScope.kind != .people {
                            SearchFilterChipsBar(appState: appState)
                                .opacity(appState.isViewerVisible ? 0 : 1)
                                .allowsHitTesting(!appState.isViewerVisible)
                        }
                        Group {
                            // Without the window, the page and its photos aren't kept
                            if appState.isWindowOpen { detailContent } else { Color.clear }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .padding(.trailing, isSidebarAway ? sidebarWidth : 0)
                    .opacity(isPageCovered ? 0 : 1)
                    .animation(nil, value: isPageCovered)

                    // Custom Apple Photos-style Hero Zoom Media Viewer mounted strictly inside the detail column
                    // so the Liquid Glass sidebar remains visible on the left and tile coordinates match 1:1.
                    if appState.isViewerVisible {
                        HeroMediaViewerOverlay(appState: appState, namespace: viewerNamespace)
                            .padding(.trailing, viewerInset)
                            .zIndex(50)
                    }

                    // In the middle of the page, like the bar for selected photos, or of the open photo
                    ActionPillLayer(appState: appState)
                        .padding(.trailing, viewerInset)
                        .zIndex(100)
                }
                .background(OverlayCoordinateProbe(bridge: appState.gridBridge))
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { nameRoom.fit(pageWidth: $0) }
                .environment(nameRoom)
                .navigationTitle("")
            }
            .padding(.leading, isSidebarAway ? -sidebarWidth : 0)
            .toolbar(removing: .title)
            .searchable(
                text: $appState.searchQuery,
                isPresented: $appState.isSearchActive,
                placement: .toolbar,
                prompt: Text(verbatim: appState.searchScope.prompt)
            )
            .onSubmit(of: .search) {
                Task { await appState.performSearch() }
            }
            .onChange(of: appState.searchQuery) { _, newValue in
                if newValue.isEmpty && appState.searchQueryOrFiltersEmpty {
                    appState.resetSearchResults()
                }
            }
            .toolbar {
                // Top-left View Options dropdown (grid zoom + Images/Videos/Match Aspect toggles)
                if !appState.isViewerVisible {
                    if let back = appState.pageBack {
                        ToolbarItem(placement: .navigation) {
                            Button(action: back.go) {
                                Image(systemName: "chevron.left")
                            }
                            .help("Back to \(back.title)")
                        }
                        .withoutGlass()
                    }

                    ToolbarItem(placement: .navigation) {
                        Button {
                            showViewOptionsPopover.toggle()
                        } label: {
                            Image(systemName: "square.grid.2x2")
                        }
                        .help("View Options")
                        .popover(isPresented: $showViewOptionsPopover, arrowEdge: .bottom) {
                            GridViewOptionsPopover(settings: appState.settings)
                        }
                    }
                    .withoutGlass()
                }

                // Context-aware toolbar buttons: swap in-place without moving the search bar or other titlebar items.
                if appState.isViewerVisible, let asset = appState.currentViewerAsset {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            appState.dismissViewer()
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .help("Back to Grid (Esc)")
                    }
                    .withoutGlass()

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Task { await appState.toggleFavorite([asset]) }
                        } label: {
                            Image(systemName: asset.isFavorite ? "heart.fill" : "heart")
                                .toolbarIconColor(asset.isFavorite ? .red : nil)
                        }
                        .help("Favorite (F)")
                        .disabled(!appState.capabilities.canUpdate || appState.photoEditor != nil)
                    }
                    .withoutGlass()

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            SharingHelper.shareAssets([asset], anchorView: viewerShareAnchor, apiClient: appState.apiClient, appState: appState)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .help("Share")
                        .disabled(appState.photoEditor != nil)
                        .background(AnchorViewProbe { viewerShareAnchor = $0 })
                    }
                    .withoutGlass()

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            showViewerDownloadPopover.toggle()
                        } label: {
                            Image(systemName: "arrow.down.circle")
                        }
                        .help("Download")
                        .disabled(!appState.capabilities.canDownload || appState.photoEditor != nil)
                        .popover(isPresented: $showViewerDownloadPopover, arrowEdge: .bottom) {
                            DownloadFormatPopover(
                                onArchive: {
                                    showViewerDownloadPopover = false
                                    Task { await appState.downloadArchiveWithSavePanel(assetIds: [asset.id]) }
                                },
                                onOriginal: {
                                    showViewerDownloadPopover = false
                                    Task { await appState.downloadOriginalWithSavePanel(asset: asset) }
                                }
                            )
                        }
                    }
                    .withoutGlass()

                    ToolbarItem(placement: .primaryAction) {
                        let obstacle = appState.editingObstacle(for: asset)
                        Button {
                            appState.togglePhotoEditor()
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .toolbarIconColor(appState.photoEditor != nil && !appState.showInspector ? .accentColor : nil)
                        }
                        .help(obstacle ?? "Edit")
                        .disabled(obstacle != nil && appState.photoEditor == nil)
                    }
                    .withoutGlass()

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            withAnimation(.spring(duration: 0.25, bounce: 0.0)) {
                                appState.showInspector.toggle()
                            }
                        } label: {
                            Image(systemName: "info")
                                .toolbarIconColor(appState.showInspector ? .accentColor : nil)
                        }
                        .help("Info (I)")
                    }
                    .withoutGlass()

                    ToolbarItem(placement: .primaryAction) {
                        Button(role: .destructive) {
                            Task { await appState.moveToTrash(ids: [asset.id]) }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .help("Move to Trash (Delete)")
                        .disabled(!appState.capabilities.canDelete || appState.photoEditor != nil || appState.isBeingRemoved(asset.id))
                    }
                    .withoutGlass()
                } else {
                    // Without something in the middle, macOS puts a page's buttons at the left. Albums and people have their name there.
                    if appState.pageBack == nil || appState.isShowingResults {
                        ToolbarItem(placement: .principal) {
                            Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
                        }
                        .withoutGlass()
                    }

                    ToolbarItem(placement: .navigation) {
                        Button {
                            Task { await appState.syncNow() }
                        } label: {
                            SyncIcon(activity: appState.syncState, hasProblem: appState.syncProblem != nil)
                        }
                        .help(appState.syncProblem.map { "Couldn't sync: \($0)\nClick to sync again (⌘R)" } ?? "Sync Library (⌘R)")
                    }
                    .withoutGlass()

                    ToolbarItem(placement: .navigation) {
                        UploadToolbarButton(
                            dropState: appState.dropState,
                            uploadManager: appState.uploadManager,
                            progress: uploadProgress,
                            isPopoverPresented: $appState.showUploadPopover,
                            isDisabled: !appState.capabilities.canUpload,
                            onRestore: { itemId, assetId in
                                Task { await appState.restoreSkippedUpload(itemId: itemId, assetId: assetId) }
                            },
                            onShowInLibrary: { assetId in
                                Task { await appState.showInLibrary(assetId: assetId) }
                            }
                        )
                    }
                    .withoutGlass()
                }
            }
        }
        .onDrop(
            of: [.fileURL],
            delegate: WindowFileDropDelegate(
                dropState: appState.dropState,
                canUpload: appState.capabilities.canUpload,
                onDroppedProviders: { providers in
                    handleDrop(providers: providers)
                }
            )
        )
        .onChange(of: appState.isWindowOpen) { _, isOpen in
            if !isOpen { monthMarkers = [] }
        }
        .onChange(of: appState.isSidePanelOpen, initial: true) { movePanel() }
        .onChange(of: appState.isViewerVisible, initial: true) { hideSearchBehindPhoto() }
        .onDisappear { slide.remove() }
        .task {
            // While the window opens, macOS can bring back how the sidebar was at the last quit. That may have been with
            // a panel open, and isn't the person's choice.
            try? await Task.sleep(for: .seconds(1))
            hasSettled = true
        }
        .onChange(of: appState.focusSearchTrigger) { _, _ in
            guard !appState.isViewerVisible else { return }
            appState.isSearchActive = true
        }
        .onChange(of: appState.selectedSection) { _, newSection in
            if appState.isViewerVisible {
                appState.closeViewerImmediately()
            }
            appState.selectedAssetIds.removeAll()
            if newSection == .trash {
                Task { await appState.refreshTrashFromServer() }
            }
        }
        .onChange(of: appState.isShowingResults) { appState.selectedAssetIds.removeAll() }
        .confirmationDialog(
            "Move \(appState.pendingLockIds.count) item\(appState.pendingLockIds.count == 1 ? "" : "s") to the Locked Folder?",
            isPresented: Binding(
                get: { !appState.pendingLockIds.isEmpty },
                set: { if !$0 { appState.pendingLockIds = [] } }
            ),
            titleVisibility: .visible,
            presenting: appState.pendingLockIds
        ) { ids in
            Button("Move to Locked Folder") {
                Task { await appState.moveAssets(ids: ids, to: .locked) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Immich removes locked items from every album. Undo puts them back into their albums, but moving them out later doesn't.")
        }
        .sheet(item: $appState.albumPicker) { picked in
            AlbumPickerSheet(appState: appState, assetIds: picked.assetIds)
        }
        .sheet(item: $appState.tagPicker) { picked in
            TagPickerSheet(appState: appState, assetIds: picked.assetIds)
        }
        // While the left sidebar opens, macOS keeps the page itself as wide as this. With the window's whole minimum here, the
        // page wouldn't fit next to the sidebar in a smaller window, and would jump into place only at the end.
        .frame(minWidth: Self.minWindowWidth - SidebarView.maxWidth, minHeight: 420)
        .background(MinWindowWidth(width: Self.minWindowWidth))
    }

    // MARK: - Sidebars

    private var sidebarVisibility: Binding<NavigationSplitViewVisibility> {
        Binding { columns } set: { newValue in
            guard newValue != columns, hasSettled else { return }
            columns = newValue
            if isSidebarAway {
                // Asked for by hand, next to the panel. macOS takes it for open, and closed it.
                bringSidebarBack()
            } else {
                wantsSidebar = newValue != .detailOnly
                if isPanelOpen { slide.leftSidebarChanged(to: newValue == .detailOnly ? 0 : sidebarWidth) }
            }
        }
    }

    /// The open photo hides the page completely, unless it is being pulled down.
    private var isPageCovered: Bool {
        (isPanelOpen || isPanelMoving) && appState.heroPhase == .open && !appState.isViewerPulled
    }

    private func movePanel() {
        Task {
            // While the window opens, its views may not be there yet
            for _ in 0..<80 where appState.gridBridge.overlayContainerView?.window == nil { try? await Task.sleep(for: .milliseconds(25)) }
            guard let page = appState.gridBridge.overlayContainerView, let window = page.window else { return }
            let isOpen = appState.isSidePanelOpen
            guard isOpen != isPanelOpen else {
                if !isOpen, !appState.isViewerVisible { SidePanelSlide.showSearch(in: window) }
                return
            }
            let sidebar = SidePanelSlide.leftSidebar(besides: page)
            if !isSidebarAway, let sidebar, sidebar.width > 0 { sidebarWidth = sidebar.width }
            // The left sidebar goes as the right one comes, or the other way around
            let goesAway = isOpen && !isSidebarAway && sidebar?.isShown == true, comesBack = !isOpen && isSidebarAway
            let shift = goesAway ? sidebarWidth : comesBack ? -sidebarWidth : 0
            if isOpen {
                appState.gridBridge.sidePanelView = slide.prepare(
                    SidePanel(appState: appState, onDrop: handleDrop), width: SidePanel.width(besides: sidebarWidth), besides: page
                ) { width, isDone in
                    viewerInset = width
                    if isDone { SidePanel.save(width: width) }
                }
            }
            let isAnimated = !reduceMotion && window.isVisible
            slide.move(open: isOpen, shift: shift, besides: page, isAnimated: isAnimated) {
                withoutAnimation {
                    isPanelOpen = isOpen
                    isPanelMoving = true
                    if goesAway { isSidebarAway = true }
                    if comesBack { isSidebarAway = false }
                    // The photo is still where it was
                    viewerInset += shift
                }
            } onEnd: {
                isPanelMoving = false
            }
            withAnimation(isAnimated ? SidePanelSlide.animation : nil) { viewerInset = isOpen ? slide.width : 0 }
        }
    }

    private func hideSearchBehindPhoto() {
        if let window = appState.gridBridge.overlayContainerView?.window {
            return slide.photoChanged(isOpen: appState.isViewerVisible, in: window)
        }
        Task {
            // While the window opens, its views may not be there yet
            for _ in 0..<80 where appState.gridBridge.overlayContainerView?.window == nil { try? await Task.sleep(for: .milliseconds(25)) }
            guard let window = appState.gridBridge.overlayContainerView?.window else { return }
            slide.photoChanged(isOpen: appState.isViewerVisible, in: window)
        }
    }

    private func bringSidebarBack() {
        Task {
            withoutAnimation { isSidebarAway = false }
            slide.leftSidebarChanged(to: sidebarWidth)
            withAnimation(reduceMotion ? nil : .default) { columns = .all }
        }
    }

    private func withoutAnimation(_ change: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }

    @ViewBuilder
    private var detailContent: some View {
        if appState.isShowingResults {
            searchResults
        } else {
            switch appState.selectedSection {
            case .library, .favorites:
                gridWithOverlay(
                    assets: appState.activeDisplayedGridAssets, isTrash: false, bar: appState.selectedSection == .favorites ? .favorites : .library
                )
            case .albums:
                AlbumsSectionView(appState: appState)
            case .shared:
                SharedSectionView(appState: appState)
            case .archive:
                ArchiveSectionView(appState: appState)
            case .trash:
                TrashSectionView(appState: appState)
            case .people:
                PeopleSectionView(appState: appState)
            case .places:
                PlacesMapView(appState: appState)
            case .memories:
                MemoriesSectionView(appState: appState)
            case .tags:
                TagsSectionView(appState: appState)
            case .duplicates:
                DuplicatesSectionView(appState: appState)
            case .lockedFolder:
                LockedFolderSectionView(appState: appState)
            }
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        let scope = appState.searchScope
        let grid = gridWithOverlay(
            assets: appState.activeDisplayedGridAssets, isTrash: scope.kind == .trash, isSearch: true, bar: barPage(scope),
            onRemoveFromAlbum: removal(from: scope)
        )
        if scope.kind == .album || scope.kind == .person {
            // Back to the open album or person, which the results have covered
            grid.pageBack(to: scope.name.isEmpty ? "Unnamed" : scope.name, in: appState) { [appState] in appState.clearSearch() }
        } else {
            grid
        }
    }

    private func barPage(_ scope: SearchScope) -> SelectionBarPage {
        switch scope.kind {
        case .library: .library
        case .favorites: .favorites
        case .albums, .album, .shared: .album
        case .people, .person, .tag: .peopleAndTags
        case .archive: .archive
        case .trash: .trash
        }
    }

    private func removal(from scope: SearchScope) -> (([String]) -> Void)? {
        guard scope.kind == .album, scope.canEdit, let id = scope.id else { return nil }
        return { ids in Task { _ = await appState.removeFromAlbum(id: id, assetIds: ids) } }
    }

    private func emptyTitle(isTrash: Bool, isSearch: Bool) -> String {
        if isSearch { return appState.isSearching ? "Searching…" : "No Results" }
        if isTrash { return "Trash is Empty" }
        if appState.isSyncing { return "Syncing Library…" }
        if !appState.settings.showImagesInLibrary && !appState.settings.showVideosInLibrary {
            return "Images and Videos are Hidden"
        }
        return appState.selectedSection == .favorites ? "No Favorites" : "Library is Empty"
    }

    private func gridWithOverlay(
        assets: [AssetRecord], isTrash: Bool, isSearch: Bool = false, bar: SelectionBarPage, onRemoveFromAlbum: (([String]) -> Void)? = nil
    ) -> some View {
        ZStack {
            if assets.isEmpty {
                EmptyPageView(emptyTitle(isTrash: isTrash, isSearch: isSearch))
            } else {
                PhotoGridCollectionView(
                    assets: assets,
                    groupByMonth: appState.settings.groupByMonth && !isTrash && !(isSearch && appState.searchResultsAreRanked),
                    targetRowHeight: CGFloat(appState.settings.gridRowHeight),
                    matchAspect: appState.settings.matchAspectRatio,
                    targetColumns: appState.settings.gridColumns,
                    stackCounts: appState.stackCounts,
                    expandedStackIds: appState.expandedStackIds,
                    imageCache: appState.imageCache,
                    apiClient: appState.apiClient,
                    bridge: appState.gridBridge,
                    selectedAssetIds: $appState.selectedAssetIds,
                    isTrashMode: isTrash,
                    onOpenAsset: { asset, rect in
                        appState.openViewer(assets: assets, selectedAssetId: asset.id, sourceRect: rect)
                    },
                    onToggleStack: { stackId in
                        appState.toggleStackExpanded(stackId)
                    },
                    onToggleFavorite: { assets in
                        if !isTrash { Task { await appState.toggleFavorite(assets) } }
                    },
                    onDeleteOrTrash: { ids in
                        if isTrash { pendingDeletion = ids } else { Task { await appState.moveToTrash(ids: ids) } }
                    },
                    onRestore: { ids in
                        Task { await appState.restoreFromTrash(ids: ids) }
                    },
                    onCopyAssets: { selected in
                        SharingHelper.copyAssetsToPasteboard(selected, apiClient: appState.apiClient, appState: appState)
                    },
                    onShareAssets: { selected, anchor in
                        SharingHelper.shareAssets(selected, anchorView: anchor, apiClient: appState.apiClient, appState: appState)
                    },
                    onDownloadOriginal: { asset in
                        Task { await appState.downloadOriginalWithSavePanel(asset: asset) }
                    },
                    onAddToAlbum: { if !isTrash { appState.pickAlbums(for: $0) } },
                    onTagAssets: { if !isTrash { appState.pickTags(for: $0) } },
                    onScrollChanged: { y, total, vp, scrolling in
                        scrollY = y
                        totalContentHeight = total
                        viewportHeight = vp
                        isGridScrolling = scrolling
                        if isSearch {
                            appState.searchResultsScrolled(y: y, total: total, viewport: vp)
                        }
                    },
                    onLayoutUpdated: { result in
                        monthMarkers = result.monthMarkers
                        totalContentHeight = result.totalHeight
                    },
                    dragExportProvider: { asset in
                        SharingHelper.makeFilePromiseProvider(for: asset, appState: appState)
                    },
                    onMoveTo: isTrash ? nil : appState.moveHandler
                )

                DateScrollbarOverlay(
                    monthMarkers: monthMarkers,
                    totalHeight: totalContentHeight,
                    viewportHeight: viewportHeight,
                    currentScrollY: $scrollY,
                    isScrolling: isGridScrolling,
                    onJumpToY: { y in
                        appState.gridBridge.jumpToY(y)
                    }
                )
            }
        }
        .selectionBar(appState, page: bar, assets: assets, onRemoveFromAlbum: onRemoveFromAlbum) { pendingDeletion = $0 }
        .confirmsDeletion(of: $pendingDeletion, in: appState)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard appState.capabilities.canUpload else { return false }
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    var url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let direct = item as? URL {
                        url = direct
                    } else if let nsurl = item as? NSURL {
                        url = nsurl as URL
                    }
                    if let url {
                        Task { @MainActor in
                            appState.showUploadPopover = true
                            appState.onEnqueueUploads?([url])
                        }
                    }
                }
            }
        }
        return handled
    }
}

/// How far all uploads are together, for the toolbar and the upload list.
@Observable
@MainActor
private final class UploadProgress {
    var run = TransferRun()
}

/// Isolated toolbar button observing ONLY `WindowDropState` so drag-hover never re-renders the main window or grid.
private struct UploadToolbarButton: View {
    let dropState: WindowDropState
    let uploadManager: UploadManager
    let progress: UploadProgress
    @Binding var isPopoverPresented: Bool
    let isDisabled: Bool
    let onRestore: (UUID, String) -> Void
    let onShowInLibrary: (String) -> Void

    var body: some View {
        Button {
            isPopoverPresented.toggle()
        } label: {
            Image(systemName: "arrow.up.circle")
                .symbolRenderingMode(.palette)
                .foregroundStyle(
                    Color.primary,
                    dropState.isTargeted ? Color.blue : Color.primary
                )
                .animation(.easeInOut(duration: 0.16), value: dropState.isTargeted)
                .opacity(progress.run.fraction == nil ? 1 : 0.35)
                .overlay {
                    if let fraction = progress.run.fraction {
                        ZStack {
                            Image(systemName: "arrow.up").font(.system(size: 8, weight: .bold))
                            Circle()
                                .trim(from: 0, to: max(0.02, fraction))
                                .stroke(Color.blue, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .padding(1)
                                .animation(.easeOut(duration: 0.2), value: fraction)
                        }
                    }
                }
        }
        .onChange(of: uploadManager.parts, initial: true) { _, parts in progress.run.update(parts) }
        .help("Upload Media (⌘U)")
        .disabled(isDisabled)
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
            UploadPopoverView(
                uploadManager: uploadManager,
                run: progress.run,
                onSelectMedia: {
                    isPopoverPresented = false
                    uploadManager.openUploadPanel()
                },
                onRestore: onRestore,
                onShowInLibrary: onShowInLibrary
            )
        }
    }
}

/// Lightweight O(1) DropDelegate avoiding per-mousemove state invalidation & cursor lag on macOS.
private struct WindowFileDropDelegate: DropDelegate {
    let dropState: WindowDropState
    let canUpload: Bool
    let onDroppedProviders: ([NSItemProvider]) -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        canUpload && info.hasItemsConforming(to: [.fileURL])
    }

    func dropEntered(info: DropInfo) {
        guard canUpload && info.hasItemsConforming(to: [.fileURL]) else { return }
        if !dropState.isTargeted {
            dropState.isTargeted = true
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: canUpload ? .copy : .forbidden)
    }

    func dropExited(info: DropInfo) {
        if dropState.isTargeted {
            dropState.isTargeted = false
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        if dropState.isTargeted {
            dropState.isTargeted = false
        }
        guard canUpload else { return false }
        let providers = info.itemProviders(for: [.fileURL])
        return onDroppedProviders(providers)
    }
}

// MARK: - Top-Left Grid View Options Dropdown

private struct GridViewOptionsPopover: View {
    @Bindable var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("Zoom")
                    .font(.subheadline.weight(.medium))
                Spacer()
                HStack(spacing: 4) {
                    Button {
                        settings.zoomOutGrid()
                    } label: {
                        Image(systemName: "minus")
                            .frame(width: 24, height: 20)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!settings.canZoomOutGrid)
                    .help("Zoom Out (More Items per Row)")

                    Button {
                        settings.zoomInGrid()
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 24, height: 20)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!settings.canZoomInGrid)
                    .help("Zoom In (Bigger Items)")
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("View")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Toggle(isOn: $settings.showImagesInLibrary) {
                    Label("Images", systemImage: "photo")
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Toggle(isOn: $settings.showVideosInLibrary) {
                    Label("Videos", systemImage: "video")
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Toggle(isOn: $settings.matchAspectRatio) {
                    Label("Match Aspect", systemImage: "aspectratio")
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Toggle(isOn: $settings.groupByMonth) {
                    Label("Show Months", systemImage: "calendar")
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 224)
    }
}

// MARK: - Compact Download Format Popup (Archive / Original)

struct DownloadFormatPopover: View {
    let onArchive: () -> Void
    let onOriginal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: onArchive) {
                Label("Archive", systemImage: "doc.zipper")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onOriginal) {
                Label("Original", systemImage: "photo")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(6)
        .frame(width: 148)
    }
}

// MARK: - Sidebar on the right

/// Info about the open photo, or the tools to edit it.
private struct SidePanel: View {
    let appState: AppState
    let onDrop: ([NSItemProvider]) -> Bool

    private enum Content {
        case info(AssetRecord), edit(PhotoEditSession)

        var id: String {
            switch self {
            case let .info(asset): "info \(asset.id)"
            case let .edit(session): "edit \(ObjectIdentifier(session).hashValue)"
            }
        }
    }

    /// Stays in the panel while it slides away.
    @State private var last: Content?
    @Environment(SidePanelBar.self) private var bar

    private static let widthKey = "sidePanelWidth"

    /// As wide as the left sidebar, until the person drags it to another width.
    static func width(besides sidebar: CGFloat) -> CGFloat {
        let width = UserDefaults.standard.double(forKey: widthKey), range = SidePanelSlide.widths
        return range.contains(width) ? width : min(max(sidebar, range.lowerBound), range.upperBound)
    }

    static func save(width: CGFloat) { UserDefaults.standard.set(Double(width), forKey: widthKey) }

    /// The editing tools begin at the top of the window. In full screen the toolbar would lie on them.
    private var isNextToToolbar: Bool {
        if case .edit = current ?? last { !bar.isFullScreen } else { false }
    }

    private var current: Content? {
        if appState.showInspector, let asset = appState.currentViewerAsset { return .info(asset) }
        return appState.photoEditor.map { .edit($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isNextToToolbar { WindowDragArea().frame(height: bar.height) }
            switch current ?? last {
            case let .info(asset): AssetInfoInspectorView(asset: asset, appState: appState)
            case let .edit(session): PhotoEditSidebar(session: session, appState: appState, titlebarHeight: isNextToToolbar ? bar.height : nil)
            case nil: Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(current != nil)
        .onDrop(
            of: [.fileURL],
            delegate: WindowFileDropDelegate(dropState: appState.dropState, canUpload: appState.capabilities.canUpload, onDroppedProviders: onDrop)
        )
        .onChange(of: current?.id, initial: true) {
            if let current { last = current }
        }
        // Here rather than on the tools, which may be just coming back from behind the info panel
        .confirmationDialog(
            appState.photoEditor?.discardQuestion ?? "",
            isPresented: Binding(
                get: { appState.photoEditor?.isConfirmingDiscard ?? false },
                set: { appState.photoEditor?.isConfirmingDiscard = $0 }
            )
        ) {
            Button("Discard Changes", role: .destructive) { appState.discardPhotoEdit() }
            Button("Keep Editing", role: .cancel) {}
        }
    }
}

// MARK: - Detail Overlay Coordinate Anchor (Zero-Offset Hero Geometry Across Albums, Search & Sections)

private final class FlippedCoordinateAnchorView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Keeps the window from getting narrower, without SwiftUI knowing.
private struct MinWindowWidth: NSViewRepresentable {
    let width: CGFloat

    func makeNSView(context: Context) -> NSView { Limiter(width: width) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Limiter: NSView {
        private let width: CGFloat
        private var limit: NSLayoutConstraint?

        init(width: CGFloat) {
            self.width = width
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            limit?.isActive = false
            limit = window?.contentView?.widthAnchor.constraint(greaterThanOrEqualToConstant: width)
            limit?.isActive = true
        }
    }
}

private struct OverlayCoordinateProbe: NSViewRepresentable {
    let bridge: GridGeometryBridge

    func makeNSView(context: Context) -> NSView {
        let view = FlippedCoordinateAnchorView()
        DispatchQueue.main.async {
            bridge.overlayContainerView = view
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if bridge.overlayContainerView !== nsView {
            DispatchQueue.main.async {
                bridge.overlayContainerView = nsView
            }
        }
    }
}
