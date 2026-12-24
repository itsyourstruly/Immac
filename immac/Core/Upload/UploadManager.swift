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
    var uploadedAssetId: String?
}

/// Disk-streamed hashing and `multipart/form-data` temporary file builder (constant ~1 MB RAM).
enum StreamingUploadBuilder {
    static let chunkSize = 1024 * 1024 // 1 MB

    static func computeSHA1Base64(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while autoreleasepool(invoking: {
            let data = (try? handle.read(upToCount: chunkSize)) ?? nil
            guard let chunk = data, !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return Data(hasher.finalize()).base64EncodedString()
    }

    static func computeSHA1Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        while autoreleasepool(invoking: {
            let data = (try? handle.read(upToCount: chunkSize)) ?? nil
            guard let chunk = data, !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Streams a valid `multipart/form-data` payload directly to a temp file on disk.
    static func buildMultipartFile(
        sourceFileURL: URL,
        deviceAssetId: String,
        deviceId: String,
        fileCreatedAt: Date,
        fileModifiedAt: Date,
        filename: String,
        durationSeconds: Double?,
        mimeType: String,
        boundary: String = "immac-\(UUID().uuidString)"
    ) throws -> (tempFileURL: URL, boundary: String) {
        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory.appendingPathComponent("immac-upload-\(UUID().uuidString).multipart")
        guard fm.createFile(atPath: tempURL.path, contents: nil) else {
            throw ImmichAPIError.httpError(statusCode: 0, message: "Could not create temporary upload file.")
        }

        let writer = try FileHandle(forWritingTo: tempURL)
        defer { try? writer.close() }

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
        if let durationSeconds, durationSeconds.isFinite && durationSeconds > 0 {
            try appendField(name: "duration", value: MediaFormatting.formatSeconds(durationSeconds))
        }

        // File part header
        try writeString("--\(boundary)\r\n")
        try writeString("Content-Disposition: form-data; name=\"assetData\"; filename=\"\(filename)\"\r\n")
        try writeString("Content-Type: \(mimeType)\r\n\r\n")

        // Stream source bytes in 1 MB chunks
        let reader = try FileHandle(forReadingFrom: sourceFileURL)
        defer { try? reader.close() }
        while autoreleasepool(invoking: {
            let chunk = (try? reader.read(upToCount: chunkSize)) ?? nil
            guard let data = chunk, !data.isEmpty else { return false }
            try? writer.write(contentsOf: data)
            return true
        }) {}

        try writeString("\r\n--\(boundary)--\r\n")
        return (tempURL, boundary)
    }

    static func scanMediaURLs(from inputs: [URL]) -> [URL] {
        let fm = FileManager.default
        var results: [URL] = []
        var seen = Set<URL>()

        func isSupportedMedia(_ url: URL) -> Bool {
            let ext = url.pathExtension
            guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
            return type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .video) || type.conforms(to: .rawImage)
        }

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
                           isSupportedMedia(fileURL),
                           seen.insert(fileURL.standardizedFileURL).inserted {
                            results.append(fileURL.standardizedFileURL)
                        }
                    }
                }
            } else if isSupportedMedia(standardized), seen.insert(standardized).inserted {
                results.append(standardized)
            }
        }
        return results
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
    var maxConcurrentUploads: Int = 3

    private let apiClient: ImmichAPIClient
    private let deviceId: String
    private let onBatchCompleted: @MainActor () -> Void
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var pumpTask: Task<Void, Never>?

    init(
        apiClient: ImmichAPIClient,
        deviceId: String,
        onBatchCompleted: @escaping @MainActor () -> Void
    ) {
        self.apiClient = apiClient
        self.deviceId = deviceId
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

    var statusSummary: String? {
        let uploading = items.filter { $0.status == .uploading }.count
        let queued = items.filter { $0.status == .queued || $0.status == .hashing || $0.status == .checkingDuplicate }.count
        if uploading > 0 || queued > 0 {
            return "Uploading \(uploading + queued) item\(uploading + queued == 1 ? "" : "s")…"
        }
        return nil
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

    func enqueue(urls: [URL]) {
        Task {
            let scanned = await Task.detached(priority: .userInitiated) {
                StreamingUploadBuilder.scanMediaURLs(from: urls)
            }.value
            guard !scanned.isEmpty else { return }

            let fm = FileManager.default
            var newItems: [UploadQueueItem] = []
            for url in scanned {
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                let id = UUID()
                newItems.append(
                    UploadQueueItem(
                        id: id,
                        fileURL: url,
                        filename: url.lastPathComponent,
                        fileSize: size
                    )
                )
            }
            items.insert(contentsOf: newItems, at: 0)

            // Generate local preview thumbnails asynchronously
            for item in newItems {
                Task.detached(priority: .utility) {
                    let thumb = StreamingUploadBuilder.generateLocalThumbnail(for: item.fileURL)
                    await MainActor.run {
                        if let thumb, let idx = self.items.firstIndex(where: { $0.id == item.id }) {
                            self.items[idx].thumbnail = thumb
                        }
                    }
                }
            }

            startPumpIfNeeded()
        }
    }

    func cancelItem(id: UUID) {
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].status = .cancelled
        }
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

    private func startPumpIfNeeded() {
        guard pumpTask == nil else { return }
        isProcessing = true
        pumpTask = Task { @MainActor in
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
                        let shaBase64 = await Task.detached(priority: .utility) {
                            try? StreamingUploadBuilder.computeSHA1Base64(fileURL: url)
                        }.value
                        guard let i2 = items.firstIndex(where: { $0.id == id }),
                              items[i2].status == .hashing else { continue }
                        if let shaBase64 {
                            items[i2].checksumHex = shaBase64
                            items[i2].status = .checkingDuplicate
                            checkItems.append(BulkUploadCheckItem(id: id.uuidString, checksum: shaBase64))
                        } else {
                            items[i2].status = .failed("Read error")
                        }
                    }

                    if !checkItems.isEmpty {
                        if let checkResp = try? await apiClient.bulkUploadCheck(checkItems) {
                            for res in checkResp.results {
                                guard let uuid = UUID(uuidString: res.id),
                                      let idx = items.firstIndex(where: { $0.id == uuid }) else { continue }
                                if res.action.lowercased() == "reject" && res.reason?.lowercased() == "duplicate" {
                                    items[idx].status = .duplicate
                                    items[idx].progress = 1.0
                                } else {
                                    items[idx].status = .uploading
                                    let uploaded = await uploadSingleItem(id: uuid)
                                    if uploaded { uploadedAny = true }
                                }
                            }
                        } else {
                            // If bulk check fails, proceed to upload (server still dedupes)
                            for c in checkItems {
                                guard let uuid = UUID(uuidString: c.id),
                                      let idx = items.firstIndex(where: { $0.id == uuid }) else { continue }
                                items[idx].status = .uploading
                                let uploaded = await uploadSingleItem(id: uuid)
                                if uploaded { uploadedAny = true }
                            }
                        }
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
        }
    }

    private func uploadSingleItem(id: UUID) async -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        let fileURL = items[idx].fileURL
        let filename = items[idx].filename
        let devId = self.deviceId
        let api = self.apiClient

        var succeeded = false
        let task = Task { @MainActor in
            while self.activeTasks.count >= self.maxConcurrentUploads {
                try? await Task.sleep(for: .milliseconds(120))
                if Task.isCancelled { return }
            }

            var tempMultipartURL: URL?
            defer {
                if let temp = tempMultipartURL {
                    try? FileManager.default.removeItem(at: temp)
                }
                self.activeTasks.removeValue(forKey: id)
            }

            do {
                let fm = FileManager.default
                let attrs = try fm.attributesOfItem(atPath: fileURL.path)
                let created = (attrs[.creationDate] as? Date) ?? Date()
                let modified = (attrs[.modificationDate] as? Date) ?? created
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let devAssetId = "\(filename)-\(size)-\(Int(modified.timeIntervalSince1970))"

                let utType = UTType(filenameExtension: fileURL.pathExtension)
                let mimeType = utType?.preferredMIMEType ?? "application/octet-stream"
                var durationSeconds: Double? = nil
                if utType?.conforms(to: .movie) == true || utType?.conforms(to: .video) == true {
                    let avAsset = AVURLAsset(url: fileURL)
                    if let cm = try? await avAsset.load(.duration), cm.seconds.isFinite {
                        durationSeconds = cm.seconds
                    }
                }

                let (tempURL, boundary) = try await Task.detached(priority: .utility) {
                    try StreamingUploadBuilder.buildMultipartFile(
                        sourceFileURL: fileURL,
                        deviceAssetId: devAssetId,
                        deviceId: devId,
                        fileCreatedAt: created,
                        fileModifiedAt: modified,
                        filename: filename,
                        durationSeconds: durationSeconds,
                        mimeType: mimeType
                    )
                }.value
                tempMultipartURL = tempURL

                try Task.checkCancellation()

                let response = try await api.uploadMultipartFile(
                    fileURL: tempURL,
                    boundary: boundary
                ) { sent, total in
                    guard total > 0 else { return }
                    let pct = min(max(Double(sent) / Double(total), 0), 1)
                    Task { @MainActor in
                        if let i = self.items.firstIndex(where: { $0.id == id }) {
                            self.items[i].progress = pct
                        }
                    }
                }

                if let i = self.items.firstIndex(where: { $0.id == id }) {
                    self.items[i].uploadedAssetId = response.id
                    self.items[i].progress = 1.0
                    self.items[i].status = (response.status?.lowercased() == "duplicate") ? .duplicate : .completed
                    if self.items[i].status == .completed { succeeded = true }
                }
            } catch is CancellationError {
                if let i = self.items.firstIndex(where: { $0.id == id }) {
                    self.items[i].status = .cancelled
                }
            } catch {
                if let i = self.items.firstIndex(where: { $0.id == id }) {
                    self.items[i].status = .failed(error.localizedDescription)
                }
            }
        }

        activeTasks[id] = task
        await task.value
        return succeeded
    }
}
