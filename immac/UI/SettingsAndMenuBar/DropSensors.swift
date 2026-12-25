import AppKit

/// Where the invisible windows go that notice a drag coming near, in screen coordinates.
extension DropPopupLayout {
    /// The bands of a circle reach a little over its edge in places. Less than `dismissDistance`, or the popup would go right away.
    static let sensorSlack: CGFloat = 24
    private static let circleBands = 7

    /// The part of a display that may be covered: not the menu bar, where dragging to the top opens Mission Control.
    static func sensorArea(visible: CGRect, screen: CGRect, menuBarHeight: CGFloat) -> CGRect {
        let top = min(visible.maxY, screen.maxY - menuBarHeight)
        return CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: max(top - visible.minY, 0))
    }

    /// Covers the same places as `distanceToTrigger`, without overlaps.
    /// - Parameter area: What `sensorArea` returns. The edges are those of `visible`.
    static func sensors(spots: [CGPoint], edgesOf visible: CGRect?, in area: CGRect) -> [CGRect] {
        var sensors: [CGRect] = [], inner = area
        if let visible {
            inner = visible.insetBy(dx: edgeDistance, dy: edgeDistance)
            // Too small a display to have anything but edges
            guard !inner.isNull, inner.width > 0, inner.height > 0 else { return [area] }
            sensors = [
                CGRect(x: visible.minX, y: visible.minY, width: edgeDistance, height: visible.height),
                CGRect(x: visible.maxX - edgeDistance, y: visible.minY, width: edgeDistance, height: visible.height),
                CGRect(x: inner.minX, y: visible.minY, width: inner.width, height: edgeDistance),
                CGRect(x: inner.minX, y: inner.maxY, width: inner.width, height: edgeDistance)
            ].map { $0.intersection(area) }
        }
        let radius = menuBarIconDistance, height = radius * 2 / CGFloat(circleBands)
        for spot in spots {
            for band in 0..<circleBands {
                let bottom = -radius + CGFloat(band) * height, middle = bottom + height / 2
                let half = (radius * radius - middle * middle).squareRoot()
                sensors.append(CGRect(x: spot.x - half, y: spot.y + bottom, width: half * 2, height: height).intersection(inner))
            }
        }
        // Whole points, as windows have them anyway
        return sensors.filter { !$0.isNull && $0.width >= 1 && $0.height >= 1 }.map {
            CGRect(x: $0.minX.rounded(), y: $0.minY.rounded(), width: $0.maxX.rounded() - $0.minX.rounded(), height: $0.maxY.rounded() - $0.minY.rounded())
        }
    }
}

/// Invisible windows that are there only while something is dragged, so macOS tells when the drag comes near.
/// They never take a drop, and get out of the way as soon as they are touched.
@MainActor
final class DropSensors {
    /// Called once, with what is being dragged. The windows no longer take the drag by then.
    var onTouched: ((any NSDraggingInfo) -> Void)?
    /// The mouse is over one without dragging, so the drag must have ended.
    var onStrayPointer: (() -> Void)?
    var onScreensChanged: (() -> Void)?
    private(set) var panels: [DropSensorPanel] = []
    private var screenObserver: NSObjectProtocol?

    var isShown: Bool { !panels.isEmpty }

    func contains(_ point: CGPoint) -> Bool {
        panels.contains { $0.frame.contains(point) }
    }

    /// - Parameter isOnScreen: The self-test keeps them off the screen.
    func show(_ frames: [CGRect], isOnScreen: Bool = true) {
        hide()
        panels = frames.map { frame in
            let panel = DropSensorPanel(frame: frame)
            panel.sensor.onEntered = { [weak self] drag in
                guard let self, self.isShown else { return }
                self.hide()
                self.onTouched?(drag)
            }
            panel.sensor.onStrayPointer = { [weak self] in
                guard let self, self.isShown else { return }
                self.hide()
                self.onStrayPointer?()
            }
            if isOnScreen { panel.orderFrontRegardless() }
            return panel
        }
        guard isShown else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isShown else { return }
                self.hide()
                self.onScreensChanged?()
            }
        }
    }

    func hide() {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        let old = panels
        panels = []
        guard !old.isEmpty else { return }
        for panel in old { panel.ignoresMouseEvents = true }
        // One of them may be in the middle of telling about the drag, so it goes right after that
        DispatchQueue.main.async {
            for panel in old { panel.orderOut(nil) }
        }
    }
}

final class DropSensorPanel: NSPanel {
    /// One step of 255, the least a pixel can have. macOS passes the mouse through windows that are entirely clear,
    /// and gray changes neither black nor white by more than that one step.
    static let color = NSColor(white: 0.5, alpha: 0.004)
    let sensor: DropSensorView

    init(frame: CGRect) {
        sensor = DropSensorView(frame: CGRect(origin: .zero, size: frame.size))
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Below the popup, above full-screen apps and the Dock
        level = .mainMenu
        // Transient windows are hidden in Mission Control
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        backgroundColor = Self.color
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        sharingType = .none
        setAccessibilityElement(false)
        setAccessibilityHidden(true)
        contentView = sensor
        sensor.register()
        // Said explicitly, macOS no longer decides by how clear the window is
        ignoresMouseEvents = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Tells when a drag comes in, and refuses to take it.
final class DropSensorView: NSView {
    var onEntered: ((any NSDraggingInfo) -> Void)?
    var onStrayPointer: (() -> Void)?

    /// As many kinds as possible. A drag of a kind that isn't registered would be held up here without a word.
    static let types: [NSPasteboard.PasteboardType] = [
        .fileURL, .URL, .string, .rtf, .rtfd, .html, .pdf, .png, .tiff, .color, .font, .sound, .tabularText, .multipleTextSelection,
        .init("NSFilenamesPboardType"), .init("public.item"), .init("public.content"), .init("public.data"), .init("public.text"),
        .init("public.image"), .init("public.movie"), .init("com.apple.application-bundle")
    ] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    func register() {
        registerForDraggedTypes(Self.types)
        // Not told about while dragging, so this only comes when the drag is over
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        onEntered?(sender)
        return []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }

    override func mouseEntered(with event: NSEvent) {
        if NSEvent.pressedMouseButtons & 1 == 0 { onStrayPointer?() }
    }

    override func isAccessibilityElement() -> Bool { false }
}
