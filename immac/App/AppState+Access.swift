import Foundation

/// What a photo's menu may offer.
struct GridAccess: Equatable {
    var canDownload = true
    var canUpdate = true
    var canDelete = true
    var canAddToAlbums = true
    var canTag = true
    var canLock = true
}

extension APIKeyCapabilities {
    /// For the sign-in screen. Immich doesn't give API keys its sync stream or the Locked Folder, whatever they are allowed to do.
    static let signInNote = """
        With an API key there is no Locked Folder, and changes made on other devices, such as favorites and edits, can show up late. \
        The key also needs permission for what you want to do. Sign in with your password to use everything.
        """
}

extension AppState {
    /// Immich never lets an API key open the Locked Folder, and other pages need a permission that the key may lack.
    func isAvailable(_ page: SidebarSection) -> Bool {
        switch page {
        case .library, .favorites, .archive, .trash: true
        case .albums: capabilities.canReadAlbums
        case .shared: capabilities.canReadAlbums || capabilities.can("partner.read") || capabilities.can("sharedLink.read")
        case .people: capabilities.can("person.read")
        case .places: capabilities.can("map.read")
        case .memories: capabilities.can("memory.read")
        case .duplicates: capabilities.can("duplicate.read")
        case .tags: capabilities.can("tag.read")
        case .lockedFolder: credentials?.authMode != .apiKey
        }
    }

    /// The page to open at launch, or when the one that was open is gone.
    var firstPage: SidebarSection {
        let page = settings.resolvedDefaultPage
        return isAvailable(page) ? page : settings.enabledPages.first(where: isAvailable) ?? .library
    }

    func accessChanged() {
        gridBridge.access = GridAccess(
            canDownload: capabilities.canDownload, canUpdate: capabilities.canUpdate, canDelete: capabilities.canDelete,
            canAddToAlbums: capabilities.canAddToAlbums, canTag: capabilities.canTag, canLock: isAvailable(.lockedFolder)
        )
        if !isAvailable(selectedSection) { selectedSection = firstPage }
    }
}
