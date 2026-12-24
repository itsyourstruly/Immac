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
    /// The `viewerContentRevision` that `displayImage` belongs to.
    @State private var displayedRevision: Int

    init(appState: AppState, namespace: Namespace.ID) {
        self.appState = appState
        self.namespace = namespace
        self._displayedRevision = State(initialValue: appState.viewerContentRevision)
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

    // Two-finger swipe between items
    private enum TrackpadAxis { case undecided, horizontal, vertical }
    @State private var trackpadAxis: TrackpadAxis = .undecided
    @State private var trackpadTravel: CGSize = .zero
    @State private var swipeOffset: CGFloat = 0
    @State private var swipeVelocity: CGFloat = 0
    /// Direction of a swipe whose slide is still animating, or 0.
    @State private var pendingSwipeStep: Int = 0

    /// Which step arrow the pointer is close to: -1 left, 1 right, 0 neither.
    @State private var nearbyArrow: Int = 0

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
                let inspectorInset: CGFloat = (appState.isSidePanelOpen && animProgress > 0.5) ? 316 : 0
                let mediaContainerSize = CGSize(width: max(200, geo.size.width - inspectorInset), height: geo.size.height)
                // Edge-to-edge aspect-fitted rect (zero margins!)
                // While editing, the photo sits exactly where the crop frame will draw it, so it moves only once.
                let isEditing = appState.photoEditor != nil && animProgress > 0.5
                let fitted = HeroGeometry.fittedRect(
                    aspectRatio: asset.aspectRatio,
                    in: isEditing ? PhotoCropView.photoArea(in: mediaContainerSize, isVideo: asset.isVideo) : mediaContainerSize,
                    padding: isEditing ? PhotoCropView.margin : 0
                )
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
                                shuttleCommand: $shuttleCommand,
                                editor: appState.photoEditor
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

                                // Selectable text (I-beam hover, drag to highlight, copy, Look Up)
                                if isOpenAnimationSettled && appState.heroPhase == .open && !asset.isVideo && !isPlayingLivePhoto
                                    && appState.photoEditor == nil && displayedRevision == appState.viewerContentRevision {
                                    LiveTextImageOverlay(
                                        assetId: asset.id,
                                        image: activeImage,
                                        imageQuality: loadedQuality,
                                        controller: liveTextController,
                                        loadOriginal: { await originalImage(for: asset, maxPixelSize: 6000) }
                                    )
                                    .frame(width: renderedW, height: renderedH)
                                }

                                if asset.livePhotoVideoId != nil && animProgress > 0.85 && appState.photoEditor == nil {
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
                        x: activeRect.midX + panOffset.width + pullOffset.width + swipeOffset,
                        y: activeRect.midY + panOffset.height + pullOffset.height
                    )
                    .frame(width: mediaContainerSize.width, height: mediaContainerSize.height, alignment: .topLeading)
                    .overlay {
                        swipeNeighbor(in: mediaContainerSize)
                    }
                    .clipped()
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let pt):
                            cursorLocation = pt
                            updateNearbyArrow(pointer: pt, in: mediaContainerSize)
                        case .ended:
                            if nearbyArrow != 0 { nearbyArrow = 0 }
                        }
                    }
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                // Let video controls handle drags natively
                                guard !asset.isVideo else { return }

                                // Yield to text selection when starting a click/drag over recognized text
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
                    // Keep the media area against the left edge, so it sits beside the info panel
                    // and pointer positions match the overlay's own coordinates.
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // Subtle Left / Right Step Controls
                    if animProgress > 0.8 && appState.viewerAssets.count > 1 && zoomScale <= 1.05 && appState.photoEditor == nil {
                        HStack {
                            if appState.viewerCurrentIndex > 0 {
                                ViewerStepButton(systemImage: "chevron.left", label: "Previous", isPointerNear: nearbyArrow == -1) {
                                    step(by: -1)
                                }
                                .padding(.leading, 6)
                            }
                            Spacer()
                            if appState.viewerCurrentIndex < appState.viewerAssets.count - 1 {
                                ViewerStepButton(systemImage: "chevron.right", label: "Next", isPointerNear: nearbyArrow == 1) {
                                    step(by: 1)
                                }
                                .padding(.trailing, 6 + inspectorInset)
                            }
                        }
                        .frame(maxHeight: .infinity)
                        .opacity(Double(animProgress))
                    }

                    if let editor = appState.photoEditor {
                        if let image = editor.image, editor.isCropVisible {
                            PhotoCropView(session: editor, image: image)
                                .background(Color(nsColor: .windowBackgroundColor))
                                .compositingGroup() // fades as one picture, or the background would flash through the photo
                                .frame(width: mediaContainerSize.width, height: mediaContainerSize.height)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                // With nothing changed, the same photo is right behind it and grows back on its own.
                                .transition(.asymmetric(insertion: .opacity, removal: editor.hasChanges || editor.zoom > 1 || (editor.video.map { abs($0.currentTime - editor.startTime) > 0.1 } ?? false) ? .opacity : .identity))
                        }
                        HStack {
                            Spacer()
                            PhotoEditSidebar(session: editor, appState: appState)
                                .padding(.trailing, 12)
                                .padding(.vertical, 14)
                        }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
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
                    // Keep a zoomed photo within reach when the info panel opens, closes, or the window resizes
                    panOffset = HeroGeometry.clampedPan(
                        panOffset,
                        scale: zoomScale,
                        fittedSize: latestFittedRect.size,
                        viewportSize: newSize
                    )
                    dragStartPan = panOffset
                }
                .task(id: asset.id) {
                    latestViewportSize = mediaContainerSize
                    latestFittedRect = fitted
                    resetZoomAndPan()
                    await loadProgressive(for: asset)
                    await prefetchNeighbors()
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
                .onChange(of: appState.photoEditor == nil) { _, _ in
                    withAnimation(.spring(duration: 0.32, bounce: 0.0)) { resetZoomAndPan() }
                }
                .onChange(of: appState.viewerContentRevision) { _, revision in
                    guard let asset = appState.currentViewerAsset else { return }
                    let (image, quality) = Self.immediateCachedImage(for: asset, cache: appState.imageCache)
                    displayImage = image
                    loadedQuality = quality
                    displayedRevision = revision
                    Task { await loadProgressive(for: asset) }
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
                                swipeOffset = 0
                                pendingSwipeStep = 0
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
        pendingSwipeStep = 0
        withAnimation(.spring(duration: 0.28, bounce: 0.0), completionCriteria: .removed) {
            animProgress = 0.0
            swipeOffset = 0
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

    // MARK: - Swipe between items

    private static let swipeGap: CGFloat = 24

    private var swipePageWidth: CGFloat { latestViewportSize.width + Self.swipeGap }

    /// The item being swiped in, one page to the side of the current one.
    @ViewBuilder
    private func swipeNeighbor(in containerSize: CGSize) -> some View {
        let direction = swipeOffset < 0 ? 1 : -1
        let index = appState.viewerCurrentIndex + direction
        if swipeOffset != 0, appState.viewerAssets.indices.contains(index) {
            let neighbor = appState.viewerAssets[index]
            let rect = HeroGeometry.fittedRect(aspectRatio: neighbor.aspectRatio, in: containerSize)
            Group {
                if let image = Self.immediateCachedImage(for: neighbor, cache: appState.imageCache).0 {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Color.primary.opacity(0.08)
                }
            }
            .frame(width: rect.width, height: rect.height)
            .clipped()
            .position(
                x: rect.midX + swipeOffset + CGFloat(direction) * (containerSize.width + Self.swipeGap),
                y: rect.midY
            )
            .allowsHitTesting(false)
        }
    }

    private func updateSwipe(by delta: CGFloat) {
        swipeVelocity = swipeVelocity * 0.6 + delta * 0.4
        let proposed = swipeOffset + delta
        let target = appState.viewerCurrentIndex + (proposed < 0 ? 1 : -1)
        // Resist at the first and last item
        let hasTarget = appState.viewerAssets.indices.contains(target)
        swipeOffset = hasTarget ? min(max(proposed, -swipePageWidth), swipePageWidth) : swipeOffset + delta * 0.2
    }

    private func endSwipe(cancelled: Bool) {
        let direction = swipeOffset < 0 ? 1 : -1
        let hasTarget = appState.viewerAssets.indices.contains(appState.viewerCurrentIndex + direction)
        let isFlick = abs(swipeVelocity) > 6 && abs(swipeOffset) > 20 && (swipeVelocity < 0) == (swipeOffset < 0)
        let isFarEnough = abs(swipeOffset) > swipePageWidth * 0.25
        guard !cancelled, hasTarget, swipeOffset != 0, isFlick || isFarEnough else {
            withAnimation(.spring(duration: 0.28, bounce: 0.0)) { swipeOffset = 0 }
            return
        }
        pendingSwipeStep = direction
        let generation = appState.viewerGeneration
        let startIndex = appState.viewerCurrentIndex
        withAnimation(.spring(duration: 0.28, bounce: 0.0), completionCriteria: .logicallyComplete) {
            swipeOffset = -CGFloat(direction) * swipePageWidth
        } completion: {
            if appState.viewerGeneration == generation, appState.viewerCurrentIndex == startIndex {
                finishPendingSwipe()
            }
        }
    }

    /// Makes the swiped-in item the current one. Safe to call when no swipe is waiting.
    private func finishPendingSwipe() {
        guard pendingSwipeStep != 0 else { return }
        let direction = pendingSwipeStep
        pendingSwipeStep = 0
        step(by: direction)
    }

    private func prefetchNeighbors() async {
        for delta in [1, -1] {
            let index = appState.viewerCurrentIndex + delta
            guard !Task.isCancelled, appState.viewerAssets.indices.contains(index) else { continue }
            let neighbor = appState.viewerAssets[index]
            guard Self.immediateCachedImage(for: neighbor, cache: appState.imageCache).1 < 2 else { continue }
            _ = try? await appState.imageCache.loadImage(
                assetId: neighbor.id,
                variant: .preview,
                thumbhash: neighbor.thumbhash,
                maxPixelSize: 1800
            )
        }
    }

    private func updateNearbyArrow(pointer: CGPoint, in size: CGSize) {
        let reach: CGFloat = 110
        let arrowInset: CGFloat = 40
        let near: Int
        if hypot(pointer.x - arrowInset, pointer.y - size.height / 2) < reach {
            near = -1
        } else if hypot(pointer.x - (size.width - arrowInset), pointer.y - size.height / 2) < reach {
            near = 1
        } else {
            near = 0
        }
        if near != nearbyArrow { nearbyArrow = near }
    }

    private func step(by delta: Int) {
        finishPendingSwipe()
        var swipeReset = Transaction()
        swipeReset.disablesAnimations = true
        withTransaction(swipeReset) { swipeOffset = 0 }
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
        if let full = await originalImage(for: asset, maxPixelSize: 4096),
           appState.currentViewerAsset?.id == asset.id {
            displayImage = full
            loadedQuality = 3
        }
    }

    private func originalImage(for asset: AssetRecord, maxPixelSize: Int) async -> NSImage? {
        guard let data = try? await appState.apiClient.fetchOriginalData(assetId: asset.id, edited: true) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            ImageDecoder.decodeDownsampledImage(data: data, maxPixelSize: maxPixelSize)
        }.value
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

            if let editor = appState.photoEditor {
                // A dialog asking about unsaved changes handles its own keys
                if editor.isConfirmingDiscard { return event }
                if event.keyCode == 53 {
                    appState.cancelPhotoEdit()
                    return nil
                }
                if flags.contains(.command), chars == "z" {
                    if flags.contains(.shift) { editor.redo() } else { editor.undo() }
                    return nil
                }
                if event.keyCode == 49, let video = editor.video {
                    if !editor.isSaving, !event.isARepeat { video.togglePlaying() }
                    return nil
                }
                if flags.contains(.command), ["=", "+", "-", "0"].contains(chars) {
                    withAnimation(.spring(duration: 0.22, bounce: 0.0)) {
                        if chars == "0" { editor.resetZoom() } else { editor.zoom(by: chars == "-" ? 1 / 1.35 : 1.35) }
                    }
                    return nil
                }
                // Nothing else may move to, close or delete a photo while it is being edited
                return flags.contains(.command) ? event : nil
            }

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
                            Task { await appState.toggleFavorite([asset]) }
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
            if let editor = appState.photoEditor {
                editor.zoom(by: max(0.5, 1 + event.magnification), at: viewerPoint(from: event))
                return nil
            }
            finishPendingSwipe()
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
                if appState.isSidePanelOpen && loc.x > contentView.bounds.width - 320 { return event }
                if let editor = appState.photoEditor {
                    let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
                    if event.modifierFlags.contains(.option) {
                        editor.zoom(by: max(0.7, min(1.4, 1 + event.scrollingDeltaY * 0.012 * scale)), at: viewerPoint(from: event))
                    } else {
                        editor.movePan(to: CGSize(
                            width: editor.pan.width + event.scrollingDeltaX * scale, height: editor.pan.height + event.scrollingDeltaY * scale
                        ))
                    }
                    return nil
                }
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
                finishPendingSwipe()
                isTrackpadPulling = true
                trackpadAxis = .undecided
                trackpadTravel = .zero
                lastTrackpadVelocityY = 0
                swipeVelocity = 0
                return nil
            case .changed:
                guard isTrackpadPulling else { return event }
                if trackpadAxis == .undecided {
                    trackpadTravel.width += horizDelta
                    trackpadTravel.height += downDelta
                    guard hypot(trackpadTravel.width, trackpadTravel.height) >= 4 else { return nil }
                    trackpadAxis = abs(trackpadTravel.width) > abs(trackpadTravel.height) ? .horizontal : .vertical
                }
                if trackpadAxis == .horizontal {
                    updateSwipe(by: horizDelta)
                    return nil
                }
                let nextY = max(0, pullOffset.height + downDelta)
                let nextX = pullOffset.width + horizDelta * 0.35
                lastTrackpadVelocityY = downDelta
                pullOffset = CGSize(width: nextY > 0 ? nextX : 0, height: nextY)
                return nil
            case .ended, .cancelled:
                guard isTrackpadPulling else { return event }
                isTrackpadPulling = false
                if trackpadAxis == .horizontal {
                    endSwipe(cancelled: event.phase == .cancelled)
                    return nil
                }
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
                // The gesture already ended; its momentum must not scroll the grid behind the viewer
                if event.momentumPhase != [] {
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

/// Previous/next control: a small glass circle that grows into a larger rounded button as the pointer approaches.
private struct ViewerStepButton: View {
    let systemImage: String
    let label: String
    let isPointerNear: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    /// A very light blue while the pointer is on the button, a little deeper in light mode so it stays visible.
    private var iconColor: Color {
        guard isHovering else { return .primary }
        return colorScheme == .dark
            ? Color(red: 0.72, green: 0.87, blue: 1.0)
            : Color(red: 0.40, green: 0.68, blue: 0.96)
    }

    private var isExpanded: Bool { isPointerNear || isHovering }

    var body: some View {
        Button(action: action) {
            ZStack {
                // Only the glass changes size, so the icon stays exactly where it is
                Color.clear
                    .frame(width: isExpanded ? 64 : 28, height: isExpanded ? 60 : 28)
                    .glassEffect(
                        .regular.interactive(),
                        in: RoundedRectangle(cornerRadius: isExpanded ? 18 : 14, style: .continuous)
                    )
                    .animation(.spring(duration: 0.26, bounce: 0.15), value: isExpanded)
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iconColor)
                    .animation(.easeOut(duration: 0.15), value: isHovering)
            }
            .frame(width: 68, height: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}
