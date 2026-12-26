import Foundation
import Synchronization

/// Checks that undoing brings back exactly what was there, and that a deletion waiting for its pill is either
/// undone or sent, and never both.
extension AssetRemovalSelfTest {
    static func checkUndo(_ app: AppState, _ album: AlbumDTO, _ ids: [String], _ check: (Bool, String) -> Void) async {
        await app.loadList(.albums)
        await app.loadList(.tags)
        await app.loadList(.people)
        func toast() -> String { app.statusToast ?? "-" }
        func deletions() -> [String] { StandInServer.state.withLock { $0.deletions } }
        /// Undoes the last change and waits for what it says.
        func undo(pin: String? = nil) async {
            let before = app.pill?.id
            app.undoLastChange()
            if pin != nil {
                await wait { app.isAskingForPin }
                app.answerPin(pin)
            }
            await wait { app.pill != nil && app.pill?.id != before && app.statusToast != "Undoing…" }
        }

        // Photos
        StandInServer.state.withLock { $0.photos[ids[1]]?.isFavorite = true }
        var favorite = StandInServer.record(ids[1])
        favorite.isFavorite = true
        await app.toggleFavorite([StandInServer.record(ids[0]), favorite])
        let bothFavorites = StandInServer.photo(ids[0]).isFavorite && StandInServer.photo(ids[1]).isFavorite
        await undo()
        check(bothFavorites && !StandInServer.photo(ids[0]).isFavorite && StandInServer.photo(ids[1]).isFavorite,
              "Undoing favorites keeps the one that was a favorite before (\(toast()))")

        await app.moveAssets(ids: [ids[2]], to: .archive)
        await app.moveAssets(ids: [ids[2], ids[3]], to: .archive)
        await undo()
        check(StandInServer.photo(ids[2]).visibility == "archive" && StandInServer.photo(ids[3]).visibility == "timeline"
                && app.archivedAssets.map(\.id) == [ids[2]], "Undoing the Archive leaves what was in it before (\(toast()))")

        await app.moveToTrash(ids: [ids[4], ids[5], ids[6]])
        let trashed = app.trashedAssets.count
        await undo()
        check(trashed == 3 && app.trashedAssets.isEmpty && !StandInServer.photo(ids[4]).isTrashed && app.lastUndo == nil && toast() == "Restored 3 items",
              "Undoing the Trash restores the photos (\(toast()))")

        await app.moveToTrash(ids: [ids[4], ids[5], ids[6]])
        StandInServer.state.withLock { $0.missingIds = [ids[5]] }
        await undo()
        check(!StandInServer.photo(ids[4]).isTrashed && !StandInServer.photo(ids[6]).isTrashed && toast().hasPrefix("Restored 2 of 3 items"),
              "One that is gone for good is left out, and it says so (\(toast()))")
        StandInServer.state.withLock { $0.missingIds = [] }

        await app.moveToTrash(ids: [ids[7]])
        StandInServer.state.withLock { $0.refuses = true }
        await undo()
        let refused = StandInServer.photo(ids[7]).isTrashed && toast().hasPrefix("Couldn't undo") && app.pill?.actions.first?.title == "Try Again"
        StandInServer.state.withLock { $0.refuses = false }
        if let pill = app.pill, let again = pill.actions.first { app.run(again, of: pill) }
        await wait { !StandInServer.photo(ids[7]).isTrashed }
        check(refused && !StandInServer.photo(ids[7]).isTrashed, "An undo that is refused can be tried again")

        await app.restoreFromTrash(ids: [ids[5]])
        await undo()
        check(StandInServer.photo(ids[5]).isTrashed, "Undoing a restore puts the photo back in the Trash")
        await app.restoreFromTrash(ids: [ids[5]])
        StandInServer.state.withLock { $0.isTrashOff = true; $0.deletions = [] }
        await undo()
        check(!StandInServer.photo(ids[5]).isTrashed && deletions().isEmpty, "but not when the server would delete it for good (\(toast()))")
        await app.moveToTrash(ids: [ids[8]])
        check(app.lastUndo == nil && app.pill?.hasAction == false, "Without a trash on the server there is no undo (\(toast()))")
        StandInServer.state.withLock { $0.isTrashOff = false }

        // Albums and tags
        StandInServer.state.withLock { $0.photos[ids[10]]?.isInAlbum = false; $0.albumCover = ids[12] }
        await app.loadList(.albums)
        app.pickAlbums(for: [ids[10], ids[11]])
        _ = try? await app.changeAlbum(id: "album", name: "Album", adds: true, assetIds: [ids[10], ids[11]], before: [ids[11]])
        let isQuiet = app.pill?.undo == nil
        app.albumPicker = nil
        let told = toast()
        await undo()
        check(isQuiet && told == "Added 1 item to \"Album\"" && !StandInServer.photo(ids[10]).isInAlbum && StandInServer.photo(ids[11]).isInAlbum,
              "Undoing an album takes out only what was added, once the sheet is closed (\(told))")
        _ = await app.removeFromAlbum(id: "album", assetIds: [ids[12], ids[13]])
        StandInServer.state.withLock { $0.albumCover = ids[20] }
        await undo()
        check(StandInServer.photo(ids[12]).isInAlbum && StandInServer.photo(ids[13]).isInAlbum && StandInServer.state.withLock { $0.albumCover } == ids[12],
              "Undoing a removal puts the photos and the album's cover back (\(toast()))")

        StandInServer.state.withLock { $0.photos[ids[14]]?.isTagged = true }
        let tagged = try? await app.apiClient.tagAssets(tagId: "tag", assetIds: [ids[14], ids[15]])
        app.noteMembership(.tag, id: "tag", name: "tag", adds: true, changed: Set((tagged ?? []).filter(\.success).map(\.id)))
        await undo()
        check(StandInServer.photo(ids[14]).isTagged && !StandInServer.photo(ids[15]).isTagged, "Undoing a tag keeps it where it was before (\(toast()))")

        if let latest = app.albums.first {
            _ = try? await app.changeAlbum(latest, UpdateAlbumRequest(albumName: "New", description: "Text"), message: "Changed")
            let renamed = app.albums.first?.albumName == "New"
            await undo()
            check(renamed && app.albums.first?.albumName == "Album" && StandInServer.state.withLock { $0.albumDescription } == "",
                  "An album gets its name and empty description back (\(toast()))")
        }
        if let ann = app.people.first {
            _ = try? await app.rename(ann, to: "Beth")
            await undo()
            check(StandInServer.state.withLock { $0.personName } == "Ann" && app.people.first?.name == "Ann", "A person gets the name back (\(toast()))")
        }

        // Details
        let old: [String: Any] = [
            "description": "Old", "rating": NSNull(), "latitude": 1.5, "longitude": 2.5,
            "dateTimeOriginal": "2026-05-01T10:00:00.000Z", "timeZone": "UTC+2"
        ]
        StandInServer.state.withLock { $0.exif[ids[16]] = StandInServer.Exif(old) }
        if let before = try? await app.apiClient.fetchAsset(id: ids[16]) {
            let update = AssetUpdateRequest(description: "New", dateTimeOriginal: "2026-06-01T10:00:00Z", latitude: 3, longitude: 4, rating: 5)
            _ = try? await app.apiClient.updateAsset(id: ids[16], update: update)
            app.offerUndo(of: update, before: before)
            let changed = StandInServer.state.withLock { $0.exif[ids[16]]?.values["description"] as? String == "New" }
            await undo()
            let now = StandInServer.state.withLock { $0.exif[ids[16]] }?.values ?? [:]
            check(changed && now["description"] as? String == "Old" && now["rating"] is NSNull && now["latitude"] as? Double == 1.5
                    && now["dateTimeOriginal"] as? String == "2026-05-01T12:00:00.000+02:00",
                  "The description, empty rating, location and date with its time zone come back (\(now["dateTimeOriginal"] ?? "-"), \(toast()))")
            let another = AssetUpdateRequest(description: "Mine")
            _ = try? await app.apiClient.updateAsset(id: ids[16], update: another)
            app.offerUndo(of: another, before: before)
            _ = try? await app.apiClient.updateAsset(id: ids[16], update: AssetUpdateRequest(description: "Someone else's"))
            await undo()
            check(StandInServer.state.withLock { $0.exif[ids[16]]?.values["description"] as? String } == "Someone else's",
                  "What was changed again elsewhere isn't overwritten (\(toast()))")
        }

        // The Locked Folder
        StandInServer.state.withLock { $0.pin = "1234"; $0.photos[ids[18]]?.isInAlbum = false }
        await app.moveAssets(ids: [ids[17], ids[18]], to: .locked)
        let left = !StandInServer.photo(ids[17]).isInAlbum
        await undo(pin: nil as String?)
        app.answerPin(nil)
        await wait { app.lastUndo != nil }
        let stillLocked = StandInServer.photo(ids[17]).visibility == "locked" && app.lastUndo != nil
        await undo(pin: "1234")
        check(left && stillLocked && StandInServer.photo(ids[17]).visibility == "timeline" && StandInServer.photo(ids[17]).isInAlbum
                && StandInServer.photo(ids[18]).visibility == "timeline" && !StandInServer.photo(ids[18]).isInAlbum
                && !StandInServer.state.withLock { $0.isUnlocked },
              "The Locked Folder gives photos back to their albums after the PIN, and is locked again (\(toast()))")

        // Deleting later
        StandInServer.state.withLock { $0.deletions = []; $0.refusesAlbums = false }
        guard let album = app.albums.first else { return check(false, "The album is listed") }
        app.deleteAlbum(album)
        await app.loadList(.albums)
        let isHidden = app.albums.isEmpty && toast() == "Deleting \"Album\"" && deletions().isEmpty
        app.undoLastChange()
        app.endPill()
        try? await Task.sleep(for: .milliseconds(200))
        check(isHidden && app.albums.count == 1 && deletions().isEmpty, "A deleted album is hidden, also when the list is loaded again, and undoing sends nothing")

        app.deleteAlbum(album)
        let step = app.lastUndo
        app.endPill()
        if let step { app.undo(step) }
        app.sendWaitingDeletion()
        await wait { toast() == "Deleted \"Album\"" }
        check(deletions() == ["/api/albums/album"] && app.albums.isEmpty && app.pill?.hasAction == false && app.lastUndo == nil,
              "Once the pill is gone it is deleted, once, and undoing in that moment does nothing (\(toast()), \(deletions()))")

        func bringBack() async {
            app.hiddenIds = []
            StandInServer.state.withLock { $0.deletions = [] }
            await app.loadList(.albums)
        }
        await bringBack()
        app.deleteAlbum(album)
        app.dropWaitingDeletion()
        app.endPill()
        try? await Task.sleep(for: .milliseconds(200))
        check(deletions().isEmpty && app.albums.count == 1, "Quitting keeps the album")
        app.deleteAlbum(album)
        app.dropPill()
        try? await Task.sleep(for: .milliseconds(200))
        check(deletions().isEmpty && app.pill == nil && app.lastUndo == nil, "and so does signing out")

        app.deleteAlbum(album)
        await app.toggleFavorite([StandInServer.record(ids[30])])
        let isFirst = toast().contains("Favorites")
        await wait { deletions().count == 1 }
        check(isFirst && deletions() == ["/api/albums/album"], "Another action sends the waiting deletion right away")
        await undo()
        check(!StandInServer.photo(ids[30]).isFavorite, "and can itself be undone")
        await wait { app.pill == nil || app.pill?.hasAction == false }
        app.dropPill()
        await bringBack()

        StandInServer.state.withLock { $0.refusesAlbums = true }
        app.deleteAlbum(album)
        app.endPill()
        await wait { app.pill != nil }
        let cameBack = app.albums.count == 1 && toast().hasPrefix("Couldn't delete \"Album\"")
        StandInServer.state.withLock { $0.refusesAlbums = false }
        if let pill = app.pill, let again = pill.actions.first { app.run(again, of: pill) }
        await wait { toast() == "Deleted \"Album\"" }
        check(cameBack && app.albums.isEmpty && deletions().count == 2, "A refused deletion brings the album back, and can be tried again")
        app.dropPill()
        await bringBack()

        app.deleteAlbum(album, movingToTrash: [ids[40], ids[41]])
        let text = toast()
        let waits = !StandInServer.photo(ids[40]).isTrashed && deletions().isEmpty
        app.undoLastChange()
        try? await Task.sleep(for: .milliseconds(200))
        let nothing = deletions().isEmpty && app.albums.count == 1
        app.deleteAlbum(album, movingToTrash: [ids[40], ids[41]])
        app.endPill()
        await wait { toast().hasPrefix("Deleted") }
        check(text == "Deleting \"Album\" and 2 items" && waits && nothing && deletions() == ["/api/assets", "/api/albums/album"] && StandInServer.photo(ids[41]).isTrashed,
              "An album's contents wait and are undone with it, and go to the Trash first (\(toast()))")
        app.dropPill()
        await bringBack()

        app.deleteAlbum(album)
        app.pillHoverChanged(true)
        try? await Task.sleep(for: .seconds(AppState.undoTime + 0.7))
        let isHeld = app.pill?.undo != nil && deletions().isEmpty
        app.pillHoverChanged(false)
        await wait(seconds: 4) { deletions().count == 1 }
        check(isHeld && deletions() == ["/api/albums/album"], "The pill stays under the mouse, and goes a moment after it")
        app.dropPill()

        StandInServer.state.withLock { $0.tags = ["Trip", "Trip/Day", "Trips"]; $0.deletions = [] }
        await app.loadList(.tags)
        app.deleteTag(id: "Trip", name: "Trip")
        let rest = app.tags.map(\.value)
        app.undoLastChange()
        let all = app.tags.count
        app.deleteSharedLink(id: "link", name: nil)
        app.endPill()
        await wait { app.pill != nil }
        check(rest == ["Trips"] && all == 3 && toast().hasPrefix("Couldn't delete the shared link") && !app.hiddenIds.contains("link"),
              "A tag goes with the ones inside it, and a refused shared link stays (\(toast()))")
        app.dropPill()
    }
}
