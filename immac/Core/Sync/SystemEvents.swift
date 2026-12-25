import AppKit
import Network

/// Tells when the Mac wakes, is unlocked, changes networks, or a disk is connected or ejected.
@MainActor
final class SystemEvents {
    enum Event: Sendable {
        case wake, unlock
        case networkChanged
        /// A disk or network volume appeared or went away.
        case volumesChanged
    }

    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
    private let monitor = NWPathMonitor()

    init(onEvent: @escaping @MainActor @Sendable (Event) -> Void) {
        // All of these may arrive off the main thread
        let workspace = NSWorkspace.shared.notificationCenter
        let sources: [(NotificationCenter, Notification.Name, Event)] = [
            (workspace, NSWorkspace.didWakeNotification, .wake),
            (workspace, NSWorkspace.didMountNotification, .volumesChanged),
            (workspace, NSWorkspace.didUnmountNotification, .volumesChanged),
            (workspace, NSWorkspace.didRenameVolumeNotification, .volumesChanged),
            (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsUnlocked"), .unlock),
        ]
        for (center, name, event) in sources {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { @Sendable _ in
                Task { @MainActor in onEvent(event) }
            }
            observers.append((center, token))
        }

        nonisolated(unsafe) var known: String? // Only used on the monitor's own queue
        monitor.pathUpdateHandler = { @Sendable path in
            let state = Self.summary(of: path)
            defer { known = state }
            guard path.status == .satisfied, let known, known != state else { return }
            Task { @MainActor in onEvent(.networkChanged) }
        }
        monitor.start(queue: DispatchQueue(label: "amo.immac.system-events", qos: .utility))
    }

    isolated deinit {
        for (center, token) in observers { center.removeObserver(token) }
        monitor.cancel()
    }

    private nonisolated static func summary(of path: NWPath) -> String {
        "\(path.status) \(path.availableInterfaces.map(\.name)) \(path.gateways)"
    }
}
