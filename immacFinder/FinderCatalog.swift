import CryptoKit
import FileProvider
import Foundation
import UniformTypeIdentifiers

/// Fetches the library for Finder, folder by folder. Nothing is asked for before someone opens a folder,
/// and later only folders that were opened are kept up to date.
actor FinderCatalog {
    private typealias Folder = FinderStore.Folder

    let api: ImmichAPIClient
    let store: FinderStore
    private(set) var account: FinderAccount?
    private var loads: [String: Task<Void, any Error>] = [:]
    private var sweep: Task<Void, any Error>?
    private var sweptAt: Date?
    private var listings: [String: Task<Void, any Error>] = [:]
    private var folders: FinderFolders { account?.abilities.folders ?? .months }

    /// Opening the same folder again within this time shows what is known.
    private static let freshTime: TimeInterval = 15
    private static let monthNames = [
        "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"
    ]

    init(store: FinderStore, account: FinderAccount?) {
        self.store = store
        self.account = account
        api = ImmichAPIClient(credentials: account?.credentials)
    }

    func setAccount(_ account: FinderAccount?) async {
        self.account = account
        await api.setCredentials(account?.credentials)
    }

    /// Changes how Library is sorted. What is on its way for the old folders must not arrive afterwards.
    func setAccount(_ account: FinderAccount, clearingLibrary: Bool) async throws {
        if clearingLibrary {
            let running = Array(loads.values) + Array(listings.values) + [sweep].compactMap { $0 }
            for task in running { task.cancel() }
            for task in running { _ = await task.result }
        }
        await setAccount(account)
        if clearingLibrary {
            try store.clearLibrary()
            // Fills it again right away, for those who are looking at it
            sweptAt = nil
        }
    }

    // MARK: Opening folders

    /// Brings one folder up to date, for someone who is looking at it.
    func load(_ folder: String) async throws { try await startLoading(folder)?.value }

    /// Returns `nil` when the folder was just loaded.
    func startLoading(_ folder: String) throws -> Task<Void, any Error>? {
        guard account != nil else { throw ImmichAPIError.missingCredentials }
        if folder == Folder.root { return nil }
        if let running = loads[folder] { return running }
        if let checked = try store.checkedAt(folder), abs(checked.timeIntervalSinceNow) < Self.freshTime { return nil }
        let task = Task {
            defer { loads[folder] = nil }
            try await fetch(folder)
        }
        loads[folder] = task
        return task
    }

    func isLoading(_ folder: String) -> Bool { loads[folder] != nil }

    /// Whether a folder can grow while it is loading.
    func loadsInParts(_ folder: String) -> Bool { folders != .months && account?.abilities.listsPhotos(in: folder) == true }

    private func fetch(_ folder: String) async throws {
        let askedAt = Date()
        switch folder {
        case Folder.albums:
            try save(albums: try await fetchAlbums(), askedAt: askedAt)
        case _ where loadsInParts(folder):
            try await list(folder)
        case Folder.library:
            try save(months: try await fetchMonths(), askedAt: askedAt)
        case _ where folder.hasPrefix("year:"):
            try save(months: try await fetchMonths(), opening: folder, askedAt: askedAt)
        case Folder.favorites:
            let buckets = try await api.fetchTimelineBuckets(size: "MONTH", isFavorite: true, isTrashed: false)
            let ids = try await members(of: buckets) { [api] in
                try await api.fetchTimelineBucket(timeBucket: $0, size: "MONTH", isFavorite: true, isTrashed: false)
            }
            let assets = try await details(of: ids, MetadataSearchRequest(isFavorite: true))
            try await save(assets, in: folder, signature: Self.signature(of: buckets), askedAt: askedAt)
        default:
            if let month = Folder.month(in: folder) {
                let buckets = try await fetchMonths().filter { MediaFormatting.monthKey(from: $0.timeBucket) == month }
                try await fetchMonth(month, buckets: buckets, askedAt: askedAt)
            } else if let id = Folder.album(in: folder) {
                let album: AlbumDTO
                // Immich's answer for an album that is gone or no longer shared
                do { album = try await api.fetchAlbum(id: id) } catch ImmichAPIError.httpError(400, let message) { throw ImmichAPIError.notFound(message) }
                try await fetchAlbum(album, askedAt: askedAt)
            } else {
                throw ImmichAPIError.notFound("")
            }
        }
    }

    private func fetchMonths() async throws -> [TimelineBucketInfoDTO] {
        try await api.fetchTimelineBuckets(size: "MONTH", isTrashed: false, visibility: "timeline")
    }

    /// Immich v2 lists the albums of others only when asked for shared ones. Later versions list all of them either way.
    private func fetchAlbums() async throws -> [AlbumDTO] {
        var seen = Set<String>()
        return (try await api.fetchAlbums() + api.fetchAlbums(shared: true)).filter { seen.insert($0.id).inserted }
    }

    /// Fills Library or a year without folders for months, the newest months first. Only months that aren't as they were
    /// are asked for, so going on after an interruption doesn't start over.
    private func list(_ folder: String, outdated: Set<String> = []) async throws {
        while let running = listings[folder] { _ = await running.result }
        try Task.checkCancellation()
        let task = Task {
            defer { listings[folder] = nil }
            try await listMonths(in: folder, outdated)
        }
        listings[folder] = task
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func listMonths(in list: String, _ outdated: Set<String>) async throws {
        let askedAt = Date()
        var months = Dictionary(grouping: try await fetchMonths().filter { $0.count > 0 }) { MediaFormatting.monthKey(from: $0.timeBucket) }
        let year = Folder.year(in: list) ?? ""
        months = months.filter { $0.key != "0000-00" && $0.key.hasPrefix(year) }
        var known: [String: String] = [:], numbers: [String: Int] = [:]
        for (folder, signature) in try store.openedFolders() {
            guard let month = Folder.part(in: folder), month.hasPrefix(year) else { continue }
            known[month] = signature
            // An empty signature marks a month that was emptied before
            if months[month] == nil, signature != "" { try store.replace(month: month, with: [], signature: "", askedAt: askedAt, numbers: &numbers) }
        }
        let todo = months.filter { outdated.contains(Folder.part($0.key)) || known[$0.key] != Self.signature(of: $0.value) }.sorted { $0.key > $1.key }
        try await withThrowingTaskGroup(of: (String, String, [AssetResponseDTO], Date).self) { group in
            var rest = todo.makeIterator()
            func askNext() {
                guard let (month, buckets) = rest.next() else { return }
                group.addTask { [self] in
                    let askedAt = Date()
                    return (month, Self.signature(of: buckets), try await assets(of: month, buckets), askedAt)
                }
            }
            for _ in 0..<3 { askNext() }
            while let (month, signature, assets, askedAt) = try await group.next() {
                askNext()
                let edited = assets.contains { $0.isEdited == true }
                    ? Dictionary(uniqueKeysWithValues: try store.entries(ofAssets: Set(assets.filter { $0.isEdited == true }.map(\.id))).map { ($0.id, $0) }) : [:]
                var entries: [FinderEntry] = []
                for asset in assets {
                    var entry = await entry(for: asset, in: list, known: edited[Folder.file(asset.id, in: list)])
                    entry.month = month
                    entries.append(entry)
                }
                try Task.checkCancellation()
                try store.replace(month: month, with: entries, signature: signature, askedAt: askedAt, numbers: &numbers)
            }
        }
        try store.setOpened(list, at: askedAt)
    }

    private func fetchMonth(_ month: String, buckets: [TimelineBucketInfoDTO], askedAt: Date) async throws {
        try await save(try await assets(of: month, buckets), in: Folder.month(month), signature: Self.signature(of: buckets), askedAt: askedAt)
    }

    private func assets(of month: String, _ buckets: [TimelineBucketInfoDTO]) async throws -> [AssetResponseDTO] {
        let ids = try await members(of: buckets) { [api] in
            try await api.fetchTimelineBucket(timeBucket: $0, size: "MONTH", isTrashed: false, visibility: "timeline")
        }
        // Months go by the time where a photo was taken, but the search by the time in Greenwich
        var request = MetadataSearchRequest(visibility: "timeline")
        if let start = MediaFormatting.parseISODate("\(month)-01T00:00:00Z") {
            request.takenAfter = MediaFormatting.isoStandard.string(from: start.addingTimeInterval(-86400))
            request.takenBefore = MediaFormatting.isoStandard.string(from: start.addingTimeInterval(32 * 86400))
        }
        return try await details(of: ids, request).sorted(by: Self.isOlder)
    }

    private func fetchAlbum(_ album: AlbumDTO, askedAt: Date) async throws {
        let ids = try await members(of: try await api.fetchTimelineBuckets(size: "MONTH", albumId: album.id)) { [api] in
            try await api.fetchTimelineBucket(timeBucket: $0, size: "MONTH", albumId: album.id)
        }
        let assets = try await details(of: ids, MetadataSearchRequest(albumIds: [album.id]))
        try await save(assets, canRemove: canChange(album), in: Folder.album(album.id), signature: Self.signature(of: album), askedAt: askedAt)
    }

    private func members(
        of buckets: [TimelineBucketInfoDTO], _ fetch: @escaping @Sendable (String) async throws -> TimelineBucketPayload
    ) async throws -> [String] {
        try await withThrowingTaskGroup(of: [String].self) { group in
            var ids: [String] = []
            var rest = buckets.map(\.timeBucket).makeIterator()
            func askNext() {
                guard let bucket = rest.next() else { return }
                group.addTask { try await fetch(bucket).normalizedAssets(timeBucket: bucket).map(\.id) }
            }
            for _ in 0..<4 { askNext() }
            while let found = try await group.next() {
                ids += found
                askNext()
            }
            return ids
        }
    }

    /// Lists only name the photos by id. A search brings file names and sizes for up to 1000 at once,
    /// and what it leaves out, such as other people's photos on older servers, is asked for one by one.
    private func details(of ids: [String], _ request: MetadataSearchRequest) async throws -> [AssetResponseDTO] {
        guard !ids.isEmpty else { return [] }
        let wanted = Set(ids)
        var found: [String: AssetResponseDTO] = [:]
        var request = request
        request.size = 1000
        // A server that ignores a filter would list the whole library
        let mostPages = wanted.count / request.size + 3
        while request.page <= mostPages, found.count < wanted.count {
            let answer = try await api.searchMetadata(request).assets
            for asset in answer.items where wanted.contains(asset.id) { found[asset.id] = asset }
            guard answer.nextPage != nil else { break }
            request.page += 1
        }
        let api = api
        try await withThrowingTaskGroup(of: AssetResponseDTO?.self) { group in
            var missing = wanted.subtracting(found.keys).makeIterator()
            func askNext() {
                guard let id = missing.next() else { return }
                group.addTask {
                    do { return try await api.fetchAsset(id: id) } catch ImmichAPIError.notFound, ImmichAPIError.forbidden { return nil }
                    // Immich answers this for a photo that is gone or not allowed
                    catch ImmichAPIError.httpError(400, _) { return nil }
                }
            }
            for _ in 0..<4 { askNext() }
            while let asset = try await group.next() {
                if let asset { found[asset.id] = asset }
                askNext()
            }
        }
        return found.values.filter { $0.isTrashed != true && $0.visibility?.lowercased() != "locked" }
    }

    // MARK: Saving

    private func save(months buckets: [TimelineBucketInfoDTO], opening folder: String? = nil, askedAt: Date) throws {
        let months = Set(buckets.filter { $0.count > 0 }.map { MediaFormatting.monthKey(from: $0.timeBucket) }).subtracting(["0000-00"])
        let years = Dictionary(grouping: months) { String($0.prefix(4)) }
        try store.replace(Folder.library, with: years.keys.sorted().map(Self.yearEntry), signature: "", askedAt: askedAt)
        let opened = try store.openedFolders()
        guard folders == .months else { return }
        for (year, months) in years where opened[Folder.year(year)] != nil || Folder.year(year) == folder {
            try store.replace(Folder.year(year), with: months.sorted().map(Self.monthEntry), signature: "", askedAt: askedAt)
        }
    }

    private func save(albums: [AlbumDTO], askedAt: Date) throws {
        let entries = albums.sorted { ($0.createdAt ?? "", $0.id) < ($1.createdAt ?? "", $1.id) }.map { album in
            FinderEntry(
                id: Folder.album(album.id), parent: Folder.albums, name: "", isFolder: true, original: album.albumName,
                created: MediaFormatting.parseISODate(album.createdAt), content: canAdd(to: album) ? "add" : "",
                canRemove: canChange(album)
            )
        }
        try store.replace(Folder.albums, with: entries, signature: "", askedAt: askedAt)
    }

    private func save(_ assets: [AssetResponseDTO], canRemove: Bool = true, in folder: String, signature: String, askedAt: Date) async throws {
        let known = Dictionary(uniqueKeysWithValues: try store.entries(in: folder).map { ($0.id, $0) })
        var entries: [FinderEntry] = []
        for asset in assets.sorted(by: Self.isOlder) {
            var entry = await entry(for: asset, in: folder, known: known[FinderStore.Folder.file(asset.id, in: folder)])
            entry.canRemove = canRemove
            entries.append(entry)
        }
        try store.replace(folder, with: entries, signature: signature, askedAt: askedAt)
    }

    private static func isOlder(_ a: AssetResponseDTO, _ b: AssetResponseDTO) -> Bool { (a.fileCreatedAt ?? "", a.id) < (b.fileCreatedAt ?? "", b.id) }

    private func canAdd(to album: AlbumDTO) -> Bool {
        guard let account, account.abilities.canUpload, account.abilities.canAddToAlbums else { return false }
        return canChange(album)
    }

    private func canChange(_ album: AlbumDTO) -> Bool {
        // Without knowing who is signed in, the server decides
        guard let userId = account?.credentials.userId else { return true }
        return ["owner", "editor"].contains(album.role(for: userId))
    }

    /// An edited photo can be another format and size than its original, which only the server knows.
    private func entry(for asset: AssetResponseDTO, in folder: String, known: FinderEntry?) async -> FinderEntry {
        var entry = Self.entry(for: asset, in: folder)
        guard entry.isEdited else { return entry }
        if let known, known.content == entry.content {
            entry.original = known.original
            entry.size = known.size
        } else {
            let file = try? await api.editedFile(assetId: asset.id)
            entry.size = file?.size
            if let format = file?.format, format.lowercased() != (entry.original as NSString).pathExtension.lowercased() {
                entry.original = "\((entry.original as NSString).deletingPathExtension).\(format)"
            }
        }
        return entry
    }

    /// Stands for what the file holds. An edit leaves the checksum as it was, but gives the photo a new preview.
    private static func content(of asset: AssetResponseDTO) -> String {
        let original = asset.checksum ?? asset.id
        return asset.isEdited == true ? "\(original)|\(asset.thumbhash ?? "")" : original
    }

    private static func yearEntry(_ year: String) -> FinderEntry {
        FinderEntry(id: Folder.year(year), parent: Folder.library, name: "", isFolder: true, original: year, content: "")
    }

    private static func monthEntry(_ month: String) -> FinderEntry {
        let number = Int(month.suffix(2)) ?? 0
        let title = (1...12).contains(number) ? "\(month.suffix(2)) \(monthNames[number - 1])" : month
        return FinderEntry(id: Folder.month(month), parent: Folder.year(String(month.prefix(4))), name: "", isFolder: true, original: title, content: "")
    }

    private static func entry(for asset: AssetResponseDTO, in folder: String) -> FinderEntry {
        FinderEntry(
            id: Folder.file(asset.id, in: folder), parent: folder, name: "", isFolder: false,
            original: asset.originalFileName ?? "\(asset.id).\(asset.type == .video ? "mp4" : "jpg")",
            assetId: asset.id, size: asset.exifInfo?.fileSizeInByte,
            created: MediaFormatting.parseISODate(asset.fileCreatedAt), modified: MediaFormatting.parseISODate(asset.fileModifiedAt),
            content: content(of: asset)
        )
    }

    private static func signature(of buckets: [TimelineBucketInfoDTO]) -> String {
        let text = buckets.map { "\($0.timeBucket)=\($0.count)" }.sorted().joined(separator: ",")
        return Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func signature(of album: AlbumDTO) -> String {
        "\(album.assetCount ?? 0)|\(album.updatedAt ?? "")|\(album.lastModifiedAssetTimestamp ?? "")"
    }

    // MARK: Following changes

    /// Finds out what is different in the opened folders. When nothing is, this takes a few small requests.
    /// Returns `nil` when the last look was within `pause`.
    func followChanges(after pause: TimeInterval) -> Task<Void, any Error>? {
        if let sweep { return sweep }
        guard isDue(after: pause) else { return nil }
        let task = Task {
            defer { sweep = nil }
            guard account != nil else { throw ImmichAPIError.missingCredentials }
            try await lookForChanges()
        }
        sweep = task
        return task
    }

    var isLooking: Bool { sweep != nil }

    /// Whether the last look was long enough ago to look again just because Finder is being used.
    func isDue(after pause: TimeInterval) -> Bool { sweep == nil && abs(sweptAt?.timeIntervalSinceNow ?? .infinity) > pause }

    private func lookForChanges() async throws {
        let start = Date()
        let opened = try store.openedFolders()
        guard !opened.isEmpty else { return sweptAt = start }
        let holdsFiles = opened.keys.contains { $0 == Folder.favorites || Folder.month(in: $0) != nil || Folder.part(in: $0) != nil || Folder.album(in: $0) != nil }
        var outdated = Set<String>()

        // New names and files don't change any count. The clocks of the server and this Mac may differ.
        if holdsFiles {
            let last = try store.note("sweptAt").flatMap(Double.init).map(Date.init(timeIntervalSince1970:)) ?? start
            var request = MetadataSearchRequest(updatedAfter: MediaFormatting.isoStandard.string(from: last.addingTimeInterval(-600)))
            request.size = 1000
            var hasMore = true
            while hasMore, request.page <= 10 {
                let answer = try await api.searchMetadata(request).assets
                try findOutdated(answer.items, opened, &outdated)
                hasMore = answer.nextPage != nil
                request.page += 1
            }
            if hasMore { outdated.formUnion(opened.keys) }
        }

        if folders == .oneList, opened[Folder.library] != nil { try await list(Folder.library, outdated: outdated) }
        if folders == .years, opened.keys.contains(where: { $0 == Folder.library || Folder.year(in: $0) != nil }) {
            let askedAt = Date()
            try save(months: try await fetchMonths(), askedAt: askedAt)
            // Read again, as a year without photos is gone now
            for folder in try store.openedFolders().keys.filter({ Folder.year(in: $0) != nil }).sorted(by: >) { try await list(folder, outdated: outdated) }
        }
        if folders == .months, opened.keys.contains(where: { $0 == Folder.library || $0.hasPrefix("year:") || Folder.month(in: $0) != nil }) {
            let askedAt = Date()
            let buckets = try await fetchMonths()
            try save(months: buckets, askedAt: askedAt)
            let byMonth = Dictionary(grouping: buckets) { Folder.month(MediaFormatting.monthKey(from: $0.timeBucket)) }
            // Read again, as a month without photos is gone now
            for (folder, signature) in try store.openedFolders() {
                guard let month = Folder.month(in: folder) else { continue }
                let current = byMonth[folder] ?? []
                if outdated.contains(folder) || Self.signature(of: current) != signature {
                    try await fetchMonth(month, buckets: current, askedAt: Date())
                }
            }
        }

        if opened.keys.contains(where: { $0 == Folder.albums || Folder.album(in: $0) != nil }) {
            let askedAt = Date()
            let albums = try await fetchAlbums()
            try save(albums: albums, askedAt: askedAt)
            let stillOpened = try store.openedFolders()
            for album in albums {
                let folder = Folder.album(album.id)
                guard let signature = stillOpened[folder], outdated.contains(folder) || signature != Self.signature(of: album) else { continue }
                try await fetchAlbum(album, askedAt: Date())
            }
        }

        if let signature = opened[Folder.favorites] {
            let buckets = try await api.fetchTimelineBuckets(size: "MONTH", isFavorite: true, isTrashed: false)
            if outdated.contains(Folder.favorites) || Self.signature(of: buckets) != signature { try await fetch(Folder.favorites) }
        }

        try store.setNote("sweptAt", String(start.timeIntervalSince1970))
        try store.tidy()
        sweptAt = start
    }

    /// Finds the opened folders where these photos aren't what they were.
    private func findOutdated(_ updated: [AssetResponseDTO], _ opened: [String: String], _ outdated: inout Set<String>) throws {
        let updated = Dictionary(updated.map { ($0.id, $0) }) { first, _ in first }
        let entries = try store.entries(ofAssets: Set(updated.keys))
        for entry in entries {
            guard let asset = updated[entry.assetId ?? ""] else { continue }
            var now = Self.entry(for: asset, in: entry.parent)
            now.name = entry.name
            now.canRemove = entry.canRemove
            now.month = entry.month
            if entry.isEdited, now.content == entry.content { (now.original, now.size) = (entry.original, entry.size) }
            if !entry.isSame(as: now) { outdated.insert(entry.month.map(Folder.part) ?? entry.parent) }
        }
        // One that was swapped for another in the same month leaves the count as it was
        let known = Set(entries.map(\.id))
        for asset in updated.values where asset.isTrashed != true {
            let month = MediaFormatting.monthKey(from: asset.localDateTime), isInTimeline = asset.visibility?.lowercased() ?? "timeline" == "timeline"
            if opened[Folder.month(month)] != nil, isInTimeline, !known.contains(Folder.file(asset.id, in: Folder.month(month))) { outdated.insert(Folder.month(month)) }
            let list = folders == .years ? Folder.year(String(month.prefix(4))) : Folder.library
            if opened[Folder.part(month)] != nil, isInTimeline, !known.contains(Folder.file(asset.id, in: list)) { outdated.insert(Folder.part(month)) }
            if opened[Folder.favorites] != nil, asset.isFavorite == true, !known.contains(Folder.file(asset.id, in: Folder.favorites)) {
                outdated.insert(Folder.favorites)
            }
        }
    }

    // MARK: Uploading

    /// Uploads a file dropped into the Library or an album, and says where it is now.
    /// `name` counts, because macOS hands over the file under another one.
    func upload(_ file: URL, name: String, created: Date, modified: Date, to folder: String, onProgress: @escaping @Sendable (Double) -> Void) async throws -> FinderEntry {
        guard let account else { throw ImmichAPIError.missingCredentials }
        let album = Folder.album(in: folder)
        guard account.abilities.canUpload, album == nil || account.abilities.canAddToAlbums else {
            throw ImmichAPIError.forbidden("This API key can't upload.")
        }
        // Asked before uploading, or the file would end up in the library only
        if album != nil, try store.entry(folder)?.content != "add" { throw FinderRefusal.viewOnly }

        let checksum = try StreamingUploadBuilder.computeSHA1Base64(fileURL: file)
        // Only what was deleted here comes back to a month or year, with Undo or Put Back. Library as one list takes both.
        let holdsDeleted = account.abilities.listsPhotos(in: folder), isReturning = holdsDeleted && folder != Folder.library
        let id: String
        if let known = try await existing(checksum, name: name) {
            if known.isTrashed {
                guard holdsDeleted else { throw FinderRefusal.inTrash }
                try await api.restoreTrashAssets(ids: [known.id])
            }
            id = known.id
        } else {
            guard !isReturning else { throw FinderRefusal.wrongFolder }
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
            let (body, boundary) = try StreamingUploadBuilder.buildMultipartFile(
                sourceFileURL: file, deviceAssetId: "\(name)-\(size)-\(Int(modified.timeIntervalSince1970))", deviceId: account.deviceId,
                fileCreatedAt: created, fileModifiedAt: modified, filename: name,
                mimeType: UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            )
            defer { try? FileManager.default.removeItem(at: body) }
            id = try await api.uploadMultipartFile(fileURL: body, boundary: boundary) { sent, total in
                if total > 0 { onProgress(min(Double(sent) / Double(total), 1)) }
            }.id
        }

        if let album { try await add(id, to: album) }
        let asset = try await api.fetchAsset(id: id)
        if album != nil { return try store.add(await entry(for: asset, in: folder, known: nil), in: []) }
        let month = MediaFormatting.monthKey(from: asset.localDateTime ?? asset.fileCreatedAt)
        let year = String(month.prefix(4))
        if folders != .months {
            var entry = await entry(for: asset, in: folders == .years ? Folder.year(year) : Folder.library, known: nil)
            entry.month = month
            return try store.add(entry, in: folders == .years ? [Self.named(Self.yearEntry(year))] : [])
        }
        return try store.add(
            await entry(for: asset, in: Folder.month(month), known: nil), in: [Self.named(Self.yearEntry(year)), Self.named(Self.monthEntry(month))]
        )
    }

    private static func named(_ folder: FinderEntry) -> FinderEntry {
        var folder = folder
        folder.name = FinderNames.clean(folder.original)
        return folder
    }

    /// The photo that a file already is in Immich, also when the file holds an edit made there.
    private func existing(_ checksum: String, name: String) async throws -> (id: String, isTrashed: Bool)? {
        if let id = try store.asset(editedAs: checksum), let asset = try? await api.fetchAsset(id: id) { return (id, asset.isTrashed == true) }
        guard let check = try await api.bulkUploadCheck([BulkUploadCheckItem(id: name, checksum: checksum)]).results.first,
              check.action.lowercased() == "reject", let id = check.assetId else { return nil }
        return (id, check.isTrashed == true)
    }

    private func add(_ id: String, to album: String) async throws {
        let answer = try await api.addAssetsToAlbum(albumId: album, assetIds: [id]).first
        if let answer, !answer.success, answer.error != "duplicate" { throw FinderRefusal.notInAlbum }
    }

    /// Puts a photo that is in the library into an album. It stays where it was, too.
    func put(_ entry: FinderEntry, into folder: String) async throws {
        guard let id = entry.assetId, let album = Folder.album(in: folder), account?.abilities.canAddToAlbums == true,
              try store.entry(folder)?.content == "add" else { return }
        try await add(id, to: album)
    }

    // MARK: Opening and deleting

    func download(_ entry: FinderEntry, to file: URL, probe: DownloadProbe) async throws -> URL {
        guard let id = entry.assetId else { throw ImmichAPIError.notFound("") }
        let file = try await api.downloadOriginalToFile(assetId: id, destinationURL: file, edited: entry.isEdited, keepsName: true, probe: probe)
        // Recognized when it is dropped into an album
        if entry.isEdited { try store.noteEdited(try StreamingUploadBuilder.computeSHA1Base64(fileURL: file), assetId: id) }
        return file
    }

    /// Returns false when it has to stay.
    func delete(_ entry: FinderEntry) async throws -> Bool {
        guard let account, let id = entry.assetId, entry.canBeDeleted(account.abilities) else { return false }
        if let album = Folder.album(in: entry.parent) {
            let answer = try await api.removeAssetsFromAlbum(albumId: album, assetIds: [id]).first
            if let answer, !answer.success, answer.error != "not_found" { return false }
            try store.remove([entry])
        } else if entry.parent == Folder.favorites {
            _ = try await api.updateAsset(id: id, update: AssetUpdateRequest(isFavorite: false))
            try store.remove([entry])
        } else {
            // Without Immich's Trash it would be gone for good
            guard try await api.isTrashEnabled() else { return false }
            try await api.deleteAssets(ids: [id])
            try store.remove(try store.entries(ofAssets: [id]))
        }
        return true
    }
}

/// Why something dropped in Finder can't go to Immich, in words for the person.
enum FinderRefusal: LocalizedError {
    case notMedia, noFolders, wrongFolder, viewOnly, inTrash, notInAlbum

    var errorDescription: String? {
        switch self {
        case .notMedia: return "Only photos and videos can be added to Immich."
        case .noFolders: return "Folders can't be added to Immich. Drop the photos and videos in them instead."
        case .wrongFolder: return "Drop photos and videos into Library or an album."
        case .viewOnly: return "You can look at this album, but not add to it."
        case .inTrash: return "This is in the Trash in Immich. Restore it there first."
        case .notInAlbum: return "It was uploaded, but Immich didn't add it to the album."
        }
    }
}
