import AppKit

/// How many pixels a photo needs to look sharp where it is shown.
enum ViewerPixels {
    /// Text in photos is read from the preview, so it stays large enough for that in a small window.
    static let smallest = 1440
    /// No layer can show more than this.
    static let largest = 16384

    /// The longer side of a photo that fills `size` points.
    static func needed(for photo: CGSize?, filling size: CGSize, zoom: CGFloat = 1, scale: CGFloat) -> Int {
        var longest = max(size.width, size.height)
        if let photo, photo.width > 0, photo.height > 0 {
            // A panorama is cut off at the sides, and so is larger than what is visible of it
            let fill = max(size.width / photo.width, size.height / photo.height)
            longest = max(photo.width, photo.height) * fill
        }
        return Int((longest * zoom * scale).rounded(.up))
    }

    /// With a little to spare, and in steps so that resizing the window doesn't load the photo all the time.
    static func atFitSize(_ needed: Int) -> Int {
        min(max(smallest, (Int(Double(needed) * 1.1) + 255) / 256 * 256), largest)
    }

    /// The original is only as large as the zoom asks for, as a whole 48 megapixel photo takes 200 MB.
    static func original(zoomedTo needed: Int) -> Int {
        needed <= 4096 ? 4096 : needed <= 6144 ? 6144 : largest
    }

    static func longestSide(of image: NSImage) -> Int {
        // Decoded pictures have the size of their pixels
        Int(max(image.size.width, image.size.height))
    }
}

/// The large pictures of the photo in the viewer and the ones next to it. All others leave memory.
@MainActor
final class ViewerImages {
    private struct Preview {
        let image: NSImage
        /// The most pixels it was allowed to have.
        let limit: Int

        func isEnough(for pixels: Int) -> Bool {
            // One smaller than allowed is all there is
            pixels <= limit || ViewerPixels.longestSide(of: image) < limit
        }
    }

    private let cache: ImageCacheManager
    private let bridge: GridGeometryBridge
    private var previews: [String: Preview] = [:]
    /// Thumbnails from disk, or `nil` when there was none.
    private var thumbnails: [String: NSImage?] = [:]
    private var original: (key: String, data: Data)?

    init(cache: ImageCacheManager, bridge: GridGeometryBridge) {
        self.cache = cache
        self.bridge = bridge
    }

    private func key(_ asset: AssetRecord) -> String { "\(asset.id) \(asset.thumbhash ?? "")" }

    /// The best picture there is right now, and its quality: 0 a blurred placeholder, 1 thumbnail, 2 preview.
    /// Never worse than what the photo's tile shows.
    func immediate(for asset: AssetRecord, withPreviewFromDisk: Bool = false) -> (image: NSImage?, quality: Int) {
        if let preview = previews[key(asset)] { return (preview.image, 2) }
        if let preview = cache.latestMemoryImage(assetId: asset.id, variant: .preview, thumbhash: asset.thumbhash) {
            return (preview, 2)
        }
        if withPreviewFromDisk,
           let preview = cache.diskImage(assetId: asset.id, variant: .preview, thumbhash: asset.thumbhash, maxPixelSize: 1800) {
            previews[key(asset)] = Preview(image: preview, limit: 1800)
            return (preview, 2)
        }
        if let tile = bridge.thumbnailProvider?(asset) { return (tile, 1) }
        if let thumbnail = cache.latestMemoryImage(assetId: asset.id, variant: .thumbnail, thumbhash: asset.thumbhash) {
            return (thumbnail, 1)
        }
        let fromDisk = thumbnails[key(asset)] ?? cache.diskImage(
            assetId: asset.id, variant: .thumbnail, thumbhash: asset.thumbhash, maxPixelSize: 640
        )
        thumbnails[key(asset)] = .some(fromDisk)
        if let fromDisk { return (fromDisk, 1) }
        return (ThumbHashDecoder.image(from: asset.thumbhash), 0)
    }

    func loadThumbnail(for asset: AssetRecord) async -> NSImage? {
        let image = try? await cache.loadImage(assetId: asset.id, variant: .thumbnail, thumbhash: asset.thumbhash, maxPixelSize: 640)
        thumbnails[key(asset)] = nil
        return image
    }

    func loadPreview(for asset: AssetRecord, pixels: Int) async -> NSImage? {
        if let preview = previews[key(asset)], preview.isEnough(for: pixels) { return preview.image }
        guard let decoded = try? await cache.loadImage(
            assetId: asset.id, variant: .preview, thumbhash: asset.thumbhash, maxPixelSize: pixels, keepsInMemory: false
        ), !Task.isCancelled else { return nil }
        let screen = screen
        let image = await Task.detached(priority: .userInitiated) { Self.prepared(decoded, for: screen) }.value
        guard !Task.isCancelled else { return nil }
        if let smaller = previews.updateValue(Preview(image: image, limit: pixels), forKey: key(asset)) { retire(smaller.image) }
        return image
    }

    func loadOriginal(for asset: AssetRecord, pixels: Int, api: ImmichAPIClient, forScreen: Bool = true) async -> NSImage? {
        let data: Data
        if let original, original.key == key(asset) {
            data = original.data
        } else {
            guard let fetched = try? await api.fetchOriginalData(assetId: asset.id, edited: true), !Task.isCancelled else { return nil }
            data = fetched
            // The file itself is small, and zooming in further needs it again
            original = data.count <= 32 * 1024 * 1024 ? (key(asset), data) : nil
        }
        let screen = forScreen ? screen : nil
        return await Task.detached(priority: .userInitiated) {
            ImageDecoder.decodeDownsampledImage(data: data, maxPixelSize: pixels).map { Self.prepared($0, for: screen) }
        }.value
    }

    private var screen: CGColorSpace? { (AppState.mainWindow?.screen ?? NSScreen.main)?.colorSpace?.cgColorSpace }

    /// Always a picture of its own, which can be emptied without emptying the one in the cache.
    private nonisolated static func prepared(_ image: NSImage, for screen: CGColorSpace?) -> NSImage {
        let matched = ImageDecoder.matched(to: screen, image)
        guard matched === image, let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return matched }
        return NSImage(cgImage: picture, size: image.size)
    }

    /// Empties a picture made here once another one is on screen. SwiftUI and event handlers can hold on to it
    /// long after that, and a zoomed photo takes up to 200 MB.
    func retire(_ image: NSImage?, after delay: Duration = .milliseconds(600)) {
        guard let image else { return }
        Task {
            try? await Task.sleep(for: delay)
            image.representations.forEach(image.removeRepresentation)
        }
    }

    /// The viewer is gone.
    func retireAll() {
        previews.values.forEach { retire($0.image) }
        previews = [:]
        thumbnails = [:]
        original = nil
    }

    /// The window moved to a screen with other colors. One of them is still on screen, so none is emptied.
    func forgetPreviews() {
        previews = [:]
    }

    func forgetOriginal() {
        original = nil
    }

    /// Whether the photos next to the open one are loaded ahead of time. Saves requests, memory and work while off;
    /// their thumbnails show at once either way.
    static let preparesNeighbors = false

    /// Lets go of every photo but these.
    func keep(only assets: [AssetRecord]) {
        let keys = Set(assets.map(key))
        for (key, preview) in previews where !keys.contains(key) { retire(preview.image) }
        previews = previews.filter { keys.contains($0.key) }
        thumbnails = thumbnails.filter { keys.contains($0.key) }
        if let original, !keys.contains(original.key) { self.original = nil }
    }
}
