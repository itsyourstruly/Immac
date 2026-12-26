import Foundation
import GRDB

final class DatabaseManager: Sendable {
    let dbPool: DatabasePool
    let path: String

    static func defaultDatabaseURL() throws -> URL {
        let fm = FileManager.default
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent("amo.immac", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("library.sqlite")
    }

    init(at url: URL? = nil) throws {
        let targetURL = try url ?? Self.defaultDatabaseURL()
        self.path = targetURL.path

        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            try db.execute(sql: "PRAGMA busy_timeout = 5000")
        }

        self.dbPool = try DatabasePool(path: targetURL.path, configuration: config)
        try migrate()
    }

    /// Runs several writes as one, which is much faster than each on its own. If one fails, none of them happened.
    func inOneTransaction(_ body: () throws -> Void) throws {
        try write { _ in try body() }
    }

    private func write<T>(_ body: (Database) throws -> T) throws -> T {
        try dbPool.unsafeReentrantWrite { db in
            if db.isInsideTransaction { return try body(db) }
            var result: T?
            try db.inTransaction {
                result = try body(db)
                return .commit
            }
            return result!
        }
    }

    func journalMode() throws -> String {
        try dbPool.read { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
        }
    }

    private func migrate() throws {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial_schema") { db in
            try db.create(table: "assets", ifNotExists: true) { t in
                t.primaryKey("id", .text)
                t.column("ownerId", .text)
                t.column("type", .text).notNull().defaults(to: "IMAGE")
                t.column("originalFileName", .text)
                t.column("localDateTime", .text).notNull()
                t.column("fileCreatedAt", .text)
                t.column("fileModifiedAt", .text)
                t.column("updatedAt", .text)
                t.column("monthKey", .text).notNull()
                t.column("width", .integer).notNull().defaults(to: 4)
                t.column("height", .integer).notNull().defaults(to: 3)
                t.column("duration", .text)
                t.column("isFavorite", .boolean).notNull().defaults(to: false)
                t.column("isArchived", .boolean).notNull().defaults(to: false)
                t.column("isTrashed", .boolean).notNull().defaults(to: false)
                t.column("visibility", .text).notNull().defaults(to: "timeline")
                t.column("livePhotoVideoId", .text)
                t.column("thumbhash", .text)
                t.column("checksum", .text)
                t.column("stackId", .text)
                t.column("city", .text)
                t.column("state", .text)
                t.column("country", .text)
                t.column("latitude", .double)
                t.column("longitude", .double)
                t.column("cameraMake", .text)
                t.column("cameraModel", .text)
                t.column("lensModel", .text)
                t.column("fNumber", .double)
                t.column("focalLength", .double)
                t.column("iso", .integer)
                t.column("exposureTime", .text)
                t.column("fileSizeInByte", .integer)
                t.column("description", .text)
                t.column("rating", .integer)
                t.column("deletedAt", .text)
            }

            try db.create(index: "idx_assets_timeline", on: "assets", columns: ["isTrashed", "visibility", "localDateTime"], ifNotExists: true)
            try db.create(index: "idx_assets_month", on: "assets", columns: ["monthKey", "localDateTime"], ifNotExists: true)
            try db.create(index: "idx_assets_favorite", on: "assets", columns: ["isFavorite", "isTrashed", "localDateTime"], ifNotExists: true)
            try db.create(index: "idx_assets_stack", on: "assets", columns: ["stackId"], ifNotExists: true)

            try db.create(table: "asset_tombstones", ifNotExists: true) { t in
                t.primaryKey("assetId", .text)
                t.column("deletedAt", .double).notNull()
            }

            try db.create(table: "albums", ifNotExists: true) { t in
                t.primaryKey("id", .text)
                t.column("ownerId", .text)
                t.column("name", .text).notNull()
                t.column("description", .text)
                t.column("thumbnailAssetId", .text)
                t.column("shared", .boolean).notNull().defaults(to: false)
                t.column("assetCount", .integer).notNull().defaults(to: 0)
                t.column("createdAt", .text)
                t.column("updatedAt", .text)
            }

            try db.create(table: "album_assets", ifNotExists: true) { t in
                t.column("albumId", .text).notNull()
                t.column("assetId", .text).notNull()
                t.primaryKey(["albumId", "assetId"])
            }
            try db.create(index: "idx_album_assets_asset", on: "album_assets", columns: ["assetId"], ifNotExists: true)

            try db.create(table: "people", ifNotExists: true) { t in
                t.primaryKey("id", .text)
                t.column("ownerId", .text)
                t.column("name", .text).notNull().defaults(to: "")
                t.column("isHidden", .boolean).notNull().defaults(to: false)
                t.column("isFavorite", .boolean).notNull().defaults(to: false)
                t.column("birthDate", .text)
                t.column("faceAssetId", .text)
                t.column("updatedAt", .text)
            }

            try db.create(table: "tags", ifNotExists: true) { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("value", .text).notNull()
                t.column("color", .text)
                t.column("parentId", .text)
            }

            try db.create(table: "asset_tags", ifNotExists: true) { t in
                t.column("assetId", .text).notNull()
                t.column("tagId", .text).notNull()
                t.primaryKey(["assetId", "tagId"])
            }

            try db.create(table: "memories", ifNotExists: true) { t in
                t.primaryKey("id", .text)
                t.column("ownerId", .text)
                t.column("type", .text)
                t.column("memoryAt", .text).notNull()
                t.column("seenAt", .text)
                t.column("showAt", .text)
                t.column("hideAt", .text)
                t.column("isSaved", .boolean).notNull().defaults(to: false)
                t.column("updatedAt", .text)
            }

            try db.create(table: "memory_assets", ifNotExists: true) { t in
                t.column("memoryId", .text).notNull()
                t.column("assetId", .text).notNull()
                t.primaryKey(["memoryId", "assetId"])
            }

            try db.create(table: "stacks", ifNotExists: true) { t in
                t.primaryKey("id", .text)
                t.column("ownerId", .text)
                t.column("primaryAssetId", .text)
            }

            try db.create(table: "partners", ifNotExists: true) { t in
                t.column("sharedById", .text).notNull()
                t.column("sharedWithId", .text).notNull()
                t.column("inTimeline", .boolean).notNull().defaults(to: true)
                t.primaryKey(["sharedById", "sharedWithId"])
            }

            try db.create(table: "sync_checkpoints", ifNotExists: true) { t in
                t.primaryKey("entityType", .text)
                t.column("ack", .text).notNull()
                t.column("updatedAt", .double).notNull()
            }

            try db.create(table: "sync_metadata", ifNotExists: true) { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
        }

        try migrator.migrate(dbPool)
    }

    // MARK: - Batch Writes & Staleness Protection

    /// Upserts assets in a single WAL transaction, skipping stale rows when `updatedAt` is older than existing
    /// and never resurrecting deleted IDs that have a newer tombstone.
    func upsertAssets(_ incoming: [AssetRecord]) throws {
        _ = try upsertAssetsNotingChanges(incoming)
    }

    /// Like `upsertAssets`, and returns what is different now.
    func upsertAssetsNotingChanges(_ incoming: [AssetRecord]) throws -> SyncChanges {
        guard !incoming.isEmpty else { return SyncChanges() }
        return try write { db in
            var changes = SyncChanges()
            for record in incoming {
                if let tombstone = try AssetTombstoneRecord.fetchOne(db, key: record.id) {
                    if let updatedDate = MediaFormatting.parseISODate(record.updatedAt),
                       updatedDate.timeIntervalSince1970 > tombstone.deletedAt {
                        try tombstone.delete(db)
                    } else {
                        continue
                    }
                }
                let existing = try AssetRecord.fetchOne(db, key: record.id)
                if let existingUpdated = existing?.updatedAt,
                   let incomingUpdated = record.updatedAt,
                   existingUpdated > incomingUpdated {
                    continue
                }
                var merged = record
                if let existing {
                    if merged.city == nil { merged.city = existing.city }
                    if merged.state == nil { merged.state = existing.state }
                    if merged.country == nil { merged.country = existing.country }
                    if merged.latitude == nil { merged.latitude = existing.latitude }
                    if merged.longitude == nil { merged.longitude = existing.longitude }
                    if merged.cameraMake == nil { merged.cameraMake = existing.cameraMake }
                    if merged.cameraModel == nil { merged.cameraModel = existing.cameraModel }
                    if merged.lensModel == nil { merged.lensModel = existing.lensModel }
                    if merged.fNumber == nil { merged.fNumber = existing.fNumber }
                    if merged.focalLength == nil { merged.focalLength = existing.focalLength }
                    if merged.iso == nil { merged.iso = existing.iso }
                    if merged.exposureTime == nil { merged.exposureTime = existing.exposureTime }
                    if merged.fileSizeInByte == nil { merged.fileSizeInByte = existing.fileSizeInByte }
                    if merged.description == nil { merged.description = existing.description }
                    if merged.rating == nil { merged.rating = existing.rating }
                    if merged.originalFileName == nil { merged.originalFileName = existing.originalFileName }
                    if merged.width <= 4 && existing.width > 4 { merged.width = existing.width }
                    if merged.height <= 4 && existing.height > 4 { merged.height = existing.height }
                }
                try merged.save(db)
                changes.note(merged, was: existing)
            }
            return changes
        }
    }

    func applyExifUpdates(_ exifs: [SyncAssetExifV1DTO]) throws {
        guard !exifs.isEmpty else { return }
        try write { db in
            for exif in exifs {
                let rawW = exif.exifImageWidth ?? 0
                let rawH = exif.exifImageHeight ?? 0
                let swapped = AssetRecord.isQuarterTurnOrientation(exif.orientation)
                let w = swapped ? rawH : rawW
                let h = swapped ? rawW : rawH
                try db.execute(
                    sql: """
                    UPDATE assets SET
                        city = COALESCE(?, city),
                        state = COALESCE(?, state),
                        country = COALESCE(?, country),
                        latitude = COALESCE(?, latitude),
                        longitude = COALESCE(?, longitude),
                        cameraMake = COALESCE(?, cameraMake),
                        cameraModel = COALESCE(?, cameraModel),
                        lensModel = COALESCE(?, lensModel),
                        fNumber = COALESCE(?, fNumber),
                        focalLength = COALESCE(?, focalLength),
                        iso = COALESCE(?, iso),
                        exposureTime = COALESCE(?, exposureTime),
                        fileSizeInByte = COALESCE(?, fileSizeInByte),
                        description = COALESCE(?, description),
                        rating = COALESCE(?, rating),
                        width = CASE WHEN ? > 0 AND width <= 4 THEN ? ELSE width END,
                        height = CASE WHEN ? > 0 AND height <= 4 THEN ? ELSE height END
                    WHERE id = ?
                    """,
                    arguments: [
                        exif.city, exif.state, exif.country,
                        exif.latitude, exif.longitude,
                        exif.make, exif.model, exif.lensModel,
                        exif.fNumber, exif.focalLength, exif.iso, exif.exposureTime,
                        exif.fileSizeInByte, exif.description, exif.rating,
                        w, w, h, h,
                        exif.assetId
                    ]
                )
            }
        }
    }

    func deleteAssets(ids: [String], recordTombstone: Bool = true) throws {
        guard !ids.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        try write { db in
            for id in ids {
                try db.execute(sql: "DELETE FROM assets WHERE id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM album_assets WHERE assetId = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM asset_tags WHERE assetId = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM memory_assets WHERE assetId = ?", arguments: [id])
                if recordTombstone {
                    try AssetTombstoneRecord(assetId: id, deletedAt: now).save(db)
                }
            }
        }
    }

    func markAssetsTrashed(ids: [String], trashed: Bool) throws {
        guard !ids.isEmpty else { return }
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let deletedAt: String? = trashed ? MediaFormatting.isoStandard.string(from: Date()) : nil
        try write { db in
            var args: [DatabaseValueConvertible?] = [trashed, deletedAt]
            args.append(contentsOf: ids)
            try db.execute(
                sql: "UPDATE assets SET isTrashed = ?, deletedAt = ? WHERE id IN (\(placeholders))",
                arguments: StatementArguments(args)
            )
        }
    }

    func setAssetsVisibility(ids: [String], visibility: String) throws {
        guard !ids.isEmpty else { return }
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        try write { db in
            try db.execute(
                sql: "UPDATE assets SET visibility = ? WHERE id IN (\(placeholders))",
                arguments: StatementArguments([visibility] + ids)
            )
        }
    }

    func setAssetsFavorite(ids: [String], isFavorite: Bool) throws {
        guard !ids.isEmpty else { return }
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        try write { db in
            var args: [DatabaseValueConvertible?] = [isFavorite]
            args.append(contentsOf: ids)
            try db.execute(
                sql: "UPDATE assets SET isFavorite = ? WHERE id IN (\(placeholders))",
                arguments: StatementArguments(args)
            )
        }
    }

    func upsertAlbums(_ records: [AlbumRecord]) throws {
        guard !records.isEmpty else { return }
        try write { db in
            for record in records {
                try record.save(db)
            }
        }
    }

    func deleteAlbums(ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try write { db in
            for id in ids {
                try db.execute(sql: "DELETE FROM albums WHERE id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM album_assets WHERE albumId = ?", arguments: [id])
            }
        }
    }

    /// Returns the albums that gained something.
    func upsertAlbumAssets(_ pairs: [AlbumAssetRecord]) throws -> Set<String> {
        guard !pairs.isEmpty else { return [] }
        return try write { db in
            var changed: Set<String> = []
            for pair in pairs where try !pair.exists(db) {
                try pair.insert(db)
                changed.insert(pair.albumId)
            }
            return changed
        }
    }

    /// Returns the albums that lost something.
    func deleteAlbumAssets(_ pairs: [AlbumAssetRecord]) throws -> Set<String> {
        guard !pairs.isEmpty else { return [] }
        return try write { db in
            var changed: Set<String> = []
            for pair in pairs {
                try db.execute(
                    sql: "DELETE FROM album_assets WHERE albumId = ? AND assetId = ?",
                    arguments: [pair.albumId, pair.assetId]
                )
                if db.changesCount > 0 { changed.insert(pair.albumId) }
            }
            return changed
        }
    }

    func upsertPeople(_ records: [PersonRecord]) throws {
        guard !records.isEmpty else { return }
        try write { db in
            for record in records { try record.save(db) }
        }
    }

    func deletePeople(ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try write { db in
            for id in ids {
                try db.execute(sql: "DELETE FROM people WHERE id = ?", arguments: [id])
            }
        }
    }

    func upsertTags(_ records: [TagRecord]) throws {
        guard !records.isEmpty else { return }
        try write { db in
            for record in records { try record.save(db) }
        }
    }

    func upsertMemories(_ records: [MemoryRecord]) throws {
        guard !records.isEmpty else { return }
        try write { db in
            for record in records { try record.save(db) }
        }
    }

    func deleteMemories(ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try write { db in
            for id in ids {
                try db.execute(sql: "DELETE FROM memories WHERE id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM memory_assets WHERE memoryId = ?", arguments: [id])
            }
        }
    }

    func upsertMemoryAssets(_ pairs: [MemoryAssetRecord]) throws {
        guard !pairs.isEmpty else { return }
        try write { db in
            for pair in pairs { try pair.save(db) }
        }
    }

    func upsertStacks(_ records: [StackRecord]) throws {
        guard !records.isEmpty else { return }
        try write { db in
            for record in records { try record.save(db) }
        }
    }

    /// Returns the photos that were in them.
    @discardableResult
    func deleteStacks(ids: [String]) throws -> [String] {
        guard !ids.isEmpty else { return [] }
        return try write { db in
            var members: [String] = []
            for id in ids {
                members += try String.fetchAll(db, sql: "SELECT id FROM assets WHERE stackId = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM stacks WHERE id = ?", arguments: [id])
                try db.execute(sql: "UPDATE assets SET stackId = NULL WHERE stackId = ?", arguments: [id])
            }
            return members
        }
    }

    func upsertPartners(_ records: [PartnerRecord]) throws {
        guard !records.isEmpty else { return }
        try write { db in
            for record in records { try record.save(db) }
        }
    }

    /// Returns the photos that came to this month or left it.
    @discardableResult
    func replaceAssetsForMonth(monthKey: String, with records: [AssetRecord]) throws -> Set<String> {
        return try write { db in
            let incomingIds = Set(records.map(\.id))
            let existingIds = try String.fetchAll(
                db,
                sql: "SELECT id FROM assets WHERE monthKey = ? AND isTrashed = 0 AND LOWER(visibility) = 'timeline'",
                arguments: [monthKey]
            )
            let removed = existingIds.filter { !incomingIds.contains($0) }
            for id in removed {
                try db.execute(sql: "DELETE FROM assets WHERE id = ?", arguments: [id])
            }
            for record in records {
                try record.save(db)
            }
            return incomingIds.symmetricDifference(existingIds)
        }
    }

    func saveCheckpoint(entityType: String, ack: String) throws {
        try write { db in
            try SyncCheckpointRecord(entityType: entityType, ack: ack, updatedAt: Date().timeIntervalSince1970).save(db)
        }
    }

    func setMetadata(key: String, value: String) throws {
        try write { db in
            try SyncMetadataRecord(key: key, value: value).save(db)
        }
    }

    func getMetadata(key: String) throws -> String? {
        try dbPool.read { db in
            try SyncMetadataRecord.fetchOne(db, key: key)?.value
        }
    }

    func clearAllData() throws {
        try write { db in
            for table in [
                "assets", "asset_tombstones", "albums", "album_assets",
                "people", "tags", "asset_tags", "memories", "memory_assets",
                "stacks", "partners", "sync_checkpoints", "sync_metadata"
            ] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
    }

    // MARK: - Queries

    func fetchTimelineAssets(favoritesOnly: Bool = false) throws -> [AssetRecord] {
        try dbPool.read { db in
            if favoritesOnly {
                // Hidden ones are the clips of Live Photos, which can be favorites too. Immich makes no thumbnails for them
                return try AssetRecord.fetchAll(
                    db,
                    sql: """
                    SELECT * FROM assets
                    WHERE isTrashed = 0 AND isFavorite = 1 AND LOWER(visibility) NOT IN ('locked', 'hidden')
                    ORDER BY localDateTime DESC, id ASC
                    """
                )
            }
            return try AssetRecord.fetchAll(
                db,
                sql: """
                SELECT * FROM assets
                WHERE isTrashed = 0 AND LOWER(visibility) = 'timeline'
                ORDER BY localDateTime DESC, id ASC
                """
            )
        }
    }

    func fetchArchivedAssets() throws -> [AssetRecord] {
        try dbPool.read { db in
            try AssetRecord.fetchAll(
                db,
                sql: "SELECT * FROM assets WHERE isTrashed = 0 AND LOWER(visibility) = 'archive' ORDER BY localDateTime DESC, id ASC"
            )
        }
    }

    func fetchTrashedAssets() throws -> [AssetRecord] {
        try dbPool.read { db in
            try AssetRecord.fetchAll(
                db,
                sql: "SELECT * FROM assets WHERE isTrashed = 1 AND LOWER(visibility) != 'hidden' ORDER BY localDateTime DESC, id ASC"
            )
        }
    }

    func fetchMonthCounts() throws -> [String: Int] {
        try dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT monthKey, COUNT(*) AS cnt FROM assets
                WHERE isTrashed = 0 AND LOWER(visibility) = 'timeline'
                GROUP BY monthKey
                """
            )
            var counts: [String: Int] = [:]
            for row in rows {
                if let key: String = row["monthKey"], let cnt: Int = row["cnt"] {
                    counts[key] = cnt
                }
            }
            return counts
        }
    }

    func fetchStackPrimaryMap() throws -> [String: String] {
        try dbPool.read { db in
            let rows = try StackRecord.fetchAll(db)
            var map: [String: String] = [:]
            for r in rows {
                if let p = r.primaryAssetId {
                    map[r.id] = p
                }
            }
            return map
        }
    }

    /// Those of the photos that are in the database, in no particular order.
    /// What is stored now, also in the middle of a transaction.
    func stored<Record: FetchableRecord & TableRecord & Identifiable>(_ type: Record.Type, _ ids: [String]) throws -> [String: Record] where Record.ID == String {
        guard !ids.isEmpty else { return [:] }
        return try write { db in Dictionary(try Record.fetchAll(db, keys: ids).map { ($0.id, $0) }) { $1 } }
    }

    func fetchAssets(ids: Set<String>) throws -> [AssetRecord] {
        guard !ids.isEmpty else { return [] }
        return try dbPool.read { db in try AssetRecord.fetchAll(db, keys: ids) }
    }

    /// The covers of those of the stacks that have one.
    func fetchStackCovers(ids: Set<String>) throws -> [String: String] {
        guard !ids.isEmpty else { return [:] }
        return try dbPool.read { db in
            try StackRecord.fetchAll(db, keys: ids).reduce(into: [:]) { $0[$1.id] = $1.primaryAssetId }
        }
    }

    func fetchAsset(id: String) throws -> AssetRecord? {
        try dbPool.read { db in
            try AssetRecord.fetchOne(db, key: id)
        }
    }

    /// How many photos and videos the Library has.
    func mediaCounts() throws -> (photos: Int, videos: Int) {
        try dbPool.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS total, COALESCE(SUM(UPPER(type) = 'VIDEO'), 0) AS videos FROM assets
                WHERE isTrashed = 0 AND LOWER(visibility) = 'timeline'
                """)
            let total: Int = row?["total"] ?? 0, videos: Int = row?["videos"] ?? 0
            return (total - videos, videos)
        }
    }

    func fetchAssetCount() throws -> Int {
        try dbPool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE isTrashed = 0 AND LOWER(visibility) = 'timeline'") ?? 0
        }
    }

    func fetchAlbums() throws -> [AlbumRecord] {
        try dbPool.read { db in
            try AlbumRecord.fetchAll(db, sql: "SELECT * FROM albums ORDER BY name COLLATE NOCASE ASC")
        }
    }

    func fetchPeople(includeHidden: Bool = false) throws -> [PersonRecord] {
        try dbPool.read { db in
            if includeHidden {
                return try PersonRecord.fetchAll(db, sql: "SELECT * FROM people ORDER BY isFavorite DESC, name COLLATE NOCASE ASC")
            }
            return try PersonRecord.fetchAll(db, sql: "SELECT * FROM people WHERE isHidden = 0 ORDER BY isFavorite DESC, name COLLATE NOCASE ASC")
        }
    }
}
