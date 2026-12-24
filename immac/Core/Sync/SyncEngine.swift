import Foundation

struct SyncResult: Sendable {
    let usedFallback: Bool
    let assetsProcessed: Int
    let syncedAt: Date
}

actor SyncEngine {
    /// Bump whenever the sync decoder schema expands (e.g. numeric video durations in SyncAssetV2)
    /// so clients with previously-acked checkpoints automatically run one clean full resync.
    private static let syncSchemaVersion = "2"

    private let api: ImmichAPIClient
    private let db: DatabaseManager
    private let decoder = JSONDecoder()
    private var isSyncing = false

    init(api: ImmichAPIClient, db: DatabaseManager) {
        self.api = api
        self.db = db
    }

    /// Runs an incremental delta sync via Immich Sync v2 (`POST /api/sync/stream` + `/api/sync/ack`),
    /// falling back to `GET /api/timeline/buckets` diffing if Sync v2 is unavailable for a restricted API key.
    func performSync(reset: Bool = false) async throws -> SyncResult {
        guard !isSyncing else {
            return SyncResult(usedFallback: false, assetsProcessed: 0, syncedAt: Date())
        }
        isSyncing = true
        defer { isSyncing = false }

        let storedVersion = try? db.getMetadata(key: "syncSchemaVersion")
        let needsSchemaResync = (storedVersion != Self.syncSchemaVersion)
        let effectiveReset = reset || needsSchemaResync

        if effectiveReset {
            try? await api.resetSyncAcks()
        }

        do {
            let processed = try await runSyncV2Stream(types: SyncStreamRequest.v2Types, reset: effectiveReset)
            let now = Date()
            try? db.setMetadata(key: "lastSyncedAt", value: String(now.timeIntervalSince1970))
            try? db.setMetadata(key: "syncSchemaVersion", value: Self.syncSchemaVersion)
            return SyncResult(usedFallback: false, assetsProcessed: processed, syncedAt: now)
        } catch let apiError as ImmichAPIError {
            switch apiError {
            case .forbidden, .notFound, .httpError(statusCode: 400, _), .httpError(statusCode: 405, _), .httpError(statusCode: 501, _):
                // Try legacy v1 sync types once if v2 was rejected, otherwise fall back to timeline buckets.
                if case .httpError(statusCode: 400, _) = apiError,
                   let v1Processed = try? await runSyncV2Stream(types: SyncStreamRequest.defaultTypes, reset: effectiveReset) {
                    let now = Date()
                    try? db.setMetadata(key: "lastSyncedAt", value: String(now.timeIntervalSince1970))
                    try? db.setMetadata(key: "syncSchemaVersion", value: Self.syncSchemaVersion)
                    return SyncResult(usedFallback: false, assetsProcessed: v1Processed, syncedAt: now)
                }
                let processed = try await runTimelineBucketFallback(forceRefresh: effectiveReset)
                let now = Date()
                try? db.setMetadata(key: "lastSyncedAt", value: String(now.timeIntervalSince1970))
                try? db.setMetadata(key: "syncSchemaVersion", value: Self.syncSchemaVersion)
                return SyncResult(usedFallback: true, assetsProcessed: processed, syncedAt: now)
            default:
                throw apiError
            }
        }
    }

    // MARK: - Primary: Sync v2 NDJSON Stream

    private func runSyncV2Stream(types: [String], reset: Bool) async throws -> Int {
        let (bytes, _) = try await api.syncStream(types: types, reset: reset)

        var pendingAssets: [AssetRecord] = []
        var pendingExifs: [SyncAssetExifV1DTO] = []
        var pendingAssetDeletes: [String] = []
        var pendingAlbums: [AlbumRecord] = []
        var pendingAlbumDeletes: [String] = []
        var pendingAlbumAssets: [AlbumAssetRecord] = []
        var pendingAlbumAssetDeletes: [AlbumAssetRecord] = []
        var pendingPeople: [PersonRecord] = []
        var pendingPersonDeletes: [String] = []
        var pendingMemories: [MemoryRecord] = []
        var pendingMemoryDeletes: [String] = []
        var pendingMemoryAssets: [MemoryAssetRecord] = []
        var pendingStacks: [StackRecord] = []
        var pendingStackDeletes: [String] = []
        var pendingPartners: [PartnerRecord] = []
        var pendingAcks: [String] = []
        var totalAssets = 0

        func flush() throws {
            if !pendingAssets.isEmpty {
                try db.upsertAssets(pendingAssets)
                totalAssets += pendingAssets.count
                pendingAssets.removeAll(keepingCapacity: true)
            }
            if !pendingExifs.isEmpty {
                try db.applyExifUpdates(pendingExifs)
                pendingExifs.removeAll(keepingCapacity: true)
            }
            if !pendingAssetDeletes.isEmpty {
                try db.deleteAssets(ids: pendingAssetDeletes, recordTombstone: true)
                pendingAssetDeletes.removeAll(keepingCapacity: true)
            }
            if !pendingAlbums.isEmpty {
                try db.upsertAlbums(pendingAlbums)
                pendingAlbums.removeAll(keepingCapacity: true)
            }
            if !pendingAlbumDeletes.isEmpty {
                try db.deleteAlbums(ids: pendingAlbumDeletes)
                pendingAlbumDeletes.removeAll(keepingCapacity: true)
            }
            if !pendingAlbumAssets.isEmpty {
                try db.upsertAlbumAssets(pendingAlbumAssets)
                pendingAlbumAssets.removeAll(keepingCapacity: true)
            }
            if !pendingAlbumAssetDeletes.isEmpty {
                try db.deleteAlbumAssets(pendingAlbumAssetDeletes)
                pendingAlbumAssetDeletes.removeAll(keepingCapacity: true)
            }
            if !pendingPeople.isEmpty {
                try db.upsertPeople(pendingPeople)
                pendingPeople.removeAll(keepingCapacity: true)
            }
            if !pendingPersonDeletes.isEmpty {
                try db.deletePeople(ids: pendingPersonDeletes)
                pendingPersonDeletes.removeAll(keepingCapacity: true)
            }
            if !pendingMemories.isEmpty {
                try db.upsertMemories(pendingMemories)
                pendingMemories.removeAll(keepingCapacity: true)
            }
            if !pendingMemoryDeletes.isEmpty {
                try db.deleteMemories(ids: pendingMemoryDeletes)
                pendingMemoryDeletes.removeAll(keepingCapacity: true)
            }
            if !pendingMemoryAssets.isEmpty {
                try db.upsertMemoryAssets(pendingMemoryAssets)
                pendingMemoryAssets.removeAll(keepingCapacity: true)
            }
            if !pendingStacks.isEmpty {
                try db.upsertStacks(pendingStacks)
                pendingStacks.removeAll(keepingCapacity: true)
            }
            if !pendingStackDeletes.isEmpty {
                try db.deleteStacks(ids: pendingStackDeletes)
                pendingStackDeletes.removeAll(keepingCapacity: true)
            }
            if !pendingPartners.isEmpty {
                try db.upsertPartners(pendingPartners)
                pendingPartners.removeAll(keepingCapacity: true)
            }
        }

        var lineEventCount = 0
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let lineData = trimmed.data(using: .utf8) else { continue }
            guard let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let typeStr = json["type"] as? String else {
                continue
            }
            let ack = json["ack"] as? String

            if typeStr == "SyncResetV1" {
                try db.clearAllData()
                if let ack, !ack.isEmpty { pendingAcks.append(ack) }
                continue
            }

            if typeStr == "SyncCompleteV1" {
                try flush()
                if let ack, !ack.isEmpty { pendingAcks.append(ack) }
                break
            }

            if let dataObj = json["data"],
               let payloadData = try? JSONSerialization.data(withJSONObject: dataObj) {
                switch typeStr {
                case "AssetsV1", "AssetV1", "AssetsV2", "AssetV2", "SyncAssetV1", "SyncAssetV2":
                    if let dto = try? decoder.decode(SyncAssetV1DTO.self, from: payloadData) {
                        pendingAssets.append(AssetRecord(from: dto))
                    }
                case "AssetDeletesV1", "AssetDeleteV1", "SyncAssetDeleteV1":
                    if let dto = try? decoder.decode(SyncDeleteDTO.self, from: payloadData),
                       let id = dto.assetId ?? dto.id {
                        pendingAssetDeletes.append(id)
                    }
                case "AssetExifsV1", "AssetExifV1", "SyncAssetExifV1", "AssetExifsV2", "AssetExifV2", "SyncAssetExifV2":
                    if let dto = try? decoder.decode(SyncAssetExifV1DTO.self, from: payloadData) {
                        pendingExifs.append(dto)
                    }
                case "AlbumsV1", "AlbumV1", "AlbumsV2", "AlbumV2", "SyncAlbumV1", "SyncAlbumV2":
                    if let dto = try? decoder.decode(SyncAlbumV1DTO.self, from: payloadData) {
                        pendingAlbums.append(
                            AlbumRecord(
                                id: dto.id,
                                ownerId: dto.ownerId,
                                name: dto.name ?? dto.albumName ?? "Untitled",
                                description: dto.description,
                                thumbnailAssetId: dto.thumbnailAssetId ?? dto.albumThumbnailAssetId,
                                shared: false,
                                assetCount: 0,
                                createdAt: dto.createdAt,
                                updatedAt: dto.updatedAt
                            )
                        )
                    }
                case "AlbumDeletesV1", "AlbumDeleteV1", "SyncAlbumDeleteV1":
                    if let dto = try? decoder.decode(SyncDeleteDTO.self, from: payloadData),
                       let id = dto.albumId ?? dto.id {
                        pendingAlbumDeletes.append(id)
                    }
                case "AlbumAssetsV1", "AlbumAssetV1", "AlbumToAssetsV1", "AlbumToAssetV1", "SyncAlbumToAssetV1":
                    if let dto = try? decoder.decode(SyncAlbumAssetV1DTO.self, from: payloadData) {
                        pendingAlbumAssets.append(AlbumAssetRecord(albumId: dto.albumId, assetId: dto.assetId))
                    }
                case "AlbumAssetDeletesV1", "AlbumAssetDeleteV1", "AlbumToAssetDeletesV1", "AlbumToAssetDeleteV1", "SyncAlbumToAssetDeleteV1":
                    if let dto = try? decoder.decode(SyncAlbumAssetV1DTO.self, from: payloadData) {
                        pendingAlbumAssetDeletes.append(AlbumAssetRecord(albumId: dto.albumId, assetId: dto.assetId))
                    }
                case "PeopleV1", "PersonV1", "SyncPersonV1":
                    if let dto = try? decoder.decode(SyncPersonV1DTO.self, from: payloadData) {
                        pendingPeople.append(
                            PersonRecord(
                                id: dto.id,
                                ownerId: dto.ownerId,
                                name: dto.name ?? "",
                                isHidden: dto.isHidden ?? false,
                                isFavorite: dto.isFavorite ?? false,
                                birthDate: dto.birthDate,
                                faceAssetId: dto.faceAssetId,
                                updatedAt: dto.updatedAt
                            )
                        )
                    }
                case "PersonDeletesV1", "PersonDeleteV1":
                    if let dto = try? decoder.decode(SyncDeleteDTO.self, from: payloadData),
                       let id = dto.id {
                        pendingPersonDeletes.append(id)
                    }
                case "MemoriesV1", "MemoryV1":
                    if let dto = try? decoder.decode(SyncMemoryV1DTO.self, from: payloadData),
                       let memoryAt = dto.memoryAt {
                        pendingMemories.append(
                            MemoryRecord(
                                id: dto.id,
                                ownerId: dto.ownerId,
                                type: dto.type,
                                memoryAt: memoryAt,
                                seenAt: dto.seenAt,
                                showAt: dto.showAt,
                                hideAt: dto.hideAt,
                                isSaved: dto.isSaved ?? false,
                                updatedAt: dto.updatedAt
                            )
                        )
                    }
                case "MemoryDeletesV1", "MemoryDeleteV1":
                    if let dto = try? decoder.decode(SyncDeleteDTO.self, from: payloadData),
                       let id = dto.memoryId ?? dto.id {
                        pendingMemoryDeletes.append(id)
                    }
                case "MemoryAssetsV1", "MemoryAssetV1":
                    if let dto = try? decoder.decode(SyncMemoryAssetV1DTO.self, from: payloadData) {
                        pendingMemoryAssets.append(MemoryAssetRecord(memoryId: dto.memoryId, assetId: dto.assetId))
                    }
                case "StacksV1", "StackV1":
                    if let dto = try? decoder.decode(SyncStackV1DTO.self, from: payloadData) {
                        pendingStacks.append(StackRecord(id: dto.id, ownerId: dto.ownerId, primaryAssetId: dto.primaryAssetId))
                    }
                case "StackDeletesV1", "StackDeleteV1":
                    if let dto = try? decoder.decode(SyncDeleteDTO.self, from: payloadData),
                       let id = dto.id {
                        pendingStackDeletes.append(id)
                    }
                case "PartnersV1", "PartnerV1":
                    if let dto = try? decoder.decode(SyncPartnerV1DTO.self, from: payloadData) {
                        pendingPartners.append(
                            PartnerRecord(
                                sharedById: dto.sharedById,
                                sharedWithId: dto.sharedWithId,
                                inTimeline: dto.inTimeline ?? true
                            )
                        )
                    }
                default:
                    break
                }
            }

            if let ack, !ack.isEmpty {
                pendingAcks.append(ack)
                try? db.saveCheckpoint(entityType: typeStr, ack: ack)
            }

            lineEventCount += 1
            if lineEventCount >= 1000 {
                try flush()
                if !pendingAcks.isEmpty {
                    try await api.sendSyncAcks(pendingAcks)
                    pendingAcks.removeAll(keepingCapacity: true)
                }
                lineEventCount = 0
            }
        }

        try flush()
        if !pendingAcks.isEmpty {
            try await api.sendSyncAcks(pendingAcks)
        }
        return totalAssets
    }

    // MARK: - Fallback: Timeline Bucket Count Diff

    private func runTimelineBucketFallback(forceRefresh: Bool = false) async throws -> Int {
        // Immich v2/v3 uses `visibility=timeline` (and omits `size`); older Immich uses `size=MONTH&isArchived=false`.
        let remoteBuckets: [TimelineBucketInfoDTO]
        let useVisibilityParam: Bool
        if let modern = try? await api.fetchTimelineBuckets(size: nil, isTrashed: false, visibility: "timeline", withStacked: true) {
            remoteBuckets = modern
            useVisibilityParam = true
        } else {
            remoteBuckets = try await api.fetchTimelineBuckets(size: "MONTH", isTrashed: false, isArchived: false)
            useVisibilityParam = false
        }
        let localCounts = try db.fetchMonthCounts()

        var remoteKeys = Set<String>()
        var totalProcessed = 0

        for bucket in remoteBuckets {
            try Task.checkCancellation()
            let key = MediaFormatting.monthKey(from: bucket.timeBucket)
            remoteKeys.insert(key)
            if !forceRefresh && localCounts[key] == bucket.count {
                continue
            }
            let payload: TimelineBucketPayload
            if useVisibilityParam {
                payload = try await api.fetchTimelineBucket(
                    timeBucket: bucket.timeBucket,
                    size: nil,
                    isTrashed: false,
                    visibility: "timeline",
                    withStacked: true
                )
            } else {
                payload = try await api.fetchTimelineBucket(
                    timeBucket: bucket.timeBucket,
                    size: "MONTH",
                    isTrashed: false,
                    isArchived: false
                )
            }
            let dtos = payload.normalizedAssets(timeBucket: bucket.timeBucket)
            let records = dtos.map { AssetRecord(from: $0) }
            try db.replaceAssetsForMonth(monthKey: key, with: records)
            totalProcessed += records.count
        }

        // Remove any local months that vanished remotely
        for localKey in localCounts.keys where !remoteKeys.contains(localKey) {
            try db.replaceAssetsForMonth(monthKey: localKey, with: [])
        }

        return totalProcessed
    }
}
