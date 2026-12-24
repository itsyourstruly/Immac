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

    init(costLimitBytes: Int = 512 * 1024 * 1024) {
        cache.totalCostLimit = costLimitBytes
        cache.countLimit = 4000
    }

    func object(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func set(_ image: NSImage, forKey key: String) {
        let reps = image.representations
        let w = reps.first?.pixelsWide ?? Int(image.size.width)
        let h = reps.first?.pixelsHigh ?? Int(image.size.height)
        let cost = max(1, w * h * 4)
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

actor ImageCacheManager {
    let memoryCache = MemoryImageCache()
    private let api: ImmichAPIClient
    private let cacheDirectory: URL
    private var maxDiskBytes: Int64
    private var inFlightTasks: [String: Task<Data, Error>] = [:]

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
        return memoryCache.object(forKey: base)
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
    }

    func diskUsageBytes() -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let size = vals.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    func loadImage(
        assetId: String,
        variant: ImageVariant,
        thumbhash: String?,
        maxPixelSize: Int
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
            // Network fetch (deduplicated across simultaneous callers for same asset+variant)
            let fetched = try await fetchDataDeduplicated(
                key: baseKey,
                assetId: assetId,
                variant: variant,
                thumbhash: thumbhash
            )
            data = fetched
            try? data.write(to: diskURL, options: .atomic)
            enforceDiskQuotaIfNeeded()
        }

        try Task.checkCancellation()

        // Off-main-thread CGImageSource downsampled decode
        guard let decoded = await Task.detached(priority: .userInitiated, operation: {
            ImageDecoder.decodeDownsampledImage(data: data, maxPixelSize: maxPixelSize)
        }).value else {
            throw ImmichAPIError.decodingError("Image decode failed for \(assetId)")
        }

        memoryCache.set(decoded, forKey: memKey)
        memoryCache.set(decoded, forKey: baseKey)
        return decoded
    }

    func storeRawData(_ data: Data, assetId: String, variant: ImageVariant, thumbhash: String?) {
        let baseKey = cacheKey(assetId: assetId, variant: variant, thumbhash: thumbhash)
        let diskURL = cacheDirectory.appendingPathComponent("\(baseKey).img")
        try? data.write(to: diskURL, options: .atomic)
        enforceDiskQuotaIfNeeded()
    }

    private func fetchDataDeduplicated(
        key: String,
        assetId: String,
        variant: ImageVariant,
        thumbhash: String?
    ) async throws -> Data {
        if let existing = inFlightTasks[key] {
            return try await existing.value
        }
        let api = self.api
        let task = Task<Data, Error> {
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
        inFlightTasks[key] = task
        defer { inFlightTasks.removeValue(forKey: key) }
        return try await task.value
    }

    func enforceDiskQuotaIfNeeded(targetBytesOverride: Int64? = nil) {
        let limit = targetBytesOverride ?? maxDiskBytes
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct Entry {
            let url: URL
            let size: Int64
            let modDate: Date
        }

        var entries: [Entry] = []
        var totalSize: Int64 = 0
        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                  vals.isRegularFile == true else { continue }
            let size = Int64(vals.fileSize ?? 0)
            let date = vals.contentModificationDate ?? .distantPast
            entries.append(Entry(url: url, size: size, modDate: date))
            totalSize += size
        }

        guard totalSize > limit else { return }
        let target = Int64(Double(limit) * 0.85)
        for entry in entries.sorted(by: { $0.modDate < $1.modDate }) {
            if totalSize <= target { break }
            try? fm.removeItem(at: entry.url)
            totalSize -= entry.size
        }
    }
}
