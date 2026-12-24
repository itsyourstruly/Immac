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
    @State private var currentLayout: JustifiedGridLayoutResult = .empty
    @State private var viewerShareAnchor: NSView?
    @State private var showViewOptionsPopover: Bool = false
    @State private var showViewerDownloadPopover: Bool = false

    var body: some View {
        ZStack {
            NavigationSplitView {
                SidebarView(appState: appState)
            } detail: {
                ZStack(alignment: .top) {
                    VStack(spacing: 0) {
                        if appState.isSearchActive {
                            SearchFilterChipsBar(appState: appState)
                                .opacity(appState.isViewerVisible ? 0 : 1)
                                .allowsHitTesting(!appState.isViewerVisible)
                        }
                        detailContent
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    // Custom Apple Photos-style Hero Zoom Media Viewer mounted strictly inside the detail column
                    // so the Liquid Glass sidebar remains visible on the left and tile coordinates match 1:1.
                    if appState.isViewerVisible {
                        HeroMediaViewerOverlay(appState: appState, namespace: viewerNamespace)
                            .zIndex(50)
                    }
                }
                .background(OverlayCoordinateProbe(bridge: appState.gridBridge))
                .navigationTitle("")
            }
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
                    appState.searchResults = []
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
                            Task { await appState.toggleFavorite(ids: [asset.id]) }
                        } label: {
                            Image(systemName: asset.isFavorite ? "heart.fill" : "heart")
                                .foregroundStyle(asset.isFavorite ? .red : .primary)
                        }
                        .help("Favorite (F)")
                        .disabled(!appState.capabilities.canUpdate)
                    }
                    .sharedBackgroundVisibility(.hidden)

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            SharingHelper.shareAssets([asset], anchorView: viewerShareAnchor, apiClient: appState.apiClient, appState: appState)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .help("Share")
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
                        .disabled(!appState.capabilities.canDownload)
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

                    ToolbarItem(placement: .primaryAction) {
                        Button(role: .destructive) {
                            Task { await appState.moveToTrash(ids: [asset.id]) }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .help("Move to Trash (Delete)")
                        .disabled(!appState.capabilities.canDelete)
                    }
                    .sharedBackgroundVisibility(.hidden)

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
                    }
                    .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            Task { await appState.performDeltaSync() }
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .symbolEffect(.rotate, isActive: appState.isSyncing)
                        }
                        .help("Sync Library (⌘R)")
                    }
                    .sharedBackgroundVisibility(.hidden)

                    ToolbarItem(placement: .primaryAction) {
                        UploadToolbarButton(
                            dropState: appState.dropState,
                            uploadManager: appState.uploadManager,
                            isPopoverPresented: $appState.showUploadPopover,
                            isDisabled: !appState.capabilities.canUpload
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
        .onChange(of: appState.focusSearchTrigger) { _, _ in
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
        .sheet(isPresented: $appState.showAddToAlbumSheet) {
            AddToAlbumPickerSheet(appState: appState, assetIds: Array(appState.selectedAssetIds))
        }
        .sheet(isPresented: $appState.showTagSheet) {
            TagPickerSheet(appState: appState, assetIds: Array(appState.selectedAssetIds))
        }
        .frame(minWidth: 920, minHeight: 600)
    }

    @ViewBuilder
    private var detailContent: some View {
        if appState.isSearchActive && !appState.searchQueryOrFiltersEmpty {
            gridWithOverlay(assets: appState.searchResults, isTrash: false)
        } else {
            switch appState.selectedSection {
            case .library, .favorites:
                gridWithOverlay(assets: appState.activeDisplayedGridAssets, isTrash: false)
            case .albums:
                AlbumsSectionView(appState: appState)
            case .shared:
                SharedSectionView(appState: appState)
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

    private func gridWithOverlay(assets: [AssetRecord], isTrash: Bool) -> some View {
        ZStack(alignment: .bottom) {
            if assets.isEmpty {
                let bothHidden = !isTrash && !appState.isSearchActive && !appState.settings.showImagesInLibrary && !appState.settings.showVideosInLibrary
                ContentUnavailableView(
                    appState.isSyncing ? "Syncing Library…" : (isTrash ? "Trash is Empty" : (bothHidden ? "All Media Hidden" : "No Media Yet")),
                    systemImage: isTrash ? "trash" : (bothHidden ? "eye.slash" : "photo.on.rectangle.angled"),
                    description: Text(
                        appState.isSyncing
                            ? "Fetching metadata index from your Immich server."
                            : (bothHidden ? "Enable Images or Videos in the top-left View Options menu." : "Click Sync or upload media to get started.")
                    )
                )
            } else {
                PhotoGridCollectionView(
                    assets: assets,
                    groupByMonth: appState.settings.groupByMonth && !isTrash,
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
                    onToggleFavorite: { ids in
                        Task { await appState.toggleFavorite(ids: ids) }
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
                    onAddToAlbum: { _ in
                        appState.showAddToAlbumSheet = true
                    },
                    onTagAssets: { _ in
                        appState.showTagSheet = true
                    },
                    onScrollChanged: { y, total, vp, scrolling in
                        scrollY = y
                        totalContentHeight = total
                        viewportHeight = vp
                        isGridScrolling = scrolling
                    },
                    onLayoutUpdated: { result in
                        currentLayout = result
                        totalContentHeight = result.totalHeight
                    },
                    dragExportProvider: { asset in
                        SharingHelper.makeFilePromiseProvider(for: asset, apiClient: appState.apiClient)
                    }
                )

                DateScrollbarOverlay(
                    monthMarkers: currentLayout.monthMarkers,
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
                    onFavorite: {
                        Task { await appState.toggleFavorite(ids: Array(appState.selectedAssetIds)) }
                    },
                    onAddToAlbum: { appState.showAddToAlbumSheet = true },
                    onTag: { appState.showTagSheet = true },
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
                }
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
