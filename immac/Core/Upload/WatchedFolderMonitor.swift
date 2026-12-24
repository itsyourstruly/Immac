import Foundation

/// Optional watched-folder monitor using security-scoped bookmarks and `DispatchSource` filesystem events.
@MainActor
final class WatchedFolderMonitor {
    nonisolated(unsafe) private var source: DispatchSourceFileSystemObject?
    nonisolated(unsafe) private var fileDescriptor: Int32 = -1
    nonisolated(unsafe) private var activeURL: URL?
    private var knownFiles: Set<String> = []
    private var debounceTask: Task<Void, Never>?
    private let onNewMediaDetected: @MainActor ([URL]) -> Void

    init(onNewMediaDetected: @escaping @MainActor ([URL]) -> Void) {
        self.onNewMediaDetected = onNewMediaDetected
    }

    deinit {
        source?.cancel()
        if source == nil && fileDescriptor >= 0 {
            close(fileDescriptor)
        }
        activeURL?.stopAccessingSecurityScopedResource()
    }

    func startMonitoring(bookmarkData: Data?) {
        stop()
        guard let bookmarkData else { return }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else { return }
        guard url.startAccessingSecurityScopedResource() else { return }

        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else {
            url.stopAccessingSecurityScopedResource()
            return
        }

        self.activeURL = url
        self.fileDescriptor = fd
        self.knownFiles = Set(StreamingUploadBuilder.scanMediaURLs(from: [url]).map(\.path))

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend],
            queue: .global(qos: .utility)
        )
        src.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.scheduleScan()
            }
        }
        src.setCancelHandler {
            close(fd)
        }
        self.source = src
        src.resume()
    }

    func stop() {
        debounceTask?.cancel()
        debounceTask = nil
        if let src = source {
            src.cancel()
            source = nil
        } else if fileDescriptor >= 0 {
            close(fileDescriptor)
        }
        fileDescriptor = -1
        if let url = activeURL {
            url.stopAccessingSecurityScopedResource()
            activeURL = nil
        }
    }

    private func scheduleScan() {
        debounceTask?.cancel()
        guard let folder = activeURL else { return }
        debounceTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .utility) {
                StreamingUploadBuilder.scanMediaURLs(from: [folder])
            }.value
            let newURLs = found.filter { !knownFiles.contains($0.path) }
            if !newURLs.isEmpty {
                for u in newURLs { knownFiles.insert(u.path) }
                onNewMediaDetected(newURLs)
            }
        }
    }
}
