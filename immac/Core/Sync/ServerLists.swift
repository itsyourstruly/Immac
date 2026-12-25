import Foundation

/// Lists the window shows that a sync doesn't bring in full. Each is requested only when it may have changed and is on screen.
struct ServerLists: OptionSet, Hashable {
    let rawValue: Int

    static let albums = ServerLists(rawValue: 1 << 0)
    static let people = ServerLists(rawValue: 1 << 1)
    static let tags = ServerLists(rawValue: 1 << 2)
    static let places = ServerLists(rawValue: 1 << 3)
    /// Comes with a sync, except when the server doesn't let the app use the sync stream.
    static let stacks = ServerLists(rawValue: 1 << 4)

    static let each: [ServerLists] = [.albums, .people, .tags, .places, .stacks]
    static let exceptStacks: ServerLists = [.albums, .people, .tags, .places]
    /// Renamed tags and album members leave no trace in a sync, so these are asked for again when changes may have been missed.
    static let unseenBySync: ServerLists = [.albums, .tags]

    /// What may be different after a sync that brought these changes.
    static func affected(by changes: SyncChanges) -> ServerLists {
        guard !changes.isUnknown else { return exceptStacks }
        let photosChanged = !changes.added.isEmpty || !changes.assets.isEmpty || !changes.restored.isEmpty
        var lists: ServerLists = []
        if photosChanged || changes.hasAlbumEdits || !changes.albums.isEmpty || !changes.updated.isEmpty || !changes.othersUpdated.isEmpty {
            lists.insert(.albums)
        }
        if photosChanged || changes.hasPeople { lists.insert(.people) }
        if photosChanged || changes.hasDetails || !changes.updated.isEmpty { lists.formUnion([.tags, .places]) }
        return lists
    }
}

extension SyncChanges {
    /// Photos in the Trash still take up space.
    var changesStorage: Bool {
        isUnknown || !added.isEmpty || assets.values.contains { $0.place == .deleted }
    }
}
