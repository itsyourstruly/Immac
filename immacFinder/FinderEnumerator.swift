import FileProvider
import Foundation

/// Lists a folder, or everything that is followed when `folder` is `nil`, and tells what changed since the last time.
final class FinderEnumerator: NSObject, NSFileProviderEnumerator {
    private static let batch = 500
    private static let page = 5000
    private let library: FinderLibrary
    private let folder: String?

    init(_ library: FinderLibrary, folder: String?) {
        self.library = library
        self.folder = folder
    }

    func invalidate() {}

    func enumerateItems(for observer: any NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let observer = Handed(observer), library = library, folder = folder
        Task {
            do {
                let (catalog, abilities) = try await library.signedIn()
                if let folder, await !catalog.loadsInParts(folder) { try await Self.load(folder, catalog) }
                let loading = if let folder, await catalog.loadsInParts(folder) { try await catalog.startLoading(folder) } else { nil as Task<Void, any Error>? }
                var position = Int64(String(decoding: page.rawValue, as: UTF8.self)) ?? 0, count = 0
                while true {
                    // Asked first, so that nothing that came in at the end is missed
                    let isLoading = if let folder, loading != nil { await catalog.isLoading(folder) } else { false }
                    let found = try catalog.store.entries(in: folder, after: position, limit: Self.batch)
                    if !found.entries.isEmpty {
                        observer.value.didEnumerate(found.entries.map { FinderItem($0, abilities) })
                        position = found.position
                        count += found.entries.count
                        if count >= Self.page { return observer.value.finishEnumerating(upTo: NSFileProviderPage(Data(String(position).utf8))) }
                    } else if !isLoading {
                        // What is known can still be shown without a connection
                        do { try await loading?.value } catch ImmichAPIError.unreachable where (try? catalog.store.checkedAt(folder ?? "")) != nil {}
                        break
                    } else if count > 0 {
                        return observer.value.finishEnumerating(upTo: NSFileProviderPage(Data(String(position).utf8)))
                    } else {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                }
                observer.value.finishEnumerating(upTo: nil)
                await library.lookAroundIfDue()
            } catch {
                observer.value.finishEnumeratingWithError(FinderProblem.forFinder(error))
            }
        }
    }

    func enumerateChanges(for observer: any NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        let observer = Handed(observer), library = library, folder = folder
        Task {
            do {
                let (catalog, abilities) = try await library.signedIn()
                let looking = folder == nil ? await catalog.followChanges(after: 3) : nil
                if let folder { try await Self.load(folder, catalog) }
                while true {
                    let isLooking = if looking != nil { await catalog.isLooking } else { false }
                    // Without a connection there is nothing new to tell, and trying again on and on would cost energy
                    if !isLooking { do { try await looking?.value } catch ImmichAPIError.unreachable {} }
                    guard let since = Int64(String(decoding: anchor.rawValue, as: UTF8.self)),
                          let changes = try catalog.store.changes(since: since, in: folder, limit: Self.batch) else {
                        return observer.value.finishEnumeratingWithError(FinderProblem.error(.syncAnchorExpired))
                    }
                    // A long list is told bit by bit while it comes in
                    if isLooking, changes.updated.isEmpty, changes.gone.isEmpty {
                        try await Task.sleep(for: .milliseconds(100))
                        continue
                    }
                    if !changes.updated.isEmpty { observer.value.didUpdate(changes.updated.map { FinderItem($0, abilities) }) }
                    if !changes.gone.isEmpty { observer.value.didDeleteItems(withIdentifiers: changes.gone.map { NSFileProviderItemIdentifier($0) }) }
                    return observer.value.finishEnumeratingChanges(upTo: Self.anchor(changes.revision), moreComing: changes.hasMore || isLooking)
                }
            } catch {
                observer.value.finishEnumeratingWithError(FinderProblem.forFinder(error))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler((try? library.catalog?.store.revision()).map(Self.anchor))
    }

    /// A folder that was opened before can still be shown without a connection.
    private static func load(_ folder: String, _ catalog: FinderCatalog) async throws {
        guard try folder == FinderStore.Folder.root || catalog.store.entry(folder) != nil else { throw FinderProblem.error(.noSuchItem) }
        do { try await catalog.load(folder) } catch ImmichAPIError.unreachable where (try? catalog.store.checkedAt(folder)) != nil {}
    }

    private static func anchor(_ revision: Int64) -> NSFileProviderSyncAnchor { NSFileProviderSyncAnchor(Data(String(revision).utf8)) }
}

/// Carries something that macOS lets any thread use, but doesn't say so.
struct Handed<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// Finder only understands its own errors.
enum FinderProblem {
    static func forFinder(_ error: any Error) -> any Error {
        let text = error.localizedDescription
        switch error {
        case is CancellationError: return CocoaError(.userCancelled)
        case let url as URLError: return url.code == .cancelled ? CocoaError(.userCancelled) : self.error(.serverUnreachable, text)
        case let refusal as FinderRefusal: return self.error(.cannotSynchronize, refusal.localizedDescription)
        case let api as ImmichAPIError:
            switch api {
            case .missingCredentials, .unauthorized: return self.error(.notAuthenticated, text)
            case .unreachable(_, .cancelled): return CocoaError(.userCancelled)
            case .unreachable, .invalidServerURL: return self.error(.serverUnreachable, text)
            case .notFound: return self.error(.noSuchItem, text)
            case .httpError(_, let message) where message.localizedCaseInsensitiveContains("quota"): return self.error(.insufficientQuota, text)
            case .httpError(let code, _) where code >= 500 || code == 429: return self.error(.serverUnreachable, text)
            case .forbidden, .httpError, .invalidResponse, .decodingError: return self.error(.cannotSynchronize, text)
            }
        case let error as NSError where [NSCocoaErrorDomain, NSFileProviderErrorDomain].contains(error.domain): return error
        default: return CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: text])
        }
    }

    static func error(_ code: NSFileProviderError.Code, _ text: String? = nil) -> any Error {
        NSError(domain: NSFileProviderErrorDomain, code: code.rawValue, userInfo: text.map { [NSLocalizedDescriptionKey: $0] } ?? [:])
    }
}
