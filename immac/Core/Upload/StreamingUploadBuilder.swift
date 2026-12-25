import Foundation
import CryptoKit
import UniformTypeIdentifiers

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
}
