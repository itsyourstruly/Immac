import AppKit

extension AppState {
    /// Command-A. The menu command takes the shortcut from the system's own, so it has to look after text as well.
    func selectAll() {
        let window = NSApp.keyWindow
        if Self.selectsPhotos(in: window, gridWindow: gridBridge.hostView?.window) {
            gridBridge.selectAll()
        } else {
            NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
        }
    }

    /// Not while typing, and not from another window or a sheet in front of the photos.
    static func selectsPhotos(in window: NSWindow?, gridWindow: NSWindow?) -> Bool {
        guard let window, let gridWindow else { return window == nil }
        return window === gridWindow && !(window.firstResponder is NSText)
    }
}
