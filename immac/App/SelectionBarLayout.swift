import Foundation

/// What the bar for selected photos can do with them. The names are saved, so they must stay.
enum SelectionBarAction: String, CaseIterable, Identifiable, Sendable {
    case lock, unlock, unarchive, removeFromAlbum, addToAlbum, tag, download, favorite, share, trash, restore, deletePermanently

    var id: Self { self }

    var title: String {
        switch self {
        case .lock: "Move to Locked Folder"
        case .unlock: "Move to Library"
        case .unarchive: "Unarchive"
        case .removeFromAlbum: "Remove from Album"
        case .addToAlbum: "Add to Album"
        case .tag: "Tags"
        case .download: "Download"
        case .favorite: "Favorite"
        case .share: "Share"
        case .trash: "Move to Trash"
        case .restore: "Restore"
        case .deletePermanently: "Delete Permanently"
        }
    }
}

/// Pages with a selection bar of their own. The names are saved, so they must stay.
enum SelectionBarPage: String, CaseIterable, Identifiable, Sendable {
    case library, favorites, album, peopleAndTags, archive, lockedFolder, trash

    var id: Self { self }

    var title: String {
        switch self {
        case .library: "Library"
        case .favorites: "Favorites"
        case .album: "Albums"
        case .peopleAndTags: "People & Tags"
        case .archive: "Archive"
        case .lockedFolder: "Locked Folder"
        case .trash: "Trash"
        }
    }

    var actions: [SelectionBarAction] {
        let common: [SelectionBarAction] = [.addToAlbum, .tag, .download, .favorite, .share, .trash]
        return switch self {
        case .library: [.lock] + common
        case .favorites, .peopleAndTags: common
        case .album: [.removeFromAlbum] + common
        case .archive: [.unarchive] + common
        case .lockedFolder: [.unlock, .download, .favorite, .share, .trash]
        case .trash: [.restore, .deletePermanently]
        }
    }
}

/// How the person arranged the bar of one page.
struct SelectionBarLayout: Equatable {
    var order: [SelectionBarAction]
    var hidden: Set<SelectionBarAction> = []

    var shown: [SelectionBarAction] { order.filter { !hidden.contains($0) } }

    init(_ page: SelectionBarPage) { order = page.actions }

    /// Leaves out what the page doesn't know, and puts what is new since then at its usual place.
    init(_ page: SelectionBarPage, saved: Saved) {
        let actions = page.actions
        var order: [SelectionBarAction] = []
        for action in saved.order.compactMap(SelectionBarAction.init) where actions.contains(action) && !order.contains(action) {
            order.append(action)
        }
        for (index, action) in actions.enumerated() where !order.contains(action) {
            let before = actions[..<index].last.flatMap { order.firstIndex(of: $0) }
            order.insert(action, at: before.map { $0 + 1 } ?? 0)
        }
        self.order = order
        hidden = Set(saved.hidden.compactMap(SelectionBarAction.init)).intersection(actions)
    }

    /// Takes over the order of the icons both have, and which of them are off. The others keep their place.
    func matching(_ other: SelectionBarLayout) -> SelectionBarLayout {
        var result = self
        var shared = other.order.filter(order.contains).makeIterator()
        result.order = order.map { other.order.contains($0) ? shared.next() ?? $0 : $0 }
        result.hidden = hidden.subtracting(other.order).union(other.hidden.intersection(order))
        return result
    }

    /// Plain names, so that one from another version doesn't make the rest unreadable.
    struct Saved: Codable, Equatable {
        var order: [String]
        var hidden: [String]
    }

    var saved: Saved { Saved(order: order.map(\.rawValue), hidden: hidden.map(\.rawValue).sorted()) }
}
