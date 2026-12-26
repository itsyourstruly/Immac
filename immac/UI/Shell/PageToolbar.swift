import AppKit
import SwiftUI

/// The way back from an album or person that was opened from a page.
struct PageBack {
    let id: UUID
    /// The page it goes back to.
    let title: String
    let go: @MainActor () -> Void
}

extension View {
    /// Offers the way back in the toolbar, and with a swipe to the right on the trackpad.
    func pageBack(to title: String, in appState: AppState, onBack: @escaping @MainActor () -> Void) -> some View {
        modifier(PageBackModifier(appState: appState, title: title, onBack: onBack))
    }
}

private struct PageBackModifier: ViewModifier {
    let appState: AppState
    let title: String
    let onBack: @MainActor () -> Void

    @State private var id = UUID()
    @State private var swipe = BackSwipe()

    func body(content: Content) -> some View {
        content
            .onAppear {
                appState.pageBack = PageBack(id: id, title: title) { [appState, onBack] in
                    appState.selectedAssetIds.removeAll()
                    onBack()
                }
                swipe.start(for: appState)
            }
            .onDisappear {
                swipe.stop()
                // Another one may have been opened already
                if appState.pageBack?.id == id { appState.pageBack = nil }
            }
    }
}

/// Goes back a page when two fingers swipe to the right. The photo viewer has its own swipes.
@MainActor
private final class BackSwipe {
    private enum Axis { case undecided, horizontal, vertical }

    private static let distance: CGFloat = 70
    private var monitor: Any?
    private var axis = Axis.vertical
    private var travel = CGSize.zero

    func start(for appState: AppState) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak appState] event in
            guard let self, let appState else { return event }
            return self.handle(event, appState)
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handle(_ event: NSEvent, _ appState: AppState) -> NSEvent? {
        guard event.hasPreciseScrollingDeltas, !appState.isViewerVisible, let back = appState.pageBack,
              let page = appState.gridBridge.overlayContainerView, event.window === page.window,
              page.bounds.contains(page.convert(event.locationInWindow, from: nil)) else {
            axis = .vertical
            return event
        }
        switch event.phase {
        case .began:
            axis = .undecided
            travel = .zero
        case .changed:
            let direction: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
            travel.width += event.scrollingDeltaX * direction
            travel.height += event.scrollingDeltaY * direction
            if axis == .undecided, hypot(travel.width, travel.height) >= 6 {
                axis = abs(travel.width) > abs(travel.height) * 1.5 ? .horizontal : .vertical
            }
        case .ended:
            if axis == .horizontal, travel.width > Self.distance { back.go() }
            return event
        default:
            break
        }
        // The page stays still while it is swiped sideways
        return axis == .horizontal && event.phase != .cancelled ? nil : event
    }
}

/// How much of the toolbar the name of an album or person can take. Without the room for all of it, macOS would put it in a menu.
@Observable
@MainActor
final class PageNameRoom {
    private(set) var width: CGFloat = 260

    func fit(pageWidth: CGFloat) {
        // What the buttons and the search field take, or its icon where there is too little left for the name.
        // In steps, so the name isn't laid out for every frame of a resize.
        let room = pageWidth - 640 >= 80 ? pageWidth - 640 : pageWidth - 340
        let free = (room / 10).rounded(.down) * 10
        let fitting = min(260, max(30, free))
        if fitting != width { width = fitting }
    }
}

/// The name of an album or person, in the middle of the toolbar. One that is too long slides to the left and comes back.
struct PageName: View {
    let name: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var width: CGFloat = 1
    @State private var isAtEnd = false

    @Environment(PageNameRoom.self) private var available: PageNameRoom?

    private var room: CGFloat { available?.width ?? 260 }
    private var overflow: CGFloat { max(0, width - room) }

    var body: some View {
        Text(name)
            .font(.headline)
            .lineLimit(1)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .offset(x: isAtEnd ? -overflow : 0)
            .frame(width: min(width, room), alignment: .leading)
            .clipped()
            .contentShape(Rectangle())
            .task(id: overflow) {
                isAtEnd = false
                guard overflow > 0, !reduceMotion else { return }
                let duration = max(1, overflow / 40)
                while true {
                    for (end, pause) in [(true, 3.0), (false, 1.5)] {
                        guard (try? await Task.sleep(for: .seconds(pause))) != nil else { return }
                        withAnimation(.easeInOut(duration: duration)) { isAtEnd = end }
                        guard (try? await Task.sleep(for: .seconds(duration))) != nil else { return }
                    }
                }
            }
    }
}

extension View {
    /// Colors an icon in the toolbar. Without a color, while it is disabled or while the window is in the background,
    /// macOS picks the color, so every icon turns gray alike.
    func toolbarIconColor(_ color: Color?) -> some View { modifier(ToolbarIconColor(color: color)) }
}

private struct ToolbarIconColor: ViewModifier {
    let color: Color?

    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        if let color, appearsActive, isEnabled {
            content.foregroundStyle(color)
        } else {
            content
        }
    }
}
