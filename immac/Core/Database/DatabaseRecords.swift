import Foundation
import GRDB

struct AssetRecord: Codable, Sendable, Equatable, Identifiable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "assets"

    var id: String
    var ownerId: String?
    var type: String
    var originalFileName: String?
    var localDateTime: String
    var fileCreatedAt: String?
    var fileModifiedAt: String?
    var updatedAt: String?
    var monthKey: String
    var width: Int
    var height: Int
    var duration: String?
    var isFavorite: Bool
    var isArchived: Bool
    var isTrashed: Bool
    var visibility: String
    var livePhotoVideoId: String?
    var thumbhash: String?
    var checksum: String?
    var stackId: String?
    var city: String?
    var state: String?
    var country: String?
    var latitude: Double?
    var longitude: Double?
    var cameraMake: String?
    var cameraModel: String?
    var lensModel: String?
    var fNumber: Double?
    var focalLength: Double?
    var iso: Int?
    var exposureTime: String?
    var fileSizeInByte: Int64?
    var description: String?
    var rating: Int?
    var deletedAt: String?

    var isVideo: Bool { type.uppercased() == "VIDEO" }
    var aspectRatio: Double {
        let w = max(Double(width), 1)
        let h = max(Double(height), 1)
        return min(max(w / h, 0.25), 4.0)
    }

    init(
        id: String,
        ownerId: String? = nil,
        type: String = "IMAGE",
        originalFileName: String? = nil,
        localDateTime: String,
        fileCreatedAt: String? = nil,
        fileModifiedAt: String? = nil,
        updatedAt: String? = nil,
        monthKey: String? = nil,
        width: Int = 4,
        height: Int = 3,
        duration: String? = nil,
        isFavorite: Bool = false,
        isArchived: Bool = false,
        isTrashed: Bool = false,
        visibility: String = "timeline",
        livePhotoVideoId: String? = nil,
        thumbhash: String? = nil,
        checksum: String? = nil,
        stackId: String? = nil,
        city: String? = nil,
        state: String? = nil,
        country: String? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        cameraMake: String? = nil,
        cameraModel: String? = nil,
        lensModel: String? = nil,
        fNumber: Double? = nil,
        focalLength: Double? = nil,
        iso: Int? = nil,
        exposureTime: String? = nil,
        fileSizeInByte: Int64? = nil,
        description: String? = nil,
        rating: Int? = nil,
        deletedAt: String? = nil
    ) {
        self.id = id
        self.ownerId = ownerId
        self.type = type
        self.originalFileName = originalFileName
        self.localDateTime = localDateTime
        self.fileCreatedAt = fileCreatedAt
        self.fileModifiedAt = fileModifiedAt
        self.updatedAt = updatedAt
        self.monthKey = monthKey ?? MediaFormatting.monthKey(from: localDateTime)
        self.width = max(width, 1)
        self.height = max(height, 1)
        self.duration = duration
        self.isFavorite = isFavorite
        self.isArchived = isArchived
        self.isTrashed = isTrashed
        self.visibility = visibility
        self.livePhotoVideoId = livePhotoVideoId
        self.thumbhash = thumbhash
        self.checksum = checksum
        self.stackId = stackId
        self.city = city
        self.state = state
        self.country = country
        self.latitude = latitude
        self.longitude = longitude
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.lensModel = lensModel
        self.fNumber = fNumber
        self.focalLength = focalLength
        self.iso = iso
        self.exposureTime = exposureTime
        self.fileSizeInByte = fileSizeInByte
        self.description = description
        self.rating = rating
        self.deletedAt = deletedAt
    }

    init(from dto: AssetResponseDTO) {
        let localDT = dto.localDateTime ?? dto.fileCreatedAt ?? dto.updatedAt ?? "1970-01-01T00:00:00Z"
        let (w, h): (Int, Int) = {
            if let dw = dto.width, let dh = dto.height, dw > 0, dh > 0 {
                return (dw, dh)
            }
            if let ew = dto.exifInfo?.exifImageWidth, let eh = dto.exifInfo?.exifImageHeight, ew > 0, eh > 0 {
                if Self.isQuarterTurnOrientation(dto.exifInfo?.orientation) {
                    return (eh, ew)
                }
                return (ew, eh)
            }
            return (4, 3)
        }()
        let rawVis = (dto.visibility ?? ((dto.isArchived == true) ? "archive" : "timeline"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let vis = rawVis.isEmpty ? "timeline" : rawVis
        self.init(
            id: dto.id,
            ownerId: dto.ownerId,
            type: dto.type.rawValue,
            originalFileName: dto.originalFileName,
            localDateTime: localDT,
            fileCreatedAt: dto.fileCreatedAt,
            fileModifiedAt: dto.fileModifiedAt,
            updatedAt: dto.updatedAt,
            monthKey: MediaFormatting.monthKey(from: localDT),
            width: w > 0 ? w : 4,
            height: h > 0 ? h : 3,
            duration: dto.duration,
            isFavorite: dto.isFavorite ?? false,
            isArchived: dto.isArchived ?? (vis == "archive"),
            isTrashed: dto.isTrashed ?? false,
            visibility: vis,
            livePhotoVideoId: dto.livePhotoVideoId,
            thumbhash: dto.thumbhash,
            checksum: dto.checksum,
            stackId: dto.stack?.id,
            city: dto.exifInfo?.city,
            state: dto.exifInfo?.state,
            country: dto.exifInfo?.country,
            latitude: dto.exifInfo?.latitude,
            longitude: dto.exifInfo?.longitude,
            cameraMake: dto.exifInfo?.make,
            cameraModel: dto.exifInfo?.model,
            lensModel: dto.exifInfo?.lensModel,
            fNumber: dto.exifInfo?.fNumber,
            focalLength: dto.exifInfo?.focalLength,
            iso: dto.exifInfo?.iso,
            exposureTime: dto.exifInfo?.exposureTime,
            fileSizeInByte: dto.exifInfo?.fileSizeInByte,
            description: dto.exifInfo?.description,
            rating: dto.exifInfo?.rating,
            deletedAt: (dto.isTrashed == true) ? (dto.updatedAt ?? localDT) : nil
        )
    }

    init(from sync: SyncAssetV1DTO) {
        let localDT = sync.localDateTime ?? sync.fileCreatedAt ?? sync.updatedAt ?? "1970-01-01T00:00:00Z"
        let rawVis = (sync.visibility ?? ((sync.isArchived == true) ? "archive" : "timeline"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let vis = rawVis.isEmpty ? "timeline" : rawVis
        let resolvedType = sync.type ?? (sync.duration != nil ? .video : .image)
        let trashed = (sync.isTrashed == true) || !(sync.deletedAt?.isEmpty ?? true)
        self.init(
            id: sync.id,
            ownerId: sync.ownerId,
            type: resolvedType.rawValue,
            originalFileName: sync.originalFileName,
            localDateTime: localDT,
            fileCreatedAt: sync.fileCreatedAt,
            fileModifiedAt: sync.fileModifiedAt,
            updatedAt: sync.updatedAt,
            monthKey: MediaFormatting.monthKey(from: localDT),
            width: max(sync.width ?? 4, 1),
            height: max(sync.height ?? 3, 1),
            duration: sync.duration,
            isFavorite: sync.isFavorite ?? false,
            isArchived: sync.isArchived ?? (vis == "archive"),
            isTrashed: trashed,
            visibility: vis,
            livePhotoVideoId: sync.livePhotoVideoId,
            thumbhash: sync.thumbhash,
            checksum: sync.checksum,
            stackId: sync.stackId,
            deletedAt: sync.deletedAt
        )
    }

    static func isQuarterTurnOrientation(_ orientation: String?) -> Bool {
        guard let o = orientation?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return o == "5" || o == "6" || o == "7" || o == "8" || o == "90" || o == "270" || o == "-90"
    }
}

struct AlbumRecord: Codable, Sendable, Equatable, Identifiable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "albums"

    var id: String
    var ownerId: String?
    var name: String
    var description: String?
    var thumbnailAssetId: String?
    var shared: Bool
    var assetCount: Int
    var createdAt: String?
    var updatedAt: String?
}

struct AlbumAssetRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "album_assets"

    var albumId: String
    var assetId: String
}

struct PersonRecord: Codable, Sendable, Equatable, Identifiable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "people"

    var id: String
    var ownerId: String?
    var name: String
    var isHidden: Bool
    var isFavorite: Bool
    var birthDate: String?
    var faceAssetId: String?
    var updatedAt: String?
}

struct TagRecord: Codable, Sendable, Equatable, Identifiable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "tags"

    var id: String
    var name: String
    var value: String
    var color: String?
    var parentId: String?
}

struct AssetTagRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "asset_tags"

    var assetId: String
    var tagId: String
}

struct MemoryRecord: Codable, Sendable, Equatable, Identifiable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "memories"

    var id: String
    var ownerId: String?
    var type: String?
    var memoryAt: String
    var seenAt: String?
    var showAt: String?
    var hideAt: String?
    var isSaved: Bool
    var updatedAt: String?
}

struct MemoryAssetRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "memory_assets"

    var memoryId: String
    var assetId: String
}

struct StackRecord: Codable, Sendable, Equatable, Identifiable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "stacks"

    var id: String
    var ownerId: String?
    var primaryAssetId: String?
}

struct PartnerRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "partners"

    var sharedById: String
    var sharedWithId: String
    var inTimeline: Bool
}

struct SyncCheckpointRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "sync_checkpoints"

    var entityType: String
    var ack: String
    var updatedAt: Double
}

struct SyncMetadataRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "sync_metadata"

    var key: String
    var value: String
}

struct AssetTombstoneRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "asset_tombstones"

    var assetId: String
    var deletedAt: Double
}
