import Foundation
import Network

/// Energy-efficient background sync scheduler using `NSBackgroundActivityScheduler` and `NWPathMonitor`.
@MainActor
final class BackgroundSyncScheduler {
    nonisolated(unsafe) private var scheduler: NSBackgroundActivityScheduler?
    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "amo.immac.network-monitor")
    private var isConstrained = false
    private var isExpensive = false
    private var isSatisfied = true

    private let onTriggerSync: @MainActor () -> Void
    private var pauseOnLowPowerOrConstrained: Bool = true

    init(onTriggerSync: @escaping @MainActor () -> Void) {
        self.onTriggerSync = onTriggerSync
        monitor.pathUpdateHandler = { [weak self] path in
            let constrained = path.isConstrained
            let expensive = path.isExpensive
            let satisfied = (path.status == .satisfied)
            Task { @MainActor in
                self?.isConstrained = constrained
                self?.isExpensive = expensive
                self?.isSatisfied = satisfied
            }
        }
        monitor.start(queue: monitorQueue)
    }

    deinit {
        monitor.cancel()
        scheduler?.invalidate()
    }

    func configure(intervalMinutes: Double, pauseOnLowPowerOrConstrained: Bool) {
        self.pauseOnLowPowerOrConstrained = pauseOnLowPowerOrConstrained
        scheduler?.invalidate()
        scheduler = nil

        let clamped = intervalMinutes.rounded()
        guard clamped >= 1 else { return } // 0 = Off (Manual & Push only)

        let activity = NSBackgroundActivityScheduler(identifier: "amo.immac.background-sync")
        activity.repeats = true
        activity.interval = clamped * 60.0
        activity.tolerance = min(120.0, clamped * 15.0)
        activity.qualityOfService = .utility

        activity.schedule { [weak self] completion in
            Task { @MainActor in
                guard let self else {
                    completion(.finished)
                    return
                }
                if !self.isSatisfied {
                    completion(.deferred)
                    return
                }
                if self.pauseOnLowPowerOrConstrained && (ProcessInfo.processInfo.isLowPowerModeEnabled || self.isConstrained || self.isExpensive) {
                    completion(.deferred)
                    return
                }
                self.onTriggerSync()
                completion(.finished)
            }
        }

        self.scheduler = activity
    }

    func stop() {
        scheduler?.invalidate()
        scheduler = nil
    }
}
