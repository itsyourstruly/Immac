import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Where the popup goes, in screen coordinates (origin at the bottom left).
enum DropPopupLayout {
    static let diameter: CGFloat = 64
    /// Room around the circle for its shadow.
    static let padding: CGFloat = 16
    static let margin: CGFloat = 12
    static let edgeDistance: CGFloat = 100
    static let menuBarIconDistance: CGFloat = 160
    /// Larger than the distances above, so the popup doesn't flicker at the boundary.
    static let dismissDistance: CGFloat = 220

    private static var inset: CGFloat { diameter / 2 + margin }

    static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }

    static func clamped(_ point: CGPoint, to area: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, area.minX + inset), area.maxX - inset),
            y: min(max(point.y, area.minY + inset), area.maxY - inset)
        )
    }

    /// Where the popup's center can be without the popup leaving `area`.
    static func room(in area: CGRect) -> CGRect {
        CGRect(x: area.minX + inset, y: area.minY + inset, width: max(area.width - inset * 2, 0), height: max(area.height - inset * 2, 0))
    }

    /// Whether the popup would be under the cursor, where letting go would upload by accident.
    static func isUnder(_ cursor: CGPoint, center: CGPoint) -> Bool {
        distance(cursor, center) < inset
    }

    static func top(of area: CGRect) -> CGPoint { CGPoint(x: area.midX, y: area.maxY - inset) }
    static func bottom(of area: CGRect) -> CGPoint { CGPoint(x: area.midX, y: area.minY + inset) }

    static func below(icon: CGRect, in area: CGRect) -> CGPoint {
        clamped(CGPoint(x: icon.midX, y: icon.minY - inset), to: area)
    }

    /// Beside or on the cursor. Uses the opposite side when the chosen one has no room.
    static func beside(cursor: CGPoint, side: DropPopupCursorSide, in area: CGRect) -> CGPoint {
        let gap = diameter / 2 + 24
        var point = cursor
        switch side {
        case .left: point.x += cursor.x - gap - inset < area.minX ? gap : -gap
        case .right: point.x += cursor.x + gap + inset > area.maxX ? -gap : gap
        case .above: point.y += cursor.y + gap + inset > area.maxY ? -gap : gap
        case .below: point.y += cursor.y - gap - inset < area.minY ? gap : -gap
        case .on: break
        }
        return clamped(point, to: area)
    }

    /// A spot on the edge nearest the cursor, or `nil` when the cursor isn't close to one.
    static func edge(near cursor: CGPoint, in area: CGRect) -> CGPoint? {
        let left = cursor.x - area.minX, right = area.maxX - cursor.x
        let bottom = cursor.y - area.minY, top = area.maxY - cursor.y
        let nearest = min(left, right, bottom, top)
        guard nearest <= edgeDistance else { return nil }

        let isSide = nearest == left || nearest == right
        var point = cursor
        if nearest == left { point.x = area.minX } else if nearest == right { point.x = area.maxX }
        else if nearest == bottom { point.y = area.minY } else { point.y = area.maxY }
        point = clamped(point, to: area)

        // Appearing under the cursor would make letting go there an upload by accident
        if isUnder(cursor, center: point) {
            let shift = diameter / 2 + margin * 3
            if isSide {
                point.y += cursor.y < area.midY ? shift : -shift
            } else {
                point.x += cursor.x < area.midX ? shift : -shift
            }
        }
        return clamped(point, to: area)
    }

    /// How far the cursor is from the closest place that brings up the popup, 0 when it is there.
    /// `spots` are places the popup itself appears at.
    /// - Parameter slack: How much farther than usual from a spot still counts.
    static func distanceToTrigger(from cursor: CGPoint, spots: [CGPoint], edgesOf area: CGRect?, slack: CGFloat = 0) -> CGFloat {
        var nearest = spots.map { distance(cursor, $0) - menuBarIconDistance - slack }.min() ?? .infinity
        if let area {
            let edge = min(cursor.x - area.minX, area.maxX - cursor.x, cursor.y - area.minY, area.maxY - cursor.y)
            nearest = min(nearest, edge - edgeDistance)
        }
        return max(nearest, 0)
    }
}

/// When to look at a drag again. macOS doesn't tell other apps how a drag of files goes on, so the app has to look.
enum DropPopupPace {
    /// How "When Approaching" notices the drag: invisible windows that macOS tells about it, or, when `false`,
    /// checking the distance to the cursor several times a second.
    static let usesSensors = true
    /// With the invisible windows, how often to look whether the drag has ended, or has left the popup.
    static let sensorPause = 1.0
    /// While the popup is about to appear or to move, which the windows can't tell.
    static let movingPause = 0.2

    /// Pauses before each look at what is being dragged, about two seconds in all. A drag without media by then is left alone.
    static let looks: [Double] = [0.05, 0.1, 0.2, 0.3, 0.5, 0.85]
    private static let near = 0.2, far = 0.5
    /// Closer than this to a place that brings up the popup, the cursor could be there before the next look.
    private static let nearDistance: CGFloat = 200

    /// - Parameters:
    ///   - distance: How far the cursor is from bringing up the popup.
    ///   - isReleaseReported: Whether macOS tells when the mouse button is released after a drag, so the popup needn't look for that.
    static func pause(isShown: Bool, trigger: DropPopupTrigger, distance: CGFloat, isReleaseReported: Bool) -> Double {
        switch trigger {
        case .immediately:
            guard isShown else { return near }
            return isReleaseReported ? 1 : 0.25
        case .approaching:
            return isShown || distance <= nearDistance ? near : far
        }
    }
}

@Observable
@MainActor
private final class DropPopupModel {
    enum State: Equatable {
        case target(isHovering: Bool)
        /// The batch is `nil` while the dropped files are being read.
        case uploading(UUID?)
        case done(UUID)
        case failed

        var isTarget: Bool {
            if case .target = self { return true }
            return false
        }
    }

    var state: State = .target(isHovering: false)
}

/// The mouse and what it drags. The self-test has its own.
struct DropPopupMouse {
    var isButtonPressed: () -> Bool = { NSEvent.pressedMouseButtons & 1 == 1 }
    var location: () -> CGPoint = { NSEvent.mouseLocation }
    var dragPasteboard: () -> NSPasteboard = { NSPasteboard(name: .drag) }
}

/// A small floating circle that appears while media is dragged anywhere on the Mac, and uploads what is dropped on it.
/// It avoids the menu bar, where dragging to the top of the screen opens Mission Control.
@MainActor
final class DropPopupController {
    private let appState: AppState
    private let menuBarIconFrame: () -> NSRect?
    private let onOpenWindow: () -> Void
    private let model = DropPopupModel()
    private let mouse: DropPopupMouse
    /// Off in the self-test, which must not show up on the screen.
    private let showsWindows: Bool
    let sensors = DropSensors()
    private var panel: DropPopupPanel?
    private var eventMonitor: Any?
    private var trackingTask: Task<Void, Never>?
    /// The mouse button was pressed for something without media, so nothing is looked at until the next press.
    private(set) var isIgnoringDrag = false
    private var isReleaseReported = false
    private var progressTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?

    private var pasteboardBaseline = 0
    private var isMediaDrag = false
    private var isShown = false
    private(set) var center: CGPoint = .zero

    var isShowingTarget: Bool { isShown && model.state.isTarget }

    init(
        appState: AppState, mouse: DropPopupMouse = DropPopupMouse(), showsWindows: Bool = true,
        menuBarIconFrame: @escaping () -> NSRect?, onOpenWindow: @escaping () -> Void
    ) {
        self.appState = appState
        self.mouse = mouse
        self.showsWindows = showsWindows
        self.onOpenWindow = onOpenWindow
        self.menuBarIconFrame = menuBarIconFrame
        sensors.onTouched = { [weak self] drag in
            // Photos dragged out of the app itself are in Immich already
            self?.sensorsTouched(byMedia: drag.draggingSource == nil && Self.containsMedia(drag.draggingPasteboard) == true)
        }
        sensors.onStrayPointer = { [weak self] in self?.dragEnded() }
        sensors.onScreensChanged = { [weak self] in
            guard let self, self.trackingTask != nil else { return }
            self.trackingTask?.cancel()
            self.trackingTask = Task { [weak self] in await self?.waitForSensors() }
        }
    }

    /// Starts or stops watching for drags, to match the settings and sign-in.
    func update() {
        let isEnabled = appState.settings.dropPopupEnabled && appState.credentials != nil
        if isEnabled, eventMonitor == nil {
            pasteboardBaseline = mouse.dragPasteboard().changeCount
            eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                self?.handle(event.type)
            }
        } else if !isEnabled, let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
            trackingTask?.cancel()
            trackingTask = nil
            sensors.hide()
            isMediaDrag = false
            isIgnoringDrag = false
            progressTask?.cancel()
            hide()
        }
    }

    // MARK: - Following a drag

    func handle(_ type: NSEvent.EventType) {
        switch type {
        case .leftMouseDown:
            // The release may have gone unnoticed between two looks
            if trackingTask != nil { dragEnded() }
            isMediaDrag = false
            isIgnoringDrag = false
            pasteboardBaseline = mouse.dragPasteboard().changeCount
        case .leftMouseUp:
            if isMediaDrag { isReleaseReported = true }
            if trackingTask != nil { dragEnded() }
        case .leftMouseDragged:
            guard trackingTask == nil, !isIgnoringDrag else { return }
            guard appState.capabilities.canUpload else { return isIgnoringDrag = true }
            // Drag events may stop once files are being dragged, so follow the mouse until the button is released
            trackingTask = Task { [weak self] in await self?.trackDrag() }
        default:
            break
        }
    }

    private var usesSensors: Bool {
        DropPopupPace.usesSensors && appState.settings.dropPopupTrigger == .approaching
    }

    private func trackDrag() async {
        for pause in DropPopupPace.looks {
            try? await Task.sleep(for: .seconds(pause), tolerance: .seconds(pause / 5))
            guard !Task.isCancelled else { return }
            guard mouse.isButtonPressed() else { return dragEnded() }
            let pasteboard = mouse.dragPasteboard()
            guard pasteboard.changeCount != pasteboardBaseline else { continue }
            // They look at what is dragged only when it comes near
            if usesSensors { return await waitForSensors() }
            guard let hasMedia = Self.containsMedia(pasteboard) else { continue }
            isMediaDrag = hasMedia
            break
        }
        guard isMediaDrag else {
            isIgnoringDrag = true
            trackingTask = nil
            return
        }
        while mouse.isButtonPressed() {
            let pause = followDrag()
            try? await Task.sleep(for: .seconds(pause), tolerance: .seconds(pause / 5))
            guard !Task.isCancelled else { return }
        }
        isReleaseReported = false
        dragEnded()
    }

    /// Puts the invisible windows up until the drag touches one or ends.
    private func waitForSensors() async {
        guard !Task.isCancelled else { return }
        sensors.show(sensorFrames(), isOnScreen: showsWindows)
        while mouse.isButtonPressed() {
            try? await Task.sleep(for: .seconds(DropPopupPace.sensorPause), tolerance: .seconds(DropPopupPace.sensorPause / 5))
            guard !Task.isCancelled else { return }
            // A drag that started right there and rests, or of a kind macOS doesn't tell about
            if mouse.isButtonPressed(), sensors.contains(mouse.location()),
               let hasMedia = Self.containsMedia(mouse.dragPasteboard()) {
                sensors.hide()
                return sensorsTouched(byMedia: hasMedia)
            }
        }
        dragEnded()
    }

    private func sensorsTouched(byMedia isMedia: Bool) {
        guard trackingTask != nil else { return }
        trackingTask?.cancel()
        trackingTask = nil
        isMediaDrag = isMedia
        // Anything else is left alone until the next press, so it can be dropped on what lies underneath
        guard isMedia else { return isIgnoringDrag = true }
        trackingTask = Task { [weak self] in await self?.followTouchedDrag() }
    }

    /// Shows the popup until the drag leaves it, and then goes back to waiting.
    private func followTouchedDrag() async {
        var slack = DropPopupLayout.sensorSlack
        while !Task.isCancelled, mouse.isButtonPressed() {
            let distance = updatePopup(slack: slack)
            slack = 0
            guard isShowingTarget || distance == 0 else { return await waitForSensors() }
            let pause = isShowingTarget ? DropPopupPace.sensorPause : DropPopupPace.movingPause
            try? await Task.sleep(for: .seconds(pause), tolerance: .seconds(pause / 5))
        }
        if !Task.isCancelled { dragEnded() }
    }

    /// Everywhere the popup would appear, on all displays.
    func sensorFrames() -> [CGRect] {
        let settings = appState.settings
        return NSScreen.screens.flatMap { screen in
            let visible = screen.visibleFrame
            let area = DropPopupLayout.sensorArea(
                visible: visible, screen: screen.frame,
                menuBarHeight: max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)
            )
            if settings.dropPopupCustomPosition {
                let point = settings.dropPopupPosition.center(display: screen.dropPopupDisplay, area: visible)
                return DropPopupLayout.sensors(spots: [point], edgesOf: nil, in: area)
            }
            let iconSpot = settings.dropPopupNearMenuBarIcon ? belowMenuBarIcon() ?? DropPopupLayout.top(of: visible) : nil
            return DropPopupLayout.sensors(
                spots: iconSpot.map { [$0] } ?? [], edgesOf: settings.dropPopupNearEdges ? visible : nil, in: area
            )
        }
    }

    /// Shows, moves or hides the popup for where the cursor is, and returns how long to wait before looking again.
    private func followDrag() -> Double {
        let distance = updatePopup()
        return DropPopupPace.pause(
            isShown: isShowingTarget, trigger: appState.settings.dropPopupTrigger,
            distance: distance, isReleaseReported: isReleaseReported
        )
    }

    /// Returns how far the cursor is from bringing up the popup.
    private func updatePopup(slack: CGFloat = 0) -> CGFloat {
        let cursor = mouse.location()
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(cursor, $0.frame, false) }) else { return .infinity }
        let area = screen.visibleFrame
        let settings = appState.settings

        if settings.dropPopupTrigger == .approaching, isShowingTarget {
            if DropPopupLayout.distance(cursor, center) > DropPopupLayout.dismissDistance { hide() }
            return 0
        }

        if settings.dropPopupCustomPosition {
            let point = settings.dropPopupPosition.center(display: screen.dropPopupDisplay, area: area)
            if settings.dropPopupTrigger == .approaching {
                // "Approaching" is measured from the chosen place, whichever screen edge or icon is near
                let distance = DropPopupLayout.distanceToTrigger(from: cursor, spots: [point], edgesOf: nil, slack: slack)
                guard distance == 0 else { return distance }
            }
            guard !isShowingTarget || point != center, !DropPopupLayout.isUnder(cursor, center: point) else { return 0 }
            showTarget(at: point)
            return 0
        }

        switch settings.dropPopupTrigger {
        case .immediately:
            // Move along when the drag crosses to another display
            guard !isShowingTarget || !screen.frame.contains(center) else { return 0 }
            switch settings.dropPopupPlacement {
            case .menuBarIcon:
                let point = belowMenuBarIcon() ?? DropPopupLayout.top(of: area)
                if !isShowingTarget || point != center { showTarget(at: point) }
            case .cursor: showTarget(at: DropPopupLayout.beside(cursor: cursor, side: settings.dropPopupCursorSide, in: area))
            case .top: showTarget(at: DropPopupLayout.top(of: area))
            case .bottom: showTarget(at: DropPopupLayout.bottom(of: area))
            }
            return 0
        case .approaching:
            let iconSpot = settings.dropPopupNearMenuBarIcon ? belowMenuBarIcon() ?? DropPopupLayout.top(of: area) : nil
            if let iconSpot, DropPopupLayout.distance(cursor, iconSpot) <= DropPopupLayout.menuBarIconDistance + slack {
                showTarget(at: iconSpot)
            } else if settings.dropPopupNearEdges, let point = DropPopupLayout.edge(near: cursor, in: area) {
                showTarget(at: point)
            }
            return DropPopupLayout.distanceToTrigger(
                from: cursor, spots: iconSpot.map { [$0] } ?? [], edgesOf: settings.dropPopupNearEdges ? area : nil,
                slack: slack
            )
        }
    }

    private func dragEnded() {
        trackingTask?.cancel()
        trackingTask = nil
        sensors.hide()
        guard isShown, case .target(let isHovering) = model.state else { return }
        // The drop itself is delivered just after the button is released
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(isHovering ? 1500 : 250))
            guard !Task.isCancelled, let self, self.trackingTask == nil, self.model.state.isTarget else { return }
            self.hide()
        }
    }

    /// `nil` while the drag's contents haven't been written yet.
    static func containsMedia(_ pasteboard: NSPasteboard) -> Bool? {
        guard let types = pasteboard.types, !types.isEmpty else { return nil }
        guard types.contains(.fileURL) else { return false }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let extensions = urls.map { (($0 as NSURL).filePathURL ?? $0).pathExtension }.filter { !$0.isEmpty }
        return extensions.contains(where: isMediaExtension)
    }

    static func isMediaExtension(_ ext: String) -> Bool {
        guard let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .video)
    }

    /// `nil` when the icon isn't on screen, for example because it is turned off.
    private func belowMenuBarIcon() -> CGPoint? {
        guard let icon = menuBarIconFrame(), icon.width > 0,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: icon.midX, y: icon.midY)) })
        else { return nil }
        return DropPopupLayout.below(icon: icon, in: screen.visibleFrame)
    }

    // MARK: - Uploading

    private func upload(_ urls: [URL]) {
        hideTask?.cancel()
        progressTask?.cancel()
        let manager: UploadManager = appState.uploadManager
        guard appState.settings.dropPopupShowsProgress else {
            hide()
            Task { _ = await manager.uploadBatch(urls: urls) }
            return
        }
        model.state = .uploading(nil)
        // Kept apart from the progress below, so a new drag that takes over the popup can't stop the upload
        let batch = Task { await manager.uploadBatch(urls: urls) }
        progressTask = Task { [weak self] in
            let batchId = await batch.value
            guard !Task.isCancelled else { return }
            if let batchId {
                self?.model.state = .uploading(batchId)
                while !manager.batchProgress(batchId).isFinished {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard !Task.isCancelled else { return }
                }
                self?.model.state = manager.batchProgress(batchId).hasFailures ? .failed : .done(batchId)
            } else {
                self?.model.state = .failed
            }
            try? await Task.sleep(for: .seconds(3))
            // Stay while the cursor is on the popup, so it doesn't vanish just before a click
            while !Task.isCancelled, self?.isCursorOnPopup == true {
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    private var isCursorOnPopup: Bool {
        isShown && DropPopupLayout.distance(mouse.location(), center) <= DropPopupLayout.diameter / 2
    }

    /// Opens the uploads in the app: the finished items in the Library, otherwise the upload dropdown.
    private func clicked() {
        guard isShown else { return }
        var finishedIds: [String] = []
        switch model.state {
        case .target:
            return
        case .uploading:
            break
        case .done(let batchId):
            finishedIds = appState.uploadManager.uploadedAssetIds(inBatch: batchId)
            progressTask?.cancel()
            hide()
        case .failed:
            progressTask?.cancel()
            hide()
        }

        onOpenWindow()
        Task { [appState] in
            if finishedIds.isEmpty {
                await appState.openUploadList()
            } else {
                await appState.waitForMainWindow()
                await appState.showUploadsInLibrary(assetIds: finishedIds)
            }
        }
    }

    // MARK: - Window

    private func showTarget(at point: CGPoint) {
        progressTask?.cancel()
        hideTask?.cancel()
        let panel = self.panel ?? makePanel()
        self.panel = panel
        center = point
        model.state = .target(isHovering: false)
        panel.ignoresMouseEvents = false
        panel.setCenter(point)
        if !isShown {
            isShown = true
            panel.alphaValue = 0
            if showsWindows { panel.orderFrontRegardless() }
        }
        fade(to: 1)
    }

    private func hide() {
        guard isShown else { return }
        isShown = false
        panel?.ignoresMouseEvents = true
        fade(to: 0)
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self, !self.isShown else { return }
            self.panel?.orderOut(nil)
            self.panel = nil
        }
    }

    private func fade(to alpha: CGFloat) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            panel?.animator().alphaValue = alpha
        }
    }

    private func makePanel() -> DropPopupPanel {
        let panel = DropPopupPanel()
        let frame = NSRect(origin: .zero, size: panel.frame.size)

        let content = NSView(frame: frame)
        let host = NSHostingView(rootView: DropPopupView(model: model, uploadManager: appState.uploadManager))
        host.frame = frame
        host.autoresizingMask = [.width, .height]
        content.addSubview(host)

        let dropView = PopupDropView(frame: frame)
        dropView.autoresizingMask = [.width, .height]
        dropView.onDragHoverChanged = { [weak self] isHovering in
            guard let self, self.model.state.isTarget else { return }
            self.model.state = .target(isHovering: isHovering)
        }
        dropView.onFilesDropped = { [weak self] urls in self?.upload(urls) }
        dropView.onClick = { [weak self] in self?.clicked() }
        content.addSubview(dropView)
        panel.contentView = content
        return panel
    }
}

extension NSScreen {
    /// Stays the same for a display when it is unplugged, or the Mac restarts.
    var dropPopupDisplay: String {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let id = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return localizedName }
        return CFUUIDCreateString(nil, id) as String
    }
}

/// A see-through window that floats above others without taking the focus from them.
private final class DropPopupPanel: NSPanel {
    init() {
        let side = DropPopupLayout.diameter + DropPopupLayout.padding * 2
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: side, height: side),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        // Dark glass keeps the white parts of the icon readable over any background
        appearance = NSAppearance(named: .darkAqua)
    }

    func setCenter(_ point: CGPoint) {
        setFrameOrigin(CGPoint(x: point.x - frame.width / 2, y: point.y - frame.height / 2))
    }
}

/// Lets the person drag a stand-in for the upload popup to where the popup should appear.
@Observable
@MainActor
final class DropPopupPlacer {
    private(set) var isPlacing = false
    @ObservationIgnored private var panel: DropPopupPanel?
    @ObservationIgnored private var closeObserver: NSObjectProtocol?
    @ObservationIgnored private(set) var center: CGPoint = .zero

    /// Shows the stand-in on the screen of the Settings window, where the popup would appear there now.
    func start(from position: DropPopupPosition, settingsWindow: NSWindow? = NSApp.keyWindow) {
        guard !isPlacing, let screen = settingsWindow?.screen ?? NSScreen.main else { return }
        let panel = DropPopupPanel()
        let host = NSHostingView(rootView: DropPopupView(model: DropPopupModel(), uploadManager: nil))
        host.frame = NSRect(origin: .zero, size: panel.frame.size)
        let dragView = PlacerDragView(frame: host.frame)
        dragView.onDrag = { [weak self] point in self?.move(to: point) }
        dragView.centerOnScreen = { [weak self] in self?.center ?? .zero }
        let content = NSView(frame: host.frame)
        content.addSubview(host)
        content.addSubview(dragView)
        panel.contentView = content
        self.panel = panel
        center = position.center(display: screen.dropPopupDisplay, area: screen.visibleFrame)
        panel.setCenter(center)
        panel.orderFrontRegardless()
        isPlacing = true

        if let settingsWindow {
            // A closed Settings window keeps its views, so they can't tell
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: settingsWindow, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.cancel() }
            }
        }
    }

    func move(to point: CGPoint) {
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? currentScreen
        guard let screen else { return }
        center = DropPopupLayout.clamped(point, to: screen.visibleFrame)
        panel?.setCenter(center)
    }

    /// Hides the stand-in and stores where it was left.
    func save(to position: inout DropPopupPosition) {
        if isPlacing, let screen = currentScreen {
            position.save(center, display: screen.dropPopupDisplay, area: screen.visibleFrame)
        }
        cancel()
    }

    func cancel() {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
        panel?.orderOut(nil)
        panel = nil
        isPlacing = false
    }

    private var currentScreen: NSScreen? {
        NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
    }
}

/// Reports where the stand-in is dragged. Takes no files, and clicks do nothing.
private final class PlacerDragView: NSView {
    var onDrag: ((CGPoint) -> Void)?
    var centerOnScreen: (() -> CGPoint)?
    private var grabOffset = CGSize.zero

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let mouse = NSEvent.mouseLocation, center = centerOnScreen?() ?? mouse
        grabOffset = CGSize(width: center.x - mouse.x, height: center.y - mouse.y)
    }

    override func mouseDragged(with event: NSEvent) {
        let mouse = NSEvent.mouseLocation
        onDrag?(CGPoint(x: mouse.x + grabOffset.width, y: mouse.y + grabOffset.height))
    }
}

/// The popup's drop target, which can also be clicked while another app is in front.
private final class PopupDropView: MediaDropView {
    var onClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}

private struct DropPopupView: View {
    let model: DropPopupModel
    /// `nil` while placing the popup, which shows no progress.
    let uploadManager: UploadManager?

    var body: some View {
        icon
            .symbolRenderingMode(.palette)
            .frame(width: DropPopupLayout.diameter, height: DropPopupLayout.diameter)
            .barBackground(in: Circle(), isAlwaysDark: true)
            .scaleEffect(model.state == .target(isHovering: true) ? 1.12 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.snappy(duration: 0.2), value: model.state)
    }

    @ViewBuilder
    private var icon: some View {
        switch model.state {
        case .target(let isHovering):
            Image(systemName: "photo.badge.plus")
                .font(.system(size: 26))
                .foregroundStyle(isHovering ? .blue : .green, .white)
                .accessibilityLabel("Drop to upload to Immich")
        case .uploading(let batchId):
            progressRing(batchId.flatMap { uploadManager?.batchProgress($0).fraction } ?? 0, color: .blue)
                .accessibilityLabel("Uploading")
        case .done(_):
            progressRing(1, color: .green)
                .accessibilityLabel("Upload complete")
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 36))
                .foregroundStyle(.white, .red)
                .accessibilityLabel("Upload failed")
        }
    }

    @ViewBuilder
    private func progressRing(_ value: Double, color: Color) -> some View {
        if #available(macOS 26.0, *) {
            Image(systemName: "arrow.up.circle", variableValue: value)
                .symbolVariableValueMode(.draw)
                .font(.system(size: 36))
                .foregroundStyle(.white, color)
                .animation(.linear(duration: 0.2), value: value)
        } else {
            // Symbols can't draw their own circle in part yet
            ZStack {
                Circle().stroke(color.opacity(0.3), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: value)
                    .stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "arrow.up")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.white)
            }
            .frame(width: 34, height: 34)
            .animation(.linear(duration: 0.2), value: value)
        }
    }
}
