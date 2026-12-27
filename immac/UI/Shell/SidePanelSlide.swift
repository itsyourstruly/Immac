import AppKit
import SwiftUI

/// The sidebar on the right, and the slide that brings it in while the one on the left moves out.
///
/// The window is laid out once, for how it will be. Everything is then moved back to where it was and slides into place as
/// finished pictures, which macOS does by itself. Laying the window out for every step would stutter.
@MainActor
final class SidePanelSlide {
    static let widths: ClosedRange<CGFloat> = 230...420
    static let animation = Animation.spring(duration: 0.34, bounce: 0)

    /// The photo keeps enough room for the buttons above it, also in a small window.
    private static let roomForButtons: CGFloat = 330

    /// How wide the panel is now.
    private(set) var width: CGFloat = 0
    private var wantedWidth: CGFloat = 0
    /// How much the left sidebar takes up, when it is opened next to the panel.
    private var leftWidth: CGFloat = 0
    private var onResize: ((_ width: CGFloat, _ isDone: Bool) -> Void)?
    private var panel: SidePanelView?
    private var isOpen = false
    private var updates: NSObjectProtocol?
    /// While a photo is open, the search field stays away also without the panel.
    private var isPhotoOpen = false
    private var searchUpdates: NSObjectProtocol?
    private var middleUpdates: NSKeyValueObservation?
    private var emptyMiddle: NSToolbarItem.Identifier?

    private static let searchWidth: CGFloat = 180
    private static let searchWidthId = "immac.searchWidth"
    private var settling: Task<Void, Never>?

    /// How wide the left sidebar is, and whether it shows. `view` is anything on the page next to it.
    static func leftSidebar(besides view: NSView) -> (width: CGFloat, isShown: Bool)? {
        guard let split = splitView(around: view), let sidebar = split.arrangedSubviews.first, split.arrangedSubviews.count > 1 else { return nil }
        return (sidebar.frame.width, !sidebar.isHidden && !split.isSubviewCollapsed(sidebar) && sidebar.frame.width > 0)
    }

    private static func splitView(around view: NSView) -> NSSplitView? {
        sequence(first: view, next: \.superview).compactMap { $0 as? NSSplitView }.last
    }

    /// Puts the panel in place, just outside the window, so that nothing is left to make once it moves.
    func prepare(_ content: some View, width: CGFloat, besides view: NSView, onResize: @escaping (_ width: CGFloat, _ isDone: Bool) -> Void) -> NSView? {
        guard let window = view.window, let frame = window.contentView?.superview else { return nil }
        settling?.cancel()
        wantedWidth = width
        guard panel == nil else { return panel }
        self.onResize = onResize
        let panel = SidePanelView(content: AnyView(content))
        panel.onDrag = { [weak self] width, isDone in
            guard let self, isOpen else { return }
            wantedWidth = width
            place()
            onResize(self.width, isDone)
        }
        panel.onWindowResize = { [weak self] in self?.fit() }
        self.panel = panel
        // Above the toolbar, so it covers the search field
        frame.addSubview(panel, positioned: .above, relativeTo: nil)
        place()
        panel.layoutSubtreeIfNeeded()
        return panel
    }

    /// `shift` is how far `change` moves the page to the left.
    func move(open: Bool, shift: CGFloat, besides view: NSView, isAnimated: Bool, change: () -> Void, onEnd: @escaping () -> Void) {
        guard let window = view.window else { return change() }
        let items = Self.toolbarViews(of: window)
        let before = items.map { Self.x(of: $0) }
        let button = Self.sidebarButton(of: window)
        // Without its sidebar the button has no place, and the toolbar would put it in a menu
        if shift > 0, let button, !button.isHidden {
            if isAnimated { Self.fadeAway(button, in: window) }
            button.isHidden = true
        } else if !open {
            button?.isHidden = false
        }
        let panelBefore = panel?.frame.minX ?? 0

        isOpen = open
        leftWidth = open && shift == 0 ? Self.leftSidebar(besides: view).map { $0.isShown ? $0.width : 0 } ?? 0 : 0
        place()
        change()
        window.contentView?.layoutSubtreeIfNeeded()
        // The toolbar follows the left sidebar's edge, but only when it is laid out the next time
        var bar = items.first
        while let view = bar, view !== window.contentView?.superview {
            view.needsLayout = true
            bar = view.superview
        }
        window.layoutIfNeeded()
        place()

        if isAnimated {
            if let split = Self.splitView(around: view) { Self.slide(split, from: shift) }
            if let panel { Self.slide(panel, from: panelBefore - panel.frame.minX) }
            let buttonView = button?.view.flatMap { Self.toolbarView(around: $0, in: window) }
            if !open, shift < 0, let buttonView { Self.fade(buttonView, from: 0) }
            for (item, x) in zip(items, before) where item.window != nil && item !== buttonView { Self.slide(item, from: x - Self.x(of: item)) }
        }
        let covered = Self.coveredViews(of: window), search = Self.searchView(of: window)
        if open { Self.hideSearch(in: window) }
        for item in covered where item === search ? !open && !isPhotoOpen : open || item.isHidden || item.alphaValue < 1 {
            let opacity = item.isHidden ? 0 : item.layer?.presentation()?.opacity ?? 1
            item.isHidden = false
            item.alphaValue = open ? 0 : 1
            if isAnimated, item !== search { Self.fade(item, from: opacity) }
        }
        if open, let editor = window.firstResponder as? NSView, covered.contains(where: editor.isDescendant) { window.makeFirstResponder(nil) }

        settling?.cancel()
        settling = Task { [weak self] in
            if isAnimated { try? await Task.sleep(for: .milliseconds(600)) }
            guard !Task.isCancelled, let self else { return }
            if open { keepCovered(in: window) } else { remove() }
            onEnd()
        }
        if !open { stopKeepingCovered() }
    }

    func remove() {
        settling?.cancel()
        stopKeepingCovered()
        if let window = panel?.window { Self.sidebarButton(of: window)?.isHidden = false
            let search = isPhotoOpen ? Self.searchView(of: window) : nil
            Self.coveredViews(of: window).filter { $0 !== search }.forEach { $0.isHidden = false; $0.alphaValue = 1 } }
        panel?.removeFromSuperview()
        panel = nil
        onResize = nil
        isOpen = false
    }

    /// Takes the search field out of the toolbar while a photo is open, so the photo's buttons get its room too.
    func photoChanged(isOpen isPhotoOpen: Bool, in window: NSWindow) {
        if self.isPhotoOpen != isPhotoOpen { Self.skipToolbarFades(in: window) }
        self.isPhotoOpen = isPhotoOpen
        if isPhotoOpen, let editor = window.firstResponder as? NSView, let search = Self.searchView(of: window), editor.isDescendant(of: search) {
            window.makeFirstResponder(nil)
        }
        Self.settleSearch(in: window, isPhotoOpen: isPhotoOpen, isPanelOpen: isOpen)
        // Every page sets it again
        window.toolbar.map(freeMiddle)
        middleUpdates = window.toolbar?.observe(\.centeredItemIdentifiers) { [weak self] toolbar, _ in
            MainActor.assumeIsolated { self?.freeMiddle(of: toolbar) }
        }
        // The toolbar can make it anew at any time
        searchUpdates.map(NotificationCenter.default.removeObserver)
        searchUpdates = NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: window, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                window.toolbar.map(self.freeMiddle)
                Self.settleSearch(in: window, isPhotoOpen: self.isPhotoOpen, isPanelOpen: self.isOpen)
            }
        }
    }

    /// Gives the search field its width, and shows or hides it at once. Left alone, it grows into all the room that a page's
    /// buttons leave. Hiding the whole toolbar item instead would make macOS fade it.
    private static func settleSearch(in window: NSWindow, isPhotoOpen: Bool, isPanelOpen: Bool) {
        guard let item = searchItem(of: window) else { return }
        let field = item.searchField, width = isPhotoOpen ? 1 : searchWidth
        let known = field.constraints.first { $0.identifier == searchWidthId }
        let limit = known ?? field.widthAnchor.constraint(lessThanOrEqualToConstant: width)
        let isChanging = known.map { $0.constant != width } ?? true
        // With the buttons, or its empty glass would show for a moment
        if isPhotoOpen { hideSearch(in: window, isAlone: false) }
        guard isChanging || item.preferredWidthForSearchField != width else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.setDisableActions(true)
            limit.identifier = searchWidthId
            limit.constant = width
            limit.isActive = true
            item.preferredWidthForSearchField = width
            if isChanging, !isPhotoOpen, !isPanelOpen {
                window.layoutIfNeeded()
                showSearch(in: window)
            }
        }
    }

    /// Where there is nothing to see in the middle, it needn't be centered. macOS would keep as much room free on its left as on
    /// its right, and take that from the search field. The gap before the search field goes too, so a page's buttons stay next to it.
    private func freeMiddle(of toolbar: NSToolbar) {
        let items = toolbar.items
        if let empty = items.first(where: { toolbar.centeredItemIdentifiers.contains($0.itemIdentifier) && ($0.view?.fittingSize.width ?? 100) <= 1 }) {
            emptyMiddle = empty.itemIdentifier
            toolbar.centeredItemIdentifiers.remove(empty.itemIdentifier)
        }
        let isEmpty = items.contains { $0.itemIdentifier == emptyMiddle }
        guard let search = items.firstIndex(where: { $0 is NSSearchToolbarItem }), search > 0 else { return }
        let gap = items[search - 1]
        if gap.itemIdentifier == .flexibleSpace, gap.isHidden != isEmpty { gap.isHidden = isEmpty }
    }

    /// When buttons come and go, macOS fades the glass behind all of them for a moment, and the search field with it.
    /// This takes the fades away before they are drawn, until the buttons have settled.
    private static func skipToolbarFades(in window: NSWindow) {
        let end = CACurrentMediaTime() + 0.4
        // The last thing before Core Animation draws, which has the order 2000000. It can also draw in between.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.allActivities.rawValue, true, 1_999_999) { observer, _ in
            MainActor.assumeIsolated {
                if let bar = titlebar(of: window), let layer = bar.layer {
                    // Drawing would lay it out, and add them only then
                    bar.layoutSubtreeIfNeeded()
                    layer.layoutIfNeeded()
                    removeFades(from: layer)
                }
            }
            if CACurrentMediaTime() > end { CFRunLoopObserverInvalidate(observer) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private static func removeFades(from layer: CALayer) {
        for key in layer.animationKeys() ?? [] {
            let animation = layer.animation(forKey: key)
            if animation is CATransition || (animation as? CAPropertyAnimation)?.keyPath == "opacity" { layer.removeAnimation(forKey: key) }
        }
        layer.sublayers?.forEach(removeFades)
    }

    /// Everything along the top of the window, with the toolbar in it.
    private static func titlebar(of window: NSWindow) -> NSView? {
        guard let button = window.standardWindowButton(.closeButton), let frame = window.contentView?.superview else { return nil }
        return sequence(first: button as NSView, next: \.superview).first { $0.superview === frame }
    }

    /// The left sidebar was opened or closed by hand while the panel is open.
    func leftSidebarChanged(to width: CGFloat) {
        leftWidth = width
        fit()
    }

    private func fit() {
        let before = width
        place()
        if isOpen, abs(width - before) > 0.5 { onResize?(width, false) }
    }

    private func place() {
        guard let panel, let frame = panel.superview else { return }
        let grip = SidePanelView.grip, room = frame.bounds.width - leftWidth - Self.roomForButtons
        width = max(Self.widths.lowerBound, min(wantedWidth, room))
        panel.frame = NSRect(x: frame.bounds.width - (isOpen ? width : -grip) - grip, y: 0, width: width + grip, height: frame.bounds.height)
    }

    // MARK: - Movement

    private static func slide(_ view: NSView, from distance: CGFloat) {
        guard abs(distance) > 0.5, let layer = view.layer else { return }
        let slide = CASpringAnimation(perceptualDuration: 0.34, bounce: 0)
        slide.keyPath = "position.x"
        slide.fromValue = distance
        slide.toValue = 0
        // Turning around halfway adds another one, and both together stay smooth
        slide.isAdditive = true
        slide.duration = slide.settlingDuration
        slide.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        layer.add(slide, forKey: nil)
    }

    private static func fade(_ view: NSView, from opacity: Float) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = opacity
        fade.toValue = view.alphaValue
        fade.duration = 0.2
        view.layer?.add(fade, forKey: "sidePanelFade")
    }

    // MARK: - Toolbar

    private static func x(of view: NSView) -> CGFloat { view.convert(view.bounds, to: nil).minX }

    /// The outermost view that belongs to one toolbar item only.
    private static func toolbarView(around view: NSView, in window: NSWindow) -> NSView? {
        sequence(first: view, next: \.superview).first { ($0.superview?.frame.width ?? .infinity) > window.frame.width * 0.9 }
    }

    private static func toolbarViews(of window: NSWindow) -> [NSView] {
        (window.toolbar?.items ?? []).compactMap { $0.view }.compactMap { toolbarView(around: $0, in: window) }
    }

    /// The search field, which the panel lies on. With the left sidebar opened next to the panel, its button stays hidden too.
    private static func coveredViews(of window: NSWindow) -> [NSView] {
        // A hidden item is out of the window. Its view must stay as it is, or the button would come back without taking clicks.
        let button = sidebarButton(of: window)?.view.flatMap { $0.window === window ? toolbarView(around: $0, in: window) : nil }
        return [searchView(of: window), button].compactMap { $0 }
    }

    private static func searchView(of window: NSWindow) -> NSView? {
        // In a narrow window there is only a button with an icon
        guard let item = searchItem(of: window),
              let view = [item.searchField, (item as NSToolbarItem).view].lazy.compactMap({ $0 }).first(where: { $0.window === window }) else { return nil }
        return toolbarView(around: view, in: window)
    }

    private static func searchItem(of window: NSWindow) -> NSSearchToolbarItem? {
        window.toolbar?.items.lazy.compactMap { $0 as? NSSearchToolbarItem }.first
    }

    /// Takes the search field and its glass off the screen at once, without waiting for anything else to be laid out.
    static func hideSearch(in window: NSWindow, isAlone: Bool = true) {
        guard let search = searchView(of: window), !search.isHidden else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.setDisableActions(true)
            // It may still be coming back
            search.layer?.removeAnimation(forKey: "sidePanelFade")
            search.alphaValue = 0
            search.isHidden = true
        }
        if isAlone { CATransaction.flush() }
    }

    /// The panel was closed again before it began to move.
    static func showSearch(in window: NSWindow) {
        guard let search = searchView(of: window) else { return }
        search.isHidden = false
        search.alphaValue = 1
    }

    private static func sidebarButton(of window: NSWindow) -> NSToolbarItem? {
        window.toolbar?.items.first { $0.itemIdentifier.rawValue.hasSuffix("toggleSidebar") }
    }

    /// Leaves a picture of the button behind that fades out, as the button itself goes at once.
    private static func fadeAway(_ button: NSToolbarItem, in window: NSWindow) {
        guard let view = button.view, let frame = window.contentView?.superview, view.window === window,
              let symbol = NSImage(systemSymbolName: "sidebar.leading", accessibilityDescription: nil) else { return }
        let picture = NSImageView(image: symbol.withSymbolConfiguration(.init(pointSize: 15, weight: .regular)) ?? symbol)
        picture.contentTintColor = .labelColor
        picture.wantsLayer = true
        picture.frame = view.convert(view.bounds, to: frame)
        frame.addSubview(picture)
        picture.alphaValue = 0
        fade(picture, from: 1)
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            picture.removeFromSuperview()
        }
    }

    /// Hidden for good, so they take no clicks and no focus. The toolbar can make them anew at any time.
    private func keepCovered(in window: NSWindow) {
        let isButtonGone = Self.sidebarButton(of: window)?.isHidden == true
        let cover: @MainActor @Sendable () -> Void = {
            if isButtonGone, let button = Self.sidebarButton(of: window), !button.isHidden { button.isHidden = true }
            for view in Self.coveredViews(of: window) where !view.isHidden {
                view.alphaValue = 0
                view.isHidden = true
            }
        }
        cover()
        stopKeepingCovered()
        updates = NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: window, queue: nil) { _ in
            MainActor.assumeIsolated { cover() }
        }
    }

    private func stopKeepingCovered() {
        updates.map(NotificationCenter.default.removeObserver)
        updates = nil
    }
}

// MARK: - Panel

/// From the top of the window to the bottom, like the left sidebar.
private final class SidePanelView: NSView {
    /// How far the handle for resizing reaches over the photo.
    static let grip: CGFloat = 5
    /// The empty page that macOS wants to have next to a sidebar. It is cut off.
    private static let spare: CGFloat = 40

    var onDrag: ((_ width: CGFloat, _ isDone: Bool) -> Void)?
    var onWindowResize: (() -> Void)?
    /// Only a sidebar in a split view gets the same material and edge as the one on the left.
    private let split = NSSplitViewController()
    private let clip = NSView()
    private let handle = SidePanelHandle()

    init(content: AnyView) {
        super.init(frame: .zero)
        wantsLayer = true
        let spare = NSSplitViewItem(viewController: SidePanelPage(view: NSView()))
        spare.minimumThickness = Self.spare
        spare.maximumThickness = Self.spare
        let sidebar = NSSplitViewItem(sidebarWithViewController: SidePanelPage(view: SidePanelContent(content)))
        sidebar.canCollapse = false
        sidebar.minimumThickness = 100
        sidebar.maximumThickness = 1000
        split.splitViewItems = [spare, sidebar]
        clip.clipsToBounds = true
        clip.addSubview(split.view)
        addSubview(clip)
        addSubview(handle)
        handle.onDrag = { [weak self] x, isDone in
            guard let self, let frame = superview else { return }
            let width = frame.bounds.width - frame.convert(NSPoint(x: x, y: 0), from: nil).x
            onDrag?(min(max(width, SidePanelSlide.widths.lowerBound), SidePanelSlide.widths.upperBound), isDone)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func resize(withOldSuperviewSize oldSize: NSSize) { onWindowResize?() }

    override func layout() {
        super.layout()
        // With the line along its edge
        clip.frame = NSRect(x: Self.grip - 1, y: 0, width: bounds.width - Self.grip + 1, height: bounds.height)
        split.view.frame = NSRect(x: 1 - Self.spare, y: 0, width: clip.frame.width - 1 + Self.spare, height: bounds.height)
        handle.frame = NSRect(x: 0, y: 0, width: Self.grip * 2, height: bounds.height)
    }

    // Nothing under the panel gets its clicks
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
}

private final class SidePanelPage: NSViewController {
    init(view: NSView) {
        super.init(nibName: nil, bundle: nil)
        self.view = view
    }

    required init?(coder: NSCoder) { nil }
}

/// The part of the panel that lies next to the toolbar.
@Observable
@MainActor
final class SidePanelBar {
    fileprivate(set) var height: CGFloat = 52
    /// The toolbar is in a window of its own then, above this one.
    fileprivate(set) var isFullScreen = false
}

/// What the panel shows, from the top of the window on. The content keeps the strip next to the toolbar free where it needs to.
private final class SidePanelContent: NSView {
    /// Otherwise pressing something next to the toolbar could move the window.
    private final class Hosting: NSHostingView<AnyView> {
        override var mouseDownCanMoveWindow: Bool { false }
    }

    private let hosting: Hosting
    private let bar = SidePanelBar()

    init(_ content: AnyView) {
        hosting = Hosting(rootView: AnyView(content.environment(bar)))
        super.init(frame: .zero)
        // The panel isn't part of the window's content, so the strip isn't known here
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        addSubview(hosting)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let end = window?.contentLayoutRect.maxY ?? bounds.height
        let height = bounds.height - min(max(0, convert(NSPoint(x: 0, y: end), from: nil).y), bounds.height)
        let isFullScreen = window?.styleMask.contains(.fullScreen) == true
        if window != nil, bar.height != height { bar.height = height }
        if bar.isFullScreen != isFullScreen { bar.isFullScreen = isFullScreen }
        hosting.frame = bounds
    }
}

/// Moves the window, like the toolbar.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { SidePanelTitlebar() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

extension View {
    /// The first row of the panel. With the toolbar's height it lies next to the toolbar, at the very top of the window, and
    /// its empty parts move the window. Without, it stays below the strip where the toolbar shows up in full screen.
    func sidePanelHeader(titlebarHeight: CGFloat?) -> some View {
        frame(height: titlebarHeight.map { max($0, 36) })
            .padding(.horizontal, 16)
            .background { if titlebarHeight != nil { WindowDragArea() } }
            .padding(.top, titlebarHeight == nil ? 16 : 0)
    }
}

/// The top of the panel moves the window, like the toolbar next to it.
private final class SidePanelTitlebar: NSView {
    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 2 else { window?.performDrag(with: event); return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window?.performMiniaturize(nil)
        case "None": break
        default: window?.performZoom(nil)
        }
    }
}

private final class SidePanelHandle: NSView {
    /// Where the pointer is in the window, and whether that was the end of it.
    var onDrag: ((CGFloat, Bool) -> Void)?
    private var offset: CGFloat = 0
    private var hasMoved = false

    override func resetCursorRects() { addCursorRect(bounds, cursor: .columnResize) }

    override func mouseDown(with event: NSEvent) {
        offset = convert(event.locationInWindow, from: nil).x - bounds.midX
        hasMoved = false
    }

    override func mouseDragged(with event: NSEvent) {
        hasMoved = true
        onDrag?(event.locationInWindow.x - offset, false)
    }

    override func mouseUp(with event: NSEvent) {
        if hasMoved { onDrag?(event.locationInWindow.x - offset, true) }
    }
}
