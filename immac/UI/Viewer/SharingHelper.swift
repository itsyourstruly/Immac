import Foundation
import AppKit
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

            for asset in assets {
                let filename = asset.originalFileName ?? "\(asset.id).\(asset.isVideo ? "mp4" : "jpg")"
                let dest = dir.appendingPathComponent(filename)
                do {
                    _ = try await apiClient.downloadOriginalToFile(assetId: asset.id, destinationURL: dest)
                    tempURLs.append(dest)
                    if firstImage == nil && !asset.isVideo, let img = NSImage(contentsOf: dest) {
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
            for asset in assets {
                let filename = asset.originalFileName ?? "\(asset.id).\(asset.isVideo ? "mp4" : "jpg")"
                let dest = dir.appendingPathComponent(filename)
                if (try? await apiClient.downloadOriginalToFile(assetId: asset.id, destinationURL: dest)) != nil {
                    items.append(dest)
                }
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

    /// Creates an `NSFilePromiseProvider` for dragging original media directly out to Finder/Desktop/Messages.
    static func makeFilePromiseProvider(for asset: AssetRecord, apiClient: ImmichAPIClient) -> NSFilePromiseProvider {
        let filename = asset.originalFileName ?? "\(asset.id).\(asset.isVideo ? "mp4" : "jpg")"
        let ext = (filename as NSString).pathExtension
        let fileType = UTType(filenameExtension: ext)?.identifier
            ?? (asset.isVideo ? UTType.movie.identifier : UTType.jpeg.identifier)
        let delegate = AssetFilePromiseDelegate(assetId: asset.id, filename: filename, apiClient: apiClient)
        let provider = NSFilePromiseProvider(fileType: fileType, delegate: delegate)
        provider.userInfo = delegate // Retain delegate strongly for the lifetime of the drag promise
        return provider
    }
}

final class AssetFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private let assetId: String
    private let filename: String
    private let apiClient: ImmichAPIClient

    init(assetId: String, filename: String, apiClient: ImmichAPIClient) {
        self.assetId = assetId
        self.filename = filename
        self.apiClient = apiClient
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        filename
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let api = self.apiClient
        let id = self.assetId
        nonisolated(unsafe) let done = completionHandler
        Task.detached(priority: .userInitiated) {
            do {
                _ = try await api.downloadOriginalToFile(assetId: id, destinationURL: url)
                done(nil)
            } catch {
                done(error)
            }
        }
    }
}
