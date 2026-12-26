import Foundation

/// What a search looks through: the page, album, person or tag that is open.
struct SearchScope {
    enum Kind { case library, favorites, albums, album, shared, people, person, tag, archive, trash }

    var kind: Kind = .library
    /// Of the open album, person or tag.
    var id: String?
    var name = ""
    /// Whether photos can be taken out of the open album.
    var canEdit = false

    func isSamePlace(as other: SearchScope) -> Bool { kind == other.kind && id == other.id }

    var prompt: String {
        switch kind {
        case .library: "Search Library"
        case .favorites: "Search in Favorites"
        case .albums: "Search in Albums"
        case .shared: "Search in Shared"
        case .people: "Search People"
        case .archive: "Search in Archive"
        case .trash: "Search in Trash"
        case .album: "Search in Album"
        case .person: "Search in Person"
        case .tag: "Search in Tag"
        }
    }
}

extension AppState {
    /// Follows the page. Places, Memories, Duplicates and the Locked Folder search the library.
    var currentPageScope: SearchScope {
        func scope(of album: AlbumDTO) -> SearchScope {
            let role = album.role(for: currentUser?.id ?? credentials?.userId)
            return SearchScope(kind: .album, id: album.id, name: album.albumName, canEdit: role == "owner" || role == "editor")
        }
        return switch selectedSection {
        case .favorites: SearchScope(kind: .favorites)
        case .albums: pageMemory.album.map(scope) ?? SearchScope(kind: .albums)
        case .shared: pageMemory.sharedAlbum.map(scope) ?? SearchScope(kind: .shared)
        case .people: pageMemory.person.map { SearchScope(kind: .person, id: $0.id, name: $0.name) } ?? SearchScope(kind: .people)
        case .tags: pageMemory.tag.map { SearchScope(kind: .tag, id: $0.id, name: $0.value) } ?? SearchScope()
        case .archive: SearchScope(kind: .archive)
        case .trash: SearchScope(kind: .trash)
        case .library, .places, .memories, .duplicates, .lockedFolder: SearchScope()
        }
    }

    /// The photos in any of the albums that the Albums or Shared page lists. Immich can only search for photos that are in
    /// all of the albums it is given, so the results are compared with these.
    func idsInAlbums(shared: Bool) async throws -> Set<String> {
        let albums = shared
            ? try await apiClient.fetchAlbums(shared: true).filter { $0.shared != false }
            : try await apiClient.fetchAlbums()
        var waiting = albums.filter { $0.assetCount != 0 && !hiddenIds.contains($0.id) }.map(\.id)[...]
        return try await withThrowingTaskGroup(of: [String].self) { [apiClient] group in
            func addNext() {
                guard let id = waiting.popFirst() else { return }
                group.addTask {
                    var request = MetadataSearchRequest(albumIds: [id], withExif: false, size: 1000)
                    var ids: [String] = []
                    while true {
                        let answer = try await apiClient.searchMetadata(request).assets
                        ids += answer.items.map(\.id)
                        guard let next = answer.nextPage.flatMap(Int.init) else { return ids }
                        request.page = next
                    }
                }
            }
            for _ in 0..<6 { addNext() }
            var all: Set<String> = []
            while let ids = try await group.next() {
                all.formUnion(ids)
                addNext()
            }
            return all
        }
    }
}
