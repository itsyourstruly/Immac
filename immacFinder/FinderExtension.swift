import FileProvider
import Foundation
import UniformTypeIdentifiers

/// Shows the library in Finder. macOS starts this when Finder needs it and stops it when it isn't used, whether the app runs or not.
final class FinderExtension: NSObject, NSFileProviderReplicatedExtension {
    private let library: FinderLibrary

    required init(domain: NSFileProviderDomain) {
        library = FinderLibrary(domain)
        super.init()
    }

    func invalidate() { library.stop() }

    /// Runs the work so that it stops when macOS cancels it.
    private func run(_ total: Int64 = 1, _ work: @escaping @Sendable (Progress) async -> Void) -> Progress {
        let progress = Progress(totalUnitCount: total)
        let task = Task { await work(progress) }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    // MARK: Listing

    func enumerator(for container: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> any NSFileProviderEnumerator {
        switch container {
        case .workingSet: return FinderEnumerator(library, folder: nil)
        case .rootContainer: return FinderEnumerator(library, folder: FinderStore.Folder.root)
        case .trashContainer: throw CocoaError(.featureUnsupported)
        default: return FinderEnumerator(library, folder: container.rawValue)
        }
    }

    func item(
        for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
        completionHandler: @escaping ((any NSFileProviderItem)?, (any Error)?) -> Void
    ) -> Progress {
        let answer = Handed(completionHandler)
        if identifier == .rootContainer {
            completionHandler(FinderItem(nil, FinderAbilities()), nil)
            return Progress(totalUnitCount: 1)
        }
        return run { [library] _ in
            do {
                let (catalog, abilities) = try await library.signedIn()
                guard let entry = try catalog.store.entry(identifier.rawValue) else { throw FinderProblem.error(.noSuchItem) }
                answer.value(FinderItem(entry, abilities), nil)
            } catch {
                answer.value(nil, FinderProblem.forFinder(error))
            }
        }
    }

    // MARK: Opening

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?, request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, (any NSFileProviderItem)?, (any Error)?) -> Void
    ) -> Progress {
        let answer = Handed(completionHandler)
        return run(100) { [library] progress in
            do {
                let (catalog, abilities) = try await library.signedIn()
                guard let entry = try catalog.store.entry(itemIdentifier.rawValue), entry.assetId != nil else {
                    throw FinderProblem.error(.noSuchItem)
                }
                let probe = DownloadProbe()
                let watcher = Task {
                    while (try? await Task.sleep(for: .milliseconds(500))) != nil {
                        guard let expected = probe.expected ?? entry.size, expected > 0 else { continue }
                        progress.completedUnitCount = min(probe.received * 100 / expected, 99)
                    }
                }
                defer { watcher.cancel() }
                let file = try await catalog.download(entry, to: library.temporaryFile(named: entry.name), probe: probe)
                progress.completedUnitCount = 100
                answer.value(file, FinderItem(entry, abilities), nil)
            } catch {
                answer.value(nil, nil, FinderProblem.forFinder(error))
            }
        }
    }

    // MARK: Adding

    func createItem(
        basedOn itemTemplate: any NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?, options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest, completionHandler: @escaping ((any NSFileProviderItem)?, NSFileProviderItemFields, Bool, (any Error)?) -> Void
    ) -> Progress {
        let answer = Handed(completionHandler)
        let name = itemTemplate.filename
        let folder = itemTemplate.parentItemIdentifier == .rootContainer ? FinderStore.Folder.root : itemTemplate.parentItemIdentifier.rawValue
        let isFolder = itemTemplate.contentType?.conforms(to: .directory) == true
        let modified = (itemTemplate.contentModificationDate ?? nil) ?? Date()
        let created = (itemTemplate.creationDate ?? nil) ?? modified
        return run(100) { [library] progress in
            do {
                // Finder keeps its own notes in hidden files
                if name.hasPrefix(".") || name == "Icon\r" { throw FinderProblem.error(.excludedFromSync) }
                let (catalog, abilities) = try await library.signedIn()
                // macOS lost track and asks whether it's in the library already
                if options.contains(.mayAlreadyExist) {
                    if let known = try catalog.store.entry(named: name, in: folder) { return answer.value(FinderItem(known, abilities), [], false, nil) }
                    // Only a placeholder, for something that is gone
                    if url == nil, !isFolder { return answer.value(nil, [], false, nil) }
                }
                if isFolder { throw FinderRefusal.noFolders }
                guard let url, StreamingUploadBuilder.isSupportedMedia(name) else { throw FinderRefusal.notMedia }
                guard folder == FinderStore.Folder.library || FinderStore.Folder.album(in: folder) != nil || FinderStore.Folder.isDated(folder) else {
                    throw FinderRefusal.wrongFolder
                }
                let entry = try await catalog.upload(url, name: name, created: created, modified: modified, to: folder) {
                    progress.completedUnitCount = Int64($0 * 99)
                }
                progress.completedUnitCount = 100
                answer.value(FinderItem(entry, abilities), [], false, nil)
                library.lookAroundSoon()
            } catch {
                answer.value(nil, [], false, FinderProblem.forFinder(error))
            }
        }
    }

    // MARK: Changing and deleting

    func modifyItem(
        _ item: any NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields, contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping ((any NSFileProviderItem)?, NSFileProviderItemFields, Bool, (any Error)?) -> Void
    ) -> Progress {
        let answer = Handed(completionHandler)
        let id = item.itemIdentifier.rawValue, folder = item.parentItemIdentifier.rawValue
        return run { [library] _ in
            do {
                let (catalog, abilities) = try await library.signedIn()
                guard let entry = try catalog.store.entry(id) else { throw FinderProblem.error(.noSuchItem) }
                // Finder doesn't offer moving, but other apps may. It puts the photo into an album, and all else stays as the library has it.
                if changedFields.contains(.parentItemIdentifier), folder != entry.parent {
                    try await catalog.put(entry, into: folder)
                    library.lookAroundSoon()
                }
                answer.value(FinderItem(entry, abilities), [], changedFields.contains(.contents), nil)
            } catch {
                answer.value(nil, [], false, FinderProblem.forFinder(error))
            }
        }
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion, options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest, completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        let answer = Handed(completionHandler)
        return run { [library] _ in
            do {
                let (catalog, abilities) = try await library.signedIn()
                guard let entry = try catalog.store.entry(identifier.rawValue) else { return answer.value(nil) }
                if try await catalog.delete(entry) {
                    answer.value(nil)
                    // It may be in other folders as well
                    return library.askToLook()
                }
                answer.value(NSError.fileProviderErrorForRejectedDeletion(of: FinderItem(entry, abilities)))
            } catch {
                answer.value(FinderProblem.forFinder(error))
            }
        }
    }
}

// MARK: Thumbnails

extension FinderExtension: NSFileProviderThumbnailing {
    func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier], requestedSize size: CGSize,
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, (any Error)?) -> Void,
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        let one = Handed(perThumbnailCompletionHandler), all = Handed(completionHandler)
        return run(Int64(itemIdentifiers.count)) { [library] progress in
            do {
                let (catalog, _) = try await library.signedIn()
                // Immich's small ones are 250 pixels high
                let kind = max(size.width, size.height) > 400 ? "preview" : "thumbnail"
                await withTaskGroup(of: Void.self) { group in
                    var rest = itemIdentifiers.makeIterator()
                    func next() {
                        guard let id = rest.next() else { return }
                        group.addTask {
                            do {
                                let assetId = try catalog.store.entry(id.rawValue)?.assetId
                                let data = try await assetId.asyncMap { try await catalog.api.fetchThumbnailData(assetId: $0, size: kind) }
                                one.value(id, data, nil)
                            } catch ImmichAPIError.notFound {
                                // Not made yet
                                one.value(id, nil, nil)
                            } catch {
                                one.value(id, nil, FinderProblem.forFinder(error))
                            }
                        }
                    }
                    for _ in 0..<4 { next() }
                    while await group.next() != nil {
                        progress.completedUnitCount += 1
                        if !Task.isCancelled { next() }
                    }
                }
                all.value(Task.isCancelled ? CocoaError(.userCancelled) : nil)
            } catch {
                all.value(FinderProblem.forFinder(error))
            }
        }
    }
}

private extension Optional where Wrapped: Sendable {
    func asyncMap<Result>(_ transform: (Wrapped) async throws -> Result) async rethrows -> Result? {
        guard let self else { return nil }
        return try await transform(self)
    }
}

// MARK: The app's line to the extension

extension FinderExtension: NSFileProviderServicing {
    func supportedServiceSources(
        for itemIdentifier: NSFileProviderItemIdentifier, completionHandler: @escaping ([any NSFileProviderServiceSource]?, (any Error)?) -> Void
    ) -> Progress {
        completionHandler(itemIdentifier == .rootContainer ? [FinderAccountSource(library)] : [], nil)
        return Progress(totalUnitCount: 1)
    }
}

private final class FinderAccountSource: NSObject, NSFileProviderServiceSource, NSXPCListenerDelegate, FinderAccountService, @unchecked Sendable {
    private let library: FinderLibrary
    private let listener = NSXPCListener.anonymous()

    init(_ library: FinderLibrary) {
        self.library = library
        super.init()
        listener.delegate = self
    }

    var serviceName: NSFileProviderServiceName { FinderLink.service }
    /// Only the app that this extension belongs to may use it.
    var isRestricted: Bool { true }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint {
        listener.resume()
        return listener.endpoint
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = FinderLink.makeInterface()
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func signIn(_ account: Data, reply: @escaping @Sendable (String?) -> Void) {
        Task {
            do {
                try await library.signIn(try JSONDecoder().decode(FinderAccount.self, from: account))
                reply(nil)
            } catch { reply(error.localizedDescription) }
        }
    }

    func signOut(reply: @escaping @Sendable (String?) -> Void) {
        Task {
            do {
                try await library.signOut()
                reply(nil)
            } catch { reply(error.localizedDescription) }
        }
    }
}
