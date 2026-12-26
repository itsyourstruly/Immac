import Foundation
import GRDB

/// A folder or file in Finder, as it was last told to macOS.
struct FinderEntry: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "entries"

    var id: String
    var parent: String
    var name: String
    var isFolder: Bool
    /// The name in Immich. `name` can differ from it, because a folder can't hold two files with the same name.
    var original: String
    var assetId: String?
    var size: Int64?
    var created: Date?
    var modified: Date?
    /// Changes when the file itself does.
    var content: String
    /// Goes up with every change, and tells what macOS hasn't heard of yet.
    var revision: Int64 = 0
    /// Kept for a while after something is gone, so that macOS can be told.
    var goneSince: Date?
    /// When it was uploaded from here. A list asked for before that doesn't know about it.
    var addedHere: Date?
    /// Off in albums that others share only for looking.
    var canRemove = true
    /// The month of a photo when months have no folders. Those lists are still brought up to date month by month.
    var month: String?
    /// Finds taken names in such a list without reading all of it.
    var nameKey: String?

    /// Immich keeps the edit apart from the file. See `FinderCatalog.content(of:)`.
    var isEdited: Bool { !isFolder && content.contains("|") }

    func isSame(as other: FinderEntry) -> Bool {
        name == other.name && original == other.original && size == other.size && content == other.content && canRemove == other.canRemove && month == other.month
            && Self.isSame(created, other.created) && Self.isSame(modified, other.modified)
    }

    /// Dates lose a little in the database.
    private static func isSame(_ a: Date?, _ b: Date?) -> Bool {
        abs((a?.timeIntervalSince1970 ?? 0) - (b?.timeIntervalSince1970 ?? 0)) < 0.01
    }
}

/// The folders that were opened so far, with what they held. Answers macOS without asking the server again,
/// and by comparing tells what is different later.
struct FinderStore: Sendable {
    enum Folder {
        static let root = "root", library = "library", albums = "albums", favorites = "favorites"
        static func year(_ year: String) -> String { "year:\(year)" }
        static func month(_ month: String) -> String { "month:\(month)" }
        static func album(_ id: String) -> String { "album:\(id)" }

        /// Notes what is known about a month while it has no folder of its own. macOS never sees this one.
        static func part(_ month: String) -> String { "part:\(month)" }

        static func part(in id: String) -> String? { id.hasPrefix("part:") ? String(id.dropFirst(5)) : nil }
        static func year(in id: String) -> String? { id.hasPrefix("year:") ? String(id.dropFirst(5)) : nil }
        static func month(in id: String) -> String? { id.hasPrefix("month:") ? String(id.dropFirst(6)) : nil }
        static func album(in id: String) -> String? { id.hasPrefix("album:") ? String(id.dropFirst(6)) : nil }
        /// Whether it is one of the year and month folders in Library.
        static func isDated(_ id: String) -> Bool { year(in: id) != nil || month(in: id) != nil }
        static func file(_ assetId: String, in folder: String) -> String { "\(folder)|\(assetId)" }
    }

    private static let keptForDays = 30.0
    private let database: DatabaseQueue

    init(at url: URL) throws {
        var config = Configuration()
        config.busyMode = .timeout(5)
        config.prepareDatabase { db in
            // The lists are small, and little memory matters more here than speed
            try db.execute(sql: "PRAGMA cache_size = -512")
        }
        database = try DatabaseQueue(path: url.path, configuration: config)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "entries") { t in
                t.primaryKey("id", .text)
                t.column("parent", .text).notNull().indexed()
                t.column("name", .text).notNull()
                t.column("isFolder", .boolean).notNull()
                t.column("original", .text).notNull()
                t.column("assetId", .text).indexed()
                t.column("size", .integer)
                t.column("created", .datetime)
                t.column("modified", .datetime)
                t.column("content", .text).notNull()
                t.column("revision", .integer).notNull().indexed()
                t.column("goneSince", .datetime)
                t.column("addedHere", .datetime)
            }
            // Only folders that were opened are listed here
            try db.create(table: "folders") { t in
                t.primaryKey("id", .text)
                t.column("signature", .text).notNull()
                t.column("checkedAt", .datetime).notNull()
            }
            try db.create(table: "notes") { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
            for (id, name) in [(Folder.library, "Library"), (Folder.albums, "Albums"), (Folder.favorites, "Favorites")] {
                // Not with `FinderEntry`, which has columns that are added later
                try db.execute(
                    sql: "INSERT INTO entries (id, parent, name, isFolder, original, content, revision) VALUES (?, ?, ?, 1, ?, '', 1)",
                    arguments: [id, Folder.root, name, name]
                )
            }
        }
        migrator.registerMigration("v2") { db in
            try db.alter(table: "entries") { t in t.add(column: "canRemove", .boolean).notNull().defaults(to: true) }
            // Edited files as they were downloaded, by checksum, which Immich itself doesn't know
            try db.create(table: "edited") { t in
                t.primaryKey("checksum", .text)
                t.column("assetId", .text).notNull()
            }
            // Fetches everything again, to find edited photos
            try db.execute(sql: "UPDATE folders SET signature = 'old', checkedAt = ?", arguments: [Date(timeIntervalSince1970: 0)])
        }
        // What may be done with a file is told differently
        migrator.registerMigration("v3") { try Self.touchAll($0) }
        migrator.registerMigration("v4") { db in
            try db.alter(table: "entries") { t in
                t.add(column: "month", .text)
                t.add(column: "nameKey", .text)
            }
            try db.execute(sql: "CREATE INDEX entries_on_month ON entries (month) WHERE month IS NOT NULL")
            try db.execute(sql: "CREATE INDEX entries_on_nameKey ON entries (nameKey) WHERE nameKey IS NOT NULL")
        }
        // Year and month folders take new files
        migrator.registerMigration("v5") { try Self.touchAll($0) }
        try migrator.migrate(database)
    }

    // MARK: Reading

    func entry(_ id: String) throws -> FinderEntry? {
        try database.read { db in try FinderEntry.fetchOne(db, sql: "SELECT * FROM entries WHERE id = ? AND goneSince IS NULL", arguments: [id]) }
    }

    func entry(named name: String, in parent: String) throws -> FinderEntry? {
        try database.read { db in
            try FinderEntry.fetchOne(db, sql: "SELECT * FROM entries WHERE parent = ? AND name = ? AND goneSince IS NULL", arguments: [parent, name])
        }
    }

    func entries(in parent: String) throws -> [FinderEntry] {
        try database.read { db in
            try FinderEntry.fetchAll(db, sql: "SELECT * FROM entries WHERE parent = ? AND goneSince IS NULL ORDER BY name, id", arguments: [parent])
        }
    }

    /// The next entries of a folder, or of everything, in the order they came in. What is added meanwhile comes last.
    func entries(in parent: String?, after position: Int64, limit: Int) throws -> (entries: [FinderEntry], position: Int64) {
        try database.read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT rowid AS position, * FROM entries WHERE \(parent == nil ? "" : "parent = ? AND ")rowid > ? AND goneSince IS NULL ORDER BY rowid LIMIT ?",
                arguments: parent.map { [$0, position, limit] } ?? [position, limit]
            )
            return (try rows.map(FinderEntry.init(row:)), rows.last?["position"] ?? position)
        }
    }

    func close() throws { try database.close() }

    func entries(ofAssets ids: Set<String>) throws -> [FinderEntry] {
        try database.read { db in
            var found: [FinderEntry] = []
            for id in ids {
                found += try FinderEntry.fetchAll(db, sql: "SELECT * FROM entries WHERE assetId = ? AND goneSince IS NULL", arguments: [id])
            }
            return found
        }
    }

    struct Changes {
        var updated: [FinderEntry]
        var gone: [String]
        var revision: Int64
        var hasMore: Bool
    }

    /// `nil` when that was too long ago to know everything that is gone since.
    func changes(since revision: Int64, in parent: String? = nil, limit: Int) throws -> Changes? {
        try database.read { db in
            let current = try Self.revision(db)
            guard revision >= (try Self.note("forgotten", db).flatMap(Int64.init) ?? 0), revision <= current else { return nil }
            var rows = try FinderEntry.fetchAll(
                db, sql: "SELECT * FROM entries WHERE revision > ? AND (? IS NULL OR parent = ?) ORDER BY revision LIMIT ?",
                arguments: [revision, parent, parent, limit + 1]
            )
            let hasMore = rows.count > limit
            if hasMore { rows.removeLast() }
            return Changes(
                updated: rows.filter { $0.goneSince == nil }, gone: rows.filter { $0.goneSince != nil }.map(\.id),
                revision: hasMore ? rows.last!.revision : current, hasMore: hasMore
            )
        }
    }

    func revision() throws -> Int64 { try database.read(Self.revision) }

    private static func revision(_ db: Database) throws -> Int64 { try note("revision", db).flatMap(Int64.init) ?? 1 }

    func openedFolders() throws -> [String: String] {
        try database.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id, signature FROM folders").map { ($0["id"], $0["signature"]) })
        }
    }

    func checkedAt(_ folder: String) throws -> Date? {
        try database.read { db in try Date.fetchOne(db, sql: "SELECT checkedAt FROM folders WHERE id = ?", arguments: [folder]) }
    }

    func note(_ key: String) throws -> String? { try database.read { db in try Self.note(key, db) } }

    func setNote(_ key: String, _ value: String) throws { try database.write { db in try Self.setNote(key, value, db) } }

    private static func note(_ key: String, _ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM notes WHERE key = ?", arguments: [key])
    }

    private static func setNote(_ key: String, _ value: String, _ db: Database) throws {
        try db.execute(sql: "INSERT INTO notes (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value", arguments: [key, value])
    }

    // MARK: Writing

    /// Makes a folder hold exactly these entries. Only what is different counts as a change.
    func replace(_ folder: String, with entries: [FinderEntry], signature: String, askedAt: Date) throws {
        try database.write { db in
            var revision = try Self.revision(db)
            let known = try FinderEntry.fetchAll(db, sql: "SELECT * FROM entries WHERE parent = ? AND goneSince IS NULL", arguments: [folder])
            let listed = Set(entries.map(\.id))
            var kept: [FinderEntry] = []
            for entry in known where !listed.contains(entry.id) {
                if let added = entry.addedHere, added > askedAt { kept.append(entry) } else { try Self.remove(entry, &revision, db) }
            }
            let knownById = Dictionary(uniqueKeysWithValues: known.map { ($0.id, $0) })
            var names = FinderNames(taken: kept.map(\.name))
            // Those that are there already keep their names, whatever joins them
            let isKnown = { (entry: FinderEntry) in knownById[entry.id]?.original == entry.original }
            for entry in entries.filter(isKnown) + entries.filter({ !isKnown($0) }) {
                var entry = entry
                entry.name = names.take(entry.original, preferring: isKnown(entry) ? knownById[entry.id]?.name : nil)
                try Self.save(entry, was: knownById[entry.id], &revision, db)
            }
            try Self.setOpened(folder, signature: signature, at: askedAt, db)
            try Self.setNote("revision", String(revision), db)
        }
    }

    /// Makes Library or a year hold exactly these photos of a month. `numbers` remembers how far names were counted up,
    /// to find free ones sooner.
    func replace(month: String, with entries: [FinderEntry], signature: String, askedAt: Date, numbers: inout [String: Int]) throws {
        try database.write { db in
            var revision = try Self.revision(db)
            let known = try FinderEntry.fetchAll(db, sql: "SELECT * FROM entries WHERE month = ? AND goneSince IS NULL", arguments: [month])
            let listed = Set(entries.map(\.id))
            for entry in known where !listed.contains(entry.id) && (entry.addedHere ?? .distantPast) <= askedAt { try Self.remove(entry, &revision, db) }
            let knownById = Dictionary(uniqueKeysWithValues: known.map { ($0.id, $0) })
            for entry in entries {
                // It may have been in another month
                let old = try knownById[entry.id] ?? FinderEntry.fetchOne(db, sql: "SELECT * FROM entries WHERE id = ? AND goneSince IS NULL", arguments: [entry.id])
                var entry = entry
                entry.name = if let old, old.original == entry.original { old.name } else { try Self.freeName(for: entry, &numbers, db) }
                try Self.save(entry, was: old, &revision, db)
            }
            try Self.setOpened(Folder.part(month), signature: signature, at: askedAt, db)
            try Self.setNote("revision", String(revision), db)
        }
    }

    private static func freeName(for entry: FinderEntry, _ numbers: inout [String: Int], _ db: Database) throws -> String {
        let clean = FinderNames.clean(entry.original), key = FinderNames.key(clean)
        var number = numbers[key] ?? 1
        while true {
            let name = FinderNames.numbered(clean, number)
            let isTaken = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM entries WHERE nameKey = ? AND parent = ? AND id != ? AND goneSince IS NULL)",
                arguments: [FinderNames.key(name), entry.parent, entry.id]
            )
            if isTaken != true {
                if number > 1 { numbers[key] = number }
                return name
            }
            number += 1
        }
    }

    func setOpened(_ folder: String, signature: String = "", at date: Date) throws {
        try database.write { db in try Self.setOpened(folder, signature: signature, at: date, db) }
    }

    private static func setOpened(_ folder: String, signature: String, at date: Date, _ db: Database) throws {
        try db.execute(
            sql: "INSERT INTO folders (id, signature, checkedAt) VALUES (?, ?, ?) ON CONFLICT (id) DO UPDATE SET signature = excluded.signature, checkedAt = excluded.checkedAt",
            arguments: [folder, signature, date]
        )
    }

    /// Empties Library, to fill it again with other folders. What was opened stays so,
    /// because macOS may keep a folder that is back at once, and then doesn't ask what is in it.
    func clearLibrary() throws {
        try database.write { db in
            try db.execute(
                sql: "UPDATE entries SET goneSince = ?, revision = rowid + ? WHERE goneSince IS NULL AND (parent = ? OR parent LIKE 'year:%' OR parent LIKE 'month:%')",
                arguments: [Date(), try Self.revision(db), Folder.library]
            )
            if let last = try Int64.fetchOne(db, sql: "SELECT MAX(revision) FROM entries") { try Self.setNote("revision", String(last), db) }
            try db.execute(sql: "DELETE FROM folders WHERE id LIKE 'part:%'")
            try db.execute(
                sql: "UPDATE folders SET signature = 'old', checkedAt = ? WHERE id = ? OR id LIKE 'year:%' OR id LIKE 'month:%'",
                arguments: [Date(timeIntervalSince1970: 0), Folder.library]
            )
        }
    }

    /// Adds something uploaded here, with the folders it needs, and returns it with the name it got.
    func add(_ entry: FinderEntry, in folders: [FinderEntry]) throws -> FinderEntry {
        try database.write { db in
            var revision = try Self.revision(db)
            for folder in folders where try FinderEntry.fetchOne(db, sql: "SELECT * FROM entries WHERE id = ? AND goneSince IS NULL", arguments: [folder.id]) == nil {
                try Self.save(folder, was: nil, &revision, db)
            }
            let known = try FinderEntry.fetchOne(db, sql: "SELECT * FROM entries WHERE id = ? AND goneSince IS NULL", arguments: [entry.id])
            var entry = entry
            if entry.month != nil {
                var numbers: [String: Int] = [:]
                entry.name = if let known, known.original == entry.original { known.name } else { try Self.freeName(for: entry, &numbers, db) }
            } else {
                let others = try String.fetchAll(db, sql: "SELECT name FROM entries WHERE parent = ? AND id != ? AND goneSince IS NULL", arguments: [entry.parent, entry.id])
                var names = FinderNames(taken: others)
                entry.name = names.take(entry.original, preferring: known?.name)
            }
            entry.addedHere = Date()
            let saved = try Self.save(entry, was: known, &revision, db)
            // Follows the folders from here on, as Immich may find another date in the file and move it
            for folder in [entry.month.map(Folder.part) ?? entry.parent] + folders.map(\.id) {
                try db.execute(sql: "INSERT OR IGNORE INTO folders (id, signature, checkedAt) VALUES (?, 'added', ?)", arguments: [folder, Date(timeIntervalSince1970: 0)])
            }
            try Self.setNote("revision", String(revision), db)
            return saved
        }
    }

    /// Tells macOS about everything again, after what may be done with it changed.
    func touchAll() throws {
        try database.write { try Self.touchAll($0) }
    }

    private static func touchAll(_ db: Database) throws {
        try db.execute(sql: "UPDATE entries SET revision = rowid + ? WHERE goneSince IS NULL", arguments: [try revision(db)])
        if let last = try Int64.fetchOne(db, sql: "SELECT MAX(revision) FROM entries") { try setNote("revision", String(last), db) }
    }

    /// Takes out what was deleted here.
    func remove(_ entries: [FinderEntry]) throws {
        try database.write { db in
            var revision = try Self.revision(db)
            for entry in entries { try Self.remove(entry, &revision, db) }
            try Self.setNote("revision", String(revision), db)
        }
    }

    func noteEdited(_ checksum: String, assetId: String) throws {
        try database.write { db in try db.execute(sql: "INSERT OR REPLACE INTO edited (checksum, assetId) VALUES (?, ?)", arguments: [checksum, assetId]) }
    }

    func asset(editedAs checksum: String) throws -> String? {
        try database.read { db in try String.fetchOne(db, sql: "SELECT assetId FROM edited WHERE checksum = ?", arguments: [checksum]) }
    }

    /// Forgets what is long gone. macOS has heard of it by then, or lists everything again.
    func tidy(now: Date = Date()) throws {
        try database.write { db in
            let limit = now.addingTimeInterval(-Self.keptForDays * 86400)
            guard let last = try Int64.fetchOne(db, sql: "SELECT MAX(revision) FROM entries WHERE goneSince < ?", arguments: [limit]) else { return }
            try db.execute(sql: "DELETE FROM entries WHERE goneSince < ?", arguments: [limit])
            try Self.setNote("forgotten", String(last), db)
        }
    }

    @discardableResult
    private static func save(_ entry: FinderEntry, was known: FinderEntry?, _ revision: inout Int64, _ db: Database) throws -> FinderEntry {
        if let known, known.isSame(as: entry) { return known }
        revision += 1
        var entry = entry
        entry.revision = revision
        if entry.month != nil { entry.nameKey = FinderNames.key(entry.name) }
        try entry.save(db)
        return entry
    }

    private static func remove(_ entry: FinderEntry, _ revision: inout Int64, _ db: Database) throws {
        if entry.isFolder {
            for child in try FinderEntry.fetchAll(db, sql: "SELECT * FROM entries WHERE parent = ? AND goneSince IS NULL", arguments: [entry.id]) {
                try remove(child, &revision, db)
            }
            try db.execute(sql: "DELETE FROM folders WHERE id = ?", arguments: [entry.id])
            if let year = Folder.year(in: entry.id) { try db.execute(sql: "DELETE FROM folders WHERE id LIKE ?", arguments: [Folder.part(year) + "-%"]) }
        }
        revision += 1
        var entry = entry
        entry.revision = revision
        entry.goneSince = Date()
        try entry.update(db)
    }
}

/// Gives the files of a folder names that work on disk and are all different, the way Finder numbers copies.
struct FinderNames {
    private var taken: Set<String>

    init(taken: [String] = []) { self.taken = Set(taken.map(Self.key)) }

    mutating func take(_ original: String, preferring known: String? = nil) -> String {
        if let known, taken.insert(Self.key(known)).inserted { return known }
        let clean = Self.clean(original)
        var number = 1
        while !taken.insert(Self.key(Self.numbered(clean, number))).inserted { number += 1 }
        return Self.numbered(clean, number)
    }

    static func numbered(_ clean: String, _ number: Int) -> String {
        guard number > 1 else { return clean }
        let base = (clean as NSString).deletingPathExtension, format = (clean as NSString).pathExtension
        return format.isEmpty ? "\(clean) \(number)" : "\(base) \(number).\(format)"
    }

    /// Upper and lower case are the same to most disks.
    static func key(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }

    static func clean(_ original: String) -> String {
        // Finder shows a colon on disk as a slash
        var name = original.replacingOccurrences(of: "/", with: ":")
        name = String(String.UnicodeScalarView(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix(".") { name = "_" + name.dropFirst() }
        if name.isEmpty { name = "Untitled" }
        // Disks allow 255 bytes, and a number may follow
        let format = (name as NSString).pathExtension
        var base = format.isEmpty || format.utf8.count > 20 ? name : (name as NSString).deletingPathExtension
        let ending = base == name ? "" : ".\(format)"
        guard base.utf8.count + ending.utf8.count > 240 else { return name }
        while base.utf8.count + ending.utf8.count > 240 { base.removeLast() }
        return base + ending
    }
}
