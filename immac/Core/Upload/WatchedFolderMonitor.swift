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

    /// The media among these files, and inside those that are folders. Leaves out files that are gone.
    static func signatures(at paths: Set<String>) -> [String: String] {
        paths.reduce(into: [:]) { result, path in
            let url = URL(fileURLWithPath: path)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isHiddenKey]),
                  values.isRegularFile == true || values.isDirectory == true, values.isHidden != true else { return }
            result.merge(signatures(in: url)) { _, new in new }
        }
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

/// Runs one monitor per watched folder, and notices when missing folders return.
@MainActor
final class WatchedFolders {
    private var folders: [WatchedFolder] = []
    private var catchUp = true
    private var monitors: [UUID: WatchedFolderMonitor] = [:]
    /// Report when something appears where a missing folder was.
    private var returnEvents: [UUID: FolderEvents] = [:]
    /// Folders watched since the app started. What was added while one was missing is uploaded even without `catchUp`.
    private var watchedBefore: Set<UUID> = []
    private var missing: Set<UUID> = [] {
        didSet { if missing != oldValue { onMissingChanged(missing) } }
    }
    private var slowCheck: Task<Void, Never>?
    private let onNewMediaDetected: @MainActor ([URL]) -> Void
    private let onMissingChanged: @MainActor (Set<UUID>) -> Void
    /// The folder's new path or a renewed bookmark.
    private let onFolderChanged: @MainActor (WatchedFolder) -> Void

    /// For what macOS doesn't report: files that other computers put on a network volume, and
    /// missing folders this app has had no access to since it started.
    private static let slowInterval = Duration.seconds(300)

    init(
        onNewMediaDetected: @escaping @MainActor ([URL]) -> Void,
        onMissingChanged: @escaping @MainActor (Set<UUID>) -> Void,
        onFolderChanged: @escaping @MainActor (WatchedFolder) -> Void
    ) {
        self.onNewMediaDetected = onNewMediaDetected
        self.onMissingChanged = onMissingChanged
        self.onFolderChanged = onFolderChanged
    }

    /// Starts and stops monitors to match `folders`. `uploadExisting` holds the answer given for folders
    /// that were just added: upload the files already in them, or leave those alone.
    func update(_ folders: [WatchedFolder], catchUp: Bool, uploadExisting: [UUID: Bool] = [:]) {
        for id in Set(self.folders.map(\.id)).subtracting(folders.map(\.id)) {
            monitors.removeValue(forKey: id)?.stop()
            returnEvents[id] = nil
            missing.remove(id)
            watchedBefore.remove(id)
            if let url = WatchedFolderRecord.fileURL(for: id) { try? FileManager.default.removeItem(at: url) }
        }
        self.folders = folders
        self.catchUp = catchUp
        for folder in folders where monitors[folder.id] == nil {
            open(folder, uploadExisting: uploadExisting[folder.id])
        }
        updateSlowCheck()
    }

    func stopAll() {
        slowCheck?.cancel()
        slowCheck = nil
        monitors.values.forEach { $0.stop() }
        monitors = [:]
        returnEvents = [:]
        folders = []
        missing = []
        watchedBefore = []
    }

    func markHandled(_ url: URL) {
        monitors.values.forEach { $0.markHandled(url) }
    }

    /// Looks whether folders went away or came back, and with `rescanning` also for files that weren't reported.
    func check(rescanning: Bool) {
        for folder in folders {
            guard let monitor = monitors[folder.id] else {
                open(folder)
                continue
            }
            if !monitor.isInPlace {
                rootChanged(folder.id)
            } else if rescanning {
                monitor.scanAll()
            }
        }
        updateSlowCheck()
    }

    private func open(_ folder: WatchedFolder, uploadExisting: Bool? = nil) {
        let id = folder.id
        let monitor = WatchedFolderMonitor(onNewMediaDetected: onNewMediaDetected) { [weak self] in
            self?.rootChanged(id)
        }
        guard let current = monitor.start(folder, catchUp: catchUp || watchedBefore.contains(id), uploadExisting: uploadExisting) else {
            missing.insert(id)
            if returnEvents[id] == nil {
                returnEvents[id] = FolderEvents(path: WatchedFolderMonitor.realPath(of: folder.path)) { @Sendable [weak self] changes in
                    guard changes.contains(where: { $0.kind == .root }) else { return }
                    Task { @MainActor in self?.rootChanged(id) }
                }
            }
            return
        }
        monitors[id] = monitor
        returnEvents[id] = nil
        watchedBefore.insert(id)
        missing.remove(id)
        if current != folder {
            if let index = folders.firstIndex(where: { $0.id == id }) { folders[index] = current }
            onFolderChanged(current)
        }
    }

    /// A folder that was only renamed or moved is followed to its new place.
    private func rootChanged(_ id: UUID) {
        monitors.removeValue(forKey: id)?.stop()
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        open(folder)
        updateSlowCheck()
    }

    private func updateSlowCheck() {
        let isNeeded = !missing.isEmpty || monitors.values.contains(where: \.isOnNetwork)
        if !isNeeded {
            slowCheck?.cancel()
            slowCheck = nil
        } else if slowCheck == nil {
            slowCheck = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.slowInterval, tolerance: .seconds(60))
                    guard !Task.isCancelled, let self else { return }
                    for monitor in self.monitors.values where monitor.isOnNetwork { monitor.scanAll() }
                    self.check(rescanning: false)
                }
            }
        }
    }
}

/// Watches one folder using a security-scoped bookmark and file system events, and looks only at what changed.
@MainActor
final class WatchedFolderMonitor {
    nonisolated(unsafe) private var activeURL: URL?
    private var events: FolderEvents?
    private var identity: Identity?
    private(set) var isOnNetwork = false
    private var recordURL: URL?
    private var record = WatchedFolderRecord(folderPath: "")
    /// Files handed to the upload queue since monitoring started, with their signatures.
    private var queued: [String: String] = [:]
    /// New files seen by the last look. A file is queued once it stops changing between two looks.
    private var settling: [String: String] = [:]
    /// Files and folders that changed since the last look.
    private var changedPaths: Set<String> = []
    private var needsFullScan = false
    /// Set until the files already in the folder have been recorded as handled, even if a scan is interrupted.
    private var recordExistingFirst = false
    private var scanTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private let onNewMediaDetected: @MainActor ([URL]) -> Void
    private let onRootChanged: @MainActor () -> Void

    /// Tells a folder from a new one with the same name.
    private struct Identity: Equatable {
        let file: ino_t, device: dev_t

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            (file, device) = (info.st_ino, info.st_dev)
        }
    }

    init(onNewMediaDetected: @escaping @MainActor ([URL]) -> Void, onRootChanged: @escaping @MainActor () -> Void) {
        self.onNewMediaDetected = onNewMediaDetected
        self.onRootChanged = onRootChanged
    }

    deinit {
        activeURL?.stopAccessingSecurityScopedResource()
    }

    /// Starts watching. Files added since last time are uploaded when `catchUp` is on. Files that were there
    /// before the folder was first watched are only uploaded when `uploadExisting` is true.
    /// Returns the folder with its current path and a bookmark that works, or nil if it is missing.
    func start(_ folder: WatchedFolder, catchUp: Bool, uploadExisting: Bool?) -> WatchedFolder? {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: folder.bookmark,
            options: [.withSecurityScope, .withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else { return nil }
        guard url.startAccessingSecurityScopedResource() else { return nil }
        guard Self.isAvailable(url), let identity = Identity(url) else {
            url.stopAccessingSecurityScopedResource()
            return nil
        }

        var current = folder
        current.path = url.path
        // A folder that was deleted and put back needs a new one, or the access is lost after a restart
        if isStale, let renewed = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
            current.bookmark = renewed
        }

        watch(url, identity: identity)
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

        // Until existing files are recorded, an empty record on disk would make them all look new next time
        if !recordExistingFirst { scheduleSave() }
        scanAll()
        return current
    }

    private func watch(_ url: URL, identity: Identity) {
        activeURL = url
        self.identity = identity
        isOnNetwork = (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false
        let realRoot = Self.realPath(of: url.path), root = url.standardizedFileURL.path
        events = FolderEvents(path: realRoot) { @Sendable [weak self] changes in
            // Paths written like those a scan finds
            let changes = changes.map { FolderEvents.Change(path: root + $0.path.dropFirst(realRoot.count), kind: $0.kind) }
            Task { @MainActor in self?.folderChanged(changes) }
        }
    }

    /// Without links such as /tmp, which is how macOS reports changes.
    static func realPath(of path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// A folder in the Trash counts as deleted, although it can still be opened there.
    private nonisolated static func isAvailable(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
            && !url.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// False when the folder is gone, or was replaced by a new one with the same name.
    var isInPlace: Bool {
        guard let activeURL else { return false }
        return Self.isAvailable(activeURL) && Identity(activeURL) == identity
    }

    private func folderChanged(_ changes: [FolderEvents.Change]) {
        guard activeURL != nil else { return }
        if changes.contains(where: { $0.kind == .root }), !isInPlace { return onRootChanged() }
        for change in changes {
            switch change.kind {
            case .file where !StreamingUploadBuilder.isSupportedMedia(change.path): break
            case .file, .folder: changedPaths.insert(change.path)
            case .root, .unknown: needsFullScan = true
            }
        }
        scheduleScan()
    }

    /// Looks through the whole folder, for files that weren't reported.
    func scanAll() {
        needsFullScan = true
        scheduleScan()
    }

    func stop() {
        events = nil
        scanTask?.cancel()
        scanTask = nil
        if saveTask != nil {
            saveTask?.cancel()
            saveTask = nil
            record.save(to: recordURL)
        }
        queued = [:]
        settling = [:]
        changedPaths = []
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
        guard scanTask == nil, needsFullScan || !changedPaths.isEmpty, let folder = activeURL else { return }
        scanTask = Task(priority: .utility) {
            if recordExistingFirst {
                let found = await Task.detached(priority: .utility) { WatchedFolderRecord.signatures(in: folder) }.value
                guard !Task.isCancelled else { return }
                // An empty answer from a deleted folder must not count as "nothing was here"
                guard Self.isAvailable(folder) else { return scanTask = nil }
                record.handled.merge(found) { _, new in new }
                recordExistingFirst = false
                scheduleSave()
            }
            while needsFullScan || !changedPaths.isEmpty || !settling.isEmpty {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                let isFull = needsFullScan, paths = changedPaths.union(settling.keys)
                needsFullScan = false
                changedPaths = []
                let found = await Task.detached(priority: .utility) {
                    isFull ? WatchedFolderRecord.signatures(in: folder) : WatchedFolderRecord.signatures(at: paths)
                }.value
                guard !Task.isCancelled else { return }

                let new = found.filter { record.handled[$0.key] != $0.value && queued[$0.key] != $0.value }
                let ready = new.filter { settling[$0.key] == $0.value }
                settling = new.filter { ready[$0.key] == nil }
                if !ready.isEmpty {
                    queued.merge(ready) { _, new in new }
                    onNewMediaDetected(ready.keys.sorted().map { URL(fileURLWithPath: $0) })
                }
            }
            scanTask = nil
        }
    }
}
