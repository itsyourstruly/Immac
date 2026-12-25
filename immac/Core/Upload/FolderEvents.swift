import CoreServices
import Foundation

/// Reports changes anywhere inside a folder, and when the folder itself is deleted, moved, renamed or put back.
/// macOS doesn't report when a folder above it is renamed, or what other computers do on a network volume.
final class FolderEvents: Sendable {
    struct Change: Sendable, Equatable {
        enum Kind: Sendable { case file, folder, root, unknown }
        let path: String
        let kind: Kind
    }

    private final class Handler: Sendable {
        let root: String
        let onChanges: @Sendable ([Change]) -> Void

        init(root: String, onChanges: @escaping @Sendable ([Change]) -> Void) {
            self.root = root
            self.onChanges = onChanges
        }
    }

    nonisolated(unsafe) private let stream: FSEventStreamRef

    /// `path` must be free of links, because that is how macOS reports it. Nothing has to be there yet.
    /// `onChanges` runs in the background.
    init?(path: String, onChanges: @escaping @Sendable ([Change]) -> Void) {
        let handler = Handler(root: path, onChanges: onChanges)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { info in
                info.map { UnsafeRawPointer(Unmanaged<Handler>.fromOpaque($0).retain().toOpaque()) }
            },
            release: { info in
                if let info { Unmanaged<Handler>.fromOpaque(info).release() }
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            let changes = zip(paths, UnsafeBufferPointer(start: flags, count: count)).compactMap {
                FolderEvents.change(at: $0, flags: $1, root: handler.root)
            }
            if !changes.isEmpty { handler.onChanges(changes) }
        }
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)
        ) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "amo.immac.folder-events", qos: .utility))
        FSEventStreamStart(stream)
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// What an event means, or `nil` when it can't have brought a photo.
    static func change(at path: String, flags: FSEventStreamEventFlags, root: String) -> Change? {
        func has(_ flag: Int) -> Bool { flags & FSEventStreamEventFlags(flag) != 0 }
        let path = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path

        if has(kFSEventStreamEventFlagRootChanged) || has(kFSEventStreamEventFlagUnmount) || has(kFSEventStreamEventFlagMount) {
            return Change(path: root, kind: .root)
        }
        // Too much happened at once, so macOS doesn't list it
        if has(kFSEventStreamEventFlagMustScanSubDirs) || has(kFSEventStreamEventFlagUserDropped)
            || has(kFSEventStreamEventFlagKernelDropped) || has(kFSEventStreamEventFlagEventIdsWrapped) {
            return Change(path: path, kind: .unknown)
        }
        if has(kFSEventStreamEventFlagHistoryDone) { return nil }
        let hasAppeared = has(kFSEventStreamEventFlagItemCreated) || has(kFSEventStreamEventFlagItemRenamed)
        if path == root {
            return hasAppeared || has(kFSEventStreamEventFlagItemRemoved) ? Change(path: root, kind: .root) : nil
        }
        guard path.hasPrefix(root + "/") else { return Change(path: root, kind: .unknown) }
        // Hidden files, and the files Finder and others write next to the real ones, are never uploaded
        if path.dropFirst(root.count + 1).split(separator: "/").contains(where: { $0.hasPrefix(".") }) { return nil }
        // Folders moved here come without word of the files in them
        if has(kFSEventStreamEventFlagItemIsDir) { return hasAppeared ? Change(path: path, kind: .folder) : nil }
        return has(kFSEventStreamEventFlagItemIsFile) ? Change(path: path, kind: .file) : nil
    }
}
