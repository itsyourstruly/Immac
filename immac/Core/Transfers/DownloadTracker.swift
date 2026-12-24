import Foundation
import Observation
import Synchronization

/// Gives access to a running download's byte counts, without taking part in the download.
nonisolated final class DownloadProbe: NSObject, URLSessionTaskDelegate, Sendable {
    private let task = Mutex<URLSessionTask?>(nil)

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        self.task.withLock { $0 = task }
    }

    var received: Int64 { task.withLock { $0?.countOfBytesReceived } ?? 0 }
    /// `nil` when the server didn't say how large the file is.
    var expected: Int64? {
        let count = task.withLock { $0?.countOfBytesExpectedToReceive } ?? 0
        return count > 0 ? count : nil
    }
}

struct DownloadFile: Sendable {
    /// What the size should be, until the server says so.
    var size: Int64?
    /// Where the person will find it, or `nil` for files that are only passed on.
    var folder: URL?
}

/// Photos dragged out together. They become downloads once the first of them is dropped somewhere.
@MainActor
final class DraggedFiles {
    fileprivate let sizes: [String: Int64?]
    fileprivate var ids: [String: UUID]?

    init(sizes: [String: Int64?]) { self.sizes = sizes }
}

/// Follows the downloads the person started: originals, archives, sharing, copying and dragging out.
@Observable
@MainActor
final class DownloadTracker {
    struct Item: Identifiable, Equatable {
        enum State: Equatable {
            case waiting, running, done, cancelled
            case failed(String)

            var isActive: Bool { self == .waiting || self == .running }
        }

        let id = UUID()
        let group: UUID
        let folder: URL?
        var expected: Int64?
        var received: Int64 = 0
        var state = State.waiting
        /// Short preparations stay out of sight.
        var isShown: Bool
        var savedFile: URL?
    }

    private(set) var items: [Item] = []
    /// Everything received so far, to measure the speed with.
    @ObservationIgnored private(set) var bytesReceived: Int64 = 0
    @ObservationIgnored private var probes: [UUID: DownloadProbe] = [:]
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    /// Adds files that will be downloaded one after another or together.
    /// With `showAfter`, they are only shown when they take longer than that.
    func add(_ files: [DownloadFile], showAfter delay: Duration? = nil) -> [UUID] {
        if !items.contains(where: \.state.isActive) {
            items.removeAll { if case .failed = $0.state { false } else { true } }
        }
        let group = UUID()
        let new = files.map { Item(group: group, folder: $0.folder.flatMap(Self.visibleFolder), expected: $0.size, isShown: delay == nil) }
        items += new
        if let delay {
            Task {
                try? await Task.sleep(for: delay)
                guard items.contains(where: { $0.group == group && $0.state.isActive }) else { return }
                for index in items.indices where items[index].group == group { items[index].isShown = true }
            }
        }
        return new.map(\.id)
    }

    /// Runs one of the added downloads, which returns where it saved the file.
    func run(_ id: UUID, _ download: @Sendable (DownloadProbe) async throws -> URL) async throws -> URL {
        let probe = DownloadProbe()
        probes[id] = probe
        change(id) { $0.state = .running }
        startPolling()
        do {
            let file = try await download(probe)
            end(id, .done, file)
            return file
        } catch {
            let isCancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            end(id, isCancelled ? .cancelled : .failed(ShortReason.of(error)))
            throw error
        }
    }

    /// The download for a dragged photo that was dropped in `folder`.
    func add(dropped assetId: String, size: Int64?, of drag: DraggedFiles?, in folder: URL) -> UUID {
        if let drag {
            if drag.ids == nil {
                let assets = Array(drag.sizes)
                drag.ids = Dictionary(uniqueKeysWithValues: zip(
                    assets.map(\.key), add(assets.map { DownloadFile(size: $0.value, folder: folder) })
                ))
            }
            if let id = drag.ids?[assetId], items.contains(where: { $0.id == id && $0.state == .waiting }) { return id }
        }
        return add([DownloadFile(size: size, folder: folder)])[0]
    }

    /// Files that won't be tried any more, because of a problem with an earlier one.
    func failWaiting(_ ids: [UUID], _ error: any Error) {
        for id in ids {
            change(id) { if $0.state == .waiting { $0.state = .failed(ShortReason.of(error)) } }
        }
    }

    func setExpected(_ id: UUID, _ size: Int64) {
        change(id) { if $0.expected == nil { $0.expected = size } }
    }

    func dismissFailures() {
        items.removeAll { if case .failed = $0.state { true } else { false } }
    }

    // MARK: - What to show

    var failures: [String] {
        items.compactMap { if case .failed(let reason) = $0.state { reason } else { nil } }
    }

    /// Weighed by size. Files of unknown size count as an average one that is either finished or not.
    var parts: [TransferPart] {
        let shown = items.filter(\.isShown)
        let sizes = shown.compactMap { item in item.expected.flatMap { $0 > 0 ? Double($0) : nil } }
        let average = sizes.isEmpty ? 1 : sizes.reduce(0, +) / Double(sizes.count)
        return shown.map { item in
            let expected = item.expected.map(Double.init) ?? 0
            let phase: TransferPart.Phase = switch item.state {
            case .waiting, .running: .running
            case .done: .succeeded
            case .cancelled: .cancelled
            case .failed: .failed
            }
            return TransferPart(
                id: item.id, weight: expected > 0 ? expected / average : 1,
                fraction: expected > 0 ? Double(item.received) / expected : 0, phase: phase
            )
        }
    }

    /// The latest finished file of the current downloads, otherwise the folder they go to.
    var placeInFinder: URL? {
        let shown = items.filter(\.isShown)
        return shown.last { $0.savedFile != nil && $0.folder != nil }?.savedFile
            ?? (shown.last { $0.state == .running && $0.folder != nil } ?? shown.last { $0.folder != nil })?.folder
    }

    // MARK: - Following

    private func change(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items[index]
        change(&item)
        if item != items[index] { items[index] = item }
    }

    private func end(_ id: UUID, _ state: Item.State, _ file: URL? = nil) {
        read(id)
        probes[id] = nil
        change(id) {
            $0.state = state
            $0.savedFile = file
            if case .failed = state { $0.isShown = true }
        }
        guard let group = items.first(where: { $0.id == id })?.group,
              items.contains(where: { $0.group == group && $0.state == .waiting }) else { return }
        // Not every app takes all the photos dropped on it
        Task {
            try? await Task.sleep(for: .seconds(5))
            guard !items.contains(where: { $0.group == group && $0.state == .running }) else { return }
            for index in items.indices where items[index].group == group && items[index].state == .waiting {
                items[index].state = .cancelled
            }
        }
    }

    private func read(_ id: UUID) {
        guard let probe = probes[id] else { return }
        let received = probe.received, expected = probe.expected
        change(id) {
            bytesReceived += max(received - $0.received, 0)
            $0.received = max(received, $0.received)
            if let expected { $0.expected = expected }
        }
    }

    /// Looks at the counters now and then, which costs the downloads nothing.
    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task {
            while !probes.isEmpty {
                try? await Task.sleep(for: .milliseconds(250))
                for id in Array(probes.keys) { read(id) }
            }
            pollTask = nil
        }
    }

    /// Apps like Messages take dropped files in a hidden folder of their own.
    private static func visibleFolder(_ url: URL) -> URL? {
        let path = url.path
        return path.contains("/Library/Containers/") || path.contains("/Library/Group Containers/")
            || path.contains("/Library/Messages/") || path.contains("/Library/Caches/") || path.hasPrefix("/private/var/") || path.hasPrefix("/var/") ? nil : url
    }
}
