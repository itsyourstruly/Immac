import CryptoKit
import FileProvider
import Foundation

/// What the app and its Finder extension agree on. The extension runs on its own, also while the app is closed,
/// and keeps the sign-in in a keychain item of its own. The app hands it over directly, so it is never on disk in between.
enum FinderLink {
    static let service = NSFileProviderServiceName("amo.immac.finder.account")

    /// The interface of the restricted service, which only the app that added the location can reach.
    static func makeInterface() -> NSXPCInterface { NSXPCInterface(with: (any FinderAccountService).self) }

    /// Another server or person is another location, so that nothing of the old one stays behind.
    static func locationId(for credentials: StoredCredentials) -> String {
        let person = credentials.userId ?? credentials.userEmail ?? credentials.secret
        let hash = SHA256.hash(data: Data("\(credentials.serverURL.absoluteString)|\(person)".utf8))
        return "immich-" + hash.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

struct FinderAccount: Codable, Sendable, Equatable {
    var credentials: StoredCredentials
    var deviceId: String
    var abilities: FinderAbilities
}

/// What may be done in Finder, from the settings and what the sign-in allows.
struct FinderAbilities: Codable, Sendable, Equatable {
    var canUpload = false
    var canAddToAlbums = false
    /// Moves photos to Immich's Trash.
    var canTrash = false
    var canRemoveFromAlbums = false
    var canUnfavorite = false
    /// Missing in what earlier versions saved.
    var folders: FinderFolders?
}

/// How Library is sorted into folders.
enum FinderFolders: String, Codable, Sendable {
    case oneList, months, years
}

@objc protocol FinderAccountService {
    /// `account` is a `FinderAccount` as JSON. Answers with what went wrong, if anything.
    func signIn(_ account: Data, reply: @escaping @Sendable (String?) -> Void)
    /// Removes the sign-in and everything known about the library.
    func signOut(reply: @escaping @Sendable (String?) -> Void)
}
