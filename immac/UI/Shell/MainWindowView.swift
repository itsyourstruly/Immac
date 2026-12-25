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
    @State private var showViewerDownloadPopover: Bool = false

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

    var body: some View {
        ZStack {
            NavigationSplitView(columnVisibility: sidebarVisibility) {
                SidebarView(appState: appState)
                    .disabled(appState.photoEditor != nil)
                    .accessibilityHidden(isSidebarAway)
            } detail: {
                ZStack(alignment: .top) {
                    VStack(spacing: 0) {
                        if appState.isSearchActive {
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
                }
                .background(OverlayCoordinateProbe(bridge: appState.gridBridge))
                .navigationTitle("")
            }
            .padding(.leading, isSidebarAway ? -sidebarWidth : 0)
            .toolbar(removing: .title)
            .searchable(
                text: $appState.searchQuery,
                isPresented: $appState.isSearchActive,
                placement: .toolbar,
                prompt: "Search photos, text, filenames…"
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
                    .sharedBackgroundVisibility(.hidden)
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
                    .sharedBackgroundVisibility(.hidden)

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Task { await appState.toggleFavorite([asset]) }
                        } label: {
                            Image(systemName: asset.isFavorite ? "heart.fill" : "heart")
                                .foregroundStyle(asset.isFavorite ? .red : .primary)
                        }
                        .help("Favorite (F)")
                        .disabled(!appState.capabilities.canUpdate || appState.photoEditor != nil)
                    }
                    .sharedBackgroundVisibility(.hidden)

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
                    .sharedBackgroundVisibility(.hidden)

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
                    .sharedBackgroundVisibility(.hidden)

                    if appState.canEditPhoto(asset) {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                appState.togglePhotoEditor()
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                                    .foregroundStyle(appState.photoEditor != nil ? Color.accentColor : .primary)
                            }
                            .help("Edit")
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            withAnimation(.spring(duration: 0.25, bounce: 0.0)) {
                                appState.showInspector.toggle()
                            }
                        } label: {
                            Image(systemName: appState.showInspector ? "info.circle.fill" : "info.circle")
                                .foregroundStyle(appState.showInspector ? Color.accentColor : .primary)
                        }
                        .help("Info Inspector (I)")
                        .disabled(appState.photoEditor != nil)
                    }
                    .sharedBackgroundVisibility(.hidden)

                    ToolbarItem(placement: .primaryAction) {
                        Button(role: .destructive) {
                            Task { await appState.moveToTrash(ids: [asset.id]) }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .help("Move to Trash (Delete)")
                        .disabled(!appState.capabilities.canDelete || appState.photoEditor != nil || appState.isBeingRemoved(asset.id))
                    }
                    .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Task { await appState.syncNow() }
                        } label: {
                            SyncIcon(activity: appState.syncState)
                        }
                        .help("Sync Library (⌘R)")
                    }
                    .sharedBackgroundVisibility(.hidden)

                    ToolbarItem(placement: .primaryAction) {
                        UploadToolbarButton(
                            dropState: appState.dropState,
                            uploadManager: appState.uploadManager,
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
                    .sharedBackgroundVisibility(.hidden)

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            appState.showAccountPopover.toggle()
                        } label: {
                            Image(systemName: "person.circle")
                        }
                        .help("Account & Status")
                        .popover(isPresented: $appState.showAccountPopover, arrowEdge: .bottom) {
                            AccountPopoverView(appState: appState)
                        }
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }

            // Toast notification capsule (clickable when a downloaded file URL is attached -> reveals in Finder)
            if let toast = appState.statusToast {
                VStack {
                    Spacer()
                    if let fileURL = appState.statusToastFileURL {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                Text(toast)
                                Image(systemName: "folder")
                                    .foregroundStyle(.secondary)
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .glassEffect(.regular, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Click to reveal in Finder")
                        .onHover { hovering in
                            if hovering { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                        }
                        .padding(.bottom, (appState.selectedAssetIds.isEmpty || appState.isViewerVisible) ? 20 : 80)
                    } else {
                        Text(toast)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .glassEffect(.regular, in: Capsule())
                            .padding(.bottom, (appState.selectedAssetIds.isEmpty || appState.isViewerVisible) ? 20 : 80)
                            .allowsHitTesting(false)
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(100)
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
        .onDisappear { slide.remove() }
        .task {
            // While the window opens, macOS can bring back how the sidebar was at the last quit. That may have been with
            // a panel open, and isn't the person's choice.
            try? await Task.sleep(for: .seconds(1))
            hasSettled = true
        }
        .onChange(of: appState.focusSearchTrigger) { _, _ in
            // The panel lies on the search field
            guard !appState.isSidePanelOpen else { return }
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
            Text("Immich removes locked items from every album. Moving them back later doesn't restore those albums.")
        }
        .sheet(item: $appState.albumPicker) { picked in
            AlbumPickerSheet(appState: appState, assetIds: picked.assetIds)
        }
        .sheet(item: $appState.tagPicker) { picked in
            TagPickerSheet(appState: appState, assetIds: picked.assetIds)
        }
        .frame(minWidth: 920, minHeight: 600)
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
                if !isOpen { SidePanelSlide.showSearch(in: window) }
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
        if appState.isSearchActive && !appState.searchQueryOrFiltersEmpty {
            gridWithOverlay(assets: appState.activeDisplayedGridAssets, isTrash: false, isSearch: true)
        } else {
            switch appState.selectedSection {
            case .library, .favorites:
                gridWithOverlay(assets: appState.activeDisplayedGridAssets, isTrash: false)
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

    private func emptyTitle(isTrash: Bool, isSearch: Bool) -> String {
        if isSearch { return appState.isSearching ? "Searching…" : "No Results" }
        if isTrash { return "Trash is Empty" }
        if appState.isSyncing { return "Syncing Library…" }
        if !appState.settings.showImagesInLibrary && !appState.settings.showVideosInLibrary {
            return "Images and Videos are Hidden"
        }
        return appState.selectedSection == .favorites ? "No Favorites" : "Library is Empty"
    }

    private func gridWithOverlay(assets: [AssetRecord], isTrash: Bool, isSearch: Bool = false) -> some View {
        ZStack(alignment: .bottom) {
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
                        Task { await appState.toggleFavorite(assets) }
                    },
                    onDeleteOrTrash: { ids in
                        Task { await appState.moveToTrash(ids: ids, force: isTrash) }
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
                    onAddToAlbum: { appState.pickAlbums(for: $0) },
                    onTagAssets: { appState.pickTags(for: $0) },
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
                    onMoveTo: appState.moveHandler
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

            if !appState.selectedAssetIds.isEmpty && !appState.isViewerVisible {
                MultiSelectActionBar(
                    selectedCount: appState.selectedAssetIds.count,
                    isTrashMode: isTrash,
                    canDelete: appState.capabilities.canDelete,
                    canUpdate: appState.capabilities.canUpdate,
                    canDownload: appState.capabilities.canDownload,
                    canAddToAlbum: appState.capabilities.canAddToAlbums,
                    canTag: appState.capabilities.canTag,
                    onFavorite: {
                        let selected = assets.filter { appState.selectedAssetIds.contains($0.id) }
                        Task { await appState.toggleFavorite(selected) }
                    },
                    onAddToAlbum: { appState.pickAlbums(for: appState.selectedAssetIds) },
                    onTag: { appState.pickTags(for: appState.selectedAssetIds) },
                    onDownloadArchive: {
                        Task { await appState.downloadArchiveWithSavePanel(assetIds: Array(appState.selectedAssetIds)) }
                    },
                    onDownloadOriginal: {
                        let selected = assets.filter { appState.selectedAssetIds.contains($0.id) }
                        Task { await appState.downloadOriginalsWithFolderPanel(assets: selected) }
                    },
                    onShare: { anchor in
                        let selected = assets.filter { appState.selectedAssetIds.contains($0.id) }
                        SharingHelper.shareAssets(selected, anchorView: anchor, apiClient: appState.apiClient, appState: appState)
                    },
                    onTrashOrRestore: {
                        let ids = Array(appState.selectedAssetIds)
                        if isTrash {
                            Task { await appState.restoreFromTrash(ids: ids) }
                        } else {
                            Task { await appState.moveToTrash(ids: ids) }
                        }
                    },
                    onClearSelection: {
                        appState.selectedAssetIds.removeAll()
                    }
                )
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.22, bounce: 0.0), value: appState.selectedAssetIds.isEmpty)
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

/// Isolated toolbar button observing ONLY `WindowDropState` so drag-hover never re-renders the main window or grid.
private struct UploadToolbarButton: View {
    let dropState: WindowDropState
    let uploadManager: UploadManager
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
        }
        .help("Upload Media (⌘U)")
        .disabled(isDisabled)
        .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
            UploadPopoverView(
                uploadManager: uploadManager,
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

    private static let widthKey = "sidePanelWidth"

    /// As wide as the left sidebar, until the person drags it to another width.
    static func width(besides sidebar: CGFloat) -> CGFloat {
        let width = UserDefaults.standard.double(forKey: widthKey), range = SidePanelSlide.widths
        return range.contains(width) ? width : min(max(sidebar, range.lowerBound), range.upperBound)
    }

    static func save(width: CGFloat) { UserDefaults.standard.set(Double(width), forKey: widthKey) }

    private var current: Content? {
        if let session = appState.photoEditor { return .edit(session) }
        guard appState.showInspector, let asset = appState.currentViewerAsset else { return nil }
        return .info(asset)
    }

    var body: some View {
        Group {
            switch current ?? last {
            case let .info(asset): AssetInfoInspectorView(asset: asset, appState: appState)
            case let .edit(session): PhotoEditSidebar(session: session, appState: appState)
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
    }
}

// MARK: - Detail Overlay Coordinate Anchor (Zero-Offset Hero Geometry Across Albums, Search & Sections)

private final class FlippedCoordinateAnchorView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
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
