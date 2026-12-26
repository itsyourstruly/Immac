import FileProvider
import Foundation
import UniformTypeIdentifiers

/// What macOS gets to know about a folder or file. Nothing can be renamed or moved from Finder.
/// Without `.allowsReparenting`, Finder copies what is dragged out instead of taking it away from the library.
final class FinderItem: NSObject, NSFileProviderItem {
    private let entry: FinderEntry?
    private let abilities: FinderAbilities

    /// Without an entry, this is the location itself.
    init(_ entry: FinderEntry?, _ abilities: FinderAbilities) {
        self.entry = entry
        self.abilities = abilities
    }

    var itemIdentifier: NSFileProviderItemIdentifier { entry.map { NSFileProviderItemIdentifier($0.id) } ?? .rootContainer }
    var parentItemIdentifier: NSFileProviderItemIdentifier {
        guard let entry, entry.parent != FinderStore.Folder.root else { return .rootContainer }
        return NSFileProviderItemIdentifier(entry.parent)
    }
    var filename: String { entry?.name ?? "Immich" }

    var contentType: UTType {
        guard let entry, !entry.isFolder else { return .folder }
        return UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data
    }

    var capabilities: NSFileProviderItemCapabilities {
        guard let entry else { return [.allowsReading, .allowsContentEnumerating] }
        // macOS locks everything that can't be written, and what is locked, or in a locked folder, can't be deleted either
        guard entry.isFolder else {
            return entry.canBeDeleted(abilities) ? [.allowsReading, .allowsWriting, .allowsTrashing, .allowsDeleting] : .allowsReading
        }
        return takesFiles || entry.canLoseFiles(abilities)
            ? [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems] : [.allowsReading, .allowsContentEnumerating]
    }

    private var takesFiles: Bool {
        guard let entry, entry.isFolder else { return false }
        let isInLibrary = entry.id == FinderStore.Folder.library || FinderStore.Folder.isDated(entry.id)
        return abilities.canUpload && (isInLibrary || entry.content == "add")
    }

    /// Photos are read-only, so that apps offer to save a copy. Changes made to the file itself wouldn't reach Immich.
    var fileSystemFlags: NSFileProviderFileSystemFlags {
        guard let entry, !entry.isFolder else {
            return capabilities.contains(.allowsAddingSubItems) ? [.userReadable, .userWritable, .userExecutable] : [.userReadable, .userExecutable]
        }
        return .userReadable
    }

    /// For the alerts in Info.plist, about folders that are only open so that photos in them can be deleted.
    var userInfo: [AnyHashable: Any]? {
        guard let entry, entry.isFolder, !takesFiles, entry.canLoseFiles(abilities) else { return nil }
        return ["takes": abilities.listsPhotos(in: entry.id) ? "deleted" : "nothing"]
    }

    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: Data((entry?.content ?? "").utf8.prefix(128)), metadataVersion: Data("\(entry?.revision ?? 0)".utf8))
    }

    var documentSize: NSNumber? { entry?.size.map { NSNumber(value: $0) } }
    var creationDate: Date? { entry?.created }
    var contentModificationDate: Date? { entry?.modified ?? entry?.created }
}

extension FinderEntry {
    /// Photos leave the library from the folders it is sorted into, and only the album or Favorites from there.
    func canBeDeleted(_ abilities: FinderAbilities) -> Bool { !isFolder && canLose(filesIn: parent, abilities) }

    func canLoseFiles(_ abilities: FinderAbilities) -> Bool { isFolder && canLose(filesIn: id, abilities) }

    private func canLose(filesIn folder: String, _ abilities: FinderAbilities) -> Bool {
        if abilities.listsPhotos(in: folder) { return abilities.canTrash }
        if FinderStore.Folder.album(in: folder) != nil { return abilities.canRemoveFromAlbums && canRemove }
        return folder == FinderStore.Folder.favorites && abilities.canUnfavorite
    }
}

extension FinderAbilities {
    /// Whether a folder holds the photos of Library, and not only other folders.
    func listsPhotos(in folder: String) -> Bool {
        switch folders ?? .months {
        case .oneList: folder == FinderStore.Folder.library
        case .months: FinderStore.Folder.month(in: folder) != nil
        case .years: FinderStore.Folder.year(in: folder) != nil
        }
    }
}
