import AppKit

/// The upload popup and the settings around the menu bar icon. Nothing here shows up on the screen or uses the real mouse.
@MainActor
enum DropPopupSelfTest {
    static func run(check: (Bool, String) -> Void) async {
        let suite = "immac-selftest-\(UUID().uuidString)"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        guard let defaults = UserDefaults(suiteName: suite),
              let database = try? DatabaseManager(at: folder.appendingPathComponent("library.sqlite")) else { return check(false, "The popup checks could be set up") }
        let app = AppState(settings: AppSettings(defaults: defaults), database: database)
        checkIcon(app, defaults, check)
        checkPlaces(check)
        checkSensors(check)
        await checkDrags(app, check)
    }

    private static func checkIcon(_ app: AppState, _ defaults: UserDefaults, _ check: (Bool, String) -> Void) {
        let settings = app.settings
        check(settings.showMenuBarIcon && !settings.isMenuBarIconShown, "The menu bar icon is on by default, and needs Run in Background")
        settings.runInBackground = true
        check(settings.isMenuBarIconShown && !settings.isInvisibleWhenClosed, "Run in Background shows the menu bar icon")
        settings.showMenuBarIcon = false
        check(!settings.isMenuBarIconShown && !settings.isInvisibleWhenClosed && !AppSettings(defaults: defaults).showMenuBarIcon,
              "Turning the menu bar icon off is saved, and the Dock icon still shows the app")
        settings.hideDockIcon = true
        check(settings.isInvisibleWhenClosed && settings.opensInMenuBarAtLogin, "Without both icons the app is invisible, and opens no window at login")

        let delegate = AppDelegate()
        delegate.appState = app
        check(!delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared), "Without the menu bar icon, closing the window leaves the app running")
        check(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow, "Command-Q quits it")
        settings.runInBackground = false
        check(!settings.isInvisibleWhenClosed && delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared),
              "Without Run in Background, closing the window quits as before")
        settings.showMenuBarIcon = true
        settings.hideDockIcon = false
    }

    private static func checkPlaces(_ check: (Bool, String) -> Void) {
        let screen = CGRect(x: -1512, y: 100, width: 1512, height: 982)
        let visible = CGRect(x: -1512, y: 170, width: 1512, height: 879)
        let area = DropPopupLayout.sensorArea(visible: visible, screen: screen, menuBarHeight: 33)
        check(area == visible, "The invisible windows stay below the menu bar and off the Dock")
        let hidden = DropPopupLayout.sensorArea(visible: screen, screen: screen, menuBarHeight: 33)
        check(hidden.maxY == screen.maxY - 33 && hidden.minY == screen.minY, "They leave room for a menu bar that is hidden, too")

        let icon = DropPopupLayout.below(icon: CGRect(x: -400, y: 1049, width: 24, height: 33), in: visible)
        let custom = CGPoint(x: -700, y: 500), slack = DropPopupLayout.sensorSlack
        for (name, spots, edges) in [("icon and edges", [icon], true), ("icon", [icon], false), ("edges", [], true), ("chosen place", [custom], false)] as [(String, [CGPoint], Bool)] {
            let frames = DropPopupLayout.sensors(spots: spots, edgesOf: edges ? visible : nil, in: area)
            var isSame = true
            for x in stride(from: visible.minX + 3.5, to: visible.maxX, by: 7) {
                for y in stride(from: visible.minY + 3.5, to: visible.maxY, by: 7) {
                    let point = CGPoint(x: x, y: y), count = frames.count { $0.contains(point) }
                    func distance(_ slack: CGFloat) -> CGFloat {
                        DropPopupLayout.distanceToTrigger(from: point, spots: spots, edgesOf: edges ? visible : nil, slack: slack)
                    }
                    // At most one window anywhere, everywhere the popup appears, and hardly anywhere else
                    if count > 1 || (count == 0 && distance(-slack) == 0) || (count == 1 && distance(slack) > 0) { isSame = false }
                }
            }
            check(isSame && !frames.isEmpty && frames.allSatisfy(area.contains), "The invisible windows cover where the popup appears: \(name)")
        }
        check(DropPopupLayout.menuBarIconDistance + slack < DropPopupLayout.dismissDistance, "A popup they bring up doesn't go away at once")
        let small = CGRect(x: 0, y: 0, width: 180, height: 180)
        check(DropPopupLayout.sensors(spots: [], edgesOf: small, in: small) == [small], "A tiny display is all edge")
    }

    private static func checkSensors(_ check: (Bool, String) -> Void) {
        let panel = DropSensorPanel(frame: CGRect(x: 10, y: 20, width: 300, height: 100))
        check(!panel.canBecomeKey && !panel.canBecomeMain && !panel.ignoresMouseEvents && panel.styleMask.contains(.nonactivatingPanel)
            && panel.level < .statusBar && panel.level > .floating, "The invisible windows take no focus, and are below the popup")
        check(panel.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]) && panel.isExcludedFromWindowsMenu
            && panel.sharingType == .none && !panel.isAccessibilityElement() && !panel.sensor.isAccessibilityElement(),
              "They are on every Space, and not in Mission Control, the Window menu, screenshots or accessibility")

        // Drawn over black and white, as on the screen
        var changes: [Int] = []
        for background in [NSColor.black, .white] {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            let rect = NSRect(x: 0, y: 0, width: 4, height: 4)
            background.setFill()
            rect.fill()
            let before = bitmap.bitmapData.map { Int($0[0]) } ?? 0
            DropSensorPanel.color.setFill()
            rect.fill(using: .sourceOver)
            NSGraphicsContext.current?.flushGraphics()
            changes.append(abs((bitmap.bitmapData.map { Int($0[0]) } ?? 999) - before))
            NSGraphicsContext.restoreGraphicsState()
        }
        check(changes.count == 2 && changes.allSatisfy { $0 <= 1 }, "They can't be seen on black or white (\(changes) of 255)")
    }

    /// Goes through drags as macOS would report them.
    private static func checkDrags(_ app: AppState, _ check: (Bool, String) -> Void) async {
        guard let screen = NSScreen.main else { return check(true, "No display, so no drags to check") }
        app.credentials = StoredCredentials(serverURL: URL(string: "http://stand-in.test/api")!, authMode: .apiKey, secret: "none", userId: "me")
        app.settings.dropPopupTrigger = .approaching
        let pasteboard = NSPasteboard(name: .init("immac-selftest-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let visible = screen.visibleFrame, middle = CGPoint(x: visible.midX, y: visible.midY)
        var isPressed = false, cursor = middle
        let popup = DropPopupController(
            appState: app, mouse: DropPopupMouse(isButtonPressed: { isPressed }, location: { cursor }, dragPasteboard: { pasteboard }),
            showsWindows: false, menuBarIconFrame: { nil }, onOpenWindow: {}
        )
        let sensors = popup.sensors
        func write(_ items: [any NSPasteboardWriting]) {
            pasteboard.clearContents()
            pasteboard.writeObjects(items)
        }
        func press(_ items: [any NSPasteboardWriting]) async {
            cursor = middle
            isPressed = true
            popup.handle(.leftMouseDown)
            popup.handle(.leftMouseDragged)
            write(items)
            await wait { sensors.isShown }
        }
        func release() {
            isPressed = false
            popup.handle(.leftMouseUp)
        }
        /// Moves onto the invisible window at the left edge, and returns what it answers.
        func touch(source: Any? = nil) async -> (answer: NSDragOperation, accepts: Bool, ignores: Bool)? {
            cursor = CGPoint(x: visible.minX + 90, y: visible.midY)
            guard let panel = sensors.panels.first(where: { $0.frame.contains(cursor) }) else { return nil }
            let drag = DragStandIn(pasteboard, source: source)
            let answer = panel.sensor.draggingEntered(drag)
            let ignores = panel.ignoresMouseEvents && !sensors.isShown
            let accepts = panel.sensor.prepareForDragOperation(drag) || panel.sensor.performDragOperation(drag)
            try? await Task.sleep(for: .milliseconds(80))
            return (answer, accepts, ignores)
        }
        let photo = URL(fileURLWithPath: "/tmp/photo.jpg") as NSURL, document = URL(fileURLWithPath: "/tmp/paper.pdf") as NSURL

        check(DropPopupController.containsMedia(pasteboard) == nil, "Nothing is known about an empty drag")
        await press([document, photo])
        check(sensors.isShown && !popup.isShowingTarget, "A drag puts the invisible windows up")
        let isEverywhere = NSScreen.screens.allSatisfy { screen in sensors.panels.contains { screen.frame.contains($0.frame) } }
        check(isEverywhere && !sensors.contains(middle), "They are on every display, and leave the middle free")
        let first = await touch()
        check(first?.answer == [] && first?.accepts == false && first?.ignores == true, "Touched, they take nothing and let the drag through at once")
        check(popup.isShowingTarget && !sensors.isShown && !DropPopupLayout.isUnder(cursor, center: popup.center), "Media brings up the popup beside the cursor")
        cursor = middle
        await wait { sensors.isShown }
        check(sensors.isShown && !popup.isShowingTarget, "Moving away hides the popup and puts the windows back")
        let second = await touch()
        check(second?.ignores == true && popup.isShowingTarget, "Coming near again brings it back")
        release()
        await wait { !popup.isShowingTarget }
        check(!popup.isShowingTarget && !sensors.isShown && app.uploadManager.items.isEmpty, "Releasing beside the popup uploads nothing, and everything goes")

        await press([photo])
        release()
        check(!sensors.isShown, "Releasing anywhere takes the invisible windows away")
        await press([photo])
        isPressed = false
        await wait { !sensors.isShown }
        check(!sensors.isShown, "Also when macOS doesn't tell about the release")
        await press([photo])
        isPressed = false
        cursor = CGPoint(x: visible.minX + 90, y: visible.midY)
        _ = await touch()
        check(!popup.isShowingTarget && app.uploadManager.items.isEmpty, "Released just as it touches one, nothing appears and nothing is uploaded")
        release()

        for (name, items, source) in [("A document", [document], nil), ("Text", ["Hello" as NSString], nil), ("A photo from immac itself", [photo], app)] as [(String, [any NSPasteboardWriting], Any?)] {
            await press(items)
            let answer = await touch(source: source)
            popup.handle(.leftMouseDragged)
            try? await Task.sleep(for: .milliseconds(150))
            check(answer?.answer == [] && !sensors.isShown && !popup.isShowingTarget && popup.isIgnoringDrag, "\(name) takes the invisible windows away until the next press")
            release()
        }
        await press([photo])
        check(sensors.isShown, "The next press starts over")
        cursor = CGPoint(x: visible.midX, y: visible.minY + 50)
        await wait { popup.isShowingTarget }
        check(popup.isShowingTarget, "A drag that rests where macOS didn't tell about it is noticed as well")
        release()

        await press([photo])
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await wait { sensors.isShown }
        check(sensors.isShown, "New displays get their own invisible windows")
        app.settings.dropPopupEnabled = false
        popup.handle(.leftMouseUp)
        check(!sensors.isShown, "And they go with the drag")
        isPressed = false

        // Something pressed and moved that is no drag of anything
        isPressed = true
        popup.handle(.leftMouseDown)
        popup.handle(.leftMouseDragged)
        await wait { popup.isIgnoringDrag }
        check(popup.isIgnoringDrag && !sensors.isShown, "Without anything dragged, no invisible windows appear")
        release()
    }

    private static func wait(seconds: Double = 4, until isDone: () -> Bool) async {
        let end = Date() + seconds
        while !isDone(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }
}

@MainActor
private final class DragStandIn: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingSource: Any?

    @MainActor init(_ pasteboard: NSPasteboard, source: Any?) {
        draggingPasteboard = pasteboard
        draggingSource = source
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .move] }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
    func resetSpringLoading() {}
}
