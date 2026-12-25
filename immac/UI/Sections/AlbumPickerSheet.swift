import SwiftUI

/// All albums with a checkbox each, showing and changing which ones the picked items are in.
struct AlbumPickerSheet: View {
    @Bindable var appState: AppState
    let assetIds: [String]
    @Environment(\.dismiss) private var dismiss

    private struct DeletionFailed: LocalizedError {
        let errorDescription: String?
    }

    var body: some View {
        ChecklistSheet(
            title: "Add to Album", kind: "Album",
            rows: appState.albums.map(row),
            assetIds: assetIds, lookAgainCount: appState.lookAgainCount,
            load: { isQuiet in
                if !isQuiet, let error = await appState.loadList(.albums) { throw error }
                return try await appState.albumMemberships(of: assetIds)
            },
            change: { album, adds, before in
                try await appState.changeAlbum(id: album.id, name: album.name, adds: adds, assetIds: assetIds, before: before)
            },
            create: { name in
                let album = try await appState.apiClient.createAlbum(CreateAlbumRequest(albumName: name))
                appState.albums.insert(album, at: 0)
                return ChecklistRow(id: album.id, name: album.albumName)
            }
        ) { isPresented, row, perform in
            let album = appState.albums.first { $0.id == row?.id }
            return AlbumDeletePrompt(
                appState: appState, isPresented: isPresented, album: album,
                offersContents: appState.capabilities.canDelete && (album?.assetCount ?? 0) > 0
            ) { album, contents in
                perform { try await delete(album, movingToTrash: contents) }
            }
        }
    }

    private func row(for album: AlbumDTO) -> ChecklistRow {
        let role = album.role(for: appState.currentUser?.id ?? appState.credentials?.userId)
        return ChecklistRow(id: album.id, name: album.albumName, canChange: role != "viewer", canDelete: role == "owner")
    }

    private func delete(_ album: AlbumDTO, movingToTrash contents: [String]) async throws {
        guard await appState.deleteAlbum(id: album.id, movingToTrash: contents) else {
            throw DeletionFailed(errorDescription: appState.statusToast ?? "Immich refused.")
        }
        appState.albums.removeAll { $0.id == album.id }
        // The picked items may have gone to the trash with it
        if !Set(contents).isDisjoint(with: assetIds) { dismiss() }
    }
}
