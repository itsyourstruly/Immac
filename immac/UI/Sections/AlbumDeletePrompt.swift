import SwiftUI

/// Asks whether to delete an album, and asks again before its photos and videos go with it.
struct AlbumDeletePrompt: ViewModifier {
    let appState: AppState
    @Binding var isPresented: Bool
    let album: AlbumDTO?
    /// Whether there is anything of one's own in the album that could go to the trash.
    let offersContents: Bool
    /// Called with the photos and videos to move to the trash first, which may be none.
    let onDelete: (_ album: AlbumDTO, _ contents: [String]) -> Void

    private struct Found {
        let album: AlbumDTO
        let contents: AlbumContents
    }

    @State private var isChecking = false
    @State private var found: Found?
    @State private var isConfirmingContents = false
    /// Why the contents can't be deleted. The first question is asked again with it.
    @State private var problem: String?

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Delete \"\(album?.albumName ?? "")\"?",
                isPresented: $isPresented,
                titleVisibility: .visible,
                presenting: album
            ) { album in
                Button("Delete Album", role: .destructive) {
                    problem = nil
                    onDelete(album, [])
                }
                if offersContents {
                    Button("& Contents", role: .destructive) {
                        problem = nil
                        isChecking = true
                    }
                    .accessibilityLabel("Delete Album & Contents")
                }
                Button("Cancel", role: .cancel) { problem = nil }
            } message: { _ in
                Text(problem ?? "Deleting only the album keeps its photos and videos in your library.")
            }
            .onChange(of: isPresented) { _, isPresented in
                // Asked anew, maybe about another album
                if isPresented { isChecking = false }
            }
            .task(id: isChecking) {
                if isChecking, let album { await check(album) }
            }
            // On a view of its own, because one view shows only one dialog reliably
            .background {
                Color.clear
                    .confirmationDialog(
                        found.map { $0.contents.question(albumName: $0.album.albumName) } ?? "",
                        isPresented: $isConfirmingContents,
                        titleVisibility: .visible,
                        presenting: found
                    ) { found in
                        Button("Yes", role: .destructive) { onDelete(found.album, found.contents.ids) }
                        Button("Cancel", role: .cancel) {}
                    } message: { found in
                        Text(found.contents.explanation)
                    }
            }
    }

    /// Looks up what is in the album, then asks the second question.
    private func check(_ album: AlbumDTO) async {
        // The next dialog wouldn't show while the first one is still closing
        async let closing: Void? = try? Task.sleep(for: .milliseconds(500))
        var contents: AlbumContents?
        var newProblem: String?
        do {
            contents = try await appState.albumContents(of: album.id)
            if contents?.ids.isEmpty == true {
                newProblem = "Nothing in this album is yours, so only the album itself can be deleted."
            }
        } catch {
            newProblem = "Couldn't look up what is in the album: \(error.localizedDescription)"
        }
        _ = await closing
        guard !Task.isCancelled else { return }
        isChecking = false
        if let newProblem {
            problem = newProblem
            isPresented = true
        } else if let contents {
            found = Found(album: album, contents: contents)
            isConfirmingContents = true
        }
    }
}

/// What would go to the trash with an album.
struct AlbumContents: Equatable {
    /// One's own photos and videos.
    let ids: [String]
    let othersCount: Int
    /// The server deletes right away because its trash is turned off.
    let isPermanent: Bool

    func question(albumName: String) -> String {
        let items = "\(ids.count) item\(ids.count == 1 ? "" : "s")"
        return isPermanent
            ? "Are you sure you want to delete \"\(albumName)\" and permanently delete its \(items)?"
            : "Are you sure you want to delete \"\(albumName)\" and move its \(items) to the trash?"
    }

    var explanation: String {
        let isOne = ids.count == 1
        var text = isPermanent
            ? "The trash is turned off on your server, so \(isOne ? "it" : "they") can't be restored."
            : "\(isOne ? "It is" : "They are") also removed from any other albums."
        if othersCount > 0 { text += " Items added by other people stay in their libraries." }
        return text
    }
}
