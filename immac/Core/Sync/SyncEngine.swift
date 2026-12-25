import Foundation

struct SyncResult: Sendable {
    let usedFallback: Bool
    let assetsProcessed: Int
    let syncedAt: Date
    var changes = SyncChanges()
    /// Something came from another device or person, unlike changes this Mac made that come back.
    var isNews = false
}

/// What is different after a sync. Changes this Mac made itself are already in the database, so they don't count.
struct SyncChanges: Sendable, Equatable {
    /// Where photos are now that went somewhere, came back or became a favorite, or stopped being one.
    var assets: [String: AssetChange] = [:]
    var added: Set<String> = []
    /// Back from the Trash or the Locked Folder.
    var restored: Set<String> = []
    /// Look different or have another date.
    var updated: Set<String> = []
    /// Other people's photos in shared albums that changed or came back from their Trash.
    var othersUpdated: Set<String> = []
    /// Albums that photos were added to or removed from.
    var albums: Set<String> = []
    var hasAlbumEdits = false
    var hasPeople = false
    var hasMemories = false
    /// Places, tags and other details.
    var hasDetails = false
    /// Something changed, but the server didn't say what.
    var isUnknown = false
    /// The database holds something new, even if it is only a detail that no page follows.
    var hasNewRows = false
    /// The photos and stacks whose rows are different, or `nil` when there are too many to follow one by one.
    private(set) var rows: Rows? = Rows()

    struct Rows: Sendable, Equatable {
        var assets: Set<String> = []
        var stacks: Set<String> = []
    }

    static let mostRows = 2000

    mutating func noteRows(_ assets: some Sequence<String> = [], stacks: some Sequence<String> = []) {
        hasNewRows = true
        rows?.assets.formUnion(assets)
        rows?.stacks.formUnion(stacks)
        if let count = rows.map({ $0.assets.count + $0.stacks.count }), count > Self.mostRows { rows = nil }
    }

    /// Nothing to tell the pages about.
    var isEmpty: Bool {
        var others = self
        others.hasNewRows = false
        others.rows = Rows()
        return others == SyncChanges()
    }

    mutating func note(_ asset: AssetRecord, was old: AssetRecord?) {
        let id = asset.id, place = asset.place, oldPlace = old?.place
        if asset != old { noteRows([id]) }
        if place != oldPlace || asset.isFavorite != old?.isFavorite {
            if old == nil, place.isShown {
                added.insert(id)
            } else {
                assets[id] = AssetChange(place: place, isFavorite: asset.isFavorite)
            }
            if place.isShown, let oldPlace, !oldPlace.isShown { restored.insert(id) }
        }
        if let old, place.isShown || place == .locked,
           asset.thumbhash != old.thumbhash || asset.localDateTime != old.localDateTime
            || asset.width != old.width || asset.height != old.height || asset.duration != old.duration {
            updated.insert(id)
        }
    }

    mutating func merge(_ other: SyncChanges) {
        assets.merge(other.assets) { $1 }
        added.formUnion(other.added)
        restored.formUnion(other.restored)
        updated.formUnion(other.updated)
        hasNewRows = hasNewRows || other.hasNewRows
        if !other.hasNewRows { return }
        if let more = other.rows { noteRows(more.assets, stacks: more.stacks) } else { rows = nil }
    }
}

private extension AssetChange.Place {
    var isShown: Bool { self == .library || self == .archive }
}

private extension AssetRecord {
    /// The video part of a Live Photo.
    var isHidden: Bool { visibility.lowercased() == "hidden" }

    var place: AssetChange.Place {
        if isTrashed { return .trash }
        switch visibility.lowercased() {
        case "archive": return .archive
        case "locked": return .locked
        case "hidden": return .deleted // The video part of a Live Photo isn't shown anywhere
        default: return .library
        }
    }
}

actor SyncEngine {
    /// Bump whenever the sync decoder schema or requested types change (e.g. numeric video durations in SyncAssetV2)
    /// so clients with previously-acked checkpoints automatically run one clean full resync.
    private static let syncSchemaVersion = "3"

    private let api: ImmichAPIClient
    private let db: DatabaseManager
    private let decoder = JSONDecoder()
    private var isSyncing = false
    /// Kept until a sync finishes, since the server doesn't repeat what a failed one already saved.
    private var changes = SyncChanges()
    private var hasNews = false
    private var looksForNews = false
    /// The library is fetched from the beginning, which isn't news.
    private var isStartingOver = false
    /// Once it has worked, a refusal is more likely a server that is just starting.
    private var streamWorks = false
    private var streamRefusedAt: Date?

    /// Someone signed in, maybe with other permissions.
    func signInChanged() {
        streamWorks = false
        streamRefusedAt = nil
    }

    init(api: ImmichAPIClient, db: DatabaseManager) {
        self.api = api
        self.db = db
    }

    /// Runs an incremental delta sync via Immich Sync v2 (`POST /api/sync/stream` + `/api/sync/ack`),
    /// falling back to `GET /api/timeline/buckets` diffing if Sync v2 is unavailable for a restricted API key.
    /// Only with `lookingForNews` it finds out whether the changes came from elsewhere.
    func performSync(reset: Bool = false, lookingForNews: Bool = false) async throws -> SyncResult {
        guard !isSyncing else {
            return SyncResult(usedFallback: false, assetsProcessed: 0, syncedAt: Date())
        }
        isSyncing = true
        defer { isSyncing = false }
        let start = Date()
        looksForNews = lookingForNews

        let storedVersion = try? db.getMetadata(key: "syncSchemaVersion")
        let needsSchemaResync = (storedVersion != Self.syncSchemaVersion)
        let effectiveReset = reset || needsSchemaResync

        if effectiveReset {
            isStartingOver = true
            try? await api.resetSyncAcks()
        }

        if !effectiveReset, let refusedAt = streamRefusedAt, Date().timeIntervalSince(refusedAt) < 3600 {
            return finishSync(since: start, usedFallback: true, assetsProcessed: try await runTimelineBucketFallback())
        }

        do {
            let processed = try await runSync(types: SyncStreamRequest.modernTypes, reset: effectiveReset)
            return finishSync(since: start, usedFallback: false, assetsProcessed: processed)
        } catch let apiError as ImmichAPIError {
            switch apiError {
            case .forbidden, .notFound, .httpError(statusCode: 400, _), .httpError(statusCode: 405, _), .httpError(statusCode: 501, _):
                // Immich v2 rejects the modern types, so try its own once, otherwise fall back to timeline buckets.
                if case .httpError(statusCode: 400, _) = apiError,
                   let v1Processed = try? await runSync(types: SyncStreamRequest.legacyTypes, reset: effectiveReset) {
                    return finishSync(since: start, usedFallback: false, assetsProcessed: v1Processed)
                }
                let processed = try await runTimelineBucketFallback(forceRefresh: effectiveReset)
                if !streamWorks { streamRefusedAt = Date() }
                return finishSync(since: start, usedFallback: true, assetsProcessed: processed)
            default:
                throw apiError
            }
        }
    }

    /// Immich starts over with an app whose last finished sync is 30 days old, so it has to hear of one now and then
    /// even if there was nothing new.
    private var hasRecentCompleteAck: Bool {
        guard let last = (try? db.getMetadata(key: Self.completeAckKey)).flatMap({ $0 }).flatMap(Double.init) else { return false }
        return abs(Date().timeIntervalSince1970 - last) < 24 * 3600
    }

    private static let completeAckKey = "lastCompleteAckAt"
    private static let confirmedAtOnce = 10_000

    private func finishSync(since start: Date, usedFallback: Bool, assetsProcessed: Int) -> SyncResult {
        let now = Date()
        try? db.inOneTransaction {
            try db.setMetadata(key: "lastSyncedAt", value: String(now.timeIntervalSince1970))
            try db.setMetadata(key: "syncSchemaVersion", value: Self.syncSchemaVersion)
        }
        api.ownChanges.synced(since: start, at: now)
        defer { (changes, hasNews, isStartingOver) = (SyncChanges(), false, false) }
        return SyncResult(
            usedFallback: usedFallback, assetsProcessed: assetsProcessed, syncedAt: now, changes: changes, isNews: hasNews && !isStartingOver
        )
    }

    // MARK: - News from elsewhere

    /// One change from elsewhere is enough, so nothing is looked at after that.
    private func lookForNews(_ find: (OwnChanges) throws -> Bool) rethrows {
        guard looksForNews, !hasNews, !isStartingOver else { return }
        hasNews = try find(api.ownChanges)
    }

    private func isNews(_ albums: [AlbumRecord], _ own: OwnChanges) throws -> Bool {
        let stored = try db.stored(AlbumRecord.self, albums.map(\.id))
        return albums.contains { album in
            guard !own.explain(album.id, onlyDetails: true) else { return false }
            guard let old = stored[album.id], old.name == album.name, (old.description ?? "") == (album.description ?? "") else { return true }
            // Immich picks another cover when that photo is deleted
            return old.thumbnailAssetId != album.thumbnailAssetId && old.thumbnailAssetId.map { own.explain($0, onlyDetails: true) } != true
        }
    }

    /// Immich finds new faces by itself, so only what someone said about a person counts.
    private func isNews(_ people: [PersonRecord], _ own: OwnChanges) throws -> Bool {
        let stored = try db.stored(PersonRecord.self, people.map(\.id))
        return people.contains { person in
            let old = stored[person.id]
            return !own.explain(person.id, onlyDetails: true)
                && (person.name != old?.name ?? "" || person.isHidden != old?.isHidden ?? false
                    || person.isFavorite != old?.isFavorite ?? false || person.birthDate != old?.birthDate)
        }
    }

    private func isNews(_ stacks: [StackRecord], _ own: OwnChanges) throws -> Bool {
        let stored = try db.stored(StackRecord.self, stacks.map(\.id))
        return stacks.contains { stack in
            let covers = [stack.primaryAssetId, stored[stack.id]?.primaryAssetId]
            return covers[0] != covers[1] && !covers.contains { $0.map { own.explain($0, onlyDetails: true) } == true }
        }
    }

    // MARK: - Primary: Sync v2 NDJSON Stream

    /// When the server asks for a reset it sends only that event, so stream once more to refill the cleared database.
    private func runSync(types: [String], reset: Bool) async throws -> Int {
        let first = try await runSyncV2Stream(types: types, reset: reset)
        guard first.serverRequestedReset else { return first.assets }
        return try await runSyncV2Stream(types: types, reset: false).assets
    }

    private func runSyncV2Stream(types: [String], reset: Bool) async throws -> (assets: Int, serverRequestedReset: Bool) {
        let (bytes, _) = try await api.syncStream(types: types, reset: reset)
        streamWorks = true
        let myId = await api.currentCredentials()?.userId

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
        /// The latest of each type, which stands for all before it.
        var pendingAcks: [String: String] = [:]
        var pendingCheckpoints: [String: String] = [:]
        var totalAssets = 0
        var serverRequestedReset = false
        var hasPending = false

        func flush() throws {
            guard hasPending else { return }
            try db.inOneTransaction(savePending)
            hasPending = false
        }

        func savePending() throws {
            if !pendingAssets.isEmpty {
                let found = try db.upsertAssetsNotingChanges(pendingAssets)
                changes.merge(found)
                lookForNews { own in
                    let hidden = Set(pendingAssets.filter(\.isHidden).map(\.id))
                    return found.added.contains { !own.explain($0) }
                        || found.assets.keys.contains { !hidden.contains($0) && !own.explain($0) }
                        || found.updated.contains { !own.explain($0, onlyDetails: true) }
                }
                totalAssets += pendingAssets.count
                pendingAssets.removeAll(keepingCapacity: true)
            }
            if !pendingExifs.isEmpty {
                try lookForNews { own in
                    let others = pendingExifs.map(\.assetId).filter { !own.explain($0, onlyDetails: true) }
                    return try db.stored(AssetRecord.self, others).values.contains { !$0.isHidden }
                }
                try db.applyExifUpdates(pendingExifs)
                changes.hasDetails = true
                changes.noteRows(pendingExifs.map(\.assetId))
                pendingExifs.removeAll(keepingCapacity: true)
            }
            if !pendingAssetDeletes.isEmpty {
                try lookForNews { own in
                    try db.stored(AssetRecord.self, pendingAssetDeletes).values.contains { !$0.isHidden && !own.explain($0.id) }
                }
                try db.deleteAssets(ids: pendingAssetDeletes, recordTombstone: true)
                for id in pendingAssetDeletes { changes.assets[id] = AssetChange(place: .deleted) }
                changes.noteRows(pendingAssetDeletes)
                pendingAssetDeletes.removeAll(keepingCapacity: true)
            }
            if !pendingAlbums.isEmpty {
                try lookForNews { try isNews(pendingAlbums, $0) }
                try db.upsertAlbums(pendingAlbums)
                changes.hasAlbumEdits = true
                pendingAlbums.removeAll(keepingCapacity: true)
            }
            if !pendingAlbumDeletes.isEmpty {
                try lookForNews { own in try db.stored(AlbumRecord.self, pendingAlbumDeletes).keys.contains { !own.explain($0) } }
                try db.deleteAlbums(ids: pendingAlbumDeletes)
                changes.hasAlbumEdits = true
                pendingAlbumDeletes.removeAll(keepingCapacity: true)
            }
            if !pendingAlbumAssets.isEmpty {
                let changed = try db.upsertAlbumAssets(pendingAlbumAssets)
                changes.albums.formUnion(changed)
                lookForNews { own in
                    pendingAlbumAssets.contains { changed.contains($0.albumId) && !own.explain($0.albumId) && !own.explain($0.assetId) }
                }
                pendingAlbumAssets.removeAll(keepingCapacity: true)
            }
            if !pendingAlbumAssetDeletes.isEmpty {
                let changed = try db.deleteAlbumAssets(pendingAlbumAssetDeletes)
                changes.albums.formUnion(changed)
                lookForNews { own in
                    pendingAlbumAssetDeletes.contains { changed.contains($0.albumId) && !own.explain($0.albumId) && !own.explain($0.assetId) }
                }
                pendingAlbumAssetDeletes.removeAll(keepingCapacity: true)
            }
            if !pendingPeople.isEmpty {
                try lookForNews { try isNews(pendingPeople, $0) }
                try db.upsertPeople(pendingPeople)
                changes.hasPeople = true
                pendingPeople.removeAll(keepingCapacity: true)
            }
            if !pendingPersonDeletes.isEmpty {
                try lookForNews { own in
                    try db.stored(PersonRecord.self, pendingPersonDeletes).values.contains { !$0.name.isEmpty && !own.explain($0.id) }
                }
                try db.deletePeople(ids: pendingPersonDeletes)
                changes.hasPeople = true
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
                try lookForNews { try isNews(pendingStacks, $0) }
                try db.upsertStacks(pendingStacks)
                changes.noteRows(stacks: pendingStacks.map(\.id))
                pendingStacks.removeAll(keepingCapacity: true)
            }
            if !pendingStackDeletes.isEmpty {
                let members = try db.deleteStacks(ids: pendingStackDeletes)
                changes.noteRows(members, stacks: pendingStackDeletes)
                lookForNews { own in !members.isEmpty && !members.contains { own.explain($0, onlyDetails: true) } }
                pendingStackDeletes.removeAll(keepingCapacity: true)
            }
            if !pendingPartners.isEmpty {
                try db.upsertPartners(pendingPartners)
                pendingPartners.removeAll(keepingCapacity: true)
            }
            for (type, ack) in pendingCheckpoints { try db.saveCheckpoint(entityType: type, ack: ack) }
            pendingCheckpoints.removeAll()
        }

        var lineEventCount = 0, unconfirmed = 0
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let lineData = trimmed.data(using: .utf8) else { continue }
            guard let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let typeStr = json["type"] as? String else {
                continue
            }
            let ack = json["ack"] as? String
            unconfirmed += 1

            if typeStr == "SyncResetV1" {
                try db.clearAllData()
                pendingCheckpoints.removeAll()
                changes.isUnknown = true
                isStartingOver = true
                serverRequestedReset = true
                if let ack, !ack.isEmpty { pendingAcks[typeStr] = ack }
                continue
            }

            if typeStr == "SyncCompleteV1" {
                try flush()
                if let ack, !ack.isEmpty, !pendingAcks.isEmpty || !hasRecentCompleteAck { pendingAcks[typeStr] = ack }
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
                case "AlbumAssetsV1", "AlbumAssetV1", "AlbumToAssetsV1", "AlbumToAssetV1", "SyncAlbumToAssetV1", "AlbumToAssetBackfillV1":
                    if let dto = try? decoder.decode(SyncAlbumAssetV1DTO.self, from: payloadData) {
                        pendingAlbumAssets.append(AlbumAssetRecord(albumId: dto.albumId, assetId: dto.assetId))
                    }
                case "AlbumAssetDeletesV1", "AlbumAssetDeleteV1", "AlbumToAssetDeletesV1", "AlbumToAssetDeleteV1", "SyncAlbumToAssetDeleteV1":
                    if let dto = try? decoder.decode(SyncAlbumAssetV1DTO.self, from: payloadData) {
                        pendingAlbumAssetDeletes.append(AlbumAssetRecord(albumId: dto.albumId, assetId: dto.assetId))
                    }
                case "AlbumAssetUpdateV1", "AlbumAssetUpdateV2":
                    // Your own come as assets too. Other people's aren't kept here, but an open album follows them
                    if let dto = try? decoder.decode(SyncAssetV1DTO.self, from: payloadData), dto.ownerId != myId {
                        lookForNews { !$0.explain(dto.id) }
                        if dto.deletedAt != nil {
                            changes.assets[dto.id] = AssetChange(place: .trash)
                            changes.othersUpdated.remove(dto.id)
                        } else {
                            changes.assets[dto.id] = nil
                            changes.othersUpdated.insert(dto.id)
                        }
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
                       let id = dto.personId ?? dto.id {
                        pendingPersonDeletes.append(id)
                    }
                case "MemoriesV1", "MemoryV1":
                    changes.hasMemories = true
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
                    changes.hasMemories = true
                    if let dto = try? decoder.decode(SyncDeleteDTO.self, from: payloadData),
                       let id = dto.memoryId ?? dto.id {
                        pendingMemoryDeletes.append(id)
                    }
                case "MemoryToAssetDeleteV1":
                    changes.hasMemories = true
                case "MemoryAssetsV1", "MemoryAssetV1", "MemoryToAssetV1":
                    changes.hasMemories = true
                    if let dto = try? decoder.decode(SyncMemoryAssetV1DTO.self, from: payloadData) {
                        pendingMemoryAssets.append(MemoryAssetRecord(memoryId: dto.memoryId, assetId: dto.assetId))
                    }
                case "StacksV1", "StackV1":
                    if let dto = try? decoder.decode(SyncStackV1DTO.self, from: payloadData) {
                        pendingStacks.append(StackRecord(id: dto.id, ownerId: dto.ownerId, primaryAssetId: dto.primaryAssetId))
                    }
                case "StackDeletesV1", "StackDeleteV1":
                    if let dto = try? decoder.decode(SyncDeleteDTO.self, from: payloadData),
                       let id = dto.stackId ?? dto.id {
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
                // "SyncAckV1" confirms other types, several of them in one sync
                let type = ack.split(separator: "|").first.map(String.init) ?? typeStr
                pendingAcks[type] = ack
                pendingCheckpoints[type] = ack
            }

            hasPending = true
            lineEventCount += 1
            if lineEventCount >= 1000 {
                try flush()
                lineEventCount = 0
                // So that a long first sync can go on where it was interrupted
                if unconfirmed >= Self.confirmedAtOnce, !pendingAcks.isEmpty {
                    try await api.sendSyncAcks(Array(pendingAcks.values))
                    pendingAcks.removeAll(keepingCapacity: true)
                    unconfirmed = 0
                }
            }
        }

        try flush()
        if !pendingAcks.isEmpty {
            try await api.sendSyncAcks(Array(pendingAcks.values))
            if pendingAcks["SyncCompleteV1"] != nil { try? db.setMetadata(key: Self.completeAckKey, value: String(Date().timeIntervalSince1970)) }
        }
        return (totalAssets, serverRequestedReset)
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
            let moved = try db.replaceAssetsForMonth(monthKey: key, with: records)
            lookForNews { own in moved.contains { !own.explain($0) } }
            totalProcessed += records.count
            changes.isUnknown = true
        }

        // Remove any local months that vanished remotely
        for localKey in localCounts.keys where !remoteKeys.contains(localKey) {
            let gone = try db.replaceAssetsForMonth(monthKey: localKey, with: [])
            lookForNews { own in gone.contains { !own.explain($0) } }
            changes.isUnknown = true
        }

        return totalProcessed
    }
}
