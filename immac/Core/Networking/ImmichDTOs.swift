import Foundation

// MARK: - Health & Auth

struct ServerPingResponse: Codable, Sendable, Equatable {
    let res: String
}

struct ServerAboutDTO: Codable, Sendable, Equatable {
    let version: String?
    let versionUrl: String?
    let licensed: Bool?
}

struct ServerFeaturesDTO: Codable, Sendable {
    let trash: Bool
}

struct LoginRequest: Codable, Sendable {
    let email: String
    let password: String
}

struct LoginResponse: Codable, Sendable {
    let accessToken: String
    let userId: String?
    let userEmail: String?
    let name: String?
    let isAdmin: Bool?
    let shouldChangePassword: Bool?
}

struct ValidateTokenResponse: Codable, Sendable {
    let authStatus: Bool
}

struct UserResponseDTO: Codable, Sendable, Equatable {
    let id: String
    let email: String
    let name: String
    let avatarColor: String?
    let profileImagePath: String?
    let isAdmin: Bool?
    let quotaSizeInBytes: Int64?
    let quotaUsageInBytes: Int64?
    let shouldChangePassword: Bool?
    let status: String?
}

struct APIKeyResponseDTO: Codable, Sendable, Equatable {
    let id: String
    let name: String
    let createdAt: String?
    let updatedAt: String?
    let permissions: [String]
}

struct APIKeyCapabilities: Sendable, Equatable {
    let isRestricted: Bool
    let permissions: Set<String>

    static let full = APIKeyCapabilities(isRestricted: false, permissions: ["all"])

    func can(_ permission: String) -> Bool {
        if !isRestricted || permissions.contains("all") {
            return true
        }
        if permissions.contains(permission) {
            return true
        }
        // Check prefix wildcard like "asset.*"
        if let prefix = permission.split(separator: ".").first {
            if permissions.contains("\(prefix).*") {
                return true
            }
        }
        return false
    }

    var canUpload: Bool { can("asset.upload") }
    var canDelete: Bool { can("asset.delete") }
    var canUpdate: Bool { can("asset.update") }
    var canReadAlbums: Bool { can("album.read") }
    var canCreateAlbums: Bool { can("album.create") }
    var canDownload: Bool { can("asset.download") }
    var canSync: Bool { can("sync.stream") }
    var canAddToAlbums: Bool { canReadAlbums && can("albumAsset.create") }
    var canTag: Bool { can("tag.read") && can("tag.asset") }
    /// Immich reports changes as they happen only to sign-ins that may do everything.
    var canFollowChanges: Bool { !isRestricted || permissions.contains("all") }
}

struct ServerStorageDTO: Codable, Sendable, Equatable {
    let diskSize: String?
    let diskUse: String?
    let diskAvailable: String?
    let diskSizeRaw: Int64?
    let diskUseRaw: Int64?
    let diskAvailableRaw: Int64?
    let diskUsagePercentage: Double?
}

struct StorageSummary: Codable, Sendable, Equatable {
    let usedBytes: Int64
    let totalBytes: Int64
    let label: String
    let fraction: Double
    let isQuotaBased: Bool
    let usedText: String
    let totalText: String

    /// `nil` for an account without a limit of its own.
    static func quota(of user: UserResponseDTO?) -> StorageSummary? {
        guard let used = user?.quotaUsageInBytes, let total = user?.quotaSizeInBytes, total > 0 else { return nil }
        return fromQuota(used: used, total: total)
    }

    static func fromQuota(used: Int64, total: Int64) -> StorageSummary {
        let clampedTotal = max(total, 1)
        let fraction = min(max(Double(used) / Double(clampedTotal), 0), 1)
        let usedText = ByteCountFormatter.string(fromByteCount: used, countStyle: .file)
        let totalText = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return StorageSummary(
            usedBytes: used,
            totalBytes: total,
            label: "\(usedText) of \(totalText)",
            fraction: fraction,
            isQuotaBased: true,
            usedText: usedText,
            totalText: totalText
        )
    }

    static func fromServer(_ dto: ServerStorageDTO) -> StorageSummary {
        let used = dto.diskUseRaw ?? 0
        let total = dto.diskSizeRaw ?? max(used, 1)
        let fraction: Double
        if let pct = dto.diskUsagePercentage {
            fraction = min(max(pct / 100.0, 0), 1)
        } else if total > 0 {
            fraction = min(max(Double(used) / Double(total), 0), 1)
        } else {
            fraction = 0
        }
        let usedText = dto.diskUse ?? ByteCountFormatter.string(fromByteCount: used, countStyle: .file)
        let totalText = dto.diskSize ?? ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return StorageSummary(
            usedBytes: used,
            totalBytes: total,
            label: "\(usedText) of \(totalText)",
            fraction: fraction,
            isQuotaBased: false,
            usedText: usedText,
            totalText: totalText
        )
    }
}

struct SessionUnlockRequest: Codable, Sendable {
    let pinCode: String?
    let password: String?
}

// MARK: - Assets & EXIF

enum AssetMediaType: String, Codable, Sendable {
    case image = "IMAGE"
    case video = "VIDEO"
    case audio = "AUDIO"
    case other = "OTHER"

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?.uppercased() ?? "OTHER"
        self = AssetMediaType(rawValue: raw) ?? .other
    }
}

struct AssetStackSummaryDTO: Codable, Sendable, Equatable {
    let id: String
    let primaryAssetId: String?
    let assetCount: Int?

    init(id: String, primaryAssetId: String?, assetCount: Int?) {
        self.id = id
        self.primaryAssetId = primaryAssetId
        self.assetCount = assetCount
    }

    private enum CodingKeys: String, CodingKey {
        case id, primaryAssetId, assetCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        primaryAssetId = try? c.decodeIfPresent(String.self, forKey: .primaryAssetId)
        if let i = try? c.decodeIfPresent(Int.self, forKey: .assetCount) {
            assetCount = i
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .assetCount) {
            assetCount = Int(s)
        } else {
            assetCount = nil
        }
    }
}

struct ExifInfoDTO: Codable, Sendable, Equatable {
    let make: String?
    let model: String?
    let lensModel: String?
    let exifImageWidth: Int?
    let exifImageHeight: Int?
    let fileSizeInByte: Int64?
    let orientation: String?
    let dateTimeOriginal: String?
    let modifyDate: String?
    let timeZone: String?
    let fNumber: Double?
    let focalLength: Double?
    let iso: Int?
    let exposureTime: String?
    let latitude: Double?
    let longitude: Double?
    let city: String?
    let state: String?
    let country: String?
    let description: String?
    let rating: Int?

    init(
        make: String?, model: String?, lensModel: String?,
        exifImageWidth: Int?, exifImageHeight: Int?,
        fileSizeInByte: Int64?, orientation: String?,
        dateTimeOriginal: String?, modifyDate: String?, timeZone: String?,
        fNumber: Double?, focalLength: Double?, iso: Int?, exposureTime: String?,
        latitude: Double?, longitude: Double?,
        city: String?, state: String?, country: String?,
        description: String?, rating: Int?
    ) {
        self.make = make
        self.model = model
        self.lensModel = lensModel
        self.exifImageWidth = exifImageWidth
        self.exifImageHeight = exifImageHeight
        self.fileSizeInByte = fileSizeInByte
        self.orientation = orientation
        self.dateTimeOriginal = dateTimeOriginal
        self.modifyDate = modifyDate
        self.timeZone = timeZone
        self.fNumber = fNumber
        self.focalLength = focalLength
        self.iso = iso
        self.exposureTime = exposureTime
        self.latitude = latitude
        self.longitude = longitude
        self.city = city
        self.state = state
        self.country = country
        self.description = description
        self.rating = rating
    }

    private enum CodingKeys: String, CodingKey {
        case make, model, lensModel, exifImageWidth, exifImageHeight, fileSizeInByte
        case orientation, dateTimeOriginal, modifyDate, timeZone, fNumber, focalLength
        case iso, exposureTime, latitude, longitude, city, state, country, description, rating
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        make = try? c.decodeIfPresent(String.self, forKey: .make)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        lensModel = try? c.decodeIfPresent(String.self, forKey: .lensModel)
        exifImageWidth = Self.decodeFlexibleInt(c, forKey: .exifImageWidth)
        exifImageHeight = Self.decodeFlexibleInt(c, forKey: .exifImageHeight)
        if let i64 = try? c.decodeIfPresent(Int64.self, forKey: .fileSizeInByte) {
            fileSizeInByte = i64
        } else if let d = try? c.decodeIfPresent(Double.self, forKey: .fileSizeInByte) {
            fileSizeInByte = Int64(d)
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .fileSizeInByte) {
            fileSizeInByte = Int64(s)
        } else {
            fileSizeInByte = nil
        }
        orientation = Self.decodeFlexibleString(c, forKey: .orientation)
        dateTimeOriginal = try? c.decodeIfPresent(String.self, forKey: .dateTimeOriginal)
        modifyDate = try? c.decodeIfPresent(String.self, forKey: .modifyDate)
        timeZone = try? c.decodeIfPresent(String.self, forKey: .timeZone)
        fNumber = Self.decodeFlexibleDouble(c, forKey: .fNumber)
        focalLength = Self.decodeFlexibleDouble(c, forKey: .focalLength)
        iso = Self.decodeFlexibleInt(c, forKey: .iso)
        exposureTime = Self.decodeFlexibleString(c, forKey: .exposureTime)
        latitude = Self.decodeFlexibleDouble(c, forKey: .latitude)
        longitude = Self.decodeFlexibleDouble(c, forKey: .longitude)
        city = try? c.decodeIfPresent(String.self, forKey: .city)
        state = try? c.decodeIfPresent(String.self, forKey: .state)
        country = try? c.decodeIfPresent(String.self, forKey: .country)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        rating = Self.decodeFlexibleInt(c, forKey: .rating)
    }

    private static func decodeFlexibleInt(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Int? {
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return i }
        if let d = try? c.decodeIfPresent(Double.self, forKey: key) { return Int(d.rounded()) }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) { return Int(s) }
        return nil
    }

    private static func decodeFlexibleDouble(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Double? {
        if let d = try? c.decodeIfPresent(Double.self, forKey: key) { return d }
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return Double(i) }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) { return Double(s) }
        return nil
    }

    private static func decodeFlexibleString(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> String? {
        if let s = try? c.decodeIfPresent(String.self, forKey: key) { return s }
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return String(i) }
        if let d = try? c.decodeIfPresent(Double.self, forKey: key) { return String(d) }
        return nil
    }
}

struct AssetResponseDTO: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let deviceAssetId: String?
    let ownerId: String?
    let deviceId: String?
    let type: AssetMediaType
    let originalPath: String?
    let originalFileName: String?
    let originalMimeType: String?
    let thumbhash: String?
    let fileCreatedAt: String?
    let fileModifiedAt: String?
    let localDateTime: String?
    let updatedAt: String?
    let isFavorite: Bool?
    let isArchived: Bool?
    let isTrashed: Bool?
    let visibility: String?
    let duration: String?
    let livePhotoVideoId: String?
    let width: Int?
    let height: Int?
    let checksum: String?
    let stack: AssetStackSummaryDTO?
    let exifInfo: ExifInfoDTO?
    let people: [PersonDTO]?
    let tags: [TagDTO]?
    let hasMetadata: Bool?
    let resized: Bool?
    /// Cropped or turned in Immich, which keeps the original file. Immich v3 and later.
    var isEdited: Bool?

    init(
        id: String, deviceAssetId: String?, ownerId: String?, deviceId: String?,
        type: AssetMediaType, originalPath: String?, originalFileName: String?, originalMimeType: String?,
        thumbhash: String?, fileCreatedAt: String?, fileModifiedAt: String?, localDateTime: String?,
        updatedAt: String?, isFavorite: Bool?, isArchived: Bool?, isTrashed: Bool?,
        visibility: String?, duration: String?, livePhotoVideoId: String?,
        width: Int?, height: Int?, checksum: String?,
        stack: AssetStackSummaryDTO?, exifInfo: ExifInfoDTO?,
        people: [PersonDTO]?, tags: [TagDTO]?, hasMetadata: Bool?, resized: Bool?
    ) {
        self.id = id
        self.deviceAssetId = deviceAssetId
        self.ownerId = ownerId
        self.deviceId = deviceId
        self.type = type
        self.originalPath = originalPath
        self.originalFileName = originalFileName
        self.originalMimeType = originalMimeType
        self.thumbhash = thumbhash
        self.fileCreatedAt = fileCreatedAt
        self.fileModifiedAt = fileModifiedAt
        self.localDateTime = localDateTime
        self.updatedAt = updatedAt
        self.isFavorite = isFavorite
        self.isArchived = isArchived
        self.isTrashed = isTrashed
        self.visibility = visibility
        self.duration = duration
        self.livePhotoVideoId = livePhotoVideoId
        self.width = width
        self.height = height
        self.checksum = checksum
        self.stack = stack
        self.exifInfo = exifInfo
        self.people = people
        self.tags = tags
        self.hasMetadata = hasMetadata
        self.resized = resized
    }

    private enum CodingKeys: String, CodingKey {
        case id, deviceAssetId, ownerId, deviceId, type, originalPath, originalFileName, originalMimeType
        case thumbhash, fileCreatedAt, fileModifiedAt, localDateTime, updatedAt
        case isFavorite, isArchived, isTrashed, visibility, duration, livePhotoVideoId
        case width, height, checksum, stack, exifInfo, people, tags, hasMetadata, resized, isEdited
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        deviceAssetId = try? c.decodeIfPresent(String.self, forKey: .deviceAssetId)
        ownerId = try? c.decodeIfPresent(String.self, forKey: .ownerId)
        deviceId = try? c.decodeIfPresent(String.self, forKey: .deviceId)
        type = (try? c.decode(AssetMediaType.self, forKey: .type)) ?? .image
        originalPath = try? c.decodeIfPresent(String.self, forKey: .originalPath)
        originalFileName = try? c.decodeIfPresent(String.self, forKey: .originalFileName)
        originalMimeType = try? c.decodeIfPresent(String.self, forKey: .originalMimeType)
        thumbhash = try? c.decodeIfPresent(String.self, forKey: .thumbhash)
        fileCreatedAt = try? c.decodeIfPresent(String.self, forKey: .fileCreatedAt)
        fileModifiedAt = try? c.decodeIfPresent(String.self, forKey: .fileModifiedAt)
        localDateTime = try? c.decodeIfPresent(String.self, forKey: .localDateTime)
        updatedAt = try? c.decodeIfPresent(String.self, forKey: .updatedAt)
        isFavorite = try? c.decodeIfPresent(Bool.self, forKey: .isFavorite)
        isArchived = try? c.decodeIfPresent(Bool.self, forKey: .isArchived)
        isTrashed = try? c.decodeIfPresent(Bool.self, forKey: .isTrashed)
        visibility = try? c.decodeIfPresent(String.self, forKey: .visibility)
        if let s = try? c.decodeIfPresent(String.self, forKey: .duration) {
            duration = MediaFormatting.normalizeDurationString(s)
        } else if let d = try? c.decodeIfPresent(Double.self, forKey: .duration), d > 0 {
            duration = MediaFormatting.normalizeDuration(milliseconds: d)
        } else if let i = try? c.decodeIfPresent(Int.self, forKey: .duration), i > 0 {
            duration = MediaFormatting.normalizeDuration(milliseconds: Double(i))
        } else {
            duration = nil
        }
        livePhotoVideoId = try? c.decodeIfPresent(String.self, forKey: .livePhotoVideoId)
        if let w = try? c.decodeIfPresent(Int.self, forKey: .width) {
            width = w
        } else if let dw = try? c.decodeIfPresent(Double.self, forKey: .width) {
            width = Int(dw.rounded())
        } else {
            width = nil
        }
        if let h = try? c.decodeIfPresent(Int.self, forKey: .height) {
            height = h
        } else if let dh = try? c.decodeIfPresent(Double.self, forKey: .height) {
            height = Int(dh.rounded())
        } else {
            height = nil
        }
        checksum = try? c.decodeIfPresent(String.self, forKey: .checksum)
        stack = try? c.decodeIfPresent(AssetStackSummaryDTO.self, forKey: .stack)
        exifInfo = try? c.decodeIfPresent(ExifInfoDTO.self, forKey: .exifInfo)
        people = try? c.decodeIfPresent([PersonDTO].self, forKey: .people)
        tags = try? c.decodeIfPresent([TagDTO].self, forKey: .tags)
        hasMetadata = try? c.decodeIfPresent(Bool.self, forKey: .hasMetadata)
        isEdited = try? c.decodeIfPresent(Bool.self, forKey: .isEdited)
        resized = try? c.decodeIfPresent(Bool.self, forKey: .resized)
    }
}

struct AssetUpdateRequest: Codable, Sendable {
    var description: String?
    var dateTimeOriginal: String?
    var latitude: Double?
    var longitude: Double?
    /// 1...5 stars. Immich v3+ rejects 0, so 0 is sent as an explicit `null` (unrated); `nil` leaves the rating alone.
    var rating: Int?
    var isFavorite: Bool?
    var visibility: String?

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(dateTimeOriginal, forKey: .dateTimeOriginal)
        try c.encodeIfPresent(latitude, forKey: .latitude)
        try c.encodeIfPresent(longitude, forKey: .longitude)
        if rating == 0 {
            try c.encodeNil(forKey: .rating)
        } else {
            try c.encodeIfPresent(rating, forKey: .rating)
        }
        try c.encodeIfPresent(isFavorite, forKey: .isFavorite)
        try c.encodeIfPresent(visibility, forKey: .visibility)
    }
}

struct BulkAssetUpdateRequest: Codable, Sendable {
    let ids: [String]
    var duplicateId: String?
    var isFavorite: Bool?
    var isArchived: Bool?
    var visibility: String?
    var dateTimeOriginal: String?
    var latitude: Double?
    var longitude: Double?
    var rating: Int?
}

struct AuthStatusDTO: Codable, Sendable {
    /// Whether the account has a PIN code, which the Locked Folder needs.
    let pinCode: Bool?
    /// Whether the PIN was entered a short while ago.
    let isElevated: Bool?
}

struct BulkAssetIdsRequest: Codable, Sendable {
    let ids: [String]
}

struct DeleteAssetsRequest: Codable, Sendable {
    let ids: [String]
    let force: Bool
}

// MARK: - Timeline Buckets (Legacy Array & Immich v2/v3 Columnar)

struct TimelineBucketInfoDTO: Codable, Sendable, Equatable {
    let timeBucket: String
    let count: Int
}

/// Resilient parser for Immich `GET /api/timeline/bucket` supporting:
/// 1. Immich v1.135 / v2 / v3 columnar `TimeBucketAssetResponseDto` (`id: [...]`, `stack: [[id, count]]`, numeric or string `duration`, nullable columns, `localOffsetHours`), AND
/// 2. Legacy `[AssetResponseDTO]` array responses.
enum TimelineBucketPayload: Sendable {
    case assets([AssetResponseDTO])

    func normalizedAssets(timeBucket: String) -> [AssetResponseDTO] {
        switch self {
        case .assets(let list):
            return list
        }
    }

    static func decode(from data: Data, timeBucket: String) throws -> TimelineBucketPayload {
        guard !data.isEmpty else { return .assets([]) }
        let rawObj = try JSONSerialization.jsonObject(with: data, options: [])

        // Case 1: Immich v2/v3 columnar object (`{ "id": [...], ... }`)
        if let dict = rawObj as? [String: Any] {
            guard let rawIds = dict["id"] as? [Any] else {
                if dict.isEmpty { return .assets([]) }
                let keys = dict.keys.sorted().joined(separator: ", ")
                throw ImmichAPIError.decodingError("Timeline bucket object missing 'id' array (keys: \(keys))")
            }
            let ids: [String] = rawIds.compactMap { $0 as? String }
            if ids.isEmpty { return .assets([]) }

            let cityArr = dict["city"] as? [Any]
            let countryArr = dict["country"] as? [Any]
            let durationArr = dict["duration"] as? [Any]
            let fileCreatedAtArr = (dict["fileCreatedAt"] as? [Any]) ?? (dict["createdAt"] as? [Any])
            let isFavoriteArr = dict["isFavorite"] as? [Any]
            let isImageArr = dict["isImage"] as? [Any]
            let typeArr = dict["type"] as? [Any]
            let isTrashedArr = dict["isTrashed"] as? [Any]
            let livePhotoArr = dict["livePhotoVideoId"] as? [Any]
            let offsetArr = (dict["localOffsetHours"] as? [Any]) ?? (dict["localOffset"] as? [Any])
            let ownerIdArr = dict["ownerId"] as? [Any]
            let ratioArr = dict["ratio"] as? [Any]
            let thumbhashArr = dict["thumbhash"] as? [Any]
            let visibilityArr = dict["visibility"] as? [Any]
            let stackArr = dict["stack"] as? [Any]
            let widthArr = dict["width"] as? [Any]
            let heightArr = dict["height"] as? [Any]

            func stringAt(_ arr: [Any]?, _ i: Int) -> String? {
                guard let arr, arr.indices.contains(i) else { return nil }
                return arr[i] as? String
            }

            func boolAt(_ arr: [Any]?, _ i: Int, default defaultVal: Bool) -> Bool {
                guard let arr, arr.indices.contains(i) else { return defaultVal }
                if let b = arr[i] as? Bool { return b }
                if let n = arr[i] as? NSNumber { return n.boolValue }
                return defaultVal
            }

            func doubleAt(_ arr: [Any]?, _ i: Int) -> Double? {
                guard let arr, arr.indices.contains(i) else { return nil }
                if let d = arr[i] as? Double { return d }
                if let n = arr[i] as? NSNumber { return n.doubleValue }
                if let s = arr[i] as? String { return Double(s) }
                return nil
            }

            func intAt(_ arr: [Any]?, _ i: Int) -> Int? {
                guard let arr, arr.indices.contains(i) else { return nil }
                if let n = arr[i] as? NSNumber { return n.intValue }
                if let s = arr[i] as? String { return Int(s) }
                return nil
            }

            func durationStringAt(_ arr: [Any]?, _ i: Int) -> String? {
                guard let arr, arr.indices.contains(i) else { return nil }
                if arr[i] is NSNull { return nil }
                if let s = arr[i] as? String {
                    return MediaFormatting.normalizeDurationString(s)
                }
                if let n = arr[i] as? NSNumber {
                    return MediaFormatting.normalizeDuration(milliseconds: n.doubleValue)
                }
                return nil
            }

            func stackAt(_ arr: [Any]?, _ i: Int, primaryId: String) -> AssetStackSummaryDTO? {
                guard let arr, arr.indices.contains(i), !(arr[i] is NSNull) else { return nil }
                if let tuple = arr[i] as? [Any], let stackId = tuple.first as? String {
                    let count: Int?
                    if tuple.count > 1 {
                        if let n = tuple[1] as? NSNumber {
                            count = n.intValue
                        } else if let s = tuple[1] as? String {
                            count = Int(s)
                        } else {
                            count = nil
                        }
                    } else {
                        count = nil
                    }
                    return AssetStackSummaryDTO(id: stackId, primaryAssetId: primaryId, assetCount: count)
                }
                if let dictObj = arr[i] as? [String: Any], let stackId = dictObj["id"] as? String {
                    let count = (dictObj["assetCount"] as? NSNumber)?.intValue
                    return AssetStackSummaryDTO(id: stackId, primaryAssetId: primaryId, assetCount: count)
                }
                return nil
            }

            var result: [AssetResponseDTO] = []
            result.reserveCapacity(ids.count)

            for i in 0..<ids.count {
                let assetId = ids[i]
                let dur = durationStringAt(durationArr, i)
                let isImg: Bool
                if isImageArr != nil {
                    isImg = boolAt(isImageArr, i, default: dur == nil)
                } else if let rawType = stringAt(typeArr, i)?.uppercased() {
                    isImg = (rawType == "IMAGE")
                } else {
                    isImg = (dur == nil)
                }
                let fav = boolAt(isFavoriteArr, i, default: false)
                let trashed = boolAt(isTrashedArr, i, default: false)
                let created = stringAt(fileCreatedAtArr, i)
                let offsetHours = doubleAt(offsetArr, i)
                let localDT: String
                if let created, let offsetHours, let utcDate = MediaFormatting.parseISODate(created) {
                    let shifted = utcDate.addingTimeInterval(offsetHours * 3600.0)
                    localDT = MediaFormatting.isoStandard.string(from: shifted)
                } else {
                    localDT = created ?? timeBucket
                }

                let hash = stringAt(thumbhashArr, i)
                let liveId = stringAt(livePhotoArr, i)
                let owner = stringAt(ownerIdArr, i)
                let rawVis = stringAt(visibilityArr, i)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let vis = (rawVis?.isEmpty == false) ? rawVis! : "timeline"
                let ratioVal = doubleAt(ratioArr, i) ?? 1.0

                let w: Int
                let h: Int
                if let explicitW = intAt(widthArr, i), let explicitH = intAt(heightArr, i), explicitW > 0, explicitH > 0 {
                    w = explicitW
                    h = explicitH
                } else if ratioVal > 0.05 && ratioVal.isFinite {
                    w = max(1, Int((1000.0 * ratioVal).rounded()))
                    h = 1000
                } else {
                    w = 4
                    h = 3
                }

                let stackInfo = stackAt(stackArr, i, primaryId: assetId)
                let cVal = stringAt(cityArr, i)
                let coVal = stringAt(countryArr, i)
                let exif: ExifInfoDTO? = (cVal != nil || coVal != nil) ? ExifInfoDTO(
                    make: nil, model: nil, lensModel: nil,
                    exifImageWidth: w, exifImageHeight: h,
                    fileSizeInByte: nil, orientation: nil,
                    dateTimeOriginal: localDT, modifyDate: nil, timeZone: nil,
                    fNumber: nil, focalLength: nil, iso: nil, exposureTime: nil,
                    latitude: nil, longitude: nil,
                    city: cVal, state: nil, country: coVal,
                    description: nil, rating: nil
                ) : nil

                result.append(
                    AssetResponseDTO(
                        id: assetId,
                        deviceAssetId: nil,
                        ownerId: owner,
                        deviceId: nil,
                        type: isImg ? .image : .video,
                        originalPath: nil,
                        originalFileName: nil,
                        originalMimeType: nil,
                        thumbhash: hash,
                        fileCreatedAt: created,
                        fileModifiedAt: nil,
                        localDateTime: localDT,
                        updatedAt: nil,
                        isFavorite: fav,
                        isArchived: vis == "archive",
                        isTrashed: trashed,
                        visibility: vis,
                        duration: dur,
                        livePhotoVideoId: liveId,
                        width: w,
                        height: h,
                        checksum: nil,
                        stack: stackInfo,
                        exifInfo: exif,
                        people: nil,
                        tags: nil,
                        hasMetadata: nil,
                        resized: nil
                    )
                )
            }
            return .assets(result)
        }

        // Case 2: Legacy array of AssetResponseDTO objects
        if rawObj is [Any] {
            let decoder = JSONDecoder()
            if let arr = try? decoder.decode([AssetResponseDTO].self, from: data) {
                return .assets(arr)
            }
        }

        throw ImmichAPIError.decodingError("Unrecognized timeline bucket payload for \(timeBucket)")
    }
}

// MARK: - Sync v2 Stream

enum SyncEntityType: String, Codable, Sendable, CaseIterable {
    case assetsV1 = "AssetsV1"
    case assetDeletesV1 = "AssetDeletesV1"
    case assetExifsV1 = "AssetExifsV1"
    case assetMetadataV1 = "AssetMetadataV1"
    case albumsV1 = "AlbumsV1"
    case albumDeletesV1 = "AlbumDeletesV1"
    case albumAssetsV1 = "AlbumAssetsV1"
    case albumAssetDeletesV1 = "AlbumAssetDeletesV1"
    case peopleV1 = "PeopleV1"
    case personDeletesV1 = "PersonDeletesV1"
    case memoriesV1 = "MemoriesV1"
    case memoryDeletesV1 = "MemoryDeletesV1"
    case memoryAssetsV1 = "MemoryAssetsV1"
    case memoryAssetDeletesV1 = "MemoryAssetDeletesV1"
    case partnersV1 = "PartnersV1"
    case partnerDeletesV1 = "PartnerDeletesV1"
    case stacksV1 = "StacksV1"
    case stackDeletesV1 = "StackDeletesV1"
    case authUsersV1 = "AuthUsersV1"
    case usersV1 = "UsersV1"
    case userDeletesV1 = "UserDeletesV1"
    case syncAckV1 = "SyncAckV1"
    case syncCompleteV1 = "SyncCompleteV1"
    case syncResetV1 = "SyncResetV1"
    case unknown

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = SyncEntityType(rawValue: raw) ?? .unknown
    }
}

struct SyncStreamRequest: Codable, Sendable {
    let types: [String]
    let reset: Bool?

    /// Accepted by Immich v3 and v4. One unknown type makes the server reject the whole request.
    static let modernTypes: [String] = [
        "AssetsV2", "AssetExifsV1",
        "AlbumsV2", "AlbumToAssetsV1", "AlbumAssetsV2",
        "PeopleV1", "MemoriesV1", "MemoryToAssetsV1",
        "PartnersV1", "StacksV1"
    ]

    /// Accepted by Immich v2.
    static let legacyTypes: [String] = [
        "AssetsV1", "AssetExifsV1",
        "AlbumsV1", "AlbumToAssetsV1", "AlbumAssetsV1",
        "PeopleV1", "MemoriesV1", "MemoryToAssetsV1",
        "PartnersV1", "StacksV1"
    ]
}

struct SyncAckDTO: Codable, Sendable {
    let type: String
    let ack: String
}

struct SyncAckRequest: Codable, Sendable {
    let acks: [String]
}

struct SyncAssetV1DTO: Codable, Sendable {
    let id: String
    let ownerId: String?
    let type: AssetMediaType?
    let originalFileName: String?
    let fileCreatedAt: String?
    let fileModifiedAt: String?
    let localDateTime: String?
    let updatedAt: String?
    let deletedAt: String?
    let isFavorite: Bool?
    let isArchived: Bool?
    let isTrashed: Bool?
    let visibility: String?
    let duration: String?
    let livePhotoVideoId: String?
    let thumbhash: String?
    let width: Int?
    let height: Int?
    let checksum: String?
    let stackId: String?

    init(
        id: String,
        ownerId: String? = nil,
        type: AssetMediaType? = nil,
        originalFileName: String? = nil,
        fileCreatedAt: String? = nil,
        fileModifiedAt: String? = nil,
        localDateTime: String? = nil,
        updatedAt: String? = nil,
        deletedAt: String? = nil,
        isFavorite: Bool? = nil,
        isArchived: Bool? = nil,
        isTrashed: Bool? = nil,
        visibility: String? = nil,
        duration: String? = nil,
        livePhotoVideoId: String? = nil,
        thumbhash: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        checksum: String? = nil,
        stackId: String? = nil
    ) {
        self.id = id
        self.ownerId = ownerId
        self.type = type
        self.originalFileName = originalFileName
        self.fileCreatedAt = fileCreatedAt
        self.fileModifiedAt = fileModifiedAt
        self.localDateTime = localDateTime
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.isFavorite = isFavorite
        self.isArchived = isArchived
        self.isTrashed = isTrashed
        self.visibility = visibility
        self.duration = duration
        self.livePhotoVideoId = livePhotoVideoId
        self.thumbhash = thumbhash
        self.width = width
        self.height = height
        self.checksum = checksum
        self.stackId = stackId
    }

    private enum CodingKeys: String, CodingKey {
        case id, ownerId, type, originalFileName, fileCreatedAt, fileModifiedAt
        case localDateTime, updatedAt, deletedAt, isFavorite, isArchived, isTrashed
        case visibility, duration, livePhotoVideoId, thumbhash, width, height, checksum, stackId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        ownerId = try? c.decodeIfPresent(String.self, forKey: .ownerId)
        type = try? c.decodeIfPresent(AssetMediaType.self, forKey: .type)
        originalFileName = try? c.decodeIfPresent(String.self, forKey: .originalFileName)
        fileCreatedAt = try? c.decodeIfPresent(String.self, forKey: .fileCreatedAt)
        fileModifiedAt = try? c.decodeIfPresent(String.self, forKey: .fileModifiedAt)
        localDateTime = try? c.decodeIfPresent(String.self, forKey: .localDateTime)
        updatedAt = try? c.decodeIfPresent(String.self, forKey: .updatedAt)
        if let rawDeleted = try? c.decodeIfPresent(String.self, forKey: .deletedAt), !rawDeleted.isEmpty {
            deletedAt = rawDeleted
        } else {
            deletedAt = nil
        }
        isFavorite = Self.decodeFlexibleBool(c, forKey: .isFavorite)
        isArchived = Self.decodeFlexibleBool(c, forKey: .isArchived)
        isTrashed = Self.decodeFlexibleBool(c, forKey: .isTrashed)
        if let rawVis = try? c.decodeIfPresent(String.self, forKey: .visibility) {
            let trimmed = rawVis.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            visibility = trimmed.isEmpty ? nil : trimmed
        } else {
            visibility = nil
        }
        // Immich Sync v2 sends video duration as an integer/number in milliseconds,
        // while legacy Sync v1 sends a formatted string (e.g. "0:00:14.23000").
        if let s = try? c.decodeIfPresent(String.self, forKey: .duration) {
            duration = MediaFormatting.normalizeDurationString(s)
        } else if let d = try? c.decodeIfPresent(Double.self, forKey: .duration), d > 0 {
            duration = MediaFormatting.normalizeDuration(milliseconds: d)
        } else if let i = try? c.decodeIfPresent(Int.self, forKey: .duration), i > 0 {
            duration = MediaFormatting.normalizeDuration(milliseconds: Double(i))
        } else {
            duration = nil
        }
        livePhotoVideoId = try? c.decodeIfPresent(String.self, forKey: .livePhotoVideoId)
        thumbhash = try? c.decodeIfPresent(String.self, forKey: .thumbhash)
        width = Self.decodeFlexibleInt(c, forKey: .width)
        height = Self.decodeFlexibleInt(c, forKey: .height)
        checksum = try? c.decodeIfPresent(String.self, forKey: .checksum)
        stackId = try? c.decodeIfPresent(String.self, forKey: .stackId)
    }

    private static func decodeFlexibleInt(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Int? {
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return i }
        if let d = try? c.decodeIfPresent(Double.self, forKey: key) { return Int(d.rounded()) }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) { return Int(s) }
        return nil
    }

    private static func decodeFlexibleBool(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Bool? {
        if let b = try? c.decodeIfPresent(Bool.self, forKey: key) { return b }
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return i != 0 }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) {
            let lower = s.lowercased()
            if lower == "true" || lower == "1" { return true }
            if lower == "false" || lower == "0" { return false }
        }
        return nil
    }
}

struct SyncAssetExifV1DTO: Codable, Sendable {
    let assetId: String
    let make: String?
    let model: String?
    let lensModel: String?
    let exifImageWidth: Int?
    let exifImageHeight: Int?
    let fileSizeInByte: Int64?
    let orientation: String?
    let dateTimeOriginal: String?
    let modifyDate: String?
    let timeZone: String?
    let fNumber: Double?
    let focalLength: Double?
    let iso: Int?
    let exposureTime: String?
    let latitude: Double?
    let longitude: Double?
    let city: String?
    let state: String?
    let country: String?
    let description: String?
    let rating: Int?

    init(
        assetId: String,
        make: String? = nil, model: String? = nil, lensModel: String? = nil,
        exifImageWidth: Int? = nil, exifImageHeight: Int? = nil,
        fileSizeInByte: Int64? = nil, orientation: String? = nil,
        dateTimeOriginal: String? = nil, modifyDate: String? = nil, timeZone: String? = nil,
        fNumber: Double? = nil, focalLength: Double? = nil, iso: Int? = nil, exposureTime: String? = nil,
        latitude: Double? = nil, longitude: Double? = nil,
        city: String? = nil, state: String? = nil, country: String? = nil,
        description: String? = nil, rating: Int? = nil
    ) {
        self.assetId = assetId
        self.make = make
        self.model = model
        self.lensModel = lensModel
        self.exifImageWidth = exifImageWidth
        self.exifImageHeight = exifImageHeight
        self.fileSizeInByte = fileSizeInByte
        self.orientation = orientation
        self.dateTimeOriginal = dateTimeOriginal
        self.modifyDate = modifyDate
        self.timeZone = timeZone
        self.fNumber = fNumber
        self.focalLength = focalLength
        self.iso = iso
        self.exposureTime = exposureTime
        self.latitude = latitude
        self.longitude = longitude
        self.city = city
        self.state = state
        self.country = country
        self.description = description
        self.rating = rating
    }

    private enum CodingKeys: String, CodingKey {
        case assetId, make, model, lensModel, exifImageWidth, exifImageHeight, fileSizeInByte
        case orientation, dateTimeOriginal, modifyDate, timeZone, fNumber, focalLength
        case iso, exposureTime, latitude, longitude, city, state, country, description, rating
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        assetId = try c.decode(String.self, forKey: .assetId)
        make = try? c.decodeIfPresent(String.self, forKey: .make)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        lensModel = try? c.decodeIfPresent(String.self, forKey: .lensModel)
        exifImageWidth = Self.decodeFlexibleInt(c, forKey: .exifImageWidth)
        exifImageHeight = Self.decodeFlexibleInt(c, forKey: .exifImageHeight)
        if let i64 = try? c.decodeIfPresent(Int64.self, forKey: .fileSizeInByte) {
            fileSizeInByte = i64
        } else if let d = try? c.decodeIfPresent(Double.self, forKey: .fileSizeInByte) {
            fileSizeInByte = Int64(d)
        } else if let s = try? c.decodeIfPresent(String.self, forKey: .fileSizeInByte) {
            fileSizeInByte = Int64(s)
        } else {
            fileSizeInByte = nil
        }
        orientation = Self.decodeFlexibleString(c, forKey: .orientation)
        dateTimeOriginal = try? c.decodeIfPresent(String.self, forKey: .dateTimeOriginal)
        modifyDate = try? c.decodeIfPresent(String.self, forKey: .modifyDate)
        timeZone = try? c.decodeIfPresent(String.self, forKey: .timeZone)
        fNumber = Self.decodeFlexibleDouble(c, forKey: .fNumber)
        focalLength = Self.decodeFlexibleDouble(c, forKey: .focalLength)
        iso = Self.decodeFlexibleInt(c, forKey: .iso)
        exposureTime = Self.decodeFlexibleString(c, forKey: .exposureTime)
        latitude = Self.decodeFlexibleDouble(c, forKey: .latitude)
        longitude = Self.decodeFlexibleDouble(c, forKey: .longitude)
        city = try? c.decodeIfPresent(String.self, forKey: .city)
        state = try? c.decodeIfPresent(String.self, forKey: .state)
        country = try? c.decodeIfPresent(String.self, forKey: .country)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        rating = Self.decodeFlexibleInt(c, forKey: .rating)
    }

    private static func decodeFlexibleInt(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Int? {
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return i }
        if let d = try? c.decodeIfPresent(Double.self, forKey: key) { return Int(d.rounded()) }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) { return Int(s) }
        return nil
    }

    private static func decodeFlexibleDouble(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Double? {
        if let d = try? c.decodeIfPresent(Double.self, forKey: key) { return d }
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return Double(i) }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) { return Double(s) }
        return nil
    }

    private static func decodeFlexibleString(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> String? {
        if let s = try? c.decodeIfPresent(String.self, forKey: key) { return s }
        if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return String(i) }
        if let d = try? c.decodeIfPresent(Double.self, forKey: key) { return String(d) }
        return nil
    }
}

struct SyncDeleteDTO: Codable, Sendable {
    let id: String?
    let assetId: String?
    let albumId: String?
    let memoryId: String?
    let personId: String?
    let stackId: String?
    let userId: String?
}

struct SyncAlbumV1DTO: Codable, Sendable {
    let id: String
    let ownerId: String?
    let name: String?
    let albumName: String?
    let description: String?
    let createdAt: String?
    let updatedAt: String?
    let thumbnailAssetId: String?
    let albumThumbnailAssetId: String?
    let isActivityEnabled: Bool?
    let order: String?
}

struct SyncAlbumAssetV1DTO: Codable, Sendable {
    let albumId: String
    let assetId: String
}

struct SyncPersonV1DTO: Codable, Sendable {
    let id: String
    let ownerId: String?
    let name: String?
    let isHidden: Bool?
    let isFavorite: Bool?
    let birthDate: String?
    let faceAssetId: String?
    let updatedAt: String?
}

struct SyncMemoryV1DTO: Codable, Sendable {
    let id: String
    let ownerId: String?
    let type: String?
    let memoryAt: String?
    let seenAt: String?
    let showAt: String?
    let hideAt: String?
    let isSaved: Bool?
    let createdAt: String?
    let updatedAt: String?
}

struct SyncMemoryAssetV1DTO: Codable, Sendable {
    let memoryId: String
    let assetId: String
}

struct SyncStackV1DTO: Codable, Sendable {
    let id: String
    let ownerId: String?
    let primaryAssetId: String?
}

struct SyncPartnerV1DTO: Codable, Sendable {
    let sharedById: String
    let sharedWithId: String
    let inTimeline: Bool?
}

struct SyncStreamEventEnvelope: Decodable, Sendable {
    let type: String
    let ack: String
    let rawData: Data?

    private enum CodingKeys: String, CodingKey {
        case type
        case ack
        case data
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        ack = (try? container.decode(String.self, forKey: .ack)) ?? ""
        if container.contains(.data) {
            // Re-encode via JSONSerialization bridge if decoded from JSONDecoder isn't available;
            // we parse NDJSON lines directly via JSONSerialization in SyncEngine for speed.
            rawData = nil
        } else {
            rawData = nil
        }
    }
}

// MARK: - Uploads

struct BulkUploadCheckItem: Codable, Sendable {
    let id: String
    let checksum: String
}

struct BulkUploadCheckRequest: Codable, Sendable {
    let assets: [BulkUploadCheckItem]
}

struct BulkUploadCheckResult: Codable, Sendable {
    let id: String
    let action: String
    let assetId: String?
    let reason: String?
    let isTrashed: Bool?
}

struct BulkUploadCheckResponse: Codable, Sendable {
    let results: [BulkUploadCheckResult]
}

struct AssetUploadResponse: Codable, Sendable {
    let id: String
    let status: String?
}

// MARK: - Search

struct SmartSearchRequest: Codable, Sendable {
    var query: String
    var page: Int = 1
    var size: Int = 100
    var withExif: Bool = true
    var type: String?
    var isFavorite: Bool?
    var isArchived: Bool?
    var personIds: [String]?
    var tagIds: [String]?
    var albumIds: [String]?
    var city: String?
    var state: String?
    var country: String?
    var takenAfter: String?
    var takenBefore: String?
    var trashedAfter: String?
    var visibility: String?
}

struct MetadataSearchRequest: Codable, Sendable {
    var ocr: String?
    var originalFileName: String?
    var description: String?
    var make: String?
    var model: String?
    var lensModel: String?
    var city: String?
    var state: String?
    var country: String?
    var type: String?
    var isFavorite: Bool?
    var isArchived: Bool?
    var personIds: [String]?
    var tagIds: [String]?
    var albumIds: [String]?
    var takenAfter: String?
    var takenBefore: String?
    var updatedAfter: String?
    var trashedAfter: String?
    var visibility: String?
    var withExif: Bool = true
    var page: Int = 1
    var size: Int = 100
}

struct SearchAssetsSectionDTO: Codable, Sendable {
    let total: Int?
    let count: Int?
    let items: [AssetResponseDTO]
    let nextPage: String?

    private enum CodingKeys: String, CodingKey {
        case total, count, items, nextPage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        total = try? c.decodeIfPresent(Int.self, forKey: .total)
        count = try? c.decodeIfPresent(Int.self, forKey: .count)
        items = (try? c.decodeIfPresent([AssetResponseDTO].self, forKey: .items)) ?? []
        if let s = try? c.decodeIfPresent(String.self, forKey: .nextPage) {
            nextPage = s
        } else if let i = try? c.decodeIfPresent(Int.self, forKey: .nextPage) {
            nextPage = String(i)
        } else {
            nextPage = nil
        }
    }
}

struct SearchResponseDTO: Codable, Sendable {
    let assets: SearchAssetsSectionDTO
}

// MARK: - Albums, Sharing & Organization

struct AlbumOwnerDTO: Codable, Sendable, Equatable {
    let id: String
    let name: String
    let email: String?
}

struct AlbumUserDTO: Codable, Sendable, Equatable {
    let role: String
    let user: AlbumOwnerDTO
}

struct AlbumDTO: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let albumName: String
    let description: String?
    let albumThumbnailAssetId: String?
    let createdAt: String?
    let updatedAt: String?
    let ownerId: String?
    let owner: AlbumOwnerDTO?
    let shared: Bool?
    let hasSharedLink: Bool?
    let isActivityEnabled: Bool?
    let assetCount: Int?
    let albumUsers: [AlbumUserDTO]?
    /// When one of its photos last changed.
    var lastModifiedAssetTimestamp: String?

    /// Whether other people can add or remove photos, or trash theirs.
    var isSharedWithPeople: Bool { shared ?? ((albumUsers?.count ?? 0) > 1) }

    /// "owner", "editor" or "viewer". Immich v2 names the owner in `ownerId`; v3+ lists them in `albumUsers`.
    func role(for userId: String?) -> String? {
        guard let userId else { return nil }
        if ownerId == userId { return "owner" }
        return albumUsers?.first { $0.user.id == userId }?.role
    }
}

struct CreateAlbumRequest: Codable, Sendable {
    let albumName: String
    var description: String?
    var assetIds: [String]?
}

struct UpdateAlbumRequest: Codable, Sendable {
    var albumName: String?
    var description: String?
    var albumThumbnailAssetId: String?
    var isActivityEnabled: Bool?
}

struct AlbumAssetsRequest: Codable, Sendable {
    let ids: [String]
}

struct AlbumAssetResultDTO: Codable, Sendable {
    let id: String
    let success: Bool
    let error: String?
}

struct PartnerDTO: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let email: String?
    let avatarColor: String?
    let inTimeline: Bool?
}

struct SharedLinkDTO: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let description: String?
    let key: String
    let type: String
    let createdAt: String?
    let expiresAt: String?
    let allowUpload: Bool?
    let allowDownload: Bool?
    let showMetadata: Bool?
    let album: AlbumDTO?
    let assets: [AssetResponseDTO]?
}

struct CreateSharedLinkRequest: Codable, Sendable {
    let type: String
    var albumId: String?
    var assetIds: [String]?
    var description: String?
    var expiresAt: String?
    var allowUpload: Bool?
    var allowDownload: Bool?
    var showMetadata: Bool?
    var password: String?
}

struct UpdateSharedLinkRequest: Codable, Sendable {
    var description: String?
    var expiresAt: String?
    var allowUpload: Bool?
    var allowDownload: Bool?
    var showMetadata: Bool?
    var password: String?
}

struct PersonDTO: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let birthDate: String?
    let thumbnailPath: String?
    let isHidden: Bool?
    let isFavorite: Bool?
    let color: String?
    let updatedAt: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, birthDate, thumbnailPath, isHidden, isFavorite, color, updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        birthDate = try? c.decodeIfPresent(String.self, forKey: .birthDate)
        thumbnailPath = try? c.decodeIfPresent(String.self, forKey: .thumbnailPath)
        isHidden = try? c.decodeIfPresent(Bool.self, forKey: .isHidden)
        isFavorite = try? c.decodeIfPresent(Bool.self, forKey: .isFavorite)
        color = try? c.decodeIfPresent(String.self, forKey: .color)
        updatedAt = try? c.decodeIfPresent(String.self, forKey: .updatedAt)
    }
}

struct PeopleResponseDTO: Codable, Sendable {
    let people: [PersonDTO]
    let total: Int?
    let hasNextPage: Bool?
}

struct PersonUpdateRequest: Codable, Sendable {
    var name: String?
    var isHidden: Bool?
    var isFavorite: Bool?
    var birthDate: String?
}

struct PersonMergeRequest: Codable, Sendable {
    let ids: [String]
}

struct AssetFaceDTO: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let imageHeight: Int?
    let imageWidth: Int?
    let boundingBoxX1: Int?
    let boundingBoxX2: Int?
    let boundingBoxY1: Int?
    let boundingBoxY2: Int?
    let sourceType: String?
    let person: PersonDTO?
}

struct MapMarkerDTO: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let lat: Double
    let lon: Double
    let city: String?
    let state: String?
    let country: String?
}

struct MemoryDataDTO: Codable, Sendable, Equatable {
    let year: Int?
}

struct MemoryDTO: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let createdAt: String?
    let updatedAt: String?
    let memoryAt: String
    let seenAt: String?
    let showAt: String?
    let hideAt: String?
    let isSaved: Bool?
    let type: String?
    let data: MemoryDataDTO?
    let assets: [AssetResponseDTO]
}

struct TagDTO: Codable, Sendable, Equatable, Hashable, Identifiable {
    let id: String
    let name: String
    let value: String
    let color: String?
    let parentId: String?
    let createdAt: String?
    let updatedAt: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, value, color, parentId, createdAt, updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let decodedName = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        name = decodedName
        value = (try? c.decodeIfPresent(String.self, forKey: .value)) ?? decodedName
        color = try? c.decodeIfPresent(String.self, forKey: .color)
        parentId = try? c.decodeIfPresent(String.self, forKey: .parentId)
        createdAt = try? c.decodeIfPresent(String.self, forKey: .createdAt)
        updatedAt = try? c.decodeIfPresent(String.self, forKey: .updatedAt)
    }
}

struct CreateTagRequest: Codable, Sendable {
    let name: String
    var color: String?
}

struct TagAssetsRequest: Codable, Sendable {
    let assetIds: [String]
    let tagIds: [String]
}

struct StackDTO: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let primaryAssetId: String
    let assets: [AssetResponseDTO]
}

struct CreateStackRequest: Codable, Sendable {
    let assetIds: [String]
}

struct AssetCopyRequest: Codable, Sendable {
    let sourceId: String
    let targetId: String
    let sharedLinks: Bool
    let favorite: Bool
    var albums = true
    var sidecar = true
    /// Stacks are made separately, so the new file can be the cover.
    var stack = false
}

struct DuplicateGroupDTO: Codable, Sendable, Equatable, Identifiable {
    let duplicateId: String
    let assets: [AssetResponseDTO]

    var id: String { duplicateId }
}

struct DownloadInfoRequest: Codable, Sendable {
    let assetIds: [String]
    var archiveSize: Int?
}

struct DownloadInfoResponse: Codable, Sendable {
    let totalSize: Int64
    let archives: [DownloadArchiveInfo]
}

struct DownloadArchiveInfo: Codable, Sendable {
    let assetIds: [String]
    let size: Int64
}

struct DownloadArchiveRequest: Codable, Sendable {
    let assetIds: [String]
    let edited: Bool
}

struct ActivityDTO: Codable, Sendable, Identifiable {
    let id: String
    let createdAt: String?
    let type: String
    let comment: String?
    let assetId: String?
    let user: AlbumOwnerDTO?
}

struct CreateActivityRequest: Codable, Sendable {
    let albumId: String
    var assetId: String?
    let type: String
    var comment: String?
}

// MARK: - Formatting Helpers

enum MediaFormatting {
    /// Normalizes a raw duration string from Immich (e.g. `"0:00:14.23000"`, `"14230"`, `"0:00:00.00000"`).
    /// Returns `nil` for empty or zero placeholder strings.
    static func normalizeDurationString(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != "0:00:00.00000",
              trimmed != "0:00:00.000000",
              trimmed != "00:00:00.00000",
              trimmed != "0:00:00",
              trimmed != "0" else {
            return nil
        }
        return trimmed
    }

    /// Converts an Immich v2/v3 numeric duration (in milliseconds) into a formatted string (e.g. `"0:14"`, `"1:05:22"`).
    static func normalizeDuration(milliseconds: Double) -> String? {
        guard milliseconds.isFinite && milliseconds > 0 else { return nil }
        let seconds = milliseconds / 1000.0
        return formatSeconds(seconds)
    }

    static func formatDuration(_ raw: String?) -> String? {
        guard let trimmed = normalizeDurationString(raw) else { return nil }
        // Immich returns duration like "0:00:14.234567" or "00:01:05.00" or numeric seconds/ms
        if let num = Double(trimmed) {
            guard num > 0 else { return nil }
            return formatSeconds(num)
        }
        let parts = trimmed.split(separator: ":")
        guard parts.count == 3,
              let hours = Int(parts[0]),
              let minutes = Int(parts[1]),
              let secsDouble = Double(parts[2]) else {
            return trimmed
        }
        let secs = Int(secsDouble.rounded(.down))
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        } else {
            return String(format: "%d:%02d", minutes, secs)
        }
    }

    static func formatSeconds(_ totalSeconds: Double) -> String {
        guard totalSeconds.isFinite && totalSeconds >= 0 else { return "0:00" }
        let total = (totalSeconds > 0 && totalSeconds < 1.0) ? 1 : Int(totalSeconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    nonisolated(unsafe) static let isoWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) static let isoStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseISODate(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        if let d = isoWithFractional.date(from: string) { return d }
        if let d = isoStandard.date(from: string) { return d }
        // Handle timezone-less localDateTime like "2026-12-22T15:04:05.000" or "2026-12-22T15:04:05"
        let trimmed = string.replacingOccurrences(of: "Z", with: "")
        if trimmed.count >= 19 {
            let prefix = String(trimmed.prefix(19)) + "Z"
            if let d = isoStandard.date(from: prefix) { return d }
        }
        if string.count >= 10 {
            let day = String(string.prefix(10)) + "T00:00:00Z"
            return isoStandard.date(from: day)
        }
        return nil
    }

    /// Returns a sortable "YYYY-MM" key directly from Immich's timezone-agnostic `localDateTime`.
    static func monthKey(from localDateTime: String?) -> String {
        guard let localDateTime, localDateTime.count >= 7 else { return "0000-00" }
        let prefix = String(localDateTime.prefix(7))
        // Validate YYYY-MM format
        let chars = Array(prefix)
        if chars.count == 7 && chars[4] == "-" && chars[0...3].allSatisfy(\.isNumber) && chars[5...6].allSatisfy(\.isNumber) {
            return prefix
        }
        return "0000-00"
    }

    /// Every month of the library gets its title again after each change, which a date formatter is slow for.
    private static let monthNames = [
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December"
    ]

    static func monthDisplayTitle(from monthKey: String) -> String {
        guard monthKey != "0000-00", monthKey.count == 7 else { return "Undated" }
        let parts = monthKey.split(separator: "-")
        guard parts.count == 2, let year = Int(parts[0]), let month = Int(parts[1]),
              (1...12).contains(month) else {
            return monthKey
        }
        return "\(monthNames[month - 1]) \(year)"
    }
}

// MARK: - Edits

/// The steps Immich keeps for a photo it edits itself.
struct AssetEditsDTO: Codable, Sendable {
    let edits: [AssetEditDTO]
}

/// One step of a non-destructive edit stored by Immich.
enum AssetEditDTO: Codable, Equatable, Sendable {
    case crop(x: Int, y: Int, width: Int, height: Int)
    case rotate(angle: Int)
    case mirror(axis: String)

    private enum Keys: String, CodingKey { case action, parameters }
    private enum Parameters: String, CodingKey { case x, y, width, height, angle, axis }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        let values = try container.nestedContainer(keyedBy: Parameters.self, forKey: .parameters)
        // Immich 2 may send these numbers with decimals.
        func number(_ key: Parameters) throws -> Int { Int(try values.decode(Double.self, forKey: key).rounded()) }
        switch try container.decode(String.self, forKey: .action) {
        case "crop":
            self = .crop(x: try number(.x), y: try number(.y), width: try number(.width), height: try number(.height))
        case "rotate":
            self = .rotate(angle: try number(.angle))
        case "mirror":
            self = .mirror(axis: try values.decode(String.self, forKey: .axis))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .action, in: container, debugDescription: "Unknown edit \(other)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        var values = container.nestedContainer(keyedBy: Parameters.self, forKey: .parameters)
        switch self {
        case let .crop(x, y, width, height):
            try container.encode("crop", forKey: .action)
            try values.encode(x, forKey: .x)
            try values.encode(y, forKey: .y)
            try values.encode(width, forKey: .width)
            try values.encode(height, forKey: .height)
        case let .rotate(angle):
            try container.encode("rotate", forKey: .action)
            try values.encode(angle, forKey: .angle)
        case let .mirror(axis):
            try container.encode("mirror", forKey: .action)
            try values.encode(axis, forKey: .axis)
        }
    }
}
