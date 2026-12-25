import AppKit
import GRDB

/// What a page showed when the window was closed. Pages keep this up to date, so that it is there when the window goes.
struct PageMemory {
    var album: AlbumDTO?
    var sharedTab = SharedSectionView.Tab.albums
    var sharedAlbum: AlbumDTO?
    var person: PersonDTO?
    var personName = ""
    var tag: TagDTO?
}

/// Where the closed window was, to show the same again.
struct WindowMemory {
    struct Viewer {
        /// `nil` when these are the photos of the page behind the viewer, which are loaded again anyway.
        var assets: [AssetRecord]?
        var currentId: String
        var showsInspector: Bool
    }

    var viewer: Viewer?
    var gridScrollY: CGFloat?
    /// For pages that aren't a photo grid.
    var pageScrollY: CGFloat?
}

// MARK: - Closing and opening the window

extension AppState {
    static var mainWindow: NSWindow? {
        NSApp?.windows.first { $0.identifier?.rawValue == "main" }
    }

    /// Lets go of everything that is only there for the window: the open photo, the page and its photos, and all pictures.
    /// Syncing, uploads, downloads and watched folders go on.
    func closeWindowContents() {
        guard isWindowOpen else { return }
        guard photoEditor?.quitWarning == nil else {
            // The edit stays as it is until the window is opened again, or until it is saved
            withObservationTracking { _ = photoEditor?.quitWarning } onChange: { [weak self] in
                Task { @MainActor in
                    guard let self, Self.mainWindow.map({ !$0.isVisible && !$0.isMiniaturized }) ?? true else { return }
                    self.closeWindowContents()
                }
            }
            Task { await imageCache.purgeMemoryCache() }
            return
        }
        let window = Self.mainWindow
        windowMemory = WindowMemory(gridScrollY: gridBridge.scrollYProvider?())
        if windowMemory.gridScrollY == nil { windowMemory.pageScrollY = Self.pageScrollView(in: window)?.contentView.bounds.minY }
        // The Locked Folder asks for its PIN again, so its photos must not come back without it
        if let asset = currentViewerAsset, heroPhase == .open || heroPhase == .opening, selectedSection != .lockedFolder {
            let isPagesList = viewerAssets.map(\.id) == activeDisplayedGridAssets.map(\.id)
            windowMemory.viewer = .init(assets: isPagesList ? nil : viewerAssets, currentId: asset.id, showsInspector: showInspector)
        }

        let selection = selectedAssetIds
        closeViewerImmediately()
        selectedAssetIds = selection
        showUploadPopover = false
        showAccountPopover = false
        isWindowOpen = false
        clearLists()
        gridBridge.releaseViews()
        // Otherwise the views would stay until the window is shown again
        window?.contentView?.layoutSubtreeIfNeeded()
        Task {
            await imageCache.purgeMemoryCache()
            try? await Task.sleep(for: .seconds(1))
            guard !isWindowOpen else { return }
            // The first pass let go of the page. What the window itself remembered of it goes with the next.
            window?.contentView?.needsLayout = true
            window?.contentView?.layoutSubtreeIfNeeded()
            await imageCache.purgeMemoryCache()
            Self.finishLastEvent()
            try? await Task.sleep(for: .seconds(1))
            guard !isWindowOpen else { return }
            database?.dbPool.releaseMemory()
            // Give freed memory back to macOS right away
            Task.detached(priority: .utility) { malloc_zone_pressure_relief(nil, 0) }
        }
    }

    /// AppKit lets go of what an event left behind only when the next one arrives. Without a window none may for hours,
    /// and the page and its pictures would stay in memory. This event does nothing else, and never leaves the app.
    static func finishLastEvent() {
        guard let event = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0
        ) else { return }
        NSApp?.postEvent(event, atStart: false)
    }

    /// Loads everything again before the window shows. Does nothing if it is all there.
    func openWindowContents() {
        guard !isWindowOpen else { return }
        let memory = windowMemory
        windowMemory = WindowMemory()
        isWindowOpen = true
        isRestoringPage = true
        gridBridge.initialScrollY = memory.gridScrollY
        reloadFromDatabase()
        if let viewer = memory.viewer { restoreViewer(viewer) }
        Self.mainWindow?.contentView?.layoutSubtreeIfNeeded()
        if isViewerVisible { gridBridge.setHiddenAsset(currentViewerAsset?.id) }

        Task {
            // The page may need a moment to load its list
            for _ in 0..<40 {
                if let y = memory.pageScrollY, y > 0, let scrollView = Self.pageScrollView(in: Self.mainWindow) {
                    guard scrollView.contentView.bounds.minY <= 0 else { break }
                    if (scrollView.documentView?.frame.height ?? 0) >= y + scrollView.contentView.bounds.height {
                        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
                        scrollView.reflectScrolledClipView(scrollView.contentView)
                        break
                    }
                } else if gridBridge.initialScrollY == nil || gridBridge.didApplyInitialScroll {
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            gridBridge.initialScrollY = nil
            isRestoringPage = false
        }
        windowContentsOpened()
    }

    private func restoreViewer(_ viewer: WindowMemory.Viewer) {
        let assets = viewer.assets.map { current($0, in: [.library, .archive, .trash]) } ?? activeDisplayedGridAssets
        guard let index = assets.firstIndex(where: { $0.id == viewer.currentId }) else { return }
        viewerGeneration = UUID()
        viewerStart = nil
        viewerAssets = assets
        viewerCurrentIndex = index
        heroSourceRect = .zero
        heroPhase = .open
        showInspector = viewer.showsInspector
    }

    /// The scroll view that fills most of the window, which is the page's own.
    private static func pageScrollView(in window: NSWindow?) -> NSScrollView? {
        var largest: NSScrollView?
        func area(_ view: NSView) -> CGFloat { view.bounds.width * view.bounds.height }
        func visit(_ view: NSView) {
            if let scrollView = view as? NSScrollView, !(scrollView.documentView is NSTableView) {
                if area(scrollView) > largest.map(area) ?? 0 { largest = scrollView }
                return
            }
            view.subviews.forEach(visit)
        }
        window?.contentView.map(visit)
        return largest
    }

    /// What the page showed before the window was closed, or `nil` when it is opened in any other way.
    func remembered<Value>(_ value: KeyPath<PageMemory, Value>) -> Value? {
        isRestoringPage ? pageMemory[keyPath: value] : nil
    }
}
