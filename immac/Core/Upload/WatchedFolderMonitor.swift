import Foundation

/// Remembers which watched-folder files were dealt with, so files added while the app was closed are found
/// on the next launch, and photos later deleted from Immich aren't uploaded again.
struct WatchedFolderRecord: Codable, Equatable {
    var folderPath: String
    /// File path to the size and date it had when it was handled. A replaced file counts as new.
    var handled: [String: String] = [:]

    static func signature(of url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return nil }
        let modified = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size.int64Value)-\(Int(modified))"
    }

    static func signatures(in folder: URL) -> [String: String] {
        var result: [String: String] = [:]
        for url in StreamingUploadBuilder.scanMediaURLs(from: [folder]) {
            if let signature = signature(of: url) { result[url.path] = signature }
        }
        return result
    }

    static func fileURL(for folderId: UUID) -> URL? {
        guard let base = try? DatabaseManager.defaultDatabaseURL().deletingLastPathComponent() else { return nil }
        let directory = base.appendingPathComponent("watched-folders", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(folderId.uuidString).json")
    }

    /// Where the record was kept when only one folder could be watched.
    static func legacyFileURL() -> URL? {
        try? DatabaseManager.defaultDatabaseURL()
            .deletingLastPathComponent()
            .appendingPathComponent("watched-folder.json")
    }

    /// The saved record, or `nil` if there is none for this folder.
    static func load(for folder: URL, from fileURL: URL?) -> WatchedFolderRecord? {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let saved = try? JSONDecoder().decode(WatchedFolderRecord.self, from: data),
              saved.folderPath == folder.path else { return nil }
        return saved
    }

    /// The record of a folder that may have been renamed or moved since, with its files at their new place.
    static func load(movedTo folder: URL, from fileURL: URL?) -> WatchedFolderRecord? {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              var saved = try? JSONDecoder().decode(WatchedFolderRecord.self, from: data) else { return nil }
        let oldPrefix = saved.folderPath + "/"
        saved.folderPath = folder.standardizedFileURL.path // written like the paths a scan finds
        saved.handled = Dictionary(saved.handled.map { path, signature in
            (path.hasPrefix(oldPrefix) ? saved.folderPath + "/" + path.dropFirst(oldPrefix.count) : path, signature)
        }, uniquingKeysWith: { first, _ in first })
        return saved
    }

    func save(to fileURL: URL?) {
        guard let fileURL, let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

/// Runs one monitor per watched folder, and keeps an eye out for folders that went missing.
@MainActor
final class WatchedFolders {
    private var folders: [WatchedFolder] = []
    private var catchUp = true
    private var monitors: [UUID: WatchedFolderMonitor] = [:]
    /// Folders watched since the app started. What was added while one was missing is uploaded even without `catchUp`.
    private var watchedBefore: Set<UUID> = []
    private var missing: Set<UUID> = [] {
        didSet { if missing != oldValue { onMissingChanged(missing) } }
    }
    private var retryTask: Task<Void, Never>?
    private let onNewMediaDetected: @MainActor ([URL]) -> Void
    private let onMissingChanged: @MainActor (Set<UUID>) -> Void
    private let onMoved: @MainActor (UUID, String) -> Void

    init(
        onNewMediaDetected: @escaping @MainActor ([URL]) -> Void,
        onMissingChanged: @escaping @MainActor (Set<UUID>) -> Void,
        onMoved: @escaping @MainActor (UUID, String) -> Void
    ) {
        self.onNewMediaDetected = onNewMediaDetected
        self.onMissingChanged = onMissingChanged
        self.onMoved = onMoved
    }

    /// Starts and stops monitors to match `folders`. `uploadExisting` holds the answer given for folders
    /// that were just added: upload the files already in them, or leave those alone.
    func update(_ folders: [WatchedFolder], catchUp: Bool, uploadExisting: [UUID: Bool] = [:]) {
        for id in Set(self.folders.map(\.id)).subtracting(folders.map(\.id)) {
            monitors.removeValue(forKey: id)?.stop()
            missing.remove(id)
            watchedBefore.remove(id)
            if let url = WatchedFolderRecord.fileURL(for: id) { try? FileManager.default.removeItem(at: url) }
        }
        self.folders = folders
        self.catchUp = catchUp
        for folder in folders where monitors[folder.id] == nil {
            open(folder, uploadExisting: uploadExisting[folder.id])
        }
        retryMissing()
    }

    func stopAll() {
        retryTask?.cancel()
        retryTask = nil
        monitors.values.forEach { $0.stop() }
        monitors = [:]
        folders = []
        missing = []
        watchedBefore = []
    }

    func markHandled(_ url: URL) {
        monitors.values.forEach { $0.markHandled(url) }
    }

    private func open(_ folder: WatchedFolder, uploadExisting: Bool? = nil) {
        let id = folder.id
        let monitor = WatchedFolderMonitor(onNewMediaDetected: onNewMediaDetected) { [weak self] in
            self?.folderWentAway(id)
        }
        guard let path = monitor.start(folder, catchUp: catchUp || watchedBefore.contains(id), uploadExisting: uploadExisting) else {
            missing.insert(id)
            return
        }
        monitors[id] = monitor
        watchedBefore.insert(id)
        missing.remove(id)
        if path != folder.path {
            if let index = folders.firstIndex(where: { $0.id == id }) { folders[index].path = path }
            onMoved(id, path)
        }
    }

    /// A folder that was only renamed or moved is followed to its new place.
    private func folderWentAway(_ id: UUID) {
        monitors.removeValue(forKey: id)?.stop()
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        open(folder)
        retryMissing()
    }

    /// Nothing tells the app when a deleted folder is put back or a disk is connected again, so look now and then.
    private func retryMissing() {
        guard !missing.isEmpty, retryTask == nil else { return }
        retryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { return }
                for folder in self.folders where self.missing.contains(folder.id) { self.open(folder) }
                if self.missing.isEmpty { break }
            }
            self?.retryTask = nil
        }
    }
}

/// Watches one folder using a security-scoped bookmark and `DispatchSource` filesystem events.
@MainActor
final class WatchedFolderMonitor {
    nonisolated(unsafe) private var source: DispatchSourceFileSystemObject?
    nonisolated(unsafe) private var fileDescriptor: Int32 = -1
    nonisolated(unsafe) private var activeURL: URL?
    private var recordURL: URL?
    private var record = WatchedFolderRecord(folderPath: "")
    /// Files handed to the upload queue since monitoring started, with their signatures.
    private var queued: [String: String] = [:]
    /// New files seen by the last scan. A file is queued once it stops changing between two scans.
    private var settling: [String: String] = [:]
    /// Set until the files already in the folder have been recorded as handled, even if a scan is interrupted.
    private var recordExistingFirst = false
    private var scanTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private let onNewMediaDetected: @MainActor ([URL]) -> Void
    private let onFolderGone: @MainActor () -> Void

    init(onNewMediaDetected: @escaping @MainActor ([URL]) -> Void, onFolderGone: @escaping @MainActor () -> Void) {
        self.onNewMediaDetected = onNewMediaDetected
        self.onFolderGone = onFolderGone
    }

    deinit {
        source?.cancel()
        if source == nil && fileDescriptor >= 0 {
            close(fileDescriptor)
        }
        activeURL?.stopAccessingSecurityScopedResource()
    }

    /// Starts watching. Files added since last time are uploaded when `catchUp` is on. Files that were there
    /// before the folder was first watched are only uploaded when `uploadExisting` is true.
    /// Returns where the folder is now, or nil if it is missing.
    func start(_ folder: WatchedFolder, catchUp: Bool, uploadExisting: Bool?) -> String? {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: folder.bookmark,
            options: [.withSecurityScope, .withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else { return nil }
        guard url.startAccessingSecurityScopedResource() else { return nil }

        let fd = Self.isAvailable(url) ? Darwin.open(url.path, O_EVTONLY) : -1
        guard fd >= 0 else {
            url.stopAccessingSecurityScopedResource()
            return nil
        }

        self.activeURL = url
        self.fileDescriptor = fd
        self.recordURL = WatchedFolderRecord.fileURL(for: folder.id)
        let saved = WatchedFolderRecord.load(movedTo: url, from: recordURL)
            ?? WatchedFolderRecord.load(for: url, from: WatchedFolderRecord.legacyFileURL())
        if uploadExisting == true {
            self.record = WatchedFolderRecord(folderPath: url.standardizedFileURL.path)
            self.recordExistingFirst = false
        } else {
            self.record = saved ?? WatchedFolderRecord(folderPath: url.standardizedFileURL.path)
            self.recordExistingFirst = saved == nil || uploadExisting == false || !catchUp
        }

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .delete, .revoke],
            queue: .global(qos: .utility)
        )
        // These run in the background, so they must not count as main-thread code
        src.setEventHandler { @Sendable [weak self] in
            Task { @MainActor in
                self?.folderChanged()
            }
        }
        src.setCancelHandler { @Sendable in
            close(fd)
        }
        self.source = src
        src.resume()

        // Until existing files are recorded, an empty record on disk would make them all look new next time
        if !recordExistingFirst { scheduleSave() }
        scheduleScan()
        return url.path
    }

    /// A folder in the Trash counts as deleted, although it can still be opened there.
    private nonisolated static func isAvailable(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
            && !url.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    private func folderChanged() {
        guard let folder = activeURL else { return }
        if Self.isAvailable(folder), isStillOpen(folder) { scheduleScan() } else { onFolderGone() }
    }

    /// False when the folder was replaced by a new one with the same name, which sends no events here.
    private func isStillOpen(_ folder: URL) -> Bool {
        var opened = stat(), current = stat()
        return fstat(fileDescriptor, &opened) == 0 && stat(folder.path, &current) == 0
            && opened.st_ino == current.st_ino && opened.st_dev == current.st_dev
    }

    func stop() {
        scanTask?.cancel()
        scanTask = nil
        if saveTask != nil {
            saveTask?.cancel()
            saveTask = nil
            record.save(to: recordURL)
        }
        queued = [:]
        settling = [:]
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

    /// Records a file from this folder as dealt with. Files from elsewhere are ignored.
    func markHandled(_ url: URL) {
        guard let signature = queued[url.path] else { return }
        record.handled[url.path] = signature
        scheduleSave()
    }

    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            saveTask = nil
            record.save(to: recordURL)
        }
    }

    private func scheduleScan() {
        scanTask?.cancel()
        guard let folder = activeURL else { return }
        scanTask = Task {
            if recordExistingFirst {
                let found = await Task.detached(priority: .utility) { WatchedFolderRecord.signatures(in: folder) }.value
                // An empty answer from a deleted folder must not count as "nothing was here"
                guard !Task.isCancelled, Self.isAvailable(folder) else { return }
                record.handled.merge(found) { _, new in new }
                recordExistingFirst = false
                scheduleSave()
            }
            while true {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                let found = await Task.detached(priority: .utility) { WatchedFolderRecord.signatures(in: folder) }.value
                guard !Task.isCancelled else { return }

                let new = found.filter { record.handled[$0.key] != $0.value && queued[$0.key] != $0.value }
                let ready = new.filter { settling[$0.key] == $0.value }
                settling = new.filter { ready[$0.key] == nil }
                if !ready.isEmpty {
                    queued.merge(ready) { _, new in new }
                    onNewMediaDetected(ready.keys.sorted().map { URL(fileURLWithPath: $0) })
                }
                if settling.isEmpty { return }
            }
        }
    }
}
