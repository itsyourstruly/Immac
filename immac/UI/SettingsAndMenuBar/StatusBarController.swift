import Foundation
import AppKit
import UniformTypeIdentifiers

/// Drop-target overlay installed on `NSStatusItem.button` to support dropping photos/videos/folders
/// directly onto the macOS menu bar icon.
final class StatusItemDropView: NSView {
    var onFilesDropped: (([URL]) -> Void)?
    var onDragHoverChanged: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) else {
            return []
        }
        onDragHoverChanged?(true)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onDragHoverChanged?(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onDragHoverChanged?(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onDragHoverChanged?(false)
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else {
            return false
        }
        onFilesDropped?(urls)
        return true
    }
}

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private let appState: AppState
    private let onOpenWindow: () -> Void
    private var refreshTimer: Timer?

    private let uploadStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let syncMenuItem = NSMenuItem(title: "Sync Now", action: #selector(handleSyncNow), keyEquivalent: "")
    private let lastSyncedItem = NSMenuItem(title: "Last synced: Never", action: nil, keyEquivalent: "")

    init(appState: AppState, onOpenWindow: @escaping () -> Void) {
        self.appState = appState
        self.onOpenWindow = onOpenWindow
        super.init()
        menu.delegate = self
        setupMenu()
    }

    func setVisible(_ visible: Bool) {
        if visible {
            if statusItem == nil {
                installStatusItem()
            }
        } else {
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                statusItem = nil
            }
            refreshTimer?.invalidate()
            refreshTimer = nil
        }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else { return }

        let symbol = NSImage(systemSymbolName: "photo.stack", accessibilityDescription: "immac")
        symbol?.isTemplate = true
        button.image = symbol

        let dropView = StatusItemDropView(frame: button.bounds)
        dropView.autoresizingMask = [.width, .height]
        dropView.onFilesDropped = { [weak self] urls in
            guard let self else { return }
            self.appState.uploadManager.enqueue(urls: urls)
            self.appState.showToast("Uploading \(urls.count) item(s) in background")
        }
        dropView.onDragHoverChanged = { [weak button] hovering in
            button?.contentTintColor = hovering ? .systemBlue : nil
        }
        button.addSubview(dropView)
        item.menu = self.menu
        self.statusItem = item
    }

    private func setupMenu() {
        menu.autoenablesItems = false

        let openItem = NSMenuItem(title: "Open", action: #selector(handleOpen), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let uploadItem = NSMenuItem(title: "Upload…", action: #selector(handleUpload), keyEquivalent: "")
        uploadItem.target = self
        menu.addItem(uploadItem)

        uploadStatusItem.isEnabled = false
        uploadStatusItem.isHidden = true
        menu.addItem(uploadStatusItem)

        menu.addItem(.separator())

        syncMenuItem.target = self
        menu.addItem(syncMenuItem)

        // Subtle secondary line directly underneath "Sync Now"
        lastSyncedItem.isEnabled = false
        menu.addItem(lastSyncedItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateDynamicMenuItems()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateDynamicMenuItems()
            }
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    private func updateDynamicMenuItems() {
        if let summary = appState.uploadManager.statusSummary {
            uploadStatusItem.title = summary
            uploadStatusItem.isHidden = false
        } else {
            uploadStatusItem.isHidden = true
        }

        syncMenuItem.title = appState.isSyncing ? "Syncing…" : "Sync Now"
        syncMenuItem.isEnabled = !appState.isSyncing && appState.credentials != nil

        let text = Self.relativeLastSyncString(from: appState.settings.lastSyncedAt)
        let attr = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        lastSyncedItem.attributedTitle = attr
    }

    static func relativeLastSyncString(from date: Date?) -> String {
        guard let date else { return "Last synced: Never" }
        let seconds = Date().timeIntervalSince(date)
        if seconds < 45 {
            return "Last synced: Just now"
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Last synced: \(formatter.localizedString(for: date, relativeTo: Date()))"
    }

    @objc private func handleOpen() {
        onOpenWindow()
    }

    @objc private func handleUpload() {
        NSApp.activate(ignoringOtherApps: true)
        appState.uploadManager.openUploadPanel()
    }

    @objc private func handleSyncNow() {
        Task { @MainActor in
            await appState.performDeltaSync()
            updateDynamicMenuItems()
        }
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
