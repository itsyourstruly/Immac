import Foundation

/// What was added to and removed from an album or a tag.
struct MembershipChange {
    enum Kind { case album, tag }

    let kind: Kind
    let id: String
    let name: String
    var added: Set<String> = []
    var removed: Set<String> = []
    /// The album's cover before, which Immich replaces when it leaves the album.
    var cover: String?

    var isEmpty: Bool { added.isEmpty && removed.isEmpty }

    var text: String {
        let name = AppState.quoted(name), hasTag = kind == .tag
        if !added.isEmpty, !removed.isEmpty { return "Changed \(name)" }
        return added.isEmpty
            ? "Removed \(hasTag ? "\(name) from " : "")\(AppState.items(removed.count))\(hasTag ? "" : " from \(name)")"
            : "Added \(hasTag ? "\(name)" : AppState.items(added.count)) to \(hasTag ? AppState.items(added.count) : name)"
    }
}

/// How changes to photos, albums, tags and people are taken back.
extension AppState {
    // MARK: - Albums and tags

    /// Changes made in the "Add to Album" or Tags sheet are told together, once it is closed.
    func noteMembership(_ kind: MembershipChange.Kind, id: String, name: String, adds: Bool, changed: Set<String>, cover: String? = nil) {
        var change = membershipChanges[id] ?? MembershipChange(kind: kind, id: id, name: name, cover: cover)
        // Checked and unchecked again is no change
        if adds {
            change.added.formUnion(changed.subtracting(change.removed))
            change.removed.subtract(changed)
        } else {
            change.removed.formUnion(changed.subtracting(change.added))
            change.added.subtract(changed)
        }
        membershipChanges[id] = change
        if albumPicker == nil, tagPicker == nil { pickerClosed() }
    }

    func pickerClosed() {
        let changes = membershipChanges.values.filter { !$0.isEmpty && !hiddenIds.contains($0.id) }.sorted { $0.name < $1.name }
        membershipChanges = [:]
        startPillAgain()
        guard let first = changes.first else { return }
        let isAlbum = first.kind == .album
        let text = changes.count == 1 ? first.text : "Changed \(changes.count) \(isAlbum ? "albums" : "tags")"
        var actions: [PillAction] = []
        if isAlbum, changes.count == 1, !first.added.isEmpty { actions = [showAlbumAction(first.id)] }
        showToast(
            text, icon: isAlbum ? "rectangle.stack" : "tag",
            undo: undoStep(isAlbum ? "Album Changes" : "Tag Changes", for: changes), actions: actions,
            waits: waitingDeletion != nil
        )
    }

    func undoStep(_ title: String, for changes: [MembershipChange]) -> UndoStep {
        UndoStep(title: title) { [self] in
            var done = 0
            for change in changes { done += try await revert(change) }
            refreshShownLists()
            guard changes.count == 1, let change = changes.first else {
                guard done > 0 else { throw UndoProblem.changedMeanwhile }
                return "Undid the changes to \(changes.count) \(changes[0].kind == .album ? "albums" : "tags")"
            }
            let name = Self.quoted(change.name)
            return try Self.undone(done, of: change.added.count + change.removed.count) {
                change.added.isEmpty ? (change.kind == .album ? "Put \($0) back in \(name)" : "Added \(name) to \($0) again")
                    : (change.kind == .album ? "Removed \($0) from \(name)" : "Removed \(name) from \($0)")
            }
        }
    }

    /// Returns how many photos are back where they were.
    private func revert(_ change: MembershipChange) async throws -> Int {
        guard !hiddenIds.contains(change.id) else { return 0 }
        let added = change.added.filter(isReachable), removed = change.removed.filter(isReachable)
        var back = Set<String>(), out = 0
        // Done already is fine, so that trying again after a failure ends the same
        func isDone(_ result: AlbumAssetResultDTO, _ reason: String) -> Bool { result.success || result.error == reason }
        if !added.isEmpty {
            let results = change.kind == .album
                ? try await apiClient.removeAssetsFromAlbum(albumId: change.id, assetIds: Array(added))
                : try await apiClient.untagAssets(tagId: change.id, assetIds: Array(added))
            out = results.count { isDone($0, "not_found") }
        }
        if !removed.isEmpty {
            let results = change.kind == .album
                ? try await apiClient.addAssetsToAlbum(albumId: change.id, assetIds: Array(removed))
                : try await apiClient.tagAssets(tagId: change.id, assetIds: Array(removed))
            back = Set(results.filter { isDone($0, "duplicate") }.map(\.id))
        }
        if change.kind == .album {
            if let cover = change.cover, back.contains(cover) {
                _ = try? await apiClient.updateAlbum(id: change.id, update: UpdateAlbumRequest(albumThumbnailAssetId: cover))
            }
            albumContentsChanged(in: change.id)
        } else {
            tellPages(updated: change.added.union(change.removed))
        }
        return out + back.count
    }

    /// Not deleted for good and not in the Locked Folder, as far as this app knows.
    private func isReachable(_ id: String) -> Bool {
        let place = place(of: id)
        return place != .deleted && place != .locked
    }

    func showAlbumAction(_ id: String) -> PillAction {
        .show("Open Album") { [self] in
            guard let album = albums.first(where: { $0.id == id }) else { return showToast("Couldn't find this album") }
            showUploadPopover = false
            if isViewerVisible { closeViewerImmediately() }
            clearSearch()
            selectedSection = .albums
            albumToOpen = album
        }
    }

    func showPhotoAction(_ assetIds: [String]) -> PillAction {
        .show("Show in Library", icon: "magnifyingglass") { [self] in
            await showUploadsInLibrary(assetIds: assetIds)
        }
    }

    /// Changes an album's name, description or cover. Returns the album as it is now.
    func changeAlbum(_ album: AlbumDTO, _ update: UpdateAlbumRequest, message: String) async throws -> AlbumDTO {
        let updated = try await apiClient.updateAlbum(id: album.id, update: update)
        var old = UpdateAlbumRequest()
        if let name = update.albumName, name != album.albumName { old.albumName = album.albumName }
        if let description = update.description, description != album.description ?? "" { old.description = album.description ?? "" }
        if let cover = update.albumThumbnailAssetId, cover != album.albumThumbnailAssetId { old.albumThumbnailAssetId = album.albumThumbnailAssetId }
        didChange(updated)
        let hasUndo = old.albumName != nil || old.description != nil || old.albumThumbnailAssetId != nil
        showToast(message, icon: update.albumThumbnailAssetId == nil ? "pencil" : "photo", undo: !hasUndo ? nil : UndoStep(title: "Album Change") { [self] in
            // Only what is still as it was left
            let now = try await apiClient.fetchAlbum(id: album.id)
            var back = old
            if now.albumName != update.albumName { back.albumName = nil }
            if now.description ?? "" != update.description { back.description = nil }
            if now.albumThumbnailAssetId != update.albumThumbnailAssetId { back.albumThumbnailAssetId = nil }
            guard back.albumName != nil || back.description != nil || back.albumThumbnailAssetId != nil else { throw UndoProblem.changedMeanwhile }
            didChange(try await apiClient.updateAlbum(id: album.id, update: back))
            return "Changed \(Self.quoted(back.albumName ?? now.albumName)) back"
        })
        return updated
    }

    private func didChange(_ album: AlbumDTO) {
        if let index = albums.firstIndex(where: { $0.id == album.id }) { albums[index] = album }
        albumContentsChanged()
        refreshShownLists()
    }

    // MARK: - People

    func rename(_ person: PersonDTO, to name: String) async throws -> PersonDTO {
        func send(_ name: String) async throws -> PersonDTO {
            let updated = try await apiClient.updatePerson(id: person.id, update: PersonUpdateRequest(name: name))
            if let index = people.firstIndex(where: { $0.id == person.id }) { people[index] = updated }
            return updated
        }
        let updated = try await send(name)
        guard name != person.name else { return updated }
        showToast(name.isEmpty ? "Removed the name" : "Renamed to \(Self.quoted(name))", icon: "person.crop.circle", undo: UndoStep(title: "Rename") { [self] in
            guard people.first(where: { $0.id == person.id }).map({ $0.name == name }) != false else { throw UndoProblem.changedMeanwhile }
            _ = try await send(person.name)
            return person.name.isEmpty ? "Removed the name" : "Renamed back to \(Self.quoted(person.name))"
        })
        return updated
    }

    // MARK: - Details in the info panel

    /// - Parameter before: The photo as it was, with all of its details.
    func offerUndo(of update: AssetUpdateRequest, before: AssetResponseDTO?) {
        // Without an undo of its own, it mustn't leave one for an earlier change
        lastUndo = nil
        guard let before, let exif = before.exifInfo else { return showToast("Saved the changes", icon: "checkmark.circle.fill") }
        var old = AssetUpdateRequest(), keepsLocation = false
        if update.description != nil { old.description = exif.description ?? "" }
        if update.rating != nil { old.rating = max(0, exif.rating ?? 0) }
        if update.dateTimeOriginal != nil { old.dateTimeOriginal = Self.captureDate(of: before) }
        if update.latitude != nil {
            if let latitude = exif.latitude, let longitude = exif.longitude {
                (old.latitude, old.longitude) = (latitude, longitude)
            } else {
                // Immich has no way to take a location away again
                keepsLocation = true
            }
        }
        guard !old.isEmpty else { return showToast("Added the location", icon: "mappin.and.ellipse") }
        showToast("Saved the changes", icon: "checkmark.circle.fill", undo: UndoStep(title: "Info Changes") { [self] in
            // Only what is still as it was left
            let now = try await apiClient.fetchAsset(id: before.id)
            var back = old
            if let known = now.exifInfo {
                if known.description ?? "" != update.description { back.description = nil }
                if max(0, known.rating ?? 0) != update.rating { back.rating = nil }
                let date = known.dateTimeOriginal.flatMap(MediaFormatting.parseISODate)
                if date == nil || date != update.dateTimeOriginal.flatMap(MediaFormatting.parseISODate) { back.dateTimeOriginal = nil }
                func isSame(_ one: Double?, _ other: Double?) -> Bool { abs((one ?? 999) - (other ?? 999)) < 0.0001 }
                if !isSame(known.latitude, update.latitude) || !isSame(known.longitude, update.longitude) {
                    (back.latitude, back.longitude) = (nil, nil)
                }
            }
            guard !back.isEmpty else { throw UndoProblem.changedMeanwhile }
            let updated = try await apiClient.updateAsset(id: before.id, update: back)
            updateAssetRecordLocally(AssetRecord(from: updated))
            tellPages(updated: [before.id])
            return keepsLocation ? "Changed back, except for the location. Immich can't remove it." : "Changed the details back"
        })
    }

    /// With the time zone it was taken in. Without one, Immich would show the time in UTC.
    static func captureDate(of asset: AssetResponseDTO) -> String? {
        guard let text = asset.exifInfo?.dateTimeOriginal, let date = MediaFormatting.parseISODate(text) else { return asset.localDateTime }
        guard asset.exifInfo?.timeZone != nil, let local = MediaFormatting.parseISODate(asset.localDateTime) else { return text }
        // Immich keeps the local time as if it were UTC
        let minutes = Int((local.timeIntervalSince(date) / 60).rounded())
        guard minutes != 0, abs(minutes) <= 14 * 60 else { return text }
        let shifted = MediaFormatting.isoStandard.string(from: date.addingTimeInterval(Double(minutes) * 60))
        guard shifted.hasSuffix("Z") else { return text }
        return shifted.dropLast() + String(format: "%@%02d:%02d", minutes < 0 ? "-" : "+", abs(minutes) / 60, abs(minutes) % 60)
    }

    // MARK: - The Archive and the Locked Folder

    /// Puts photos back where each of them was, and into the albums that the Locked Folder took them out of.
    func undoMove(from destination: AssetDestination, to old: [String: AssetDestination], albums: [MembershipChange]) -> UndoStep {
        UndoStep(title: "Move to \(destination.title)") { [self] in
            let left = AssetChange.Place(destination)
            // What went somewhere else since then stays there
            let ids = old.keys.filter { place(of: $0) == nil || place(of: $0) == left }.sorted()
            guard !ids.isEmpty else { throw UndoProblem.changedMeanwhile }
            let unlocked = destination == .locked ? try await unlockForUndo() : false
            var done: Set<String> = [], failure: (any Error)?
            do {
                for place in AssetDestination.allCases {
                    let group = ids.filter { old[$0] == place }
                    done.formUnion(try await Self.withoutRefused(group) { try await setVisibility(of: $0, to: place) })
                }
            } catch {
                failure = error
            }
            if unlocked { try? await apiClient.lockSession() }
            if let failure { throw failure }

            var missing = 0
            for var change in albums {
                change.removed.formIntersection(done)
                guard !change.isEmpty else { continue }
                if (try? await revert(change)) != change.removed.count { missing += 1 }
            }
            refreshShownLists()
            await performDeltaSync()
            let text = try Self.undone(done.count, of: old.count) { "Moved \($0) back" }
            return missing == 0 ? text : text + ", but not into \(missing == 1 ? "one album" : "\(missing) albums")"
        }
    }

    /// Where each photo is now. Unknown ones are left out.
    func places(of ids: [String]) -> [String: AssetDestination] {
        let wanted = Set(ids)
        var found: [String: AssetDestination] = [:]
        for asset in searchResults + viewerAssets + timelineAssets + archivedAssets where wanted.contains(asset.id) {
            found[asset.id] = AssetDestination(rawValue: asset.visibility)
        }
        for id in ids {
            switch place(of: id) {
            case .library: found[id] = .library
            case .archive: found[id] = .archive
            case .locked: found[id] = .locked
            case .trash, .deleted: found[id] = nil
            // The library doesn't know what is in the Locked Folder
            case nil: if selectedSection == .lockedFolder, !isShowingResults { found[id] = .locked }
            }
        }
        return found
    }

    /// The albums the photos are in, as if they had just been removed from them. `nil` when Immich doesn't tell.
    func albumsLosing(_ ids: [String]) async -> [MembershipChange]? {
        // Many photos are looked up by album, which takes a list of all of them
        guard await loadList(.albums) == nil, let found = try? await albumMemberships(of: ids) else { return nil }
        return found.map { id, members in
            let album = albums.first { $0.id == id }
            return MembershipChange(kind: .album, id: id, name: album?.albumName ?? "", removed: members, cover: album?.albumThumbnailAssetId)
        }
    }
}

extension AssetUpdateRequest {
    var isEmpty: Bool {
        description == nil && dateTimeOriginal == nil && latitude == nil && longitude == nil && rating == nil
            && isFavorite == nil && visibility == nil
    }
}
