import SwiftUI
import AppKit
import CoreGraphics
import AVFoundation
import UniformTypeIdentifiers

// MARK: - Drag-Out Promise Support Hook

@MainActor
protocol GridDragExportProviding: AnyObject {
    func filePromiseProvider(for asset: AssetRecord) -> NSFilePromiseProvider?
}

// MARK: - Scrollerless NSScrollView (Permanently Hides AppKit System Scroller)

final class HiddenScroller: NSScroller {
    override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat {
        0
    }

    override func draw(_ dirtyRect: NSRect) {}
    override func drawKnob() {}
    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}
}

final class ScrollerlessScrollView: NSScrollView {
    private var suppressMomentumUntil: Date = .distantPast

    func suppressCurrentMomentumTail() {
        // Absorb any lingering trackpad momentum events from a viewer pull-down dismiss gesture
        suppressMomentumUntil = Date().addingTimeInterval(1.2)
    }

    override func scrollWheel(with event: NSEvent) {
        if Date() < suppressMomentumUntil {
            // A brand-new intentional user finger touch ends suppression immediately
            if event.phase == .began || event.phase == .mayBegin {
                suppressMomentumUntil = .distantPast
                super.scrollWheel(with: event)
                return
            }
            // Swallow momentum tail and residual events from the dismissed viewer gesture
            if event.momentumPhase != [] || event.phase == .ended || event.phase == .cancelled || event.phase == [] {
                if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
                    suppressMomentumUntil = .distantPast
                }
                return
            }
        }
        super.scrollWheel(with: event)
    }

    override var hasVerticalScroller: Bool {
        get { false }
        set { super.hasVerticalScroller = false }
    }

    override var hasHorizontalScroller: Bool {
        get { false }
        set { super.hasHorizontalScroller = false }
    }

    override func tile() {
        super.tile()
        verticalScroller?.isHidden = true
        verticalScroller?.alphaValue = 0
        verticalScroller?.frame = .zero
        horizontalScroller?.isHidden = true
        horizontalScroller?.alphaValue = 0
        horizontalScroller?.frame = .zero
    }
}

// MARK: - Flipped Host View (1:1 Coordinate Parity with SwiftUI Overlay)

final class PhotoGridHostView: NSView {
    var onLayout: (() -> Void)?
    /// When several photos are dragged, AppKit reads this from several threads at once.
    nonisolated override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        onLayout?()
    }
}

// MARK: - Month Section Header (Clean Transparent Inline Text That Scrolls Away Naturally)

final class PhotoGridHeaderView: NSView, NSCollectionViewElement {
    static let identifier = NSUserInterfaceItemIdentifier("PhotoGridHeaderView")

    private let inlineTitleLabel = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        inlineTitleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        inlineTitleLabel.textColor = .labelColor
        inlineTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(inlineTitleLabel)

        NSLayoutConstraint.activate([
            inlineTitleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            inlineTitleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func configure(title: String, count: Int) {
        inlineTitleLabel.stringValue = title.isEmpty ? "" : "\(title) (\(count.formatted()))"
    }
}

// MARK: - Custom Image Layer Tile View (Unobstructed, Crisp, Fast)

final class PhotoTileView: NSView {
    let visualContainerView = NSView()
    let contentClipView = NSView()
    let mediaLayer = CALayer()
    let selectionBorderLayer = CALayer()
    let durationPillView = NSView()
    let durationBadge = NSTextField(labelWithString: "")
    let stackButton = NSButton()
    let favoriteBadge = NSImageView()
    let livePhotoBadge = NSImageView()
    let videoPreviewContainer = NSView()

    var onStackTapped: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var suppressHoverUntilExit: Bool = false
    private var trackingArea: NSTrackingArea?
    private(set) var isTileSelected: Bool = false
    private(set) var isSingleSelectZoom: Bool = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.zPosition = 0
        // Outer layer is owned by NSCollectionView (transform stays identity forever)
        // and does NOT clip so expanded visualContainerView + black shadow overflow cleanly.
        layer?.masksToBounds = false

        visualContainerView.wantsLayer = true
        visualContainerView.layer?.masksToBounds = false
        visualContainerView.layer?.shadowColor = NSColor.black.cgColor
        visualContainerView.layer?.shadowOpacity = 0
        visualContainerView.layer?.shadowRadius = 0
        visualContainerView.layer?.shadowOffset = CGSize(width: 0, height: -5)
        addSubview(visualContainerView)

        contentClipView.wantsLayer = true
        contentClipView.autoresizingMask = [.width, .height]
        contentClipView.layer?.masksToBounds = true
        contentClipView.layer?.cornerRadius = 0
        contentClipView.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        visualContainerView.addSubview(contentClipView)

        mediaLayer.contentsGravity = .resizeAspectFill
        mediaLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        mediaLayer.masksToBounds = true
        mediaLayer.zPosition = -1
        contentClipView.layer?.addSublayer(mediaLayer)

        videoPreviewContainer.wantsLayer = true
        videoPreviewContainer.autoresizingMask = [.width, .height]
        videoPreviewContainer.isHidden = true
        contentClipView.addSubview(videoPreviewContainer)

        // Thin crisp blue outline overlay shown on selected media items.
        selectionBorderLayer.backgroundColor = NSColor.clear.cgColor
        selectionBorderLayer.borderColor = NSColor.systemBlue.cgColor
        selectionBorderLayer.borderWidth = 2.0
        selectionBorderLayer.cornerRadius = 8
        selectionBorderLayer.opacity = 0
        selectionBorderLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        selectionBorderLayer.zPosition = 25
        contentClipView.layer?.addSublayer(selectionBorderLayer)

        // Video duration ONLY in bottom-right corner — tightly fitted pill with uniform small margin around centered text.
        durationPillView.wantsLayer = true
        durationPillView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        durationPillView.layer?.cornerRadius = 5
        durationPillView.layer?.zPosition = 20
        durationPillView.isHidden = true
        contentClipView.addSubview(durationPillView)

        durationBadge.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        durationBadge.textColor = .white
        durationBadge.alignment = .center
        durationBadge.drawsBackground = false
        durationBadge.isBezeled = false
        durationBadge.usesSingleLineMode = true
        durationBadge.lineBreakMode = .byClipping
        durationPillView.addSubview(durationBadge)

        favoriteBadge.image = NSImage(systemSymbolName: "heart.fill", accessibilityDescription: "Favorite")
        favoriteBadge.contentTintColor = .white
        favoriteBadge.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        favoriteBadge.wantsLayer = true
        favoriteBadge.layer?.zPosition = 20
        favoriteBadge.shadow = {
            let s = NSShadow()
            s.shadowBlurRadius = 3
            s.shadowColor = NSColor.black.withAlphaComponent(0.65)
            return s
        }()
        favoriteBadge.isHidden = true
        contentClipView.addSubview(favoriteBadge)

        livePhotoBadge.image = NSImage(systemSymbolName: "livephoto", accessibilityDescription: "Live Photo")
        livePhotoBadge.contentTintColor = .white
        livePhotoBadge.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        livePhotoBadge.wantsLayer = true
        livePhotoBadge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        livePhotoBadge.layer?.cornerRadius = 8
        livePhotoBadge.layer?.zPosition = 20
        livePhotoBadge.isHidden = true
        contentClipView.addSubview(livePhotoBadge)

        stackButton.bezelStyle = .inline
        stackButton.isBordered = false
        stackButton.wantsLayer = true
        stackButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        stackButton.layer?.cornerRadius = 5
        stackButton.layer?.zPosition = 20
        stackButton.contentTintColor = .white
        stackButton.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        stackButton.imagePosition = .imageLeading
        stackButton.image = NSImage(systemSymbolName: "square.stack.fill", accessibilityDescription: "Stack")
        stackButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        stackButton.target = self
        stackButton.action = #selector(handleStackClick)
        stackButton.isHidden = true
        contentClipView.addSubview(stackButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleStackClick() {
        onStackTapped?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !suppressHoverUntilExit else { return }
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        suppressHoverUntilExit = false
        onHoverChanged?(false)
    }

    func markCursorMustExitIfInside() {
        guard let window else {
            suppressHoverUntilExit = false
            return
        }
        let localPoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        suppressHoverUntilExit = bounds.contains(localPoint)
    }

    private func targetVisualFrame(for tileBounds: NSRect) -> NSRect {
        guard isTileSelected && isSingleSelectZoom, tileBounds.width > 0, tileBounds.height > 0 else {
            return tileBounds
        }
        let scale: CGFloat = 1.09
        let extraHalfW = tileBounds.width * (scale - 1.0) / 2.0
        let extraHalfH = tileBounds.height * (scale - 1.0) / 2.0
        var edgeShiftX: CGFloat = 0
        if let superBounds = superview?.bounds, superBounds.width > 0 {
            if frame.minX - extraHalfW < 4 {
                edgeShiftX = 4 - (frame.minX - extraHalfW)
            } else if frame.maxX + extraHalfW > superBounds.width - 4 {
                edgeShiftX = (superBounds.width - 4) - (frame.maxX + extraHalfW)
            }
        }
        return NSRect(
            x: -extraHalfW + edgeShiftX,
            y: -extraHalfH,
            width: tileBounds.width * scale,
            height: tileBounds.height * scale
        )
    }

    private func layoutClipContents(targetSize: NSSize? = nil, animated: Bool = false) {
        let size = targetSize ?? contentClipView.bounds.size
        let clipBounds = NSRect(origin: .zero, size: size)

        if !animated {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            mediaLayer.frame = clipBounds
            selectionBorderLayer.frame = clipBounds
            CATransaction.commit()
            videoPreviewContainer.frame = clipBounds
        }

        // Note: `contentClipView` is unflipped (y = 0 is bottom), keeping CGImage media right-side up.
        let badgeBottomY: CGFloat = 6
        if !durationPillView.isHidden {
            durationBadge.sizeToFit()
            let textSize = durationBadge.fittingSize
            let padX: CGFloat = 3
            let padY: CGFloat = 2
            let pillW = ceil(textSize.width) + padX * 2
            let pillH = ceil(textSize.height) + padY * 2
            let pillFrame = NSRect(x: clipBounds.width - pillW - 6, y: badgeBottomY, width: pillW, height: pillH)
            if animated {
                durationPillView.animator().frame = pillFrame
            } else {
                durationPillView.frame = pillFrame
            }
            durationBadge.frame = NSRect(
                x: ((pillW - textSize.width) / 2.0).rounded(),
                y: ((pillH - textSize.height) / 2.0).rounded(),
                width: textSize.width,
                height: textSize.height
            )
        }
        if !favoriteBadge.isHidden {
            let favFrame = NSRect(x: 6, y: badgeBottomY, width: 16, height: 16)
            if animated { favoriteBadge.animator().frame = favFrame } else { favoriteBadge.frame = favFrame }
        }
        if !livePhotoBadge.isHidden {
            let liveFrame = NSRect(x: 6, y: clipBounds.height - 24, width: 18, height: 18)
            if animated { livePhotoBadge.animator().frame = liveFrame } else { livePhotoBadge.frame = liveFrame }
        }
        if !stackButton.isHidden {
            let size = stackButton.fittingSize
            let w = size.width + 10
            let h: CGFloat = 18
            let stackFrame = NSRect(x: clipBounds.width - w - 6, y: clipBounds.height - h - 6, width: w, height: h)
            if animated { stackButton.animator().frame = stackFrame } else { stackButton.frame = stackFrame }
        }
    }

    func prepareSelectionFlags(selected: Bool, singleSelectZoom: Bool) {
        isTileSelected = selected
        isSingleSelectZoom = singleSelectZoom
    }

    override func layout() {
        super.layout()
        let targetFrame = targetVisualFrame(for: bounds)
        if NSAnimationContext.current.allowsImplicitAnimation && NSAnimationContext.current.duration > 0 {
            visualContainerView.animator().frame = targetFrame
            contentClipView.animator().frame = NSRect(origin: .zero, size: targetFrame.size)
            layoutClipContents(targetSize: targetFrame.size, animated: true)
        } else {
            visualContainerView.frame = targetFrame
            contentClipView.frame = visualContainerView.bounds
            layoutClipContents(targetSize: targetFrame.size, animated: false)
        }
    }

    /// Updates selection visual state (thin blue outline, black drop shadow, rounded corners) and
    /// smoothly expands/contracts `visualContainerView` in-place without ever mutating `self.layer.transform`,
    /// eliminating AppKit `NSCollectionView` layout animation conflicts when transitioning between multi-select and single-select.
    func setSelectedAppearance(_ selected: Bool, singleSelectZoom: Bool = false, dimmed: Bool = false, animated: Bool = true) {
        let stateUnchanged = (isTileSelected == selected && isSingleSelectZoom == singleSelectZoom)
        isTileSelected = selected
        isSingleSelectZoom = singleSelectZoom

        let targetFrame = targetVisualFrame(for: bounds)
        if stateUnchanged && visualContainerView.frame.equalTo(targetFrame) {
            return
        }

        let applyLayerStyles = {
            self.layer?.zPosition = selected ? 5 : 0
            self.contentClipView.layer?.opacity = 1.0
            self.selectionBorderLayer.opacity = selected ? 1.0 : 0.0
            if selected {
                self.visualContainerView.layer?.shadowColor = NSColor.black.cgColor
                self.visualContainerView.layer?.shadowOpacity = 0.42
                self.visualContainerView.layer?.shadowRadius = 11
                self.visualContainerView.layer?.shadowOffset = CGSize(width: 0, height: -5)
                self.contentClipView.layer?.cornerRadius = 8
            } else {
                self.visualContainerView.layer?.shadowOpacity = 0
                self.visualContainerView.layer?.shadowRadius = 0
                self.contentClipView.layer?.cornerRadius = 0
            }
        }

        // A photo that just scrolled in and was never laid out would grow from nothing
        if animated && !visualContainerView.frame.isEmpty {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                self.visualContainerView.animator().frame = targetFrame
                self.contentClipView.animator().frame = NSRect(origin: .zero, size: targetFrame.size)
                applyLayerStyles()
                self.layoutClipContents(targetSize: targetFrame.size, animated: true)
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            visualContainerView.frame = targetFrame
            contentClipView.frame = visualContainerView.bounds
            applyLayerStyles()
            layoutClipContents(targetSize: targetFrame.size, animated: false)
            CATransaction.commit()
        }
    }

    /// Synchronizes selection flags and animated frame inside an enclosing `NSAnimationContext`
    /// (used during multi-select <-> single-select layout reflows so tile frame and zoom animate atomically).
    func applySelectionInsideActiveAnimation(selected: Bool, singleSelectZoom: Bool) {
        isTileSelected = selected
        isSingleSelectZoom = singleSelectZoom

        let targetFrame = targetVisualFrame(for: bounds)
        visualContainerView.animator().frame = targetFrame
        contentClipView.animator().frame = NSRect(origin: .zero, size: targetFrame.size)

        layer?.zPosition = selected ? 5 : 0
        contentClipView.layer?.opacity = 1.0
        selectionBorderLayer.opacity = selected ? 1.0 : 0.0
        if selected {
            visualContainerView.layer?.shadowColor = NSColor.black.cgColor
            visualContainerView.layer?.shadowOpacity = 0.42
            visualContainerView.layer?.shadowRadius = 11
            visualContainerView.layer?.shadowOffset = CGSize(width: 0, height: -5)
            contentClipView.layer?.cornerRadius = 8
        } else {
            visualContainerView.layer?.shadowOpacity = 0
            visualContainerView.layer?.shadowRadius = 0
            contentClipView.layer?.cornerRadius = 0
        }
        layoutClipContents(targetSize: targetFrame.size, animated: true)
    }
}

// MARK: - Collection View Item (Strict Cell Recycling & Immediate Task Cancellation)

final class PhotoGridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("PhotoGridItem")

    private let tileView = PhotoTileView()
    private var loadTask: Task<Void, Never>?
    private var liveHoverTask: Task<Void, Never>?
    private var livePlayer: AVPlayer?
    private var livePlayerLayer: AVPlayerLayer?
    private var liveWindowObserver: NSObjectProtocol?
    private var representedAssetId: String?
    private var representedAsset: AssetRecord?
    private var stack: (count: Int, isExpanded: Bool) = (0, false)
    private weak var apiClient: ImmichAPIClient?

    var onStackToggle: ((String) -> Void)?
    var isSingleSelectMode: Bool = true
    var isDimmedInMonth: Bool = false
    private(set) var assetId: String?
    private(set) var monthKey: String?

    override func loadView() {
        self.view = tileView
    }

    override var isSelected: Bool {
        didSet {
            guard oldValue != isSelected else { return }
            tileView.setSelectedAppearance(isSelected, singleSelectZoom: isSingleSelectMode, dimmed: false, animated: true)
        }
    }

    func updateSelectionVisuals(isSingleSelect: Bool, selectedOverride: Bool? = nil, animated: Bool) {
        isSingleSelectMode = isSingleSelect
        let effectiveSelected = selectedOverride ?? isSelected
        tileView.setSelectedAppearance(effectiveSelected, singleSelectZoom: isSingleSelect, dimmed: false, animated: animated)
    }

    func prepareSelectionFlags(isSingleSelect: Bool, selectedOverride: Bool? = nil) {
        isSingleSelectMode = isSingleSelect
        let effectiveSelected = selectedOverride ?? isSelected
        tileView.prepareSelectionFlags(selected: effectiveSelected, singleSelectZoom: isSingleSelect)
    }

    func applySelectionInsideActiveAnimation(isSingleSelect: Bool, selectedOverride: Bool? = nil) {
        isSingleSelectMode = isSingleSelect
        let effectiveSelected = selectedOverride ?? isSelected
        tileView.applySelectionInsideActiveAnimation(selected: effectiveSelected, singleSelectZoom: isSingleSelect)
    }

    /// The tile shows a blurred placeholder, or nothing, while the thumbnail is loading.
    private(set) var isShowingPlaceholder = true

    /// The thumbnail of exactly this version of the photo.
    func thumbnail(of asset: AssetRecord) -> NSImage? {
        guard !isShowingPlaceholder, representedAsset?.id == asset.id, representedAsset?.thumbhash == asset.thumbhash,
              let shownImage else { return nil }
        return NSImage(cgImage: shownImage, size: NSSize(width: shownImage.width, height: shownImage.height))
    }

    func showUntilLoaded(_ image: NSImage) {
        if isShowingPlaceholder { setLayerImage(image) }
    }

    /// The thumbnail, or its blurred placeholder while that is loading.
    var shownImage: CGImage? {
        switch tileView.mediaLayer.contents {
        case let image as NSImage: image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        case let contents? where CFGetTypeID(contents as CFTypeRef) == CGImage.typeID: (contents as! CGImage)
        default: nil
        }
    }

    var showsHeart: Bool { !tileView.favoriteBadge.isHidden }

    var isDimmed: Bool { tileView.mediaLayer.opacity < 1 }

    func setDimmed(_ isDimmed: Bool, animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        tileView.mediaLayer.opacity = isDimmed ? 0.5 : 1
        CATransaction.commit()
    }

    func setHeroHidden(_ hidden: Bool) {
        if hidden {
            stopLivePhotoPlayback()
            tileView.suppressHoverUntilExit = true
            tileView.alphaValue = 0
        } else {
            stopLivePhotoPlayback()
            tileView.alphaValue = 1
            // Require cursor to leave and re-enter before hover Live Photo plays again
            tileView.markCursorMustExitIfInside()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelPendingWork()
        representedAssetId = nil
        assetId = nil
        monthKey = nil
        isDimmedInMonth = false
        representedAsset = nil
        isShowingPlaceholder = true
        tileView.suppressHoverUntilExit = false
        tileView.alphaValue = 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tileView.mediaLayer.contents = nil
        CATransaction.commit()
        tileView.durationPillView.isHidden = true
        tileView.favoriteBadge.isHidden = true
        tileView.livePhotoBadge.isHidden = true
        tileView.stackButton.isHidden = true
        tileView.setSelectedAppearance(false, singleSelectZoom: false, dimmed: false, animated: false)
    }

    func shows(_ asset: AssetRecord, stackCount: Int, isStackExpanded: Bool) -> Bool {
        representedAsset.map { PhotoGridCollectionView.Coordinator.looksSame($0, asset) } == true && stack == (stackCount, isStackExpanded)
    }

    func cancelPendingWork() {
        loadTask?.cancel()
        loadTask = nil
        stopLivePhotoPlayback()
    }

    func configure(
        asset: AssetRecord,
        stackCount: Int,
        isStackExpanded: Bool,
        imageCache: ImageCacheManager,
        apiClient: ImmichAPIClient,
        targetPixelSize: Int,
        showsThumbnailAtOnce: Bool = false
    ) {
        cancelPendingWork()
        self.representedAssetId = asset.id
        self.assetId = asset.id
        self.monthKey = asset.monthKey
        self.representedAsset = asset
        self.apiClient = apiClient
        stack = (stackCount, isStackExpanded)

        // Video duration ONLY in bottom-right corner
        if asset.isVideo {
            let formatted = MediaFormatting.formatDuration(asset.duration) ?? "0:00"
            tileView.durationBadge.stringValue = formatted
            tileView.durationPillView.isHidden = false
        } else {
            tileView.durationPillView.isHidden = true
        }

        tileView.favoriteBadge.isHidden = !asset.isFavorite
        tileView.livePhotoBadge.isHidden = (asset.livePhotoVideoId == nil)

        if let stackId = asset.stackId, stackCount > 1 {
            tileView.stackButton.title = isStackExpanded ? "−" : "\(stackCount)"
            tileView.stackButton.isHidden = false
            tileView.onStackTapped = { [weak self] in
                self?.onStackToggle?(stackId)
            }
        } else {
            tileView.stackButton.isHidden = true
            tileView.onStackTapped = nil
        }

        tileView.onHoverChanged = { [weak self] hovering in
            guard let self, self.representedAsset?.livePhotoVideoId != nil else { return }
            if hovering {
                self.scheduleLivePhotoPlayback()
            } else {
                self.stopLivePhotoPlayback()
            }
        }

        tileView.setSelectedAppearance(isSelected, singleSelectZoom: isSingleSelectMode, dimmed: isDimmedInMonth, animated: false)
        tileView.needsLayout = true

        // Instant Tier-1 memory hit
        if let hit = imageCache.cachedMemoryImage(
            assetId: asset.id,
            variant: .thumbnail,
            thumbhash: asset.thumbhash,
            maxPixelSize: targetPixelSize
        ) ?? (showsThumbnailAtOnce ? imageCache.diskImage(
            assetId: asset.id, variant: .thumbnail, thumbhash: asset.thumbhash, maxPixelSize: targetPixelSize, keepsInMemory: true
        ) : nil) {
            setLayerImage(hit)
            return
        }

        // Instant ThumbHash placeholder while thumbnail loads off main thread
        if let placeholder = ThumbHashDecoder.image(from: asset.thumbhash) {
            setLayerImage(placeholder)
            isShowingPlaceholder = true
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tileView.mediaLayer.contents = nil
            CATransaction.commit()
        }

        let assetId = asset.id
        let thumbhash = asset.thumbhash
        loadTask = Task { @MainActor [weak self] in
            do {
                let image = try await imageCache.loadImage(
                    assetId: assetId,
                    variant: .thumbnail,
                    thumbhash: thumbhash,
                    maxPixelSize: targetPixelSize
                )
                guard !Task.isCancelled, let self, self.representedAssetId == assetId else { return }
                self.setLayerImage(image)
            } catch {
                // Keep placeholder on cancellation or transient failure
            }
        }
    }

    private func setLayerImage(_ image: NSImage) {
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tileView.mediaLayer.contents = cg ?? image
        CATransaction.commit()
        isShowingPlaceholder = false
    }

    private func scheduleLivePhotoPlayback() {
        liveHoverTask?.cancel()
        guard let liveId = representedAsset?.livePhotoVideoId, let api = apiClient else { return }
        liveHoverTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, self.representedAsset?.livePhotoVideoId == liveId else { return }
            let headers = await api.authHeaders()
            guard let url = try? await api.originalAssetURL(assetId: liveId), !Task.isCancelled else { return }
            let urlAsset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            let playerItem = AVPlayerItem(asset: urlAsset)
            let player = AVPlayer(playerItem: playerItem)
            player.isMuted = true
            let layer = AVPlayerLayer(player: player)
            layer.videoGravity = .resizeAspectFill
            layer.frame = self.tileView.videoPreviewContainer.bounds
            self.tileView.videoPreviewContainer.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
            self.tileView.videoPreviewContainer.layer?.addSublayer(layer)
            self.tileView.videoPreviewContainer.isHidden = false
            self.livePlayer = player
            self.livePlayerLayer = layer
            // The pointer isn't followed in a window that is in the background, so nothing else would stop it
            if let window = self.tileView.window {
                self.liveWindowObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResignKeyNotification, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.stopLivePhotoPlayback() }
                }
            }
            player.play()
        }
    }

    private func stopLivePhotoPlayback() {
        liveHoverTask?.cancel()
        liveHoverTask = nil
        if let liveWindowObserver {
            NotificationCenter.default.removeObserver(liveWindowObserver)
            self.liveWindowObserver = nil
        }
        livePlayer?.pause()
        // Otherwise it keeps loading the video, and its decoder stays
        livePlayer?.replaceCurrentItem(with: nil)
        livePlayer = nil
        livePlayerLayer?.player = nil
        livePlayerLayer?.removeFromSuperlayer()
        livePlayerLayer = nil
        tileView.videoPreviewContainer.isHidden = true
    }
}

// MARK: - Interactive Collection View Subclass (Keyboard + Double Click + Space)

final class ImmichCollectionView: NSCollectionView {
    var onOpenSelection: (() -> Void)?
    var onToggleFavorite: (() -> Void)?
    var onDeleteSelection: (() -> Void)?
    var onCopySelection: (() -> Void)?
    var onEscapePressed: (() -> Void)?
    var onDoubleClickItem: ((IndexPath) -> Void)?
    var onToggleDeselectItem: ((IndexPath) -> Void)?
    var contextMenuProvider: (([IndexPath]) -> NSMenu?)?
    /// A click on an item with Shift or Command held.
    var onModifiedClick: ((IndexPath, NSEvent.ModifierFlags) -> Void)?
    /// A drag with Shift or Command held: the area so far, and whether the button was released.
    var onSelectArea: ((NSRect, NSEvent.ModifierFlags, Bool) -> Void)?
    var onSelectOnly: ((IndexPath) -> Void)?
    var onToggleStack: ((String) -> Void)?

    /// The stack last opened or closed from its badge, and where the pointer was. Toggling moves
    /// the photos, so while the pointer stays put, clicks there keep toggling the same stack
    /// instead of landing on whatever slid under it.
    private var stackToggle: (stackId: String, location: CGPoint)?
    private var stackToggleTracking: NSTrackingArea?
    /// The item pressed while several were selected, and where. It becomes the only one selected
    /// when the button is released, not before, so several can still be dragged out together.
    private var pressedAmongSeveral: (indexPath: IndexPath, location: CGPoint)?
    /// The only selected item, pressed again, and where. It is deselected when the button is
    /// released without a drag, not before, so it stays selected while it is dragged out.
    private var pressedOnlySelected: (indexPath: IndexPath, location: CGPoint)?

    override var acceptsFirstResponder: Bool { true }

    func stackBadgeClicked(_ stackId: String) {
        if let window, let type = NSApp.currentEvent?.type, type == .leftMouseUp || type == .leftMouseDown {
            stackToggle = (stackId, window.mouseLocationOutsideOfEventStream)
        }
        onToggleStack?(stackId)
    }

    private func isAtStackToggle(_ windowPoint: CGPoint) -> Bool {
        guard let location = stackToggle?.location else { return false }
        return hypot(windowPoint.x - location.x, windowPoint.y - location.y) <= 4
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard hit != nil, stackToggle != nil, let superview else { return hit }
        return isAtStackToggle(superview.convert(point, to: nil)) ? self : hit
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard stackToggleTracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        stackToggleTracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if !isAtStackToggle(event.locationInWindow) { stackToggle = nil }
    }

    override func scrollWheel(with event: NSEvent) {
        stackToggle = nil
        super.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        pressedAmongSeveral = nil
        pressedOnlySelected = nil
        if let stackId = stackToggle?.stackId, isAtStackToggle(event.locationInWindow) {
            onToggleStack?(stackId)
            return
        }
        stackToggle = nil
        let point = convert(event.locationInWindow, from: nil)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if !flags.isDisjoint(with: [.shift, .command]) {
            trackModifiedClick(from: event, at: point, flags: flags)
            return
        }
        if event.clickCount == 2, let indexPath = indexPathForItem(at: point) {
            onDoubleClickItem?(indexPath)
            return
        }

        let clickedIndexPath = indexPathForItem(at: point)
        let wasAlreadySolelySelected = (
            event.clickCount == 1 &&
            clickedIndexPath != nil &&
            selectionIndexPaths.contains(clickedIndexPath!) &&
            selectionIndexPaths.count == 1
        )
        let hadSeveralSelected = selectionIndexPaths.count > 1
        let startLocation = event.locationInWindow

        super.mouseDown(with: event)
        window?.makeFirstResponder(self)

        if wasAlreadySolelySelected, let ip = clickedIndexPath {
            pressedOnlySelected = (ip, startLocation)
        } else if hadSeveralSelected, let ip = clickedIndexPath {
            pressedAmongSeveral = (ip, startLocation)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if let start = pressedOnlySelected?.location,
           hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= 4 {
            pressedOnlySelected = nil
        }
        super.mouseDragged(with: event)
    }

    /// Several photos gather into a small pile under the pointer. The system adds the count.
    override func beginDraggingSession(with items: [NSDraggingItem], event: NSEvent, source: any NSDraggingSource) -> NSDraggingSession {
        guard items.count > 1 else {
            let session = super.beginDraggingSession(with: items, event: event, source: source)
            // Let go, it is back in the grid at once instead of flying there
            session.animatesToStartingPositionsOnCancelOrFail = false
            return session
        }
        SharingHelper.prepareToDragTogether(items)
        let pointer = convert(event.locationInWindow, from: nil)
        func distance(_ index: Int) -> CGFloat {
            let frame = items[index].draggingFrame
            return frame.contains(pointer) ? -1 : hypot(frame.midX - pointer.x, frame.midY - pointer.y)
        }
        let shown = items.indices
            .filter { items[$0].draggingFrame.intersects(visibleRect) }
            .sorted { distance($0) < distance($1) }
            .prefix(DragCard.limit)
        let photos = visibleItems().compactMap { $0 as? PhotoGridItem }
        let cards = Dictionary(uniqueKeysWithValues: shown.compactMap { index -> (Int, DragCard)? in
            let frame = items[index].draggingFrame
            // Not by point, since the dragged photos are already hidden here
            guard let photo = photos.first(where: { $0.view.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) }),
                  let card = DragCard(photo.shownImage, tile: frame, pointer: pointer) else { return nil }
            return (index, card)
        })
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for (index, item) in items.enumerated() {
            if let card = cards[index] {
                card.show(in: item, frame: reduceMotion ? card.piled : card.tile)
            } else {
                item.imageComponentsProvider = nil
            }
        }

        let session = super.beginDraggingSession(with: items, event: event, source: source)
        session.draggingFormation = .pile
        if let pressed = shown.first { session.draggingLeaderIndex = pressed }
        // Let go, they are back in the grid at once instead of flying there
        session.animatesToStartingPositionsOnCancelOrFail = false
        if !reduceMotion {
            // Shrinks the photos while they gather. Done right here, before the drag is under way, they would vanish.
            DispatchQueue.main.async {
                session.enumerateDraggingItems(options: [], for: self, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, index, _ in
                    if let card = cards[index] { card.show(in: item, frame: card.piled) }
                }
            }
        }
        return session
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if let (indexPath, start) = pressedOnlySelected {
            pressedOnlySelected = nil
            if hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) < 4,
               selectionIndexPaths.contains(indexPath) {
                deselectItems(at: [indexPath])
                onToggleDeselectItem?(indexPath)
            }
        }
        guard let (indexPath, start) = pressedAmongSeveral else { return }
        pressedAmongSeveral = nil
        if hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) < 4 { onSelectOnly?(indexPath) }
    }

    /// Follows the mouse until it is released. Moving it selects everything the drawn rectangle touches,
    /// also when the drag starts on a photo.
    private func trackModifiedClick(from event: NSEvent, at start: NSPoint, flags: NSEvent.ModifierFlags) {
        guard let window else { return }
        window.makeFirstResponder(self)
        let clicked = indexPathForItem(at: start)
        var marquee: NSView?
        var lastDrag = event
        defer {
            NSEvent.stopPeriodicEvents()
            marquee?.removeFromSuperview()
        }

        func area() -> NSRect {
            let point = convert(lastDrag.locationInWindow, from: nil)
            return NSRect(x: min(start.x, point.x), y: min(start.y, point.y), width: abs(point.x - start.x), height: abs(point.y - start.y))
        }
        while let next = window.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp, .periodic], until: .distantFuture, inMode: .eventTracking, dequeue: true
        ) {
            if next.type == .leftMouseUp { break }
            if next.type == .leftMouseDragged { lastDrag = next }
            if marquee == nil {
                let travel = hypot(lastDrag.locationInWindow.x - event.locationInWindow.x, lastDrag.locationInWindow.y - event.locationInWindow.y)
                guard travel >= 4 else { continue }
                let view = MarqueeView(frame: .zero)
                addSubview(view)
                marquee = view
                // Keeps scrolling while the pointer rests past the top or bottom edge
                NSEvent.startPeriodicEvents(afterDelay: 0.05, withPeriod: 0.02)
            }
            let didScroll = autoscroll(with: lastDrag)
            guard next.type == .leftMouseDragged || didScroll else { continue }
            let selected = area()
            marquee?.frame = selected
            onSelectArea?(selected, flags, false)
        }
        if marquee != nil {
            onSelectArea?(area(), flags, true)
        } else if let clicked {
            onModifiedClick?(clicked, flags)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        if let indexPath = indexPathForItem(at: point) {
            if !selectionIndexPaths.contains(indexPath) {
                // Selecting it directly wouldn't tell the page, which would then act on nothing
                onSelectOnly?(indexPath)
                return contextMenuProvider?([indexPath])
            }
            return contextMenuProvider?(Array(selectionIndexPaths))
        }
        return nil
    }

    override func keyDown(with event: NSEvent) {
        stackToggle = nil
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        switch event.keyCode {
        case 49: // Space
            onOpenSelection?()
        case 53: // Esc
            onEscapePressed?()
        case 51, 117: // Delete / Forward Delete
            onDeleteSelection?()
        default:
            if flags.contains(.command) && chars == "c" {
                onCopySelection?()
            } else if !flags.contains(.command) && chars == "f" {
                onToggleFavorite?()
            } else {
                super.keyDown(with: event)
            }
        }
    }

    @objc func copy(_ sender: Any?) {
        onCopySelection?()
    }
}

/// One photo in the pile that is dragged when several are selected.
struct DragCard: Sendable {
    /// More would only be hidden behind these.
    static let limit = 6
    private static let maxSide: CGFloat = 112

    let image: CGImage
    /// Where the photo is in the grid.
    let tile: NSRect
    /// Its smaller size in the pile, around the pointer.
    let piled: NSRect

    @MainActor
    init?(_ photo: CGImage?, tile: NSRect, pointer: NSPoint) {
        guard let photo, tile.width > 0, tile.height > 0 else { return nil }
        self.tile = tile
        let shrink = min(1, Self.maxSide / max(tile.width, tile.height))
        let size = NSSize(width: tile.width * shrink, height: tile.height * shrink)
        piled = NSRect(x: pointer.x - size.width / 2, y: pointer.y - size.height / 2, width: size.width, height: size.height)

        // Drawn at twice the pile's size, which also looks fine during the short way from a larger tile
        let pixels = NSSize(width: (size.width * 2).rounded(), height: (size.height * 2).rounded())
        guard let context = CGContext(
            data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: pixels), cornerWidth: 16, cornerHeight: 16, transform: nil))
        context.clip()
        let fill = max(pixels.width / CGFloat(photo.width), pixels.height / CGFloat(photo.height))
        let drawn = CGSize(width: CGFloat(photo.width) * fill, height: CGFloat(photo.height) * fill)
        context.draw(photo, in: CGRect(
            x: (pixels.width - drawn.width) / 2, y: (pixels.height - drawn.height) / 2, width: drawn.width, height: drawn.height
        ))
        guard let image = context.makeImage() else { return nil }
        self.image = image
    }

    /// AppKit may ask for the picture from any thread.
    nonisolated func show(in item: NSDraggingItem, frame: NSRect) {
        let image = image
        item.draggingFrame = frame
        item.imageComponentsProvider = {
            let component = NSDraggingImageComponent(key: .icon)
            component.contents = image
            component.frame = NSRect(origin: .zero, size: frame.size)
            return [component]
        }
    }
}

/// The rectangle drawn while dragging over photos to select them.
private final class MarqueeView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.zPosition = 1000
        layer?.borderWidth = 1
        layer?.cornerRadius = 2
        layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.8).cgColor
        layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.15).cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - SwiftUI NSViewRepresentable Wrapper

struct PhotoGridCollectionView: NSViewRepresentable {
    let assets: [AssetRecord]
    let groupByMonth: Bool
    let targetRowHeight: CGFloat
    var matchAspect: Bool = true
    var targetColumns: Int? = nil
    let stackCounts: [String: Int]
    let expandedStackIds: Set<String>
    let imageCache: ImageCacheManager
    let apiClient: ImmichAPIClient
    let bridge: GridGeometryBridge
    @Binding var selectedAssetIds: Set<String>
    let isTrashMode: Bool
    let onOpenAsset: (AssetRecord, CGRect?) -> Void
    let onToggleStack: (String) -> Void
    let onToggleFavorite: ([AssetRecord]) -> Void
    let onDeleteOrTrash: ([String]) -> Void
    let onRestore: ([String]) -> Void
    let onCopyAssets: ([AssetRecord]) -> Void
    let onShareAssets: ([AssetRecord], NSView?) -> Void
    let onDownloadOriginal: (AssetRecord) -> Void
    let onAddToAlbum: ([String]) -> Void
    let onTagAssets: ([String]) -> Void
    let onScrollChanged: (CGFloat, CGFloat, CGFloat, Bool) -> Void
    let onLayoutUpdated: (JustifiedGridLayoutResult) -> Void
    var dragExportProvider: (@MainActor (AssetRecord) -> NSFilePromiseProvider?)?
    /// Set only inside an album the user can edit; adds "Set as Album Cover" to the context menu.
    var onSetAlbumCover: ((String) -> Void)? = nil
    /// Adds the "Move to" submenu when set.
    var onMoveTo: ((AssetDestination, [String]) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> PhotoGridHostView {
        let hostView = PhotoGridHostView(frame: .zero)
        let scrollView = ScrollerlessScrollView(frame: .zero)
        scrollView.verticalScroller = HiddenScroller()
        scrollView.horizontalScroller = HiddenScroller()
        scrollView.scrollerStyle = .legacy
        scrollView.hasVerticalScroller = false // Replaced exclusively by DateScrollbarOverlay
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = false
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let layout = JustifiedCollectionViewLayout()
        let collectionView = ImmichCollectionView(frame: .zero)
        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.clear]
        collectionView.dataSource = context.coordinator
        collectionView.delegate = context.coordinator
        collectionView.register(PhotoGridItem.self, forItemWithIdentifier: PhotoGridItem.identifier)
        collectionView.register(
            PhotoGridHeaderView.self,
            forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
            withIdentifier: PhotoGridHeaderView.identifier
        )
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: false)

        let coord = context.coordinator
        collectionView.onDoubleClickItem = { [weak coord] indexPath in
            coord?.openAsset(at: indexPath)
        }
        collectionView.onToggleDeselectItem = { [weak coord] _ in
            if let cv = coord?.collectionView {
                coord?.syncSelectionAfterToggle(cv)
            }
        }
        collectionView.onModifiedClick = { [weak coord] indexPath, flags in
            coord?.selectWithModifiers(indexPath, flags: flags)
        }
        collectionView.onSelectArea = { [weak coord] area, flags, isFinished in
            coord?.selectArea(area, flags: flags, isFinished: isFinished)
        }
        collectionView.onSelectOnly = { [weak coord] indexPath in
            coord?.selectOnly(indexPath)
        }
        collectionView.onOpenSelection = { [weak coord] in
            coord?.openFirstSelected()
        }
        collectionView.onToggleStack = { [weak coord] stackId in
            coord?.parent.onToggleStack(stackId)
        }
        collectionView.onToggleFavorite = { [weak coord] in
            coord?.triggerFavoriteSelected()
        }
        collectionView.onDeleteSelection = { [weak coord] in
            coord?.triggerDeleteSelected()
        }
        collectionView.onCopySelection = { [weak coord] in
            coord?.triggerCopySelected()
        }
        collectionView.onEscapePressed = { [weak coord] in
            coord?.clearSelection()
        }
        collectionView.contextMenuProvider = { [weak coord] indexPaths in
            coord?.buildContextMenu(for: indexPaths)
        }

        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.verticalScroller?.isHidden = true
        scrollView.horizontalScroller?.isHidden = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        hostView.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: hostView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: hostView.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: hostView.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: hostView.bottomAnchor)
        ])

        coord.hostView = hostView
        coord.scrollView = scrollView
        coord.collectionView = collectionView
        coord.layout = layout
        hostView.onLayout = { [weak coord] in
            coord?.handleWidthResizeSmoothly()
        }
        coord.observeScrollAndResize()
        coord.bindBridge(bridge)

        return hostView
    }

    func updateNSView(_ nsView: PhotoGridHostView, context: Context) {
        let coord = context.coordinator
        coord.parent = self
        coord.bindBridge(bridge)
        coord.syncDataIfNeeded()
        coord.syncSelectionFromSwiftUI()
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        var parent: PhotoGridCollectionView
        weak var hostView: PhotoGridHostView?
        weak var scrollView: ScrollerlessScrollView?
        weak var collectionView: ImmichCollectionView?
        weak var layout: JustifiedCollectionViewLayout?

        private var currentLayout: JustifiedGridLayoutResult = .empty
        /// What the layout was made from.
        private var shownAssets: [AssetRecord] = []
        private var isWaitingForWidth = false
        private var shownStackCounts: [String: Int] = [:]
        private var shownExpandedStacks: Set<String> = []
        private var lastWidth: CGFloat = 0
        private var lastRowHeight: CGFloat = 0
        private var lastGroupByMonth: Bool = true
        private var lastMatchAspect: Bool = true
        private var lastTargetColumns: Int? = nil
        private var lastSelectedIds: Set<String> = []
        private var hiddenHeroAssetId: String?
        private var isUpdatingSelection = false
        private var gridSelection = GridSelection()
        /// The selection before the drag that is selecting an area.
        private var areaBase: Set<String>?
        private var scrollIdleTask: Task<Void, Never>?
        private var resizeMetricsTask: Task<Void, Never>?
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        init(parent: PhotoGridCollectionView) {
            self.parent = parent
        }

        deinit {
            let nc = NotificationCenter.default
            for obs in observers {
                nc.removeObserver(obs)
            }
        }

        func observeScrollAndResize() {
            guard let scrollView else { return }
            let nc = NotificationCenter.default
            let boundsObs = nc.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.handleScrollChange()
                }
            }
            let frameObs = nc.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleWidthResizeSmoothly() }
            }
            scrollView.postsFrameChangedNotifications = true
            observers = [boundsObs, frameObs]
        }

        func bindBridge(_ bridge: GridGeometryBridge) {
            bridge.hostView = hostView
            bridge.rectProvider = { [weak self] assetId, includeSelectionZoom in
                self?.rectInHostView(for: assetId, includeSelectionZoom: includeSelectionZoom)
            }
            bridge.scrollProvider = { [weak self] assetId in
                self?.scrollAssetIntoViewIfNeeded(assetId)
            }
            bridge.jumpToYProvider = { [weak self] y in
                self?.jumpToScrollY(y)
            }
            bridge.scrollYProvider = { [weak self] in
                self?.scrollView?.contentView.bounds.minY
            }
            bridge.selectAllProvider = { [weak self] in
                self?.collectionView?.selectAll(nil)
            }
            bridge.hiddenAssetProvider = { [weak self] assetId in
                self?.setHiddenHeroAsset(assetId)
            }
            bridge.dimmedAssetsProvider = { [weak self, weak bridge] in
                guard let self, let bridge, let collectionView else { return }
                for case let item as PhotoGridItem in collectionView.visibleItems() {
                    item.setDimmed(item.assetId.map(bridge.dimmedAssetIds.contains) ?? false, animated: true)
                }
            }
            bridge.thumbnailProvider = { [weak self] asset in
                self?.tile(of: asset.id)?.thumbnail(of: asset)
            }
            bridge.stopgapProvider = { [weak self] asset, image in
                self?.tile(of: asset.id)?.showUntilLoaded(image)
            }
            bridge.suppressMomentumProvider = { [weak self] in
                self?.scrollView?.suppressCurrentMomentumTail()
            }
        }

        private func tile(of assetId: String) -> PhotoGridItem? {
            currentLayout.assetIndexPaths[assetId].flatMap { collectionView?.item(at: $0) as? PhotoGridItem }
        }

        private func setHiddenHeroAsset(_ assetId: String?) {
            hiddenHeroAssetId = assetId
            guard let collectionView else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for item in collectionView.visibleItems() {
                if let photoItem = item as? PhotoGridItem {
                    photoItem.setHeroHidden(assetId != nil && photoItem.assetId == assetId)
                }
            }
            CATransaction.commit()
        }

        /// Lightweight resize path (e.g., while sidebar expands/collapses):
        /// Never calls `reloadData()` and debounces SwiftUI state callbacks so split-view animation stays 120fps jitter-free.
        func handleWidthResizeSmoothly() {
            guard let scrollView, let collectionView, let layout else { return }
            let width = scrollView.contentSize.width
            guard width > 40 else { return }
            if abs(width - lastWidth) <= 0.5 { return }

            // What SwiftUI passed while there was no room, or before the first load, isn't in the grid yet
            if isWaitingForWidth || (shownAssets.isEmpty && !parent.assets.isEmpty) {
                syncDataIfNeeded()
                return
            }

            lastWidth = width
            let result = JustifiedPhotoLayoutEngine.computeLayout(
                assets: shownAssets,
                containerWidth: width,
                targetRowHeight: parent.targetRowHeight,
                groupByMonth: parent.groupByMonth,
                matchAspect: parent.matchAspect,
                targetColumns: parent.targetColumns,
                selectedIds: parent.selectedAssetIds
            )
            currentLayout = result
            layout.selectedIds = parent.selectedAssetIds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layout.layoutResult = result
            collectionView.setFrameSize(layout.collectionViewContentSize)
            applyInitialScroll()
            CATransaction.commit()

            // Debounce SwiftUI overlay metric sync so SwiftUI does not re-render mid-sidebar-animation
            resizeMetricsTask?.cancel()
            resizeMetricsTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, let self else { return }
                self.parent.onLayoutUpdated(self.currentLayout)
                self.reportScrollMetrics(isScrolling: false)
            }
        }

        func syncDataIfNeeded() {
            let width = scrollView?.contentSize.width ?? hostView?.bounds.width ?? 0
            isWaitingForWidth = width <= 40
            guard !isWaitingForWidth else { return }

            // SwiftUI also comes here for updates that change nothing in the grid
            let stacksChanged = parent.expandedStackIds != shownExpandedStacks || parent.stackCounts != shownStackCounts
            let dataChanged = parent.groupByMonth != lastGroupByMonth || stacksChanged || !Self.looksSame(parent.assets, shownAssets)
            let layoutChanged = abs(width - lastWidth) > 1.5
                || abs(parent.targetRowHeight - lastRowHeight) > 0.5
                || parent.matchAspect != lastMatchAspect
                || parent.targetColumns != lastTargetColumns
            let selectionChanged = parent.selectedAssetIds != lastSelectedIds

            if dataChanged {
                recomputeLayout(
                    width: width,
                    reloadCells: true,
                    animated: false
                )
            } else if selectionChanged {
                let wasMulti = lastSelectedIds.count > 1
                let isMulti = parent.selectedAssetIds.count > 1
                lastSelectedIds = parent.selectedAssetIds
                // Only run layout reflow when entering/updating/exiting multi-select;
                // coordinate frame reflow and single-select zoom atomically inside one animation pass.
                if wasMulti || isMulti {
                    recomputeLayout(
                        width: width,
                        reloadCells: false,
                        animated: true,
                        syncSelectionIsSingle: !isMulti
                    )
                } else {
                    updateVisibleSelectionStyles(isSingleSelect: true, animated: true)
                }
            } else if layoutChanged {
                let shouldAnimate = (parent.matchAspect != lastMatchAspect) || (parent.targetColumns != lastTargetColumns)
                recomputeLayout(
                    width: width,
                    reloadCells: false,
                    animated: shouldAnimate
                )
            }
        }

        private func recomputeLayout(
            width: CGFloat,
            reloadCells: Bool,
            animated: Bool,
            syncSelectionIsSingle: Bool? = nil
        ) {
            guard let collectionView, let layout else { return }
            shownAssets = parent.assets
            shownStackCounts = parent.stackCounts
            shownExpandedStacks = parent.expandedStackIds
            lastWidth = width
            lastRowHeight = parent.targetRowHeight
            lastGroupByMonth = parent.groupByMonth
            lastMatchAspect = parent.matchAspect
            lastTargetColumns = parent.targetColumns
            lastSelectedIds = parent.selectedAssetIds

            let result = JustifiedPhotoLayoutEngine.computeLayout(
                assets: parent.assets,
                containerWidth: width,
                targetRowHeight: parent.targetRowHeight,
                groupByMonth: parent.groupByMonth,
                matchAspect: parent.matchAspect,
                targetColumns: parent.targetColumns,
                selectedIds: parent.selectedAssetIds
            )
            let changes = reloadCells ? GridChanges(from: currentLayout, to: result) : nil
            let anchor = reloadCells && parent.bridge.initialScrollY == nil ? scrollAnchor(staying: result) : nil
            currentLayout = result
            layout.selectedIds = parent.selectedAssetIds

            if reloadCells {
                if let changes, collectionView.window != nil, parent.bridge.initialScrollY == nil {
                    apply(changes, result, anchor: anchor, to: collectionView, layout)
                } else {
                    layout.layoutResult = result
                    collectionView.setFrameSize(layout.collectionViewContentSize)
                    applyInitialScroll()
                    if let anchor { restore(anchor, in: result) }
                    collectionView.reloadData()
                    collectionView.layoutSubtreeIfNeeded()
                }
                syncSelectionFromSwiftUI()
            } else if animated {
                // Pre-sync each visible item's single-select mode flag BEFORE layoutSubtreeIfNeeded()
                // so PhotoTileView.layout() and NSAnimationContext animate the frame + 1.09x expansion
                // in one single atomic pass (zero shrink -> expand -> shrink glitch).
                if let isSingle = syncSelectionIsSingle {
                    for item in collectionView.visibleItems() {
                        if let photoItem = item as? PhotoGridItem {
                            let isSel = photoItem.assetId.map { parent.selectedAssetIds.contains($0) } ?? photoItem.isSelected
                            photoItem.prepareSelectionFlags(isSingleSelect: isSingle, selectedOverride: isSel)
                        }
                    }
                }
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    ctx.allowsImplicitAnimation = true
                    layout.layoutResult = result
                    collectionView.setFrameSize(layout.collectionViewContentSize)
                    collectionView.layoutSubtreeIfNeeded()
                    if let isSingle = syncSelectionIsSingle {
                        for item in collectionView.visibleItems() {
                            if let photoItem = item as? PhotoGridItem {
                                let isSel = photoItem.assetId.map { parent.selectedAssetIds.contains($0) } ?? photoItem.isSelected
                                photoItem.applySelectionInsideActiveAnimation(isSingleSelect: isSingle, selectedOverride: isSel)
                            }
                        }
                    }
                }
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layout.layoutResult = result
                collectionView.setFrameSize(layout.collectionViewContentSize)
                CATransaction.commit()
            }

            let captured = result
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.parent.onLayoutUpdated(captured)
                self.reportScrollMetrics(isScrolling: false)
            }
        }

        /// Moves, adds and removes only what is different, so the other tiles keep their pictures and what they are playing.
        private func apply(_ changes: GridChanges, _ result: JustifiedGridLayoutResult, anchor: ScrollAnchor?, to collectionView: NSCollectionView, _ layout: JustifiedCollectionViewLayout) {
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            NSAnimationContext.current.allowsImplicitAnimation = false
            CATransaction.setDisableActions(true)
            if changes.isEmpty {
                layout.layoutResult = result
                collectionView.setFrameSize(layout.collectionViewContentSize)
            } else {
                collectionView.performBatchUpdates {
                    layout.layoutResult = result
                    if !changes.removedSections.isEmpty { collectionView.deleteSections(changes.removedSections) }
                    if !changes.removed.isEmpty { collectionView.deleteItems(at: changes.removed) }
                    if !changes.addedSections.isEmpty { collectionView.insertSections(changes.addedSections) }
                    if !changes.added.isEmpty { collectionView.insertItems(at: changes.added) }
                }
                collectionView.setFrameSize(layout.collectionViewContentSize)
            }
            if let anchor { restore(anchor, in: result) }
            collectionView.layoutSubtreeIfNeeded()
            for path in collectionView.indexPathsForVisibleItems() {
                guard let item = collectionView.item(at: path) as? PhotoGridItem, let asset = result.asset(at: path) else { continue }
                if !item.shows(asset, stackCount: stackCount(of: asset), isStackExpanded: isExpanded(asset)) { configure(item, at: path) }
            }
            for path in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: NSCollectionView.elementKindSectionHeader) {
                guard let header = collectionView.supplementaryView(forElementKind: NSCollectionView.elementKindSectionHeader, at: path) as? PhotoGridHeaderView,
                      result.sections.indices.contains(path.section) else { continue }
                header.configure(title: result.sections[path.section].title, count: result.sections[path.section].items.count)
            }
            NSAnimationContext.endGrouping()
        }

        private struct ScrollAnchor {
            let id: String
            /// From the photo's top to the top of what is visible.
            let offset: CGFloat
        }

        /// The first photo in view that keeps its place in time, so what comes or goes above it doesn't move what is being
        /// looked at. None at the very top, where new photos should show up.
        private func scrollAnchor(staying result: JustifiedGridLayoutResult) -> ScrollAnchor? {
            guard let collectionView, let y = scrollView?.contentView.bounds.minY, y > 1 else { return nil }
            return collectionView.indexPathsForVisibleItems().compactMap { path -> (id: String, frame: CGRect)? in
                guard let old = currentLayout.asset(at: path), let frame = currentLayout.frame(for: path), frame.maxY > y,
                      let new = result.assetIndexPaths[old.id].flatMap(result.asset), new.localDateTime == old.localDateTime else { return nil }
                return (old.id, frame)
            }
            .min { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
            .map { ScrollAnchor(id: $0.id, offset: y - $0.frame.minY) }
        }

        private func restore(_ anchor: ScrollAnchor, in result: JustifiedGridLayoutResult) {
            guard let scrollView, let frame = result.assetIndexPaths[anchor.id].flatMap(result.frame) else { return }
            let y = min(max(0, frame.minY + anchor.offset), max(0, result.totalHeight - scrollView.contentSize.height))
            guard abs(y - scrollView.contentView.bounds.minY) > 0.5 else { return }
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        /// Whether the grid would look the same. Unchanged text is compared by address, so this is quick.
        private static func looksSame(_ a: [AssetRecord], _ b: [AssetRecord]) -> Bool {
            a.count == b.count && a.indices.allSatisfy { looksSame(a[$0], b[$0]) }
        }

        fileprivate static func looksSame(_ a: AssetRecord, _ b: AssetRecord) -> Bool {
            a.id == b.id && a.isFavorite == b.isFavorite && a.thumbhash == b.thumbhash && a.width == b.width && a.height == b.height
                && a.localDateTime == b.localDateTime && a.stackId == b.stackId && a.type == b.type && a.duration == b.duration
                && a.livePhotoVideoId == b.livePhotoVideoId && a.visibility == b.visibility && a.originalFileName == b.originalFileName
        }

        private func stackCount(of asset: AssetRecord) -> Int { asset.stackId.flatMap { parent.stackCounts[$0] } ?? 0 }
        private func isExpanded(_ asset: AssetRecord) -> Bool { asset.stackId.map(parent.expandedStackIds.contains) ?? false }

        private func handleScrollChange() {
            reportScrollMetrics(isScrolling: true)
            scrollIdleTask?.cancel()
            scrollIdleTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled else { return }
                self?.reportScrollMetrics(isScrolling: false)
            }
        }

        private func reportScrollMetrics(isScrolling: Bool) {
            guard let scrollView else { return }
            let y = scrollView.contentView.bounds.origin.y
            let vp = scrollView.contentSize.height
            parent.onScrollChanged(y, currentLayout.totalHeight, vp, isScrolling)
        }

        /// Shows the same place as before the window was closed.
        private func applyInitialScroll() {
            guard let y = parent.bridge.initialScrollY, let scrollView else { return }
            let maxY = max(0, currentLayout.totalHeight - scrollView.contentSize.height)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(y, maxY)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            parent.bridge.didApplyInitialScroll = true
        }

        private func jumpToScrollY(_ y: CGFloat) {
            guard let scrollView else { return }
            let maxY = max(0, currentLayout.totalHeight - scrollView.contentSize.height)
            let clamped = min(max(y, 0), maxY)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            reportScrollMetrics(isScrolling: true)
        }

        /// Returns the exact on-screen visual rect of the tile in `hostView` coordinates,
        /// accounting for single-selection 1.12x centered expansion & edge clamping so hero open/close matches 1:1.
        private func rectInHostView(for assetId: String, includeSelectionZoom: Bool = true) -> CGRect? {
            guard let hostView, let collectionView,
                  collectionView.window != nil,
                  let indexPath = currentLayout.assetIndexPaths[assetId],
                  var frame = currentLayout.frame(for: indexPath) else {
                return nil
            }
            if includeSelectionZoom && parent.selectedAssetIds.count == 1 && parent.selectedAssetIds.contains(assetId) {
                let scale: CGFloat = 1.09
                let extraHalfW = frame.width * (scale - 1.0) / 2.0
                let extraHalfH = frame.height * (scale - 1.0) / 2.0
                var edgeShiftX: CGFloat = 0
                let contentW = collectionView.bounds.width
                if contentW > 0 {
                    if frame.minX - extraHalfW < 4 {
                        edgeShiftX = 4 - (frame.minX - extraHalfW)
                    } else if frame.maxX + extraHalfW > contentW - 4 {
                        edgeShiftX = (contentW - 4) - (frame.maxX + extraHalfW)
                    }
                }
                frame = CGRect(
                    x: frame.minX - extraHalfW + edgeShiftX,
                    y: frame.minY - extraHalfH,
                    width: frame.width * scale,
                    height: frame.height * scale
                )
            }
            // Convert directly into the HeroMediaViewerOverlay coordinate anchor when available
            // so grids nested below headers (Albums, Search, People, Tags, Trash, Locked Folder) align to 0.0pt.
            if let overlayView = parent.bridge.overlayContainerView,
               overlayView.window != nil,
               overlayView.window === collectionView.window {
                return collectionView.convert(frame, to: overlayView)
            }
            return collectionView.convert(frame, to: hostView)
        }

        private func scrollAssetIntoViewIfNeeded(_ assetId: String) {
            guard let collectionView, let scrollView,
                  let indexPath = currentLayout.assetIndexPaths[assetId],
                  let frame = currentLayout.frame(for: indexPath) else {
                return
            }
            let visible = collectionView.visibleRect
            if !visible.contains(frame) {
                let targetY = max(0, frame.midY - scrollView.contentSize.height / 2)
                let maxY = max(0, currentLayout.totalHeight - scrollView.contentSize.height)
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(targetY, maxY)))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                collectionView.layoutSubtreeIfNeeded()
            }
        }

        func syncSelectionFromSwiftUI() {
            guard let collectionView, !isUpdatingSelection else { return }
            let desired = Set(parent.selectedAssetIds.compactMap { currentLayout.assetIndexPaths[$0] })
            if collectionView.selectionIndexPaths != desired {
                isUpdatingSelection = true
                collectionView.selectionIndexPaths = desired
                isUpdatingSelection = false
            }
        }

        // MARK: - DataSource

        func numberOfSections(in collectionView: NSCollectionView) -> Int {
            currentLayout.sections.count
        }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            guard currentLayout.sections.indices.contains(section) else { return 0 }
            return currentLayout.sections[section].items.count
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: PhotoGridItem.identifier, for: indexPath)
            if let photoItem = item as? PhotoGridItem { configure(photoItem, at: indexPath) }
            return item
        }

        private func configure(_ photoItem: PhotoGridItem, at indexPath: IndexPath) {
            guard let collectionView, let asset = currentLayout.asset(at: indexPath), let frame = currentLayout.frame(for: indexPath) else { return }

            let scale = collectionView.window?.backingScaleFactor ?? 2.0
            let maxDim = Int((max(frame.width, frame.height) * scale).rounded())
            let bucketedSize = max(128, ((maxDim + 63) / 64) * 64)

            photoItem.isSingleSelectMode = (parent.selectedAssetIds.count <= 1)
            let selectedMonths = selectedMonthKeys()
            photoItem.isDimmedInMonth = selectedMonths.contains(asset.monthKey) && !parent.selectedAssetIds.contains(asset.id)
            photoItem.onStackToggle = { [weak self] stackId in
                self?.collectionView?.stackBadgeClicked(stackId)
            }
            photoItem.configure(
                asset: asset,
                stackCount: stackCount(of: asset),
                isStackExpanded: isExpanded(asset),
                imageCache: parent.imageCache,
                apiClient: parent.apiClient,
                targetPixelSize: min(bucketedSize, 900),
                // When the window comes back, the photos are there at once
                showsThumbnailAtOnce: parent.bridge.initialScrollY != nil
            )
            photoItem.setHeroHidden(hiddenHeroAssetId != nil && hiddenHeroAssetId == asset.id)
            photoItem.setDimmed(parent.bridge.dimmedAssetIds.contains(asset.id), animated: false)
        }

        func collectionView(
            _ collectionView: NSCollectionView,
            viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
            at indexPath: IndexPath
        ) -> NSView {
            let view = collectionView.makeSupplementaryView(
                ofKind: kind,
                withIdentifier: PhotoGridHeaderView.identifier,
                for: indexPath
            )
            if let header = view as? PhotoGridHeaderView, currentLayout.sections.indices.contains(indexPath.section) {
                let sec = currentLayout.sections[indexPath.section]
                header.configure(title: sec.title, count: sec.items.count)
            }
            return view
        }

        // MARK: - Delegate (Cancellation, Selection, Drag-Out)

        func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
            (item as? PhotoGridItem)?.cancelPendingWork()
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            pushSelectionToSwiftUI(collectionView)
        }

        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
            pushSelectionToSwiftUI(collectionView)
        }

        private func selectedMonthKeys() -> Set<String> {
            guard !parent.selectedAssetIds.isEmpty else { return [] }
            var months = Set<String>()
            for id in parent.selectedAssetIds {
                if let ip = currentLayout.assetIndexPaths[id],
                   let asset = currentLayout.asset(at: ip) {
                    months.insert(asset.monthKey)
                }
            }
            return months
        }

        private func updateVisibleSelectionStyles(isSingleSelect: Bool, animated: Bool) {
            guard let collectionView else { return }
            for item in collectionView.visibleItems() {
                if let photoItem = item as? PhotoGridItem {
                    let isSel = photoItem.assetId.map { parent.selectedAssetIds.contains($0) } ?? photoItem.isSelected
                    photoItem.updateSelectionVisuals(isSingleSelect: isSingleSelect, selectedOverride: isSel, animated: animated)
                }
            }
        }

        func syncSelectionAfterToggle(_ collectionView: NSCollectionView) {
            pushSelectionToSwiftUI(collectionView)
        }

        // MARK: Selecting with Shift and Command

        func selectWithModifiers(_ indexPath: IndexPath, flags: NSEvent.ModifierFlags) {
            guard let id = currentLayout.asset(at: indexPath)?.id else { return }
            let selected = parent.selectedAssetIds
            setSelection(
                flags.contains(.shift)
                    ? gridSelection.extend(
                        to: id, in: selected, items: currentLayout.sections.flatMap(\.items), sameTypeOnly: flags.contains(.command)
                    )
                    : gridSelection.toggle(id, in: selected)
            )
        }

        func selectOnly(_ indexPath: IndexPath) {
            guard let id = currentLayout.asset(at: indexPath)?.id, parent.selectedAssetIds != [id] else { return }
            setSelection([id])
        }

        /// Shift adds what the area touches, Command switches it on or off, and both together add
        /// only the type of the first selected item. Photos make room for the new selection once
        /// the drag is over, so they don't move away under the pointer.
        func selectArea(_ area: NSRect, flags: NSEvent.ModifierFlags, isFinished: Bool) {
            guard let layout else { return }
            let base = areaBase ?? parent.selectedAssetIds
            areaBase = isFinished ? nil : base
            var touched = layout.layoutAttributesForElements(in: area)
                .filter { $0.representedElementCategory == .item && $0.frame.intersects(area) }
                .compactMap { $0.indexPath.flatMap { currentLayout.asset(at: $0) } }
            if flags.isSuperset(of: [.shift, .command]) {
                let first = currentLayout.sections.lazy.flatMap(\.items).first { base.contains($0.id) } ?? touched.first
                touched.removeAll { $0.isVideo != first?.isVideo }
            }
            let ids = Set(touched.map(\.id))
            let selected = flags.contains(.shift) ? base.union(ids) : base.symmetricDifference(ids)
            if isFinished {
                setSelection(selected, previousCount: base.count)
            } else if selected != parent.selectedAssetIds {
                setSelection(selected, movesPhotos: false)
            }
        }

        private func setSelection(_ ids: Set<String>, previousCount: Int? = nil, movesPhotos: Bool = true) {
            guard let collectionView else { return }
            let indexPaths = Set(ids.compactMap { currentLayout.assetIndexPaths[$0] })
            // Photos prepared outside the visible area may still expect to be the only one selected
            for indexPath in indexPaths {
                (collectionView.item(at: indexPath) as? PhotoGridItem)?.isSingleSelectMode = ids.count <= 1
            }
            isUpdatingSelection = true
            collectionView.selectionIndexPaths = indexPaths
            isUpdatingSelection = false
            pushSelectionToSwiftUI(collectionView, previousCount: previousCount, movesPhotos: movesPhotos)
        }

        private func pushSelectionToSwiftUI(_ collectionView: NSCollectionView, previousCount: Int? = nil, movesPhotos: Bool = true) {
            guard !isUpdatingSelection else { return }
            isUpdatingSelection = true
            let prevCount = max(previousCount ?? 0, lastSelectedIds.count)
            let ids = Set(collectionView.selectionIndexPaths.compactMap { currentLayout.asset(at: $0)?.id })
            parent.selectedAssetIds = ids
            lastSelectedIds = ids
            isUpdatingSelection = false

            let isMulti = ids.count > 1
            let wasMulti = prevCount > 1

            if movesPhotos, isMulti || wasMulti {
                let width = scrollView?.contentSize.width ?? lastWidth
                if width > 40 {
                    recomputeLayout(
                        width: width,
                        reloadCells: false,
                        animated: true,
                        syncSelectionIsSingle: !isMulti
                    )
                    return
                }
            }
            updateVisibleSelectionStyles(isSingleSelect: !isMulti, animated: true)
        }

        func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool {
            parent.dragExportProvider != nil && !indexPaths.isEmpty
        }

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
            guard let asset = currentLayout.asset(at: indexPath),
                  let provider = parent.dragExportProvider else {
                return nil
            }
            return provider(asset)
        }

        // MARK: - Actions & Context Menu

        func openAsset(at indexPath: IndexPath) {
            guard let asset = currentLayout.asset(at: indexPath) else { return }
            let rect = rectInHostView(for: asset.id)
            parent.onOpenAsset(asset, rect)
        }

        func openFirstSelected() {
            guard let first = collectionView?.selectionIndexPaths.sorted().first else { return }
            openAsset(at: first)
        }

        func clearSelection() {
            collectionView?.deselectAll(nil)
            parent.selectedAssetIds = []
        }

        func triggerFavoriteSelected() {
            let assets = selectedAssets()
            if !assets.isEmpty { parent.onToggleFavorite(assets) }
        }

        func triggerDeleteSelected() {
            let ids = Array(parent.selectedAssetIds)
            if !ids.isEmpty {
                if parent.isTrashMode {
                    parent.onDeleteOrTrash(ids)
                } else {
                    parent.onDeleteOrTrash(ids)
                }
            }
        }

        func triggerCopySelected() {
            let assets = selectedAssets()
            if !assets.isEmpty { parent.onCopyAssets(assets) }
        }

        private func selectedAssets() -> [AssetRecord] {
            let ids = parent.selectedAssetIds
            return parent.assets.filter { ids.contains($0.id) }
        }

        func buildContextMenu(for indexPaths: [IndexPath]) -> NSMenu? {
            let assets = indexPaths.compactMap { currentLayout.asset(at: $0) }
            guard !assets.isEmpty else { return nil }
            let ids = assets.map(\.id), access = parent.bridge.access
            let menu = NSMenu()

            if assets.count == 1, let single = assets.first {
                let openItem = NSMenuItem(title: "Open", action: #selector(menuOpen(_:)), keyEquivalent: " ")
                openItem.target = self
                openItem.representedObject = indexPaths.first
                menu.addItem(openItem)
                menu.addItem(.separator())

                if access.canDownload {
                    let downloadItem = NSMenuItem(title: "Download…", action: #selector(menuDownload(_:)), keyEquivalent: "")
                    downloadItem.target = self
                    downloadItem.representedObject = single
                    menu.addItem(downloadItem)
                }
            }

            if parent.isTrashMode {
                guard access.canDelete else { return menu }
                let restoreItem = NSMenuItem(title: "Restore", action: #selector(menuRestore(_:)), keyEquivalent: "")
                restoreItem.target = self
                restoreItem.representedObject = ids
                menu.addItem(restoreItem)

                let permDelete = NSMenuItem(title: "Delete Permanently", action: #selector(menuDelete(_:)), keyEquivalent: "")
                permDelete.target = self
                permDelete.representedObject = ids
                menu.addItem(permDelete)
                return menu
            }

            let allFav = assets.allSatisfy(\.isFavorite)
            let favItem = NSMenuItem(title: allFav ? "Remove from Favorites" : "Favorite", action: #selector(menuFavorite(_:)), keyEquivalent: "f")
            favItem.keyEquivalentModifierMask = []
            favItem.target = self
            favItem.representedObject = assets
            if access.canUpdate { menu.addItem(favItem) }

            let copyItem = NSMenuItem(title: assets.count == 1 ? "Copy" : "Copy \(assets.count) Items", action: #selector(menuCopy(_:)), keyEquivalent: "c")
            copyItem.keyEquivalentModifierMask = [.command]
            copyItem.target = self
            copyItem.representedObject = assets
            if access.canDownload { menu.addItem(copyItem) }

            let shareItem = NSMenuItem(title: "Share…", action: #selector(menuShare(_:)), keyEquivalent: "")
            shareItem.target = self
            shareItem.representedObject = assets
            if access.canDownload { menu.addItem(shareItem) }

            menu.addItem(.separator())

            let albumItem = NSMenuItem(title: "Add to Album…", action: #selector(menuAddToAlbum(_:)), keyEquivalent: "")
            albumItem.target = self
            albumItem.representedObject = ids
            if access.canAddToAlbums { menu.addItem(albumItem) }

            if parent.onSetAlbumCover != nil, assets.count == 1, let single = assets.first {
                let coverItem = NSMenuItem(title: "Set as Album Cover", action: #selector(menuSetAlbumCover(_:)), keyEquivalent: "")
                coverItem.target = self
                coverItem.representedObject = single.id
                menu.addItem(coverItem)
            }

            let tagItem = NSMenuItem(title: "Tags", action: #selector(menuTag(_:)), keyEquivalent: "")
            tagItem.target = self
            tagItem.representedObject = ids
            if access.canTag { menu.addItem(tagItem) }

            if parent.onMoveTo != nil {
                let submenu = NSMenu()
                for destination in AssetDestination.allCases
                where !assets.allSatisfy({ $0.visibility.lowercased() == destination.rawValue })
                    && (destination != .locked || access.canLock) {
                    let item = NSMenuItem(title: destination.title, action: #selector(menuMoveTo(_:)), keyEquivalent: "")
                    item.image = NSImage(systemSymbolName: destination.systemImage, accessibilityDescription: nil)
                    item.target = self
                    item.identifier = NSUserInterfaceItemIdentifier(destination.rawValue)
                    item.representedObject = ids
                    submenu.addItem(item)
                }
                let moveItem = NSMenuItem(title: "Move to", action: nil, keyEquivalent: "")
                moveItem.submenu = submenu
                menu.addItem(moveItem)
            }

            guard access.canDelete else { return menu }
            menu.addItem(.separator())

            let trashItem = NSMenuItem(title: "Move to Trash", action: #selector(menuDelete(_:)), keyEquivalent: "")
            trashItem.target = self
            trashItem.representedObject = ids
            menu.addItem(trashItem)
            return menu
        }

        @objc private func menuOpen(_ sender: NSMenuItem) {
            if let ip = sender.representedObject as? IndexPath { openAsset(at: ip) }
        }
        @objc private func menuDownload(_ sender: NSMenuItem) {
            if let asset = sender.representedObject as? AssetRecord { parent.onDownloadOriginal(asset) }
        }
        @objc private func menuFavorite(_ sender: NSMenuItem) {
            if let assets = sender.representedObject as? [AssetRecord] { parent.onToggleFavorite(assets) }
        }
        @objc private func menuCopy(_ sender: NSMenuItem) {
            if let assets = sender.representedObject as? [AssetRecord] { parent.onCopyAssets(assets) }
        }
        @objc private func menuShare(_ sender: NSMenuItem) {
            if let assets = sender.representedObject as? [AssetRecord] { parent.onShareAssets(assets, collectionView) }
        }
        @objc private func menuAddToAlbum(_ sender: NSMenuItem) {
            if let ids = sender.representedObject as? [String] { parent.onAddToAlbum(ids) }
        }
        @objc private func menuSetAlbumCover(_ sender: NSMenuItem) {
            if let id = sender.representedObject as? String { parent.onSetAlbumCover?(id) }
        }
        @objc private func menuMoveTo(_ sender: NSMenuItem) {
            if let ids = sender.representedObject as? [String],
               let destination = sender.identifier.flatMap({ AssetDestination(rawValue: $0.rawValue) }) {
                parent.onMoveTo?(destination, ids)
            }
        }
        @objc private func menuTag(_ sender: NSMenuItem) {
            if let ids = sender.representedObject as? [String] { parent.onTagAssets(ids) }
        }
        @objc private func menuRestore(_ sender: NSMenuItem) {
            if let ids = sender.representedObject as? [String] { parent.onRestore(ids) }
        }
        @objc private func menuDelete(_ sender: NSMenuItem) {
            if let ids = sender.representedObject as? [String] { parent.onDeleteOrTrash(ids) }
        }
    }
}
