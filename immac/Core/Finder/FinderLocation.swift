import AppKit
import FileProvider
import Foundation
import Observation

/// Adds the library to Finder's sidebar and takes it away again. The rest happens in the extension, which macOS runs when Finder needs it.
@Observable
@MainActor
final class FinderLocation {
    enum State: Equatable {
        case off, turningOn, on, turningOff
        /// macOS waits for the person to allow it in Finder.
        case needsApproval
        case failed(String)
    }

    private(set) var state = State.off
    /// Dropped files that weren't uploaded yet when the location went away.
    private(set) var keptFiles: URL?

    @ObservationIgnored private var wanted: FinderAccount?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var hasNewWish = false
    @ObservationIgnored private var refresh: Task<Void, Never>?
    @ObservationIgnored private var refreshedAt = Date.distantPast
    @ObservationIgnored private var domainObserver: (any NSObjectProtocol)?
    /// Whether macOS may know a location, so that nobody asks while the feature was never used.
    private static let addedKey = "finder.isAdded"
    private static let name = "immac"

    /// Follows the setting and the sign-in. `nil` removes the location. The latest wish wins, one step at a time.
    func update(_ account: FinderAccount?) {
        if account == nil, work == nil, !UserDefaults.standard.bool(forKey: Self.addedKey) { return state = .off }
        wanted = account
        hasNewWish = true
        guard work == nil else { return }
        work = Task {
            while hasNewWish {
                hasNewWish = false
                do {
                    if let wanted { try await add(wanted) } else { try await remove() }
                } catch {
                    state = .failed(error.localizedDescription)
                }
            }
            work = nil
        }
    }

    /// Lets Finder look for changes, once for all that happen shortly after each other.
    func libraryChanged() {
        guard state == .on, refresh == nil else { return }
        refresh = Task {
            try? await Task.sleep(for: .seconds(max(1, 15 + refreshedAt.timeIntervalSinceNow)))
            refresh = nil
            guard state == .on, let domain = try? await Self.domains().first else { return }
            refreshedAt = Date()
            try? await NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet)
        }
    }

    // MARK: Adding

    private func add(_ account: FinderAccount) async throws {
        if state != .on { state = .turningOn }
        keptFiles = nil
        let id = NSFileProviderDomainIdentifier(FinderLink.locationId(for: account.credentials))
        for other in try await Self.domains() where other.identifier != id { try await remove(other) }
        // Adding it again only changes the name
        if try await Self.domains().first?.displayName != Self.name {
            let domain = NSFileProviderDomain(identifier: id, displayName: Self.name)
            domain.supportsSyncingTrash = false
            UserDefaults.standard.set(true, forKey: Self.addedKey)
            try await NSFileProviderManager.add(domain)
        }
        UserDefaults.standard.set(true, forKey: Self.addedKey)
        followApproval()
        guard let domain = try await Self.domains().first, let manager = NSFileProviderManager(for: domain) else {
            throw CocoaError(.featureUnsupported)
        }
        guard domain.userEnabled else { return state = .needsApproval }
        let data = try JSONEncoder().encode(account)
        try await Self.ask(manager) { $0.signIn(data, reply: $1) }
        // Whatever Finder gave up on because of the old sign-in can go on now
        for code in [NSFileProviderError.notAuthenticated, .cannotSynchronize] {
            try? await manager.signalErrorResolved(NSFileProviderError(code))
        }
        try? await manager.signalEnumerator(for: .workingSet)
        refreshedAt = Date()
        state = .on
    }

    private func followApproval() {
        guard domainObserver == nil else { return }
        domainObserver = NotificationCenter.default.addObserver(forName: .fileProviderDomainDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkApproval() }
        }
    }

    /// Coming back from Finder, in case macOS didn't say that it was allowed there.
    func appBecameActive() { if state == .needsApproval { checkApproval() } }

    /// Finder asks for the permission inside the location.
    func openInFinder() {
        Task {
            guard let domain = try? await Self.domains().first,
                  let folder = try? await NSFileProviderManager(for: domain)?.getUserVisibleURL(for: .rootContainer) else { return }
            let isScoped = folder.startAccessingSecurityScopedResource()
            NSWorkspace.shared.open(folder)
            if isScoped { folder.stopAccessingSecurityScopedResource() }
        }
    }

    private func checkApproval() {
        guard work == nil, let wanted, state == .on || state == .needsApproval else { return }
        Task {
            guard let domain = try? await Self.domains().first, work == nil else { return }
            if !domain.userEnabled { state = .needsApproval } else if state == .needsApproval { update(wanted) }
        }
    }

    // MARK: Removing

    private func remove() async throws {
        state = .turningOff
        refresh?.cancel()
        refresh = nil
        for domain in try await Self.domains() { try await remove(domain) }
        UserDefaults.standard.set(false, forKey: Self.addedKey)
        if let domainObserver { NotificationCenter.default.removeObserver(domainObserver) }
        domainObserver = nil
        state = .off
    }

    private func remove(_ domain: NSFileProviderDomain) async throws {
        // The extension forgets the sign-in and its list first, as it can't be reached afterwards
        if domain.userEnabled, let manager = NSFileProviderManager(for: domain) {
            try? await Self.ask(manager) { $0.signOut(reply: $1) }
        }
        if let kept = try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData), Self.holdsFiles(kept) { keptFiles = kept }
    }

    /// macOS names a folder even when there was nothing to keep, and then it doesn't exist.
    private static func holdsFiles(_ folder: URL) -> Bool {
        let isScoped = folder.startAccessingSecurityScopedResource()
        defer { if isScoped { folder.stopAccessingSecurityScopedResource() } }
        do {
            return try !FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty
        } catch let error as CocoaError where [.fileReadNoSuchFile, .fileNoSuchFile].contains(error.code) {
            return false
        } catch {
            return true
        }
    }

    func showKeptFiles() {
        if let keptFiles { NSWorkspace.shared.activateFileViewerSelecting([keptFiles]) }
    }

    // MARK: Talking to the extension

    private static func domains() async throws -> [NSFileProviderDomain] { try await NSFileProviderManager.domains() }

    private nonisolated static func ask(
        _ manager: NSFileProviderManager, _ request: @escaping (any FinderAccountService, @escaping @Sendable (String?) -> Void) -> Void
    ) async throws {
        guard let service = try await manager.service(named: FinderLink.service, for: .rootContainer) else { throw CocoaError(.xpcConnectionInvalid) }
        // Any thread may use a connection
        nonisolated(unsafe) let connection = try await service.fileProviderConnection()
        connection.remoteObjectInterface = FinderLink.makeInterface()
        connection.resume()
        // Ends the wait below with an error, should there never be an answer
        let limit = Task {
            try await Task.sleep(for: .seconds(20))
            connection.invalidate()
        }
        defer {
            limit.cancel()
            connection.invalidate()
        }
        let problem: String? = try await withCheckedThrowingContinuation { continuation in
            // XPC calls exactly one of the two
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in continuation.resume(throwing: error) }
            guard let proxy = proxy as? any FinderAccountService else { return continuation.resume(throwing: CocoaError(.xpcConnectionInvalid)) }
            request(proxy) { continuation.resume(returning: $0) }
        }
        if let problem { throw NSError(domain: "immac.finder", code: 1, userInfo: [NSLocalizedDescriptionKey: problem]) }
    }
}
