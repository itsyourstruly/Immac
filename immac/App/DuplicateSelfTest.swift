import Foundation
import Synchronization

/// Checks that sorting out duplicates never trashes a whole group.
extension AssetRemovalSelfTest {
    static func checkDuplicates(_ app: AppState, _ ids: [String], _ check: (Bool, String) -> Void) async {
        let all = ["a": [ids[0], ids[1], ids[2]], "b": [ids[3], ids[4]], "c": [ids[5], ids[6]]]
        StandInServer.state.withLock { state in
            state.duplicates = all
            for (index, id) in ids[0...6].enumerated() { state.exif[id] = .init(["fileSizeInByte": 100 + index]) }
        }
        func groups() -> [String: [String]] { StandInServer.state.withLock { $0.duplicates } }
        func trashed() -> [String] { ids.filter { StandInServer.photo($0).isTrashed } }

        guard let found = try? await app.apiClient.fetchDuplicates(), found.count == 3 else { return check(false, "Duplicates are found") }
        // "a" with a picked one, "b" without, "c" with one that isn't in the group anymore
        let choices = zip(found, [ids[0], nil, ids[50]]).compactMap { DuplicateChoice($0, picked: $1) }
        check(choices.map(\.keepId) == [ids[0], ids[4], ids[6]], "The picked photo stays, or else the largest one (\(choices.map(\.keepId)))")

        StandInServer.state.withLock { $0.refuses = true }
        let refused = await app.trashDuplicates(choices) {}
        StandInServer.state.withLock { $0.refuses = false }
        check(!refused && trashed().isEmpty && groups() == all, "When the server refuses, all duplicates stay")

        let deletions = StandInServer.count("DELETE", "/api/assets")
        let done = await app.trashDuplicates(choices) {}
        check(done && trashed() == [ids[1], ids[2], ids[3], ids[5]] && groups().isEmpty && StandInServer.count("DELETE", "/api/assets") == deletions + 1,
              "Trashing all keeps one of each group, with one request (\(trashed()))")
        check(app.pill?.text == "Kept 3 and moved 4 to Trash", "and tells how many (\(app.pill?.text ?? "-"))")

        app.undoLastChange()
        await wait { groups().count == 3 }
        check(trashed().isEmpty && groups() == all, "Undo brings the photos and their groups back")
        try? await app.apiClient.dismissDuplicateGroups(ids: ["b"])
        check(groups().keys.sorted() == ["a", "c"] && trashed().isEmpty, "Dismissing one group leaves its photos and the other groups alone")
    }
}
