import AppKit
import WidgetKit

/// Lets files be dropped on the widget. macOS doesn't let a widget take them, so while media is dragged,
/// an invisible window of the app lies exactly over the widget, and colors the widget's icon when the drag is there.
@MainActor
final class WidgetDropController {
    private static let looks: [Double] = [0.05, 0.1, 0.2, 0.3, 0.5, 0.85]
    private static let pause = 1.0

    /// The widgets the person has, which may be in Notification Center instead of on the desktop.
    var families: [WidgetFamily] = [] { didSet { update() } }

    private let appState: AppState
    private var eventMonitor: Any?
    private var trackingTask: Task<Void, Never>?
    private var isIgnoringDrag = false
    private var pasteboardBaseline = 0
    private var panels: [WidgetDropPanel] = []
    /// Windows that turned out to be immac's because of a click.
    private var knownWindows: [CGWindowID: CGRect] = [:]

    init(appState: AppState) { self.appState = appState }

    private func update() {
        if !families.isEmpty, eventMonitor == nil {
            eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                self?.handle(event.type)
            }
        } else if families.isEmpty, let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
            dragEnded()
        }
    }

    // MARK: - Following a drag

    private func handle(_ type: NSEvent.EventType) {
        switch type {
        case .leftMouseDown:
            dragEnded()
            isIgnoringDrag = false
            pasteboardBaseline = NSPasteboard(name: .drag).changeCount
        case .leftMouseUp:
            dragEnded()
        case .leftMouseDragged:
            guard trackingTask == nil, !isIgnoringDrag else { return }
            guard appState.credentials != nil, appState.capabilities.canUpload else { return isIgnoringDrag = true }
            trackingTask = Task { [weak self] in await self?.trackDrag() }
        default: break
        }
    }

    private func trackDrag() async {
        var hasMedia = false
        for pause in Self.looks {
            try? await Task.sleep(for: .seconds(pause), tolerance: .seconds(pause / 5))
            guard !Task.isCancelled else { return }
            guard NSEvent.pressedMouseButtons & 1 == 1 else { return dragEnded() }
            let pasteboard = NSPasteboard(name: .drag)
            guard pasteboard.changeCount != pasteboardBaseline, let found = DropPopupController.containsMedia(pasteboard) else { continue }
            hasMedia = found
            break
        }
        guard hasMedia else {
            isIgnoringDrag = true
            trackingTask = nil
            return
        }
        showPanels()
        // macOS may not tell when the button is released after a drag of files
        while !panels.isEmpty, NSEvent.pressedMouseButtons & 1 == 1 {
            try? await Task.sleep(for: .seconds(Self.pause), tolerance: .seconds(Self.pause / 5))
            guard !Task.isCancelled else { return }
        }
        if panels.isEmpty { isIgnoringDrag = true }
        dragEnded()
    }

    private func dragEnded() {
        trackingTask?.cancel()
        trackingTask = nil
        guard !panels.isEmpty else { return }
        let old = panels
        panels = []
        // The drop itself is delivered just after the button is released
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            for panel in old { panel.orderOut(nil) }
        }
    }

    private func showPanels() {
        panels = widgetWindows().map { window in
            let family = window.fits(.systemMedium) ? WidgetFamily.systemMedium : .systemSmall
            let icon = WidgetLayout.iconFrame(in: window.frame.size, family: family.rawValue)
            let panel = WidgetDropPanel(frame: window.frame, level: window.level + 1, icon: icon)
            panel.dropView.onFilesDropped = { [weak self] urls in
                guard let self else { return }
                self.appState.uploadManager.enqueue(urls: urls)
                self.appState.showToast("Uploading \(urls.count) in background", icon: "arrow.up.circle", waits: true)
            }
            panel.orderFrontRegardless()
            return panel
        }
    }

    // MARK: - Finding the widget

    struct WidgetWindow: Equatable {
        var id: CGWindowID
        /// In screen coordinates, with the origin at the bottom left.
        var frame: CGRect
        var level: Int

        /// Nothing tells which app a widget belongs to, but the sizes have different shapes.
        func fits(_ family: WidgetFamily) -> Bool {
            guard frame.height > 0, 100...260 ~= frame.height else { return false }
            let shape = frame.width / frame.height
            return family == .systemMedium ? 1.8...2.4 ~= shape : 0.9...1.1 ~= shape
        }
    }

    /// The widget under the cursor was clicked, so it is one of immac's.
    func widgetClicked() {
        let mouse = NSEvent.mouseLocation
        guard let window = Self.desktopWidgets().first(where: { $0.frame.contains(mouse) }) else { return }
        knownWindows[window.id] = window.frame
    }

    /// All of immac's when no other app's widget has the same size. Otherwise those that were clicked before.
    private func widgetWindows() -> [WidgetWindow] {
        let windows = Self.desktopWidgets()
        return [WidgetFamily.systemSmall, .systemMedium].flatMap { family -> [WidgetWindow] in
            let count = families.count { $0 == family }, fitting = windows.filter { $0.fits(family) }
            guard count > 0 else { return [] }
            return fitting.count <= count ? fitting : fitting.filter { knownWindows[$0.id] != nil }
        }
    }

    private static func desktopWidgets() -> [WidgetWindow] {
        guard let host = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first,
              let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[CFString: Any]],
              let mainHeight = NSScreen.screens.first?.frame.height else { return [] }
        return list.compactMap { info in
            guard info[kCGWindowOwnerPID] as? pid_t == host.processIdentifier, let id = info[kCGWindowNumber] as? CGWindowID,
                  let level = info[kCGWindowLayer] as? Int, level < 0,
                  let bounds = info[kCGWindowBounds] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return WidgetWindow(
                id: id, frame: CGRect(x: frame.minX, y: mainHeight - frame.maxY, width: frame.width, height: frame.height), level: level
            )
        }
    }
}

private final class WidgetDropPanel: NSPanel {
    let dropView: MediaDropView

    init(frame: CGRect, level: Int, icon: CGRect) {
        let area = CGRect(origin: .zero, size: frame.size)
        dropView = MediaDropView(frame: area)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Right above the widget, so windows that cover it also cover this
        self.level = NSWindow.Level(rawValue: level)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        isOpaque = false
        // macOS passes the mouse through windows that are entirely clear
        backgroundColor = DropSensorPanel.color
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        setAccessibilityElement(false)
        let content = NSView(frame: area)
        // Drawn as in the widget, so it covers the icon there
        let blades = NSImageView(frame: icon)
        blades.image = NSImage(size: icon.size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            BladeLook.dropTarget.draw(in: rect, context, isDark: false)
            return true
        }
        blades.alphaValue = 0
        content.addSubview(blades)
        content.addSubview(dropView)
        contentView = content
        ignoresMouseEvents = false
        dropView.onDragHoverChanged = { [weak blades] isHovering in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                blades?.animator().alphaValue = isHovering ? 1 : 0
            }
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
