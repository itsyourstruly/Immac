import FileProvider
import Foundation
import Synchronization

/// The sign-in and the known part of the library behind one location in Finder.
final class FinderLibrary: Sendable {
    private struct State {
        var catalog: FinderCatalog?
        var problem: (any Error)?
        var nextLook: Task<Void, Never>?
    }

    /// Looking around because Finder is in use happens this often at most.
    private static let pause: TimeInterval = 300
    private static let keychainService = KeychainManager.service("amo.immac.finder.credentials")

    private let id: String
    private let manager: Handed<NSFileProviderManager?>
    private let state = Mutex(State())

    init(_ domain: NSFileProviderDomain) {
        id = domain.identifier.rawValue
        manager = Handed(NSFileProviderManager(for: domain))
        // After a sign-out nothing is on disk, and nothing is made again before the next sign-in
        guard FileManager.default.fileExists(atPath: Self.folder(for: id).path) else { return }
        removeOldTemporaryFiles()
        do {
            let catalog = try open()
            state.withLock { $0.catalog = catalog }
        } catch {
            state.withLock { $0.problem = error }
        }
    }

    var catalog: FinderCatalog? { state.withLock { $0.catalog } }

    func signedIn() async throws -> (FinderCatalog, FinderAbilities) {
        let (catalog, problem) = state.withLock { ($0.catalog, $0.problem) }
        guard let catalog else { throw problem ?? ImmichAPIError.missingCredentials }
        guard let account = await catalog.account else { throw ImmichAPIError.missingCredentials }
        return (catalog, account.abilities)
    }

    // MARK: Signing in and out

    func signIn(_ account: FinderAccount) async throws {
        let folder = Self.folder(for: id)
        removeOthers()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.keychain(for: id).save(account.credentials)
        let catalog = try self.catalog ?? open()
        let old = try Self.abilities(in: catalog.store)
        try catalog.store.setNote("device", account.deviceId)
        try catalog.store.setNote("abilities", String(decoding: JSONEncoder().encode(account.abilities), as: UTF8.self))
        try await catalog.setAccount(account, clearingLibrary: (old?.folders ?? .months) != (account.abilities.folders ?? .months))
        if old != account.abilities { try catalog.store.touchAll() }
        state.withLock {
            $0.catalog = catalog
            $0.problem = nil
        }
    }

    func signOut() async throws {
        let catalog = state.withLock { state in
            defer { state = State() }
            state.nextLook?.cancel()
            return state.catalog
        }
        await catalog?.setAccount(nil)
        try Self.keychain(for: id).delete()
        try? catalog?.store.close()
        let folder = Self.folder(for: id)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    private func open() throws -> FinderCatalog {
        let store = try FinderStore(at: Self.folder(for: id).appendingPathComponent("library.sqlite"))
        var account: FinderAccount?
        if let credentials = try Self.keychain(for: id).load(), let device = try store.note("device"), let abilities = try Self.abilities(in: store) {
            account = FinderAccount(credentials: credentials, deviceId: device, abilities: abilities)
        }
        return FinderCatalog(store: store, account: account)
    }

    /// There is one location at a time. What an earlier one left behind, because it couldn't be reached, goes now.
    private func removeOthers() {
        let others = (try? FileManager.default.contentsOfDirectory(atPath: Self.home.path)) ?? []
        for other in others where other != id {
            try? Self.keychain(for: other).delete()
            try? FileManager.default.removeItem(at: Self.folder(for: other))
        }
    }

    private static func abilities(in store: FinderStore) throws -> FinderAbilities? {
        try store.note("abilities").flatMap { try? JSONDecoder().decode(FinderAbilities.self, from: Data($0.utf8)) }
    }

    /// What transfers left behind when they were cut off.
    private func removeOldTemporaryFiles() {
        let files = FileManager.default
        let found = (try? files.contentsOfDirectory(at: files.temporaryDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in found where ["CFNetworkDownload_", "immac-upload-"].contains(where: file.lastPathComponent.hasPrefix) {
            guard let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            if date.timeIntervalSinceNow < -86400 { try? files.removeItem(at: file) }
        }
    }

    private static let home = URL.applicationSupportDirectory.appendingPathComponent("Locations", isDirectory: true)
    private static func folder(for id: String) -> URL { home.appendingPathComponent(id, isDirectory: true) }
    private static func keychain(for id: String) -> KeychainManager { KeychainManager(service: keychainService, account: id) }

    // MARK: Looking for changes

    /// While Finder is showing the library, changes are looked for now and then, also when the app is closed.
    func lookAroundIfDue() async {
        guard let catalog, await catalog.isDue(after: Self.pause) else { return }
        askToLook()
    }

    /// Immich reads the date of a new file a little later, and may move it to another month.
    func lookAroundSoon() {
        let task = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(15))) != nil else { return }
            self?.askToLook()
        }
        state.withLock {
            $0.nextLook?.cancel()
            $0.nextLook = task
        }
    }

    func stop() { state.withLock { $0.nextLook?.cancel() } }

    func askToLook() {
        manager.value?.signalEnumerator(for: .workingSet) { _ in }
    }

    func temporaryFile(named name: String) -> URL {
        let folder = (try? manager.value?.temporaryDirectoryURL()) ?? FileManager.default.temporaryDirectory
        return folder.appendingPathComponent(UUID().uuidString).appendingPathExtension((name as NSString).pathExtension)
    }
}
