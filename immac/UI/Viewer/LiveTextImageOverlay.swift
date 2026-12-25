import SwiftUI
import AppKit
import CoreGraphics

// MARK: - Universal SwiftUI Hero Source Tile Anchor (Memories, Places, etc.)

private final class HeroTileAnchorNSView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct HeroSourceTileAnchorRepresentable: NSViewRepresentable {
    let assetId: String
    let bridge: GridGeometryBridge

    final class Coordinator {
        var registeredAssetId: String?
        weak var registeredView: NSView?
        weak var bridge: GridGeometryBridge?

        deinit {
            if let id = registeredAssetId, let view = registeredView, let bridge {
                Task { @MainActor in
                    bridge.unregisterSwiftUITile(view, for: id)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = HeroTileAnchorNSView()
        context.coordinator.registeredAssetId = assetId
        context.coordinator.registeredView = view
        context.coordinator.bridge = bridge
        bridge.registerSwiftUITile(view, for: assetId)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coord = context.coordinator
        if coord.registeredAssetId != assetId {
            if let oldId = coord.registeredAssetId {
                bridge.unregisterSwiftUITile(nsView, for: oldId)
            }
            coord.registeredAssetId = assetId
        }
        coord.registeredView = nsView
        coord.bridge = bridge
        bridge.registerSwiftUITile(nsView, for: assetId)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let oldId = coordinator.registeredAssetId {
            coordinator.bridge?.unregisterSwiftUITile(nsView, for: oldId)
        }
        coordinator.registeredAssetId = nil
        coordinator.registeredView = nil
    }
}

extension View {
    /// Registers any SwiftUI thumbnail tile with `GridGeometryBridge` so opening and closing
    /// the Hero Media Viewer expands directly from and shrinks cleanly back into this tile,
    /// while hiding the tile during the transition.
    func heroSourceTile(assetId: String, bridge: GridGeometryBridge) -> some View {
        self
            .background(HeroSourceTileAnchorRepresentable(assetId: assetId, bridge: bridge))
            .opacity(bridge.hiddenHeroAssetId == assetId ? 0 : 1)
    }
}

// MARK: - Text Selection Over Photos

@MainActor
final class LiveTextController {
    weak var textView: PhotoTextView?

    /// True while the pointer is on text or a selection is being dragged, so the photo stays still.
    var isPointerOverText: Bool {
        textView?.isPointerOverText ?? false
    }

    /// Returns `true` if text was selected and copied.
    func copySelectedTextIfAny() -> Bool {
        textView?.copySelection() ?? false
    }
}

/// Lets text in the photo below be selected by dragging, character by character.
final class PhotoTextView: NSView {
    private(set) var selection = PhotoTextSelection()
    private var pendingLines: [RecognizedLine]?
    private let highlight = CAShapeLayer()
    private var isDragging = false
    private var clickMonitor: Any?

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(highlight)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Shows newly read text, or waits until the current selection is done with.
    func setLines(_ lines: [RecognizedLine]) {
        guard selection.isEmpty, !isDragging else {
            pendingLines = lines
            return
        }
        pendingLines = nil
        selection = PhotoTextSelection()
        selection.lines = lines
        selectionChanged()
        window?.invalidateCursorRects(for: self)
    }

    func removeText() {
        isDragging = false
        selection.clear()
        setLines([])
    }

    var isPointerOverText: Bool {
        guard let window else { return false }
        return isDragging || selection.line(at: convert(window.mouseLocationOutsideOfEventStream, from: nil), in: bounds.size) != nil
    }

    func copySelection() -> Bool {
        guard !selection.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(selection.text, forType: .string)
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        selectionChanged()
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        for line in selection.lines {
            let corners = line.corners(of: 0..<line.characterCount, in: bounds.size)
            let xs = corners.map(\.x), ys = corners.map(\.y)
            let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            let visible = box.intersection(visibleRect)
            if !visible.isEmpty { addCursorRect(visible, cursor: .iBeam) }
        }
    }

    private func selectionChanged() {
        let path = CGMutablePath()
        for part in selection.parts {
            path.addLines(between: selection.lines[part.line].corners(of: part.range, in: bounds.size))
            path.closeSubpath()
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        highlight.path = path
        highlight.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.4).cgColor
        CATransaction.commit()
    }

    private func clearSelection() {
        selection.clear()
        selectionChanged()
        if let pendingLines { setLines(pendingLines) }
    }

    // MARK: Mouse

    /// Everything that isn't text stays with the viewer, so panning and zooming keep working.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) && selection.line(at: local, in: bounds.size) != nil ? self : nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        guard newWindow != nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self, event.window === self.window, !self.selection.isEmpty else { return event }
            let point = self.convert(event.locationInWindow, from: nil)
            if self.visibleRect.contains(point), self.selection.line(at: point, in: self.bounds.size) == nil {
                self.clearSelection()
            }
            return event
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        isDragging = true
        if event.modifierFlags.contains(.shift), selection.range != nil {
            selection.extend(to: point, in: bounds.size)
        } else {
            let unit: PhotoTextSelection.Unit = event.clickCount == 1 ? .character : event.clickCount == 2 ? .word : .line
            selection.begin(at: point, in: bounds.size, unit: unit)
        }
        selectionChanged()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        selection.extend(to: convert(event.locationInWindow, from: nil), in: bounds.size)
        selectionChanged()
    }

    override func mouseUp(with event: NSEvent) {
        isDragging = false
        if selection.isEmpty, let pendingLines { setLines(pendingLines) }
    }

    // MARK: Commands

    @objc func copy(_ sender: Any?) {
        _ = copySelection()
    }

    override func selectAll(_ sender: Any?) {
        selection.selectAll()
        selectionChanged()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        window?.makeFirstResponder(self)
        if !selection.contains(point, in: bounds.size) {
            selection.begin(at: point, in: bounds.size, unit: .word)
            selectionChanged()
        }
        let menu = NSMenu()
        if let link = link(at: point) {
            let title = link.scheme == "mailto" ? "New Email" : link.scheme == "tel" ? "Call" : "Open Link"
            let item = menu.addItem(withTitle: title, action: #selector(openLink), keyEquivalent: "")
            item.representedObject = link
            menu.addItem(.separator())
        }
        if !selection.isEmpty {
            menu.addItem(withTitle: "Look Up", action: #selector(lookUp), keyEquivalent: "")
            menu.addItem(.separator())
            menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
        }
        menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "")
        for item in menu.items { item.target = self }
        return menu
    }

    /// A web address, email address or phone number under the pointer.
    private func link(at point: CGPoint) -> URL? {
        guard let index = selection.line(at: point, in: bounds.size) else { return nil }
        let line = selection.lines[index]
        let character = line.character(at: line.hit(point, in: bounds.size).position)
        let types: NSTextCheckingResult.CheckingType = [.link, .phoneNumber]
        guard let detector = try? NSDataDetector(types: types.rawValue) else { return nil }
        let text = line.text
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text),
                  range.contains(text.index(text.startIndex, offsetBy: character)) else { continue }
            if let url = match.url { return url }
            if let digits = match.phoneNumber?.filter({ $0.isNumber || $0 == "+" }) { return URL(string: "tel:\(digits)") }
        }
        return nil
    }

    @objc private func openLink(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { NSWorkspace.shared.open(url) }
    }

    @objc private func lookUp(_ sender: Any?) {
        guard let part = selection.parts.first else { return }
        let corners = selection.lines[part.line].corners(of: part.range, in: bounds.size)
        let height = hypot(corners[0].x - corners[3].x, corners[0].y - corners[3].y)
        let text = NSAttributedString(
            string: selection.text,
            attributes: [.font: NSFont.systemFont(ofSize: min(max(height * 0.8, 10), 60))]
        )
        showDefinition(for: text, at: corners[3])
    }
}

/// Places selectable text over the opened photo. The preview is read first; when it has text,
/// the original file is read as well, because small print is often lost in the preview.
struct LiveTextImageOverlay: NSViewRepresentable {
    let assetId: String
    let image: NSImage
    let imageQuality: Int
    let controller: LiveTextController
    let loadOriginal: @MainActor () async -> NSImage?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> PhotoTextView {
        let view = PhotoTextView()
        update(view, context.coordinator)
        return view
    }

    func updateNSView(_ nsView: PhotoTextView, context: Context) {
        update(nsView, context.coordinator)
    }

    private func update(_ view: PhotoTextView, _ coordinator: Coordinator) {
        controller.textView = view
        coordinator.readIfNeeded(view, assetId: assetId, image: image, quality: imageQuality, loadOriginal: loadOriginal)
    }

    static func dismantleNSView(_ nsView: PhotoTextView, coordinator: Coordinator) {
        coordinator.cancel()
    }

    @MainActor
    final class Coordinator {
        private var task: Task<Void, Never>?
        private var readAssetId: String?

        func cancel() {
            task?.cancel()
            task = nil
        }

        func readIfNeeded(
            _ view: PhotoTextView,
            assetId: String,
            image: NSImage,
            quality: Int,
            loadOriginal: @escaping @MainActor () async -> NSImage?
        ) {
            if readAssetId != nil, readAssetId != assetId {
                cancel()
                readAssetId = nil
                view.removeText()
            }
            // A thumbnail is too small to read; wait for the preview.
            guard readAssetId == nil, quality >= 2 else { return }
            readAssetId = assetId

            task = Task { [weak view] in
                // Skip photos that are only passed on the way to another one.
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let preview = Self.cgImage(image) else { return }
                let lines = await Self.read(preview)
                guard !Task.isCancelled, !lines.isEmpty else { return }
                view?.setLines(lines)

                // The original can be a large download, so only for a photo that is looked at
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled, quality < 3, let loaded = await loadOriginal(), let original = Self.cgImage(loaded),
                      Self.sameShape(preview, original) else { return }
                let sharper = await Self.read(original)
                guard !Task.isCancelled, !sharper.isEmpty else { return }
                view?.setLines(sharper)
            }
        }

        private static func cgImage(_ image: NSImage) -> CGImage? {
            image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }

        private static func read(_ image: CGImage) async -> [RecognizedLine] {
            (try? await PhotoTextRecognizer.recognize(image)) ?? []
        }

        /// The original of some RAW files is framed differently from the preview on screen.
        private static func sameShape(_ a: CGImage, _ b: CGImage) -> Bool {
            let first = Double(a.width) / Double(a.height), second = Double(b.width) / Double(b.height)
            return abs(first / second - 1) < 0.02
        }
    }
}
