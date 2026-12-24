import SwiftUI
import AppKit
import CoreGraphics
import AVFoundation

enum HeroGeometry {
    /// Computes the aspect-fitted viewport rect for an asset inside `containerSize` (default edge-to-edge with `padding: 0`).
    static func fittedRect(aspectRatio: Double, in containerSize: CGSize, padding: CGFloat = 0) -> CGRect {
        let maxW = max(1, containerSize.width - padding * 2)
        let maxH = max(1, containerSize.height - padding * 2)
        let safeRatio = max(0.2, min(aspectRatio, 5.0))
        let containerRatio = Double(maxW / maxH)

        let width: CGFloat
        let height: CGFloat
        if safeRatio > containerRatio {
            width = maxW
            height = max(1, maxW / CGFloat(safeRatio))
        } else {
            height = maxH
            width = max(1, maxH * CGFloat(safeRatio))
        }
        let originX = (containerSize.width - width) / 2
        let originY = (containerSize.height - height) / 2
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    static func interpolate(from a: CGRect, to b: CGRect, progress t: CGFloat) -> CGRect {
        let clamped = min(max(t, 0), 1)
        return CGRect(
            x: a.origin.x + (b.origin.x - a.origin.x) * clamped,
            y: a.origin.y + (b.origin.y - a.origin.y) * clamped,
            width: max(1, a.size.width + (b.size.width - a.size.width) * clamped),
            height: max(1, a.size.height + (b.size.height - a.size.height) * clamped)
        )
    }

    /// Computes the new pan offset when zooming from `currentScale` to `newScale` anchored at `cursor`
    /// so the exact pixel under the cursor remains stationary, clamped cleanly within viewport bounds.
    static func cursorAnchoredPan(
        cursor: CGPoint,
        imageCenter: CGPoint,
        currentPan: CGSize,
        currentScale: CGFloat,
        newScale: CGFloat,
        fittedSize: CGSize,
        viewportSize: CGSize
    ) -> CGSize {
        guard newScale > 1.001 else { return .zero }
        let safeCurrent = max(currentScale, 0.01)
        let relX = (cursor.x - (imageCenter.x + currentPan.width)) / safeCurrent
        let relY = (cursor.y - (imageCenter.y + currentPan.height)) / safeCurrent
        let rawX = cursor.x - imageCenter.x - relX * newScale
        let rawY = cursor.y - imageCenter.y - relY * newScale
        return clampedPan(
            CGSize(width: rawX, height: rawY),
            scale: newScale,
            fittedSize: fittedSize,
            viewportSize: viewportSize
        )
    }

    static func clampedPan(
        _ proposed: CGSize,
        scale: CGFloat,
        fittedSize: CGSize,
        viewportSize: CGSize
    ) -> CGSize {
        guard scale > 1.001 else { return .zero }
        let maxX = max(0, (fittedSize.width * scale - viewportSize.width) / 2)
        let maxY = max(0, (fittedSize.height * scale - viewportSize.height) / 2)
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }
}

struct HeroMediaViewerOverlay: View {
    @Bindable var appState: AppState
    let namespace: Namespace.ID

    /// Drives the Apple Photos-style expand (0 -> 1) and shrink-back (1 -> 0) hero transition.
    @State private var animProgress: CGFloat = 0
    @State private var isOpenAnimationSettled: Bool = false
    @State private var displayImage: NSImage?
    @State private var loadedQuality: Int = 0 // 0=placeholder, 1=thumb, 2=preview, 3=original

    init(appState: AppState, namespace: Namespace.ID) {
        self.appState = appState
        self.namespace = namespace
        if let asset = appState.currentViewerAsset {
            let (initial, quality) = Self.immediateCachedImage(for: asset, cache: appState.imageCache)
            self._displayImage = State(initialValue: initial)
            self._loadedQuality = State(initialValue: quality)
        } else {
            self._displayImage = State(initialValue: nil)
            self._loadedQuality = State(initialValue: 0)
        }
    }

    private static func immediateCachedImage(for asset: AssetRecord, cache: ImageCacheManager) -> (NSImage?, Int) {
        if let cachedPreview = cache.latestMemoryImage(
            assetId: asset.id,
            variant: .preview,
            thumbhash: asset.thumbhash
        ) {
            return (cachedPreview, 2)
        }
        if let cachedThumb = cache.latestMemoryImage(
            assetId: asset.id,
            variant: .thumbnail,
            thumbhash: asset.thumbhash
        ) {
            return (cachedThumb, 1)
        }
        return (ThumbHashDecoder.image(from: asset.thumbhash), 0)
    }

    // Cursor-anchored zoom & low-sensitivity pan state
    @State private var zoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragStartPan: CGSize = .zero
    @State private var isPointerDraggingPan: Bool = false
    @State private var cursorLocation: CGPoint?
    @State private var latestViewportSize: CGSize = CGSize(width: 800, height: 600)
    @State private var latestFittedRect: CGRect = .zero

    // Pull-down dismissal state
    @State private var pullOffset: CGSize = .zero
    @State private var isTrackpadPulling: Bool = false
    @State private var lastTrackpadVelocityY: CGFloat = 0

    // Video & event monitors
    @State private var videoPlayTrigger: Int = 0
    @State private var shuttleCommand: VideoShuttleCommand?
    @State private var livePlayer: AVPlayer?
    @State private var isPlayingLivePhoto: Bool = false
    @State private var liveHoldTask: Task<Void, Never>?
    @State private var isPressingLiveCandidate: Bool = false
    @State private var keyMonitor: Any?
    @State private var scrollMonitor: Any?
    @State private var magnifyMonitor: Any?
    @State private var liveTextController = LiveTextController()
    @State private var isDraggingLiveText: Bool = false

    private var pullDismissScale: CGFloat {
        guard pullOffset.height > 0 else { return 1.0 }
        return max(0.55, 1.0 - pullOffset.height / 620.0)
    }

    private var backdropOpacity: Double {
        let dragFade = pullOffset.height > 0 ? min(Double(pullOffset.height) / 340.0, 0.78) : 0
        return max(0, Double(animProgress) * (1.0 - dragFade))
    }

    var body: some View {
        GeometryReader { geo in
            if let asset = appState.currentViewerAsset, appState.isViewerVisible {
                let inspectorInset: CGFloat = (appState.showInspector && animProgress > 0.5) ? 316 : 0
                let mediaContainerSize = CGSize(width: max(200, geo.size.width - inspectorInset), height: geo.size.height)
                // Edge-to-edge aspect-fitted rect (zero margins!)
                let fitted = HeroGeometry.fittedRect(aspectRatio: asset.aspectRatio, in: mediaContainerSize, padding: 0)
                let source = appState.heroSourceRect != .zero
                    ? appState.heroSourceRect
                    : fitted.insetBy(dx: fitted.width * 0.28, dy: fitted.height * 0.28)
                let activeRect = HeroGeometry.interpolate(from: source, to: fitted, progress: animProgress)
                let isTargetSelected = appState.selectedAssetIds.contains(asset.id)
                let targetTileCornerRadius: CGFloat = isTargetSelected ? 8.0 : 0.0
                let currentCornerRadius = (1.0 - animProgress) * targetTileCornerRadius
                let tileShadowOpacity = isTargetSelected ? Double(1.0 - animProgress) * 0.45 : 0.0

                ZStack(alignment: .top) {
                    // Clean background inside the detail column (sidebar stays visible on the left!)
                    Color(nsColor: .windowBackgroundColor)
                        .opacity(backdropOpacity)
                        .ignoresSafeArea()

                    // Edge-to-edge unobstructed media canvas (stays 100% opaque while gliding straight into hidden tile slot!)
                    ZStack {
                        let resolvedImage = displayImage ?? Self.immediateCachedImage(for: asset, cache: appState.imageCache).0
                        if asset.isVideo && isOpenAnimationSettled && appState.heroPhase == .open {
                            AuthenticatedVideoPlayerView(
                                asset: asset,
                                apiClient: appState.apiClient,
                                posterImage: resolvedImage,
                                autoPlayDelay: 0.25,
                                togglePlayTrigger: $videoPlayTrigger,
                                shuttleCommand: $shuttleCommand
                            )
                            .frame(width: activeRect.width, height: activeRect.height)
                            .scaleEffect(pullDismissScale)
                        } else if let activeImage = resolvedImage {
                            let renderedW = max(1, activeRect.width * zoomScale * pullDismissScale)
                            let renderedH = max(1, activeRect.height * zoomScale * pullDismissScale)
                            ZStack(alignment: .topLeading) {
                                Image(nsImage: activeImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: renderedW, height: renderedH)

                                if isPlayingLivePhoto, let livePlayer {
                                    AVPlayerLayerRepresentable(player: livePlayer)
                                        .frame(width: renderedW, height: renderedH)
                                        .transition(.opacity)
                                }

                                // Native macOS VisionKit Live Text overlay (I-beam hover, drag-to-highlight, copy, Look Up)
                                if isOpenAnimationSettled && appState.heroPhase == .open && !asset.isVideo && !isPlayingLivePhoto {
                                    LiveTextImageOverlay(
                                        assetId: asset.id,
                                        image: activeImage,
                                        imageQuality: loadedQuality,
                                        controller: liveTextController
                                    )
                                    .frame(width: renderedW, height: renderedH)
                                }

                                if asset.livePhotoVideoId != nil && animProgress > 0.85 {
                                    HStack(spacing: 4) {
                                        Image(systemName: "livephoto")
                                        Text("LIVE")
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .foregroundStyle(isPlayingLivePhoto ? Color.yellow : Color.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(.black.opacity(0.48), in: Capsule())
                                    .padding(12)
                                }
                            }
                            .frame(width: renderedW, height: renderedH)
                            .clipShape(RoundedRectangle(cornerRadius: currentCornerRadius, style: .continuous))
                            .shadow(
                                color: Color.black.opacity(tileShadowOpacity),
                                radius: 16 * (1.0 - animProgress),
                                x: 0,
                                y: 6 * (1.0 - animProgress)
                            )
                        } else {
                            Color.primary.opacity(0.08)
                                .frame(width: activeRect.width, height: activeRect.height)
                                .clipShape(RoundedRectangle(cornerRadius: currentCornerRadius, style: .continuous))
                        }
                    }
                    .position(
                        x: activeRect.midX + panOffset.width + pullOffset.width,
                        y: activeRect.midY + panOffset.height + pullOffset.height
                    )
                    .frame(width: mediaContainerSize.width, height: mediaContainerSize.height, alignment: .topLeading)
                    .clipped()
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let pt):
                            cursorLocation = pt
                        case .ended:
                            break
                        }
                    }
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                // Let video controls handle drags natively
                                guard !asset.isVideo else { return }

                                // Yield to VisionKit Live Text when starting a click/drag over recognized text
                                if !isPointerDraggingPan && pullOffset == .zero && !isDraggingLiveText {
                                    if liveTextController.isPointerOverText {
                                        isDraggingLiveText = true
                                        cancelLivePhotoHold()
                                        return
                                    }
                                }
                                if isDraggingLiveText { return }

                                let dist = hypot(value.translation.width, value.translation.height)

                                // Long-press on a Live Photo plays motion clip while pressed
                                if asset.livePhotoVideoId != nil && zoomScale <= 1.01 && !isPointerDraggingPan {
                                    if !isPressingLiveCandidate && dist < 8 {
                                        isPressingLiveCandidate = true
                                        startLivePhotoHoldTimer(liveVideoId: asset.livePhotoVideoId!)
                                    } else if dist >= 8 && !isPlayingLivePhoto {
                                        cancelLivePhotoHold()
                                    }
                                    if isPlayingLivePhoto {
                                        return
                                    }
                                }

                                guard dist >= 5 else { return }

                                if zoomScale > 1.01 {
                                    if !isPointerDraggingPan {
                                        isPointerDraggingPan = true
                                        dragStartPan = panOffset
                                    }
                                    // Low-sensitivity natural pointer panning when zoomed in
                                    let sensitivity: CGFloat = 0.65
                                    let proposed = CGSize(
                                        width: dragStartPan.width + value.translation.width * sensitivity,
                                        height: dragStartPan.height + value.translation.height * sensitivity
                                    )
                                    panOffset = HeroGeometry.clampedPan(
                                        proposed,
                                        scale: zoomScale,
                                        fittedSize: fitted.size,
                                        viewportSize: mediaContainerSize
                                    )
                                } else if value.translation.height > 0 {
                                    pullOffset = CGSize(
                                        width: value.translation.width * 0.45,
                                        height: value.translation.height
                                    )
                                }
                            }
                            .onEnded { value in
                                guard !asset.isVideo else { return }
                                if isDraggingLiveText {
                                    isDraggingLiveText = false
                                    return
                                }
                                let wasLive = isPlayingLivePhoto
                                cancelLivePhotoHold()
                                if wasLive { return }

                                if isPointerDraggingPan {
                                    isPointerDraggingPan = false
                                    dragStartPan = panOffset
                                } else if zoomScale <= 1.01 {
                                    if value.translation.height > 90 || value.predictedEndTranslation.height > 200 {
                                        appState.dismissViewer()
                                    } else {
                                        withAnimation(.spring(duration: 0.26, bounce: 0.0)) {
                                            pullOffset = .zero
                                        }
                                    }
                                }
                            }
                    )
                    .onTapGesture(count: 2) { tapPoint in
                        guard !asset.isVideo, !liveTextController.isPointerOverText else { return }
                        withAnimation(.spring(duration: 0.28, bounce: 0.0)) {
                            if zoomScale > 1.05 {
                                resetZoomAndPan()
                            } else {
                                let targetScale: CGFloat = 2.5
                                let anchor = cursorLocation ?? tapPoint
                                panOffset = HeroGeometry.cursorAnchoredPan(
                                    cursor: anchor,
                                    imageCenter: CGPoint(x: fitted.midX, y: fitted.midY),
                                    currentPan: panOffset,
                                    currentScale: zoomScale,
                                    newScale: targetScale,
                                    fittedSize: fitted.size,
                                    viewportSize: mediaContainerSize
                                )
                                zoomScale = targetScale
                                dragStartPan = panOffset
                                if loadedQuality < 3 {
                                    Task { await loadOriginal(for: asset) }
                                }
                            }
                        }
                    }

                    // Subtle Left / Right Step Controls
                    if animProgress > 0.8 && appState.viewerAssets.count > 1 && zoomScale <= 1.05 {
                        HStack {
                            if appState.viewerCurrentIndex > 0 {
                                Button {
                                    step(by: -1)
                                } label: {
                                    Image(systemName: "chevron.left")
                                        .frame(width: 28, height: 28)
                                }
                                .buttonStyle(.glass)
                                .padding(.leading, 16)
                            }
                            Spacer()
                            if appState.viewerCurrentIndex < appState.viewerAssets.count - 1 {
                                Button {
                                    step(by: 1)
                                } label: {
                                    Image(systemName: "chevron.right")
                                        .frame(width: 28, height: 28)
                                }
                                .buttonStyle(.glass)
                                .padding(.trailing, 16 + inspectorInset)
                            }
                        }
                        .frame(maxHeight: .infinity)
                        .opacity(Double(animProgress))
                    }

                    // Slide-Over Info Inspector
                    if appState.showInspector && animProgress > 0.5 {
                        HStack {
                            Spacer()
                            AssetInfoInspectorView(asset: asset, appState: appState)
                                .padding(.trailing, 12)
                                .padding(.vertical, 14)
                        }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .allowsHitTesting(appState.heroPhase != .dismissing)
                .onChange(of: mediaContainerSize) { _, newSize in
                    latestViewportSize = newSize
                    latestFittedRect = HeroGeometry.fittedRect(aspectRatio: asset.aspectRatio, in: newSize, padding: 0)
                }
                .task(id: asset.id) {
                    latestViewportSize = mediaContainerSize
                    latestFittedRect = fitted
                    resetZoomAndPan()
                    await loadProgressive(for: asset)
                }
                .onAppear {
                    latestViewportSize = mediaContainerSize
                    latestFittedRect = fitted
                    animProgress = 0
                    installEventMonitors()
                    triggerOpenAnimation()
                }
                .onDisappear {
                    cancelLivePhotoHold()
                    removeEventMonitors()
                }
                .onChange(of: appState.viewerGeneration) { _, _ in
                    if appState.heroPhase == .opening {
                        if let asset = appState.currentViewerAsset {
                            let (initial, quality) = Self.immediateCachedImage(for: asset, cache: appState.imageCache)
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                displayImage = initial
                                loadedQuality = quality
                                animProgress = 0
                                isOpenAnimationSettled = false
                                pullOffset = .zero
                                resetZoomAndPan()
                            }
                        }
                        triggerOpenAnimation()
                    }
                }
                .onChange(of: appState.heroPhase) { _, phase in
                    if phase == .dismissing {
                        triggerDismissAnimation()
                    }
                }
            }
        }
    }

    private func triggerOpenAnimation() {
        let token = appState.viewerGeneration
        isOpenAnimationSettled = false
        DispatchQueue.main.async {
            guard appState.viewerGeneration == token, appState.heroPhase == .opening else { return }
            withAnimation(.spring(duration: 0.34, bounce: 0.0), completionCriteria: .removed) {
                animProgress = 1.0
                appState.heroPhase = .open
            } completion: {
                if appState.viewerGeneration == token {
                    isOpenAnimationSettled = true
                    if appState.heroPhase == .opening {
                        appState.heroPhase = .open
                    }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                if appState.viewerGeneration == token {
                    isOpenAnimationSettled = true
                }
            }
        }
    }

    private func triggerDismissAnimation() {
        let token = appState.viewerGeneration
        withAnimation(.spring(duration: 0.28, bounce: 0.0), completionCriteria: .removed) {
            animProgress = 0.0
            pullOffset = .zero
            zoomScale = 1.0
            panOffset = .zero
            dragStartPan = .zero
        } completion: {
            if appState.viewerGeneration == token && appState.heroPhase == .dismissing {
                appState.closeViewerImmediately()
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(340))
            if appState.viewerGeneration == token && appState.heroPhase == .dismissing {
                appState.closeViewerImmediately()
            }
        }
    }

    private func resetZoomAndPan() {
        cancelLivePhotoHold()
        zoomScale = 1.0
        panOffset = .zero
        dragStartPan = .zero
        isPointerDraggingPan = false
        pullOffset = .zero
    }

    private func startLivePhotoHoldTimer(liveVideoId: String) {
        liveHoldTask?.cancel()
        liveHoldTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, isPressingLiveCandidate else { return }
            let headers = await appState.apiClient.authHeaders()
            let originalURL = try? await appState.apiClient.originalAssetURL(assetId: liveVideoId)
            let playbackURL = try? await appState.apiClient.videoPlaybackURL(assetId: liveVideoId)
            guard let url = originalURL ?? playbackURL,
                  !Task.isCancelled,
                  isPressingLiveCandidate else { return }
            let urlAsset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            let item = AVPlayerItem(asset: urlAsset)
            let player = AVPlayer(playerItem: item)
            player.actionAtItemEnd = .none
            self.livePlayer = player
            withAnimation(.easeOut(duration: 0.14)) {
                self.isPlayingLivePhoto = true
            }
            player.play()
        }
    }

    private func cancelLivePhotoHold() {
        isPressingLiveCandidate = false
        liveHoldTask?.cancel()
        liveHoldTask = nil
        livePlayer?.pause()
        livePlayer = nil
        if isPlayingLivePhoto {
            withAnimation(.easeOut(duration: 0.16)) {
                isPlayingLivePhoto = false
            }
        }
    }

    private func step(by delta: Int) {
        resetZoomAndPan()
        appState.stepViewer(by: delta)
        if let next = appState.currentViewerAsset {
            let (initial, quality) = Self.immediateCachedImage(for: next, cache: appState.imageCache)
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                displayImage = initial
                loadedQuality = quality
                isOpenAnimationSettled = true
            }
        }
    }

    private func applyCursorZoom(factor: CGFloat, at point: CGPoint?) {
        guard let asset = appState.currentViewerAsset, !asset.isVideo else { return }
        let proposed = max(0.55, min(zoomScale * factor, 8.0))
        let anchor = point ?? cursorLocation ?? CGPoint(x: latestFittedRect.midX, y: latestFittedRect.midY)
        let center = CGPoint(x: latestFittedRect.midX, y: latestFittedRect.midY)

        let newPan = HeroGeometry.cursorAnchoredPan(
            cursor: anchor,
            imageCenter: center,
            currentPan: panOffset,
            currentScale: zoomScale,
            newScale: proposed,
            fittedSize: latestFittedRect.size,
            viewportSize: latestViewportSize
        )
        zoomScale = proposed
        panOffset = newPan
        dragStartPan = newPan

        if proposed > 1.4 && loadedQuality < 3 {
            Task { await loadOriginal(for: asset) }
        }
    }

    private func loadProgressive(for asset: AssetRecord) async {
        let (initial, initialQuality) = Self.immediateCachedImage(for: asset, cache: appState.imageCache)
        if displayImage == nil || appState.currentViewerAsset?.id == asset.id && loadedQuality < initialQuality {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                displayImage = initial
                loadedQuality = initialQuality
            }
        }

        // If preview is already cached, nothing else to load.
        if initialQuality >= 2 {
            return
        }

        // Start fetching preview immediately in background while the open spring runs.
        async let fetchedPreview: NSImage? = try? appState.imageCache.loadImage(
            assetId: asset.id,
            variant: .preview,
            thumbhash: asset.thumbhash,
            maxPixelSize: 1800
        )

        let preview = await fetchedPreview
        guard !Task.isCancelled, appState.currentViewerAsset?.id == asset.id else { return }

        // Wait until the open spring animation has settled so swapping thumbnail -> preview
        // never perturbs the active expand animation on first-time opens.
        var waitedMs = 0
        while !isOpenAnimationSettled && waitedMs < 400 && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
            waitedMs += 25
        }

        guard !Task.isCancelled, appState.currentViewerAsset?.id == asset.id, appState.heroPhase != .dismissing else { return }

        if let preview {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                displayImage = preview
                loadedQuality = 2
            }
        } else if loadedQuality < 1,
                  let thumb = try? await appState.imageCache.loadImage(
                      assetId: asset.id,
                      variant: .thumbnail,
                      thumbhash: asset.thumbhash,
                      maxPixelSize: 640
                  ),
                  !Task.isCancelled,
                  appState.currentViewerAsset?.id == asset.id {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                displayImage = thumb
                loadedQuality = 1
            }
        }
    }

    private func loadOriginal(for asset: AssetRecord) async {
        guard loadedQuality < 3 else { return }
        if let data = try? await appState.apiClient.fetchOriginalData(assetId: asset.id),
           let full = await Task.detached(priority: .userInitiated, operation: {
               ImageDecoder.decodeDownsampledImage(data: data, maxPixelSize: 4096)
           }).value,
           appState.currentViewerAsset?.id == asset.id {
            displayImage = full
            loadedQuality = 3
        }
    }

    private func viewerPoint(from event: NSEvent) -> CGPoint? {
        if let overlay = appState.gridBridge.overlayContainerView, overlay.window === event.window {
            return overlay.convert(event.locationInWindow, from: nil)
        }
        if let host = appState.gridBridge.hostView, host.window === event.window {
            return host.convert(event.locationInWindow, from: nil)
        }
        return cursorLocation
    }

    private func installEventMonitors() {
        removeEventMonitors()

        // 1. Keyboard shortcuts inside viewer (including Cmd+ / Cmd- / Cmd+0 zoom)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard appState.isViewerVisible else { return event }
            if let first = event.window?.firstResponder, first is NSTextView {
                if event.keyCode == 53 {
                    event.window?.makeFirstResponder(nil)
                    return nil
                }
                return event
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

            switch event.keyCode {
            case 53: // Esc
                appState.dismissViewer()
                return nil
            case 123: // Left arrow
                step(by: -1)
                return nil
            case 124: // Right arrow
                step(by: 1)
                return nil
            case 49: // Space
                if appState.currentViewerAsset?.isVideo == true {
                    videoPlayTrigger += 1
                } else {
                    appState.dismissViewer()
                }
                return nil
            case 51, 117: // Delete
                if let asset = appState.currentViewerAsset, appState.capabilities.canDelete {
                    Task { await appState.moveToTrash(ids: [asset.id]) }
                    return nil
                }
            default:
                if flags.contains(.command) {
                    if chars == "c" {
                        if liveTextController.copySelectedTextIfAny() {
                            appState.showToast("Copied text")
                            return nil
                        }
                        if let asset = appState.currentViewerAsset {
                            SharingHelper.copyAssetsToPasteboard([asset], apiClient: appState.apiClient, appState: appState)
                        }
                        return nil
                    } else if chars == "=" || chars == "+" {
                        withAnimation(.spring(duration: 0.22, bounce: 0.0)) {
                            applyCursorZoom(factor: 1.35, at: cursorLocation)
                        }
                        return nil
                    } else if chars == "-" {
                        withAnimation(.spring(duration: 0.22, bounce: 0.0)) {
                            applyCursorZoom(factor: 1.0 / 1.35, at: cursorLocation)
                            if zoomScale < 1.02 { resetZoomAndPan() }
                        }
                        return nil
                    } else if chars == "0" {
                        withAnimation(.spring(duration: 0.24, bounce: 0.0)) {
                            resetZoomAndPan()
                        }
                        return nil
                    }
                } else {
                    switch chars {
                    case "f":
                        if let asset = appState.currentViewerAsset, appState.capabilities.canUpdate {
                            Task { await appState.toggleFavorite(ids: [asset.id]) }
                        }
                        return nil
                    case "i":
                        withAnimation(.spring(duration: 0.25, bounce: 0.0)) {
                            appState.showInspector.toggle()
                        }
                        return nil
                    case "j":
                        shuttleCommand = VideoShuttleCommand(kind: .rewind)
                        return nil
                    case "k":
                        shuttleCommand = VideoShuttleCommand(kind: .pause)
                        return nil
                    case "l":
                        shuttleCommand = VideoShuttleCommand(kind: .forward)
                        return nil
                    default:
                        break
                    }
                }
            }
            return event
        }

        // 2. Native Mac Trackpad Pinch-to-Zoom anchored strictly at live cursor position!
        magnifyMonitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { event in
            guard appState.isViewerVisible, appState.heroPhase == .open else { return event }
            let pt = viewerPoint(from: event)
            if let pt { cursorLocation = pt }

            switch event.phase {
            case .began, .changed:
                let factor = max(0.5, 1.0 + event.magnification)
                applyCursorZoom(factor: factor, at: pt)
                return nil
            case .ended, .cancelled:
                if zoomScale < 0.84 {
                    resetZoomAndPan()
                    appState.dismissViewer()
                } else if zoomScale < 1.02 {
                    withAnimation(.spring(duration: 0.24, bounce: 0.0)) {
                        resetZoomAndPan()
                    }
                }
                return nil
            default:
                return nil
            }
        }

        // 3. Natural Mac Trackpad Two-Finger Pan (when zoomed in, low sensitivity) OR Pull-Down Dismiss (when at 1x)
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard appState.isViewerVisible else {
                return event
            }
            // While dismissing, absorb any lingering scroll/momentum events from the pull-down gesture
            if appState.heroPhase == .dismissing {
                if event.momentumPhase != [] || event.phase != .began {
                    return nil
                }
                return event
            }
            guard appState.heroPhase == .open else {
                return event
            }
            if let contentView = event.window?.contentView {
                let loc = event.locationInWindow
                // Do not intercept sidebar or Info inspector scrolling
                if let host = appState.gridBridge.hostView {
                    let hostPt = host.convert(loc, from: nil)
                    if !host.bounds.contains(hostPt) { return event }
                }
                if appState.showInspector && loc.x > contentView.bounds.width - 320 { return event }
            }

            // Option + Scroll wheel zooms smoothly into the cursor position (for mouse wheel users too!)
            if event.modifierFlags.contains(.option) {
                let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.012 : event.scrollingDeltaY * 0.08
                let factor = max(0.7, min(1.4, 1.0 + dy))
                let pt = viewerPoint(from: event)
                applyCursorZoom(factor: factor, at: pt)
                if zoomScale < 1.02 { resetZoomAndPan() }
                return nil
            }

            // When zoomed in: natural low-sensitivity 2-finger panning around the image
            if zoomScale > 1.01 {
                let sensitivity: CGFloat = event.hasPreciseScrollingDeltas ? 0.55 : 6.0
                let dx = event.scrollingDeltaX * sensitivity
                let dy = event.scrollingDeltaY * sensitivity
                let proposed = CGSize(
                    width: panOffset.width + dx,
                    height: panOffset.height + dy
                )
                panOffset = HeroGeometry.clampedPan(
                    proposed,
                    scale: zoomScale,
                    fittedSize: latestFittedRect.size,
                    viewportSize: latestViewportSize
                )
                dragStartPan = panOffset
                return nil
            }

            // At 1x scale on Mac trackpad: natural two-finger pull-down to interactively shrink & dismiss
            guard event.hasPreciseScrollingDeltas else { return event }
            let downDelta = event.isDirectionInvertedFromDevice ? event.scrollingDeltaY : -event.scrollingDeltaY
            let horizDelta = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX

            switch event.phase {
            case .began:
                isTrackpadPulling = true
                lastTrackpadVelocityY = 0
                return nil
            case .changed:
                guard isTrackpadPulling else { return event }
                let nextY = max(0, pullOffset.height + downDelta)
                let nextX = pullOffset.width + horizDelta * 0.35
                lastTrackpadVelocityY = downDelta
                pullOffset = CGSize(width: nextY > 0 ? nextX : 0, height: nextY)
                return nil
            case .ended, .cancelled:
                guard isTrackpadPulling else { return event }
                isTrackpadPulling = false
                if pullOffset.height > 75 || (pullOffset.height > 30 && lastTrackpadVelocityY > 10) {
                    appState.gridBridge.suppressPostDismissScrollMomentum()
                    appState.dismissViewer()
                } else {
                    withAnimation(.spring(duration: 0.26, bounce: 0.0)) {
                        pullOffset = .zero
                    }
                }
                return nil
            default:
                if event.momentumPhase != [] && pullOffset.height > 0 {
                    return nil
                }
                return event
            }
        }
    }

    private func removeEventMonitors() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
            scrollMonitor = nil
        }
        if let monitor = magnifyMonitor {
            NSEvent.removeMonitor(monitor)
            magnifyMonitor = nil
        }
    }
}
