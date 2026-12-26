import Foundation

/// Adding to and removing from albums, for the "Add to Album" sheet.
extension AppState {
    func pickAlbums(for assetIds: some Collection<String>) {
        if !assetIds.isEmpty { albumPicker = PickedItems(assetIds: Array(assetIds)) }
    }

    func pickTags(for assetIds: some Collection<String>) {
        if !assetIds.isEmpty { tagPicker = PickedItems(assetIds: Array(assetIds)) }
    }

    /// Asks for every item what it belongs to, a few at a time, and returns the items by what they belong to.
    nonisolated static func memberships(
        of assetIds: [String], ask: @escaping @Sendable (String) async throws -> [String]
    ) async throws -> [String: Set<String>] {
        var found: [String: Set<String>] = [:]
        try await withThrowingTaskGroup(of: (String, [String]).self) { group in
            var waiting = assetIds.makeIterator()
            func addNext() {
                guard let id = waiting.next() else { return }
                group.addTask { (id, try await ask(id)) }
            }
            for _ in 0..<8 { addNext() }
            while let (id, owners) = try await group.next() {
                for owner in owners { found[owner, default: []].insert(id) }
                addNext()
            }
        }
        return found
    }

    /// Which of the items are in each album. Asks per item or per album, whichever takes fewer requests.
    func albumMemberships(of assetIds: [String]) async throws -> [String: Set<String>] {
        let api = apiClient
        let filled = albums.filter { ($0.assetCount ?? 1) > 0 }.map(\.id)
        // Listing an album takes a request for each month in it
        if assetIds.count <= max(16, filled.count * 4) {
            return try await Self.memberships(of: assetIds) { try await api.fetchAlbums(containing: $0).map(\.id) }
        }
        let wanted = Set(assetIds)
        let contents = try await Self.memberships(of: filled) { try await api.fetchAssets(albumId: $0).map(\.id).filter(wanted.contains) }
        var found: [String: Set<String>] = [:]
        for (assetId, albumIds) in contents {
            for albumId in albumIds { found[albumId, default: []].insert(assetId) }
        }
        return found
    }

    /// Adds items to an album or takes them out. Immich answers for each item, also when it refuses some or all of them.
    func changeAlbum(id: String, name: String, adds: Bool, assetIds: [String], before: Set<String>) async throws -> ChecklistResult {
        let results = adds
            ? try await apiClient.addAssetsToAlbum(albumId: id, assetIds: assetIds)
            : try await apiClient.removeAssetsFromAlbum(albumId: id, assetIds: assetIds)
        // Already in the album, or not in it anymore, is what was asked for
        let isDone = { (result: AlbumAssetResultDTO) in result.success || result.error == (adds ? "duplicate" : "not_found") }
        let done = Set(results.filter(isDone).map(\.id))
        noteMembership(
            .album, id: id, name: name, adds: adds, changed: Set(results.filter(\.success).map(\.id)),
            cover: albums.first { $0.id == id }?.albumThumbnailAssetId
        )
        albumContentsChanged(in: id)
        refreshShownLists()

        let missing = assetIds.filter { !done.contains($0) }
        var problem: String?
        if !missing.isEmpty {
            let what = missing.count == assetIds.count ? (missing.count == 1 ? "it" : "them") : "\(missing.count) of \(assetIds.count) items"
            let reason = switch results.first(where: { !isDone($0) })?.error {
            case "no_permission": "Immich says you don't have permission."
            case "not_found": "Immich can't find \(missing.count == 1 ? "it" : "them") anymore."
            case let error?: "Immich answered \"\(error)\"."
            case nil: "Immich gave no reason."
            }
            problem = "Couldn't \(adds ? "add \(what) to" : "remove \(what) from") \"\(name)\". \(reason)"
        }
        return ChecklistResult(members: adds ? before.union(done) : before.subtracting(done), problem: problem)
    }
}
