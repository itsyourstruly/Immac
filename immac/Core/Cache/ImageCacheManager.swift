import Foundation
import AppKit
import CoreGraphics
import ImageIO

enum ImageVariant: String, Sendable {
    case thumbnail = "thumbnail"
    case preview = "preview"
    case person = "person"
}

enum ImageDecoder {
    /// Decodes and downsamples image data off the main thread to exact target pixel dimensions.
    /// Falls back cleanly to full-frame decode / NSImage when a video thumbnail or WebP image
    /// cannot be thumbnailed directly via `CGImageSourceCreateThumbnailAtIndex`.
    static func decodeDownsampledImage(data: Data, maxPixelSize: Int) -> NSImage? {
        let target = max(64, maxPixelSize)
        if let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: target
            ]
            let decodedCG = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            if let cgImage = decodedCG {
                let finalCG = downsampleIfNeeded(cgImage, maxPixelSize: target)
                return NSImage(cgImage: finalCG, size: NSSize(width: finalCG.width, height: finalCG.height))
            }
        }
        if let fallbackImage = NSImage(data: data),
           let cg = fallbackImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let finalCG = downsampleIfNeeded(cg, maxPixelSize: target)
            return NSImage(cgImage: finalCG, size: NSSize(width: finalCG.width, height: finalCG.height))
        }
        return nil
    }

    /// The same picture in the colors and layout of the screen. In any other, macOS makes that version itself to show it,
    /// next to the one it is given, and a large photo takes three times the memory.
    static func matched(to screen: CGColorSpace?, _ image: NSImage) -> NSImage {
        guard let screen, screen.model == .rgb,
              let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil), picture.bitsPerComponent == 8 else { return image }
        let bytesPerRow = (picture.width * 4 + 63) / 64 * 64, count = bytesPerRow * picture.height
        guard let memory = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0), memory != MAP_FAILED else { return image }
        let layout = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let release: CGDataProviderReleaseDataCallback = { _, data, size in munmap(UnsafeMutableRawPointer(mutating: data), size) }
        let isDrawn = autoreleasepool {
            guard let context = CGContext(
                data: memory, width: picture.width, height: picture.height, bitsPerComponent: 8,
                bytesPerRow: bytesPerRow, space: screen, bitmapInfo: layout
            ) else { return false }
            context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
            return true
        }
        guard let provider = CGDataProvider(dataInfo: nil, data: memory, size: count, releaseData: release) else {
            munmap(memory, count)
            return image
        }
        guard isDrawn, let result = CGImage(
            width: picture.width, height: picture.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: screen, bitmapInfo: CGBitmapInfo(rawValue: layout), provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent
        ) else { return image }
        return NSImage(cgImage: result, size: image.size)
    }

    private static func downsampleIfNeeded(_ cgImage: CGImage, maxPixelSize target: Int) -> CGImage {
        let maxDim = max(cgImage.width, cgImage.height)
        guard maxDim > target else { return cgImage }
        let scale = Double(target) / Double(maxDim)
        let newW = max(1, Int((Double(cgImage.width) * scale).rounded()))
        let newH = max(1, Int((Double(cgImage.height) * scale).rounded()))
        let colorSpace = cgImage.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return cgImage
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage() ?? cgImage
    }
}

/// Fast synchronous memory tier accessor usable from main thread during NSCollectionView scrolling.
final class MemoryImageCache: @unchecked Sendable {
    private let cache = NSCache<NSString, NSImage>()
    /// The key of the size last loaded of each picture.
    private let latestKeys = NSCache<NSString, NSString>()

    init(costLimitBytes: Int = 96 * 1024 * 1024) {
        cache.totalCostLimit = costLimitBytes
        cache.countLimit = 4000
    }

    func latest(of picture: String) -> NSImage? {
        latestKeys.object(forKey: picture as NSString).flatMap { cache.object(forKey: $0) }
    }

    func set(_ image: NSImage, forKey key: String, of picture: String) {
        set(image, forKey: key)
        latestKeys.setObject(key as NSString, forKey: picture as NSString)
    }

    func object(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func set(_ image: NSImage, forKey key: String) {
        // Decoded pictures have the size of their pixels. Their representations claim twice as many on a Retina screen,
        // which used to push out thumbnails that were still on screen.
        let cost = max(1, Int(image.size.width * image.size.height) * 4)
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    func removeAll() {
        cache.removeAllObjects()
        latestKeys.removeAllObjects()
    }
}

actor ImageCacheManager {
    let memoryCache = MemoryImageCache()
    private let api: ImmichAPIClient
    private let cacheDirectory: URL
    private var maxDiskBytes: Int64
    /// Size of the cache folder, or `nil` until it has been counted once.
    private var diskBytes: Int64?
    private var trimTask: Task<Void, Never>?
    private var countTask: Task<Void, Never>?
    /// Written while the folder is being counted, which may or may not have seen them.
    private var writtenWhileCounting: [String: Int64] = [:]
    private var downloads: [String: Download] = [:]
    /// Not yet started, in the order they will be.
    private var waitingKeys: [String] = []
    private var runningDownloads = 0

    init(api: ImmichAPIClient, directoryOverride: URL? = nil, maxDiskGB: Double = 3.0) {
        self.api = api
        self.maxDiskBytes = Int64(max(0.1, maxDiskGB) * 1_073_741_824)
        let fm = FileManager.default
        if let directoryOverride {
            self.cacheDirectory = directoryOverride
        } else {
            let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? fm.temporaryDirectory
            self.cacheDirectory = caches
                .appendingPathComponent("amo.immac", isDirectory: true)
                .appendingPathComponent("ImageCache", isDirectory: true)
        }
        try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    func setMaxDiskCacheGB(_ gb: Double) {
        self.maxDiskBytes = Int64(max(1.0, min(gb, 10.0)) * 1_073_741_824)
        trimIfOverLimit()
    }

    nonisolated func cacheKey(assetId: String, variant: ImageVariant, thumbhash: String?) -> String {
        let safeHash = Self.sanitizeKeyComponent(thumbhash ?? "none")
        return "\(assetId)_\(variant.rawValue)_\(safeHash)"
    }

    nonisolated static func sanitizeKeyComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.prefix(32))
    }

    nonisolated func cachedMemoryImage(assetId: String, variant: ImageVariant, thumbhash: String?, maxPixelSize: Int) -> NSImage? {
        let base = cacheKey(assetId: assetId, variant: variant, thumbhash: thumbhash)
        if let exact = memoryCache.object(forKey: "\(base)_\(maxPixelSize)") {
            return exact
        }
        return nil
    }

    nonisolated func latestMemoryImage(assetId: String, variant: ImageVariant, thumbhash: String?) -> NSImage? {
        let base = cacheKey(assetId: assetId, variant: variant, thumbhash: thumbhash)
        return memoryCache.latest(of: base)
    }

    /// Reads a picture right away, for when showing a blurred placeholder first would be visible.
    nonisolated func diskImage(assetId: String, variant: ImageVariant, thumbhash: String?, maxPixelSize: Int, keepsInMemory: Bool = false) -> NSImage? {
        let base = cacheKey(assetId: assetId, variant: variant, thumbhash: thumbhash)
        guard let data = try? Data(contentsOf: cacheDirectory.appendingPathComponent("\(base).img")), !data.isEmpty,
              let image = ImageDecoder.decodeDownsampledImage(data: data, maxPixelSize: maxPixelSize) else { return nil }
        if keepsInMemory { memoryCache.set(image, forKey: "\(base)_\(maxPixelSize)", of: base) }
        return image
    }

    func purgeMemoryCache() {
        memoryCache.removeAll()
        ThumbHashDecoder.purgeCache()
    }

    func clearAllCaches() {
        memoryCache.removeAll()
        ThumbHashDecoder.purgeCache()
        let fm = FileManager.default
        try? fm.removeItem(at: cacheDirectory)
        try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        countTask?.cancel()
        countTask = nil
        trimTask?.cancel()
        trimTask = nil
        writtenWhileCounting = [:]
        diskBytes = 0
    }

    func diskUsageBytes() -> Int64 {
        CachedFile.all(in: cacheDirectory).reduce(0) { $0 + $1.size }
    }

    func loadImage(
        assetId: String,
        variant: ImageVariant,
        thumbhash: String?,
        maxPixelSize: Int,
        keepsInMemory: Bool = true
    ) async throws -> NSImage {
        try Task.checkCancellation()
        let baseKey = cacheKey(assetId: assetId, variant: variant, thumbhash: thumbhash)
        let memKey = "\(baseKey)_\(maxPixelSize)"

        // Tier 1: Memory
        if let hit = memoryCache.object(forKey: memKey) {
            return hit
        }

        // Tier 2: Disk
        let diskURL = cacheDirectory.appendingPathComponent("\(baseKey).img")
        let fm = FileManager.default
        let data: Data
        if fm.fileExists(atPath: diskURL.path), let diskData = try? Data(contentsOf: diskURL), !diskData.isEmpty {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: diskURL.path)
            data = diskData
        } else {
            data = try await download(key: baseKey, assetId: assetId, variant: variant, thumbhash: thumbhash)
        }

        try Task.checkCancellation()

        // Off-main-thread CGImageSource downsampled decode
        guard let decoded = await Task.detached(priority: .userInitiated, operation: {
            ImageDecoder.decodeDownsampledImage(data: data, maxPixelSize: maxPixelSize)
        }).value else {
            throw ImmichAPIError.decodingError("Image decode failed for \(assetId)")
        }

        if keepsInMemory { memoryCache.set(decoded, forKey: memKey, of: baseKey) }
        return decoded
    }

    func storeRawData(_ data: Data, assetId: String, variant: ImageVariant, thumbhash: String?) {
        let baseKey = cacheKey(assetId: assetId, variant: variant, thumbhash: thumbhash)
        let diskURL = cacheDirectory.appendingPathComponent("\(baseKey).img")
        store(data, at: diskURL)
    }

    /// Writes a file and keeps the running total, so the folder doesn't have to be read again.
    private func store(_ data: Data, at url: URL) {
        let replaced = CachedFile(url)?.size ?? 0
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        if let diskBytes {
            self.diskBytes = diskBytes - replaced + Int64(data.count)
            trimIfOverLimit()
        } else {
            writtenWhileCounting[url.lastPathComponent] = Int64(data.count)
            countDiskBytes()
        }
    }

    private func countDiskBytes() {
        guard countTask == nil else { return }
        let directory = cacheDirectory
        countTask = Task(priority: .utility) {
            let counted = await Task.detached(priority: .utility) { CachedFile.all(in: directory) }.value
            guard !Task.isCancelled else { return }
            let written = writtenWhileCounting
            writtenWhileCounting = [:]
            countTask = nil
            diskBytes = counted.reduce(0) { $0 + (written[$1.url.lastPathComponent] == nil ? $1.size : 0) }
                + written.values.reduce(0, +)
            trimIfOverLimit()
        }
    }

    private func trimIfOverLimit() {
        guard let diskBytes, diskBytes > maxDiskBytes, trimTask == nil else { return }
        trim(to: maxDiskBytes, priority: .background)
    }

    // MARK: Requests

    /// One request for everyone who wants the same picture.
    private final class Download {
        let url: URL
        let isUrgent: Bool
        let fetch: @Sendable () async throws -> Data
        var waiters: [UUID: CheckedContinuation<Data, any Error>] = [:]
        var task: Task<Void, Never>?

        init(url: URL, isUrgent: Bool, fetch: @escaping @Sendable () async throws -> Data) {
            self.url = url
            self.isUrgent = isUrgent
            self.fetch = fetch
        }
    }

    /// Few enough that a picture scrolled past is usually still waiting then, and never asked for.
    static let downloadsAtOnce = 8

    private func download(key: String, assetId: String, variant: ImageVariant, thumbhash: String?) async throws -> Data {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(throwing: CancellationError()) }
                if let download = downloads[key] {
                    download.waiters[id] = continuation
                    return
                }
                let download = Download(
                    url: cacheDirectory.appendingPathComponent("\(key).img"), isUrgent: variant == .preview,
                    fetch: Self.request(api: api, assetId: assetId, variant: variant, thumbhash: thumbhash)
                )
                download.waiters[id] = continuation
                downloads[key] = download
                // The open photo goes before the tiles
                let index = download.isUrgent ? waitingKeys.firstIndex { downloads[$0]?.isUrgent != true } : nil
                waitingKeys.insert(key, at: index ?? waitingKeys.endIndex)
                startDownloads()
            }
        } onCancel: {
            Task { await self.stopWaiting(id, for: key) }
        }
    }

    private func startDownloads() {
        while runningDownloads < Self.downloadsAtOnce, !waitingKeys.isEmpty {
            let key = waitingKeys.removeFirst()
            guard let download = downloads[key] else { continue }
            runningDownloads += 1
            let fetch = download.fetch
            download.task = Task {
                let result: Result<Data, any Error>
                do { result = .success(try await fetch()) } catch { result = .failure(error) }
                finish(download, key: key, with: result)
            }
        }
    }

    private func finish(_ download: Download, key: String, with result: Result<Data, any Error>) {
        runningDownloads -= 1
        // One that was given up may have been asked for anew
        if downloads[key] === download { downloads[key] = nil }
        if case .success(let data) = result { store(data, at: download.url) }
        for waiter in download.waiters.values { waiter.resume(with: result) }
        startDownloads()
    }

    /// Nobody waits for a tile that is gone, so its request isn't made. One already under way is finished and kept,
    /// since the server has done the work and would have to do it again on the way back. The larger pictures of the viewer stop.
    private func stopWaiting(_ id: UUID, for key: String) {
        guard let download = downloads[key], let waiter = download.waiters.removeValue(forKey: id) else { return }
        waiter.resume(throwing: CancellationError())
        guard download.waiters.isEmpty else { return }
        if let task = download.task {
            guard download.isUrgent else { return }
            task.cancel()
        } else {
            waitingKeys.removeAll { $0 == key }
        }
        downloads[key] = nil
    }

    private nonisolated static func request(
        api: ImmichAPIClient, assetId: String, variant: ImageVariant, thumbhash: String?
    ) -> @Sendable () async throws -> Data {
        {
            switch variant {
            case .thumbnail:
                do {
                    return try await api.fetchThumbnailData(assetId: assetId, size: "thumbnail", cacheKey: thumbhash)
                } catch ImmichAPIError.notFound {
                    // Some videos or newly uploaded assets may only have a preview thumbnail generated
                    return try await api.fetchThumbnailData(assetId: assetId, size: "preview", cacheKey: thumbhash)
                }
            case .preview:
                do {
                    return try await api.fetchThumbnailData(assetId: assetId, size: "preview", cacheKey: thumbhash)
                } catch ImmichAPIError.notFound {
                    return try await api.fetchThumbnailData(assetId: assetId, size: "thumbnail", cacheKey: thumbhash)
                }
            case .person:
                return try await api.fetchPersonThumbnailData(personId: assetId)
            }
        }
    }

    /// Reads the whole folder, and removes the files unused for longest when it is over the limit.
    func enforceDiskQuotaIfNeeded(targetBytesOverride: Int64? = nil) async {
        await trimmingEnded()
        await trim(to: targetBytesOverride ?? maxDiskBytes, priority: .utility).value
    }

    func trimmingEnded() async {
        while let trimTask { await trimTask.value }
    }

    /// Reading and deleting thousands of files takes a while, so pictures can be loaded meanwhile.
    @discardableResult
    private func trim(to limit: Int64, priority: TaskPriority) -> Task<Void, Never> {
        let directory = cacheDirectory
        let task = Task(priority: priority) {
            let freed = await Task.detached(priority: priority) { CachedFile.trim(directory, to: limit) }.value
            // The cache was cleared meanwhile
            guard !Task.isCancelled else { return }
            trimTask = nil
            if let diskBytes { self.diskBytes = max(diskBytes - freed, 0) }
            if freed > 0 { trimIfOverLimit() }
        }
        trimTask = task
        return task
    }

    /// The running total, for the self-test.
    var countedDiskBytes: Int64? { diskBytes }
}

private struct CachedFile {
    let url: URL
    let size: Int64
    let modDate: Date

    private static let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]

    init?(_ url: URL) {
        guard let values = try? url.resourceValues(forKeys: Self.keys), values.isRegularFile == true else { return nil }
        self.url = url
        size = Int64(values.fileSize ?? 0)
        modDate = values.contentModificationDate ?? .distantPast
    }

    /// Returns how many bytes were removed.
    static func trim(_ directory: URL, to limit: Int64) -> Int64 {
        let files = all(in: directory)
        let total = files.reduce(0) { $0 + $1.size }
        guard total > limit else { return 0 }
        let excess = total - Int64(Double(limit) * 0.85)
        var freed: Int64 = 0
        for file in files.sorted(by: { $0.modDate < $1.modDate }) {
            if freed >= excess { break }
            if (try? FileManager.default.removeItem(at: file.url)) != nil { freed += file.size }
        }
        return freed
    }

    static func all(in directory: URL) -> [CachedFile] {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        return files?.compactMap { ($0 as? URL).flatMap(CachedFile.init) } ?? []
    }
}
