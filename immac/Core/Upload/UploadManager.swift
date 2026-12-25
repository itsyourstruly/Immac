import Foundation
import AppKit
import Observation
import CryptoKit
import UniformTypeIdentifiers
import ImageIO
import AVFoundation
import CoreMedia

enum UploadItemStatus: Sendable, Equatable {
    case queued
    case hashing
    case checkingDuplicate
    case uploading
    case completed
    case duplicate
    case cancelled
    case failed(String)

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .queued: return "Queued"
        case .hashing: return "Hashing…"
        case .checkingDuplicate: return "Checking…"
        case .uploading: return "Uploading…"
        case .completed: return "Uploaded"
        case .duplicate: return "Duplicate (Skipped)"
        case .cancelled: return "Cancelled"
        case .failed(let msg): return msg
        }
    }

    var isFinished: Bool {
        switch self {
        case .completed, .duplicate, .cancelled, .failed: return true
        default: return false
        }
    }

    var isActive: Bool {
        switch self {
        case .hashing, .checkingDuplicate, .uploading: return true
        default: return false
        }
    }
}

struct UploadQueueItem: Identifiable, Sendable {
    let id: UUID
    let fileURL: URL
    let filename: String
    let fileSize: Int64
    var thumbnail: NSImage?
    var progress: Double = 0
    var status: UploadItemStatus = .queued
    var checksumHex: String?
    /// The photo in Immich: the new upload, or the existing copy when skipped as a duplicate.
    var uploadedAssetId: String?
    var isDuplicateTrashed: Bool = false
    var isInUploadAlbum: Bool = false
    /// Whether the album setting was on Auto when this upload finished. Turning Auto on later doesn't pick up older uploads.
    var finishedInAutoMode: Bool = false

    /// Motion clip of a Live Photo, uploaded together with `fileURL` as one item.
    var liveVideoURL: URL?
    var liveVideoAssetId: String?

    /// Why it failed, in a few words.
    var failureReason: String?

    /// Set when the item came from a drop that shows its own progress.
    var batchId: UUID?
}

/// Combined progress of files dropped together.
struct UploadBatchProgress: Equatable {
    var fraction: Double
    var isFinished: Bool
    var hasFailures: Bool

    init(_ items: [UploadQueueItem]) {
        let sum = items.reduce(0.0) { $0 + ($1.status.isFinished ? 1 : $1.progress) }
        fraction = items.isEmpty ? 1 : min(max(sum / Double(items.count), 0), 1)
        isFinished = items.allSatisfy(\.status.isFinished)
        hasFailures = items.contains {
            if case .failed = $0.status { return true }
            return false
        }
    }
}

/// A photo or video to upload, with its motion clip when it is a Live Photo.
struct UploadMediaFile: Sendable, Equatable {
    let url: URL
    var liveVideoURL: URL?
}

/// Disk-streamed hashing and `multipart/form-data` temporary file builder (constant ~1 MB RAM).
enum StreamingUploadBuilder {
    static let chunkSize = 1024 * 1024 // 1 MB

    static func computeSHA1Base64(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return Data(hasher.finalize()).base64EncodedString()
    }

    static func computeSHA1Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Streams a valid `multipart/form-data` payload directly to a temp file on disk.
    /// Video duration is left out: Immich reads it from the file, and v2 and v3+ expect different formats.
    /// Throws, and removes the partial temp file, if the source can't be read or the temp file can't be written.
    static func buildMultipartFile(
        sourceFileURL: URL,
        deviceAssetId: String,
        deviceId: String,
        fileCreatedAt: Date,
        fileModifiedAt: Date,
        filename: String,
        mimeType: String,
        extraFields: [(name: String, value: String)] = [],
        boundary: String = "immac-\(UUID().uuidString)"
    ) throws -> (tempFileURL: URL, boundary: String) {
        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory.appendingPathComponent("immac-upload-\(UUID().uuidString).multipart")
        guard fm.createFile(atPath: tempURL.path, contents: nil) else {
            throw ImmichAPIError.httpError(statusCode: 0, message: "Could not create temporary upload file.")
        }

        let writer = try FileHandle(forWritingTo: tempURL)
        var finished = false
        defer {
            try? writer.close()
            if !finished { try? fm.removeItem(at: tempURL) }
        }

        func writeString(_ string: String) throws {
            if let data = string.data(using: .utf8) {
                try writer.write(contentsOf: data)
            }
        }

        func appendField(name: String, value: String) throws {
            try writeString("--\(boundary)\r\n")
            try writeString("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            try writeString("\(value)\r\n")
        }

        let isoCreated = MediaFormatting.isoStandard.string(from: fileCreatedAt)
        let isoModified = MediaFormatting.isoStandard.string(from: fileModifiedAt)

        try appendField(name: "deviceAssetId", value: deviceAssetId)
        try appendField(name: "deviceId", value: deviceId)
        try appendField(name: "fileCreatedAt", value: isoCreated)
        try appendField(name: "fileModifiedAt", value: isoModified)
        try appendField(name: "filename", value: filename)
        for field in extraFields {
            try appendField(name: field.name, value: field.value)
        }

        // File part header
        try writeString("--\(boundary)\r\n")
        try writeString("Content-Disposition: form-data; name=\"assetData\"; filename=\"\(filename)\"\r\n")
        try writeString("Content-Type: \(mimeType)\r\n\r\n")

        // Stream source bytes in 1 MB chunks
        let reader = try FileHandle(forReadingFrom: sourceFileURL)
        defer { try? reader.close() }
        while try autoreleasepool(invoking: {
            guard let data = try reader.read(upToCount: chunkSize), !data.isEmpty else { return false }
            try writer.write(contentsOf: data)
            return true
        }) {}

        try writeString("\r\n--\(boundary)--\r\n")
        finished = true
        return (tempURL, boundary)
    }

    static func isSupportedMedia(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .video) || type.conforms(to: .rawImage)
    }

    static func scanMediaURLs(from inputs: [URL]) -> [URL] {
        let fm = FileManager.default
        var results: [URL] = []
        var seen = Set<URL>()

        for input in inputs {
            let standardized = input.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: standardized.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let enumerator = fm.enumerator(
                    at: standardized,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for case let fileURL as URL in enumerator {
                        if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
                           vals.isRegularFile == true,
                           isSupportedMedia(fileURL.path),
                           seen.insert(fileURL.standardizedFileURL).inserted {
                            results.append(fileURL.standardizedFileURL)
                        }
                    }
                }
            } else if isSupportedMedia(standardized.path), seen.insert(standardized).inserted {
                results.append(standardized)
            }
        }
        return results
    }

    /// Groups each Live Photo's still and motion clip, matched by the identifier Apple writes into both files.
    static func pairLivePhotos(in urls: [URL]) async -> [UploadMediaFile] {
        let movies = urls.filter { $0.pathExtension.lowercased() == "mov" }
        guard !movies.isEmpty, movies.count < urls.count else { return urls.map { UploadMediaFile(url: $0) } }

        var movieById: [String: URL] = [:]
        for movie in movies {
            if let id = await liveVideoIdentifier(for: movie), movieById[id] == nil {
                movieById[id] = movie
            }
        }
        guard !movieById.isEmpty else { return urls.map { UploadMediaFile(url: $0) } }

        let movieSet = Set(movies)
        var movieByStill: [URL: URL] = [:]
        for url in urls where !movieSet.contains(url) {
            guard let id = livePhotoIdentifier(for: url), let movie = movieById.removeValue(forKey: id) else { continue }
            movieByStill[url] = movie
        }
        let pairedMovies = Set(movieByStill.values)
        return urls.filter { !pairedMovies.contains($0) }.map {
            UploadMediaFile(url: $0, liveVideoURL: movieByStill[$0])
        }
    }

    private static func livePhotoIdentifier(for url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let maker = properties[kCGImagePropertyMakerAppleDictionary] as? [String: Any] else { return nil }
        // Key 17 of Apple's maker note is the Live Photo content identifier
        return maker["17"] as? String
    }

    private static func liveVideoIdentifier(for url: URL) async -> String? {
        guard let metadata = try? await AVURLAsset(url: url).load(.metadata),
              let item = AVMetadataItem.metadataItems(
                  from: metadata,
                  filteredByIdentifier: .quickTimeMetadataContentIdentifier
              ).first else { return nil }
        return try? await item.load(.stringValue)
    }

    static func generateLocalThumbnail(for url: URL, maxPixelSize: Int = 96) -> NSImage? {
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) || type.conforms(to: .rawImage) {
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                ]
                if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                }
            }
        } else {
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
            if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) {
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
        return nil
    }
}

@Observable
@MainActor
final class UploadManager {
    var items: [UploadQueueItem] = []
    var isProcessing: Bool = false
    /// Everything sent so far, to measure the speed with.
    @ObservationIgnored private(set) var bytesSent: Int64 = 0
    @ObservationIgnored private var hasFailedSinceStart = false
    /// Called when uploading starts, and when it ends with whether any upload failed.
    @ObservationIgnored var onRunningChanged: ((_ isRunning: Bool, _ hasFailures: Bool) -> Void)?
    var maxConcurrentUploads: Int = 3

    private let apiClient: ImmichAPIClient
    private let deviceId: String
    private let settings: AppSettings
    private let onBatchCompleted: @MainActor () -> Void
    /// Called for each file that needs no further upload: uploaded, already in Immich, or cancelled by the person.
    @ObservationIgnored var onFileHandled: ((URL) -> Void)?
    @ObservationIgnored var onAlbumsChanged: (() -> Void)?
    private(set) var isAddingToAlbum = false
    private(set) var albumError: String?
    @ObservationIgnored private var incomingURLs: [URL] = []
    @ObservationIgnored private var incomingAreAutomatic = true
    @ObservationIgnored private var intakeTask: Task<Void, Never>?
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var pumpTask: Task<Void, Never>?

    init(
        apiClient: ImmichAPIClient,
        deviceId: String,
        settings: AppSettings,
        onBatchCompleted: @escaping @MainActor () -> Void
    ) {
        self.apiClient = apiClient
        self.deviceId = deviceId
        self.settings = settings
        self.onBatchCompleted = onBatchCompleted
    }

    var activeCount: Int {
        items.filter { $0.status.isActive || $0.status == .queued }.count
    }

    var overallProgress: Double {
        let relevant = items.filter { $0.status != .cancelled && $0.status != .duplicate }
        guard !relevant.isEmpty else { return 0 }
        let sum = relevant.reduce(0.0) { acc, item in
            acc + (item.status == .completed ? 1.0 : item.progress)
        }
        return min(max(sum / Double(relevant.count), 0), 1)
    }

    /// Every file counts the same.
    var parts: [TransferPart] {
        items.map { item in
            let phase: TransferPart.Phase = switch item.status {
            case .completed, .duplicate: .succeeded
            case .cancelled: .cancelled
            case .failed: .failed
            default: .running
            }
            return TransferPart(id: item.id, fraction: item.progress, phase: phase)
        }
    }

    func openUploadPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image, .movie, .video, .rawImage, .folder]
        panel.prompt = "Upload"
        panel.message = "Select photos, videos, RAWs, or folders to upload to Immich."
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        enqueue(urls: panel.urls)
    }

    /// Files that arrive together are collected briefly, because a drop delivers them one at a time
    /// and a Live Photo's two files must be seen together to be paired.
    /// `isAutomatic` is for files nobody is waiting for, from watched folders.
    func enqueue(urls: [URL], isAutomatic: Bool = false) {
        if !isAutomatic { incomingAreAutomatic = false }
        incomingURLs.append(contentsOf: urls)
        guard intakeTask == nil else { return }
        intakeTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            let batch = incomingURLs
            let isAutomatic = incomingAreAutomatic
            incomingURLs = []
            incomingAreAutomatic = true
            intakeTask = nil
            await addToQueue(batch, isAutomatic: isAutomatic)
        }
    }

    /// Queues files dropped together. Returns an id to follow them by, or `nil` if there was nothing to upload.
    func uploadBatch(urls: [URL]) async -> UUID? {
        let id = UUID()
        await addToQueue(urls, batchId: id)
        return items.contains { $0.batchId == id } ? id : nil
    }

    func batchProgress(_ id: UUID) -> UploadBatchProgress {
        UploadBatchProgress(items.filter { $0.batchId == id })
    }

    /// The batch's items in Immich, including ones that were already there.
    func uploadedAssetIds(inBatch id: UUID) -> [String] {
        items.filter { $0.batchId == id }.compactMap(\.uploadedAssetId)
    }

    private func addToQueue(_ urls: [URL], batchId: UUID? = nil, isAutomatic: Bool = false) async {
        let findFiles = { @Sendable in
            await StreamingUploadBuilder.pairLivePhotos(in: StreamingUploadBuilder.scanMediaURLs(from: urls))
        }
        let files = isAutomatic
            ? ((try? await atLowPriority(findFiles)) ?? []) : await Task.detached(priority: .userInitiated, operation: findFiles).value
        guard !files.isEmpty else { return }

        func size(of url: URL) -> Int64 {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        let newItems = files.map { file in
            UploadQueueItem(
                id: UUID(),
                fileURL: file.url,
                filename: file.url.lastPathComponent,
                fileSize: size(of: file.url) + (file.liveVideoURL.map(size(of:)) ?? 0),
                liveVideoURL: file.liveVideoURL,
                batchId: batchId
            )
        }
        items.insert(contentsOf: newItems, at: 0)

        // Generate local preview thumbnails asynchronously
        let addThumbnail = { @Sendable (item: UploadQueueItem) in
            let thumb = StreamingUploadBuilder.generateLocalThumbnail(for: item.fileURL)
            await MainActor.run {
                if let thumb, let idx = self.items.firstIndex(where: { $0.id == item.id }) {
                    self.items[idx].thumbnail = thumb
                }
            }
        }
        if isAutomatic {
            Task.detached(priority: .background) { for item in newItems { await addThumbnail(item) } }
        } else {
            for item in newItems { Task.detached(priority: .utility) { await addThumbnail(item) } }
        }

        startPumpIfNeeded()
    }

    func cancelItem(id: UUID) {
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].status = .cancelled
            reportHandled(items[idx])
        }
    }

    private func reportHandled(_ item: UploadQueueItem) {
        onFileHandled?(item.fileURL)
        if let video = item.liveVideoURL { onFileHandled?(video) }
    }

    func markRestored(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].isDuplicateTrashed = false
    }

    // MARK: - Upload album

    /// New uploads not yet in the upload album. Skipped duplicates were in Immich before, so they don't count.
    private var itemsAwaitingAlbum: [UploadQueueItem] {
        let isAuto = settings.uploadAlbumMode == .auto
        return items.filter {
            $0.status == .completed && !$0.isInUploadAlbum && $0.uploadedAssetId != nil
                && (!isAuto || $0.finishedInAutoMode)
        }
    }

    /// Title for the "Add to album" button, or `nil` when there is nothing to offer.
    /// In Auto it only appears if adding failed, as a way to try again.
    var albumButtonTitle: String? {
        switch settings.uploadAlbumMode {
        case .off: return nil
        case .auto where albumError == nil: return nil
        default: break
        }
        return itemsAwaitingAlbum.isEmpty ? nil : "Add to \(settings.resolvedUploadAlbumName)"
    }

    func addFinishedToAlbum() async {
        let waiting = itemsAwaitingAlbum
        guard !waiting.isEmpty, !isAddingToAlbum else { return }
        isAddingToAlbum = true
        defer { isAddingToAlbum = false }
        do {
            let albumId = try await resolveUploadAlbum()
            let results = try await apiClient.addAssetsToAlbum(
                albumId: albumId,
                assetIds: Array(Set(waiting.compactMap(\.uploadedAssetId)))
            )
            // "duplicate" means the photo was already in the album
            let added = Set(results.filter { $0.success || $0.error == "duplicate" }.map(\.id))
            var missed = 0
            for item in waiting {
                guard let assetId = item.uploadedAssetId, added.contains(assetId) else {
                    missed += 1
                    continue
                }
                if let idx = items.firstIndex(where: { $0.id == item.id }) { items[idx].isInUploadAlbum = true }
            }
            albumError = missed == 0 ? nil : "Couldn't add \(missed) item\(missed == 1 ? "" : "s")"
            onAlbumsChanged?()
        } catch {
            albumError = "Couldn't add to album: \(error.localizedDescription)"
        }
    }

    /// The chosen album, or one with the chosen name, created if it doesn't exist.
    private func resolveUploadAlbum() async throws -> String {
        let name = settings.resolvedUploadAlbumName
        let userId = if let known = await apiClient.currentCredentials()?.userId { known } else { try await apiClient.fetchCurrentUser().id }
        let editable = try await apiClient.fetchAlbums().filter {
            ["owner", "editor"].contains($0.role(for: userId))
        }
        let album: AlbumDTO
        if let chosen = editable.first(where: { $0.id == settings.uploadAlbumId }) ?? editable.first(where: { $0.albumName == name }) {
            album = chosen
        } else {
            album = try await apiClient.createAlbum(CreateAlbumRequest(albumName: name))
        }
        if settings.uploadAlbumId != album.id { settings.uploadAlbumId = album.id }
        if settings.uploadAlbumName != album.albumName { settings.uploadAlbumName = album.albumName }
        return album.id
    }

    func retryItem(id: UUID) {
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].status = .queued
            items[idx].progress = 0
            startPumpIfNeeded()
        }
    }

    func clearFinished() {
        items.removeAll { $0.status.isFinished }
    }

    /// Marks the motion clip's entry in a duplicate check, which otherwise uses the item's id.
    private static let liveVideoSuffix = "-live"

    private func startPumpIfNeeded() {
        guard pumpTask == nil else { return }
        isProcessing = true
        hasFailedSinceStart = false
        onRunningChanged?(true, false)
        // Waiting for something at a higher priority would raise it, so the whole queue runs at this one
        pumpTask = Task(priority: .utility) { @MainActor in
            var uploadedAny = false
            while true {
                // Hash & deduplicate queued items in batches
                let queuedIds = items.filter { $0.status == .queued }.map(\.id)
                if !queuedIds.isEmpty {
                    let batch = Array(queuedIds.prefix(20))
                    var checkItems: [BulkUploadCheckItem] = []
                    for id in batch {
                        guard let idx = items.firstIndex(where: { $0.id == id }) else { continue }
                        items[idx].status = .hashing
                        let url = items[idx].fileURL
                        let liveVideoURL = items[idx].liveVideoURL
                        let (shaBase64, liveVideoSHA) = await Task.detached(priority: .utility) {
                            (
                                try? StreamingUploadBuilder.computeSHA1Base64(fileURL: url),
                                liveVideoURL.flatMap { try? StreamingUploadBuilder.computeSHA1Base64(fileURL: $0) }
                            )
                        }.value
                        guard let i2 = items.firstIndex(where: { $0.id == id }),
                              items[i2].status == .hashing else { continue }
                        if let shaBase64 {
                            items[i2].checksumHex = shaBase64
                            items[i2].status = .checkingDuplicate
                            checkItems.append(BulkUploadCheckItem(id: id.uuidString, checksum: shaBase64))
                            if let liveVideoSHA {
                                checkItems.append(BulkUploadCheckItem(id: id.uuidString + Self.liveVideoSuffix, checksum: liveVideoSHA))
                            }
                        } else {
                            items[i2].status = .failed("Read error")
                            items[i2].failureReason = "Couldn't read the file"
                            hasFailedSinceStart = true
                        }
                    }

                    if !checkItems.isEmpty {
                        var toUpload: [UUID] = []
                        if let checkResp = try? await apiClient.bulkUploadCheck(checkItems) {
                            for res in checkResp.results {
                                let isDuplicate = res.action.lowercased() == "reject" && res.reason?.lowercased() == "duplicate"
                                if res.id.hasSuffix(Self.liveVideoSuffix) {
                                    // The clip is already in Immich, so link that copy instead of sending it again
                                    if isDuplicate, res.isTrashed != true,
                                       let idx = items.firstIndex(where: { $0.id.uuidString + Self.liveVideoSuffix == res.id }) {
                                        items[idx].liveVideoAssetId = res.assetId
                                    }
                                    continue
                                }
                                guard let uuid = UUID(uuidString: res.id),
                                      let idx = items.firstIndex(where: { $0.id == uuid }),
                                      items[idx].status == .checkingDuplicate else { continue }
                                if isDuplicate {
                                    items[idx].uploadedAssetId = res.assetId
                                    items[idx].isDuplicateTrashed = res.isTrashed == true
                                    items[idx].status = .duplicate
                                    reportHandled(items[idx])
                                    items[idx].progress = 1.0
                                } else {
                                    toUpload.append(uuid)
                                }
                            }
                        } else {
                            // If bulk check fails, proceed to upload (server still dedupes)
                            toUpload = checkItems.compactMap { UUID(uuidString: $0.id) }
                        }
                        if await uploadItems(toUpload) { uploadedAny = true }
                        if settings.uploadAlbumMode == .auto { await addFinishedToAlbum() }
                    }
                    continue
                }

                // Wait for any active uploads to finish
                if activeTasks.isEmpty {
                    break
                }
                try? await Task.sleep(for: .milliseconds(150))
            }

            isProcessing = false
            pumpTask = nil
            if uploadedAny {
                onBatchCompleted()
            }
            onRunningChanged?(false, hasFailedSinceStart)
        }
    }

    /// Uploads the given items, at most `maxConcurrentUploads` at a time. Returns whether any succeeded.
    private func uploadItems(_ ids: [UUID]) async -> Bool {
        let limit = max(1, maxConcurrentUploads)
        return await withTaskGroup(of: Bool.self) { group in
            var pending = ids.makeIterator()
            var uploadedAny = false
            for _ in 0..<limit {
                guard let id = pending.next() else { break }
                group.addTask { await self.uploadSingleItem(id: id) }
            }
            while let uploaded = await group.next() {
                if uploaded { uploadedAny = true }
                if let id = pending.next() {
                    group.addTask { await self.uploadSingleItem(id: id) }
                }
            }
            return uploadedAny
        }
    }

    private func uploadSingleItem(id: UUID) async -> Bool {
        // Skip items cancelled while they waited for a free slot.
        guard let idx = items.firstIndex(where: { $0.id == id }),
              items[idx].status == .checkingDuplicate else { return false }
        items[idx].status = .uploading
        let fileURL = items[idx].fileURL
        let liveVideoURL = items[idx].liveVideoURL
        let existingLiveVideoId = items[idx].liveVideoAssetId

        // A Live Photo's clip and still share one progress bar, split by size.
        func fileSize(_ url: URL) -> Double {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.doubleValue ?? 0
        }
        let clipBytes = existingLiveVideoId == nil ? (liveVideoURL.map(fileSize) ?? 0) : 0
        let clipShare = clipBytes / max(clipBytes + fileSize(fileURL), 1)

        var succeeded = false
        let task = Task { @MainActor in
            defer { self.activeTasks.removeValue(forKey: id) }
            do {
                var fields: [(name: String, value: String)] = []
                if let liveVideoURL {
                    let videoId: String
                    if let existingLiveVideoId {
                        videoId = existingLiveVideoId
                    } else {
                        videoId = try await self.uploadFile(
                            liveVideoURL,
                            extraFields: [(name: "visibility", value: "hidden")]
                        ) { self.setProgress($0 * clipShare, for: id) }.id
                        if let i = self.items.firstIndex(where: { $0.id == id }) {
                            self.items[i].liveVideoAssetId = videoId
                        }
                    }
                    fields.append((name: "livePhotoVideoId", value: videoId))
                }

                let response = try await self.uploadFile(fileURL, extraFields: fields) {
                    self.setProgress(clipShare + $0 * (1 - clipShare), for: id)
                }

                if let i = self.items.firstIndex(where: { $0.id == id }) {
                    self.items[i].uploadedAssetId = response.id
                    self.items[i].progress = 1.0
                    self.items[i].status = (response.status?.lowercased() == "duplicate") ? .duplicate : .completed
                    if self.items[i].status == .completed {
                        succeeded = true
                        self.items[i].finishedInAutoMode = self.settings.uploadAlbumMode == .auto
                    }
                    self.reportHandled(self.items[i])
                }
            } catch is CancellationError {
                if let i = self.items.firstIndex(where: { $0.id == id }), self.items[i].status == .uploading {
                    self.items[i].status = .cancelled
                }
            } catch {
                if let i = self.items.firstIndex(where: { $0.id == id }) {
                    self.items[i].status = .failed(error.localizedDescription)
                    self.items[i].failureReason = ShortReason.of(error)
                    self.hasFailedSinceStart = true
                    // Check for the clip again on retry, in case it was the problem
                    self.items[i].liveVideoAssetId = nil
                }
            }
        }

        activeTasks[id] = task
        await task.value
        return succeeded
    }

    private func setProgress(_ progress: Double, for id: UUID) {
        if let i = items.firstIndex(where: { $0.id == id }), items[i].status == .uploading {
            bytesSent += Int64(max(progress - items[i].progress, 0) * Double(items[i].fileSize))
            items[i].progress = progress
        }
    }

    /// Uploads a photo made by the editor and returns its id. It stays out of the upload queue.
    func uploadEditedPhoto(_ data: Data, fileName: String, createdAt: Date, visibility: String) async throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("immac-edit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent((fileName as NSString).lastPathComponent)
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: file)
        }.value
        return try await uploadEditedFile(file, createdAt: createdAt, visibility: visibility) { _ in }
    }

    /// Uploads a file the app made, dated like the original. Returns its id in Immich.
    func uploadEditedFile(
        _ file: URL, createdAt: Date, visibility: String, onProgress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws -> String {
        try FileManager.default.setAttributes([.creationDate: createdAt, .modificationDate: createdAt], ofItemAtPath: file.path)
        return try await uploadFile(file, extraFields: [("visibility", visibility.lowercased())], onProgress: onProgress).id
    }

    private func uploadFile(
        _ fileURL: URL,
        extraFields: [(name: String, value: String)],
        onProgress: @escaping @MainActor @Sendable (Double) -> Void
    ) async throws -> AssetUploadResponse {
        try Task.checkCancellation()
        let filename = fileURL.lastPathComponent
        let deviceId = self.deviceId
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let created = (attrs[.creationDate] as? Date) ?? Date()
        let modified = (attrs[.modificationDate] as? Date) ?? created
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mimeType = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"

        let (tempURL, boundary) = try await Task.detached(priority: .utility) {
            try StreamingUploadBuilder.buildMultipartFile(
                sourceFileURL: fileURL,
                deviceAssetId: "\(filename)-\(size)-\(Int(modified.timeIntervalSince1970))",
                deviceId: deviceId,
                fileCreatedAt: created,
                fileModifiedAt: modified,
                filename: filename,
                mimeType: mimeType,
                extraFields: extraFields
            )
        }.value
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try Task.checkCancellation()
        return try await apiClient.uploadMultipartFile(fileURL: tempURL, boundary: boundary) { sent, total in
            guard total > 0 else { return }
            let fraction = min(max(Double(sent) / Double(total), 0), 1)
            Task { @MainActor in onProgress(fraction) }
        }
    }
}
