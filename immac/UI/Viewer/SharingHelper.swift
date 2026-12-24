import Foundation
import AppKit
import Synchronization
import UniformTypeIdentifiers

@MainActor
enum SharingHelper {
    /// Copies the original image or video to the macOS clipboard (`Cmd+C`).
    static func copyAssetsToPasteboard(_ assets: [AssetRecord], apiClient: ImmichAPIClient, appState: AppState) {
        guard !assets.isEmpty else { return }
        appState.showToast(assets.count == 1 ? "Copying original…" : "Copying \(assets.count) items…")
        Task {
            var tempURLs: [URL] = []
            var firstImage: NSImage?
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("immac-copy-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

            for (asset, download) in zip(assets, addDownloads(assets, to: appState)) {
                let filename = asset.originalFileName ?? "\(asset.id).\(asset.isVideo ? "mp4" : "jpg")"
                let dest = dir.appendingPathComponent(filename)
                do {
                    let file = try await appState.downloads.run(download) {
                        try await apiClient.downloadOriginalToFile(assetId: asset.id, destinationURL: dest, edited: !asset.isVideo, probe: $0)
                    }
                    tempURLs.append(file)
                    if firstImage == nil && !asset.isVideo, let img = NSImage(contentsOf: file) {
                        firstImage = img
                    }
                } catch {
                    continue
                }
            }

            guard !tempURLs.isEmpty else {
                appState.showToast("Copy failed: could not download media")
                return
            }

            let pb = NSPasteboard.general
            pb.clearContents()
            var objects: [any NSPasteboardWriting] = tempURLs.map { $0 as NSURL }
            if assets.count == 1, let firstImage {
                objects.append(firstImage)
            }
            pb.writeObjects(objects)
            appState.showToast(assets.count == 1 ? "Copied to clipboard" : "Copied \(tempURLs.count) items")
        }
    }

    /// Downloads original files to temp directory and presents the native macOS `NSSharingServicePicker`.
    static func shareAssets(_ assets: [AssetRecord], anchorView: NSView?, apiClient: ImmichAPIClient, appState: AppState) {
        guard !assets.isEmpty else { return }
        appState.showToast("Preparing items to share…")
        Task {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("immac-share-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

            var items: [URL] = []
            for (asset, download) in zip(assets, addDownloads(assets, to: appState)) {
                let filename = asset.originalFileName ?? "\(asset.id).\(asset.isVideo ? "mp4" : "jpg")"
                let dest = dir.appendingPathComponent(filename)
                let file = try? await appState.downloads.run(download) {
                    try await apiClient.downloadOriginalToFile(assetId: asset.id, destinationURL: dest, edited: !asset.isVideo, probe: $0)
                }
                if let file { items.append(file) }
            }
            guard !items.isEmpty else {
                appState.showToast("Failed to prepare items for sharing")
                return
            }

            let picker = NSSharingServicePicker(items: items)
            if let anchorView, anchorView.window != nil {
                picker.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
            } else if let contentView = NSApp.keyWindow?.contentView {
                let centerRect = NSRect(x: contentView.bounds.midX - 1, y: contentView.bounds.midY - 1, width: 2, height: 2)
                picker.show(relativeTo: centerRect, of: contentView, preferredEdge: .minY)
            }
        }
    }

    /// Copying and sharing are usually done in a moment, so only longer ones are shown as downloads.
    private static func addDownloads(_ assets: [AssetRecord], to appState: AppState) -> [UUID] {
        appState.downloads.add(assets.map { DownloadFile(size: $0.fileSizeInByte) }, showAfter: .seconds(1))
    }

    /// Creates an `NSFilePromiseProvider` for dragging original media directly out to Finder/Desktop/Messages.
    static func makeFilePromiseProvider(for asset: AssetRecord, appState: AppState) -> NSFilePromiseProvider {
        let filename = asset.originalFileName ?? "\(asset.id).\(asset.isVideo ? "mp4" : "jpg")"
        let ext = (filename as NSString).pathExtension
        let fileType = UTType(filenameExtension: ext)?.identifier
            ?? (asset.isVideo ? UTType.movie.identifier : UTType.jpeg.identifier)
        let delegate = AssetFilePromiseDelegate(
            assetId: asset.id, filename: filename, size: asset.fileSizeInByte, apiClient: appState.apiClient, downloads: appState.downloads
        )
        let provider = NSFilePromiseProvider(fileType: fileType, delegate: delegate)
        provider.userInfo = delegate // Retain delegate strongly for the lifetime of the drag promise
        return provider
    }

    /// Photos dragged together must not replace each other where they are dropped, and count as one download.
    static func prepareToDragTogether(_ items: [NSDraggingItem]) {
        let promises = items.compactMap { ($0.item as? NSFilePromiseProvider)?.delegate as? AssetFilePromiseDelegate }
        for (promise, name) in zip(promises, uniqueFileNames(promises.map(\.fileName))) { promise.fileName = name }
        let drag = DraggedFiles(sizes: Dictionary(promises.map { ($0.assetId, $0.size) }) { first, _ in first })
        for promise in promises { promise.drag = drag }
    }

    /// Numbers repeated names like Finder does: "IMG_1.jpg", "IMG_1 2.jpg". Names that differ only
    /// in upper and lower case are the same file on most disks.
    nonisolated static func uniqueFileNames(_ names: [String]) -> [String] {
        var used = Set(names.map { $0.lowercased() })
        var seen: Set<String> = []
        var next: [String: Int] = [:]
        return names.map { name in
            let key = name.lowercased()
            if seen.insert(key).inserted { return name }
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            var number = next[key] ?? 2
            var numbered: String
            repeat {
                numbered = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
                number += 1
            } while !used.insert(numbered.lowercased()).inserted
            next[key] = number
            return numbered
        }
    }
}

/// Downloads one dragged photo when it is dropped. AppKit calls this from several threads.
nonisolated final class AssetFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, Sendable {
    /// Each download keeps its place here until it is done, so only a few run at once.
    private static let downloadQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "immac.drag-downloads"
        queue.maxConcurrentOperationCount = 3
        queue.qualityOfService = .userInitiated
        return queue
    }()

    let assetId: String
    let size: Int64?
    private let apiClient: ImmichAPIClient
    private let downloads: DownloadTracker
    private let name: Mutex<String>
    private let sharedDrag = Mutex<DraggedFiles?>(nil)

    var fileName: String {
        get { name.withLock { $0 } }
        set { name.withLock { $0 = newValue } }
    }

    /// The other photos dragged along.
    var drag: DraggedFiles? {
        get { sharedDrag.withLock { $0 } }
        set { sharedDrag.withLock { $0 = newValue } }
    }

    init(assetId: String, filename: String, size: Int64?, apiClient: ImmichAPIClient, downloads: DownloadTracker) {
        self.assetId = assetId
        self.size = size
        self.downloads = downloads
        self.name = Mutex(filename)
        self.apiClient = apiClient
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        fileName
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        Self.downloadQueue
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let outcome = DownloadOutcome()
        let finished = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { [apiClient, downloads, assetId, size, drag] in
            do {
                let id = await downloads.add(dropped: assetId, size: size, of: drag, in: url.deletingLastPathComponent())
                _ = try await downloads.run(id) {
                    try await apiClient.downloadOriginalToFile(assetId: assetId, destinationURL: url, probe: $0)
                }
            } catch {
                outcome.error.withLock { $0 = error }
            }
            finished.signal()
        }
        finished.wait()
        completionHandler(outcome.error.withLock { $0 })
    }
}

private nonisolated final class DownloadOutcome: Sendable {
    let error = Mutex<(any Error)?>(nil)
}
