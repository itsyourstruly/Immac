import Foundation

/// A group of duplicates, and the photo that stays.
struct DuplicateChoice {
    let group: DuplicateGroupDTO
    let keepId: String
    var trashIds: [String] { group.assets.map(\.id).filter { $0 != keepId } }

    /// The picked photo may have left the group since. Then the largest file stays, and never none.
    init?(_ group: DuplicateGroupDTO, picked: String?) {
        let assets = group.assets
        guard let largest = assets.max(by: { ($0.exifInfo?.fileSizeInByte ?? 0) < ($1.exifInfo?.fileSizeInByte ?? 0) }) else { return nil }
        self.group = group
        keepId = assets.first { $0.id == picked }?.id ?? largest.id
    }
}

extension AppState {
    /// Keeps one photo of each group and moves the others to the trash. When the server refuses, nothing changes.
    func trashDuplicates(_ choices: [DuplicateChoice], retry: @escaping @MainActor () async -> Void) async -> Bool {
        let trashIds = choices.flatMap(\.trashIds)
        if !trashIds.isEmpty, await !moveToTrash(
            ids: trashIds, message: "Kept \(choices.count.formatted()) and moved \(trashIds.count.formatted()) to Trash",
            alsoUndo: { [self] in
                // The groups are gone once they were sorted out, so the photos are put together again
                for group in choices.map(\.group) {
                    try? await apiClient.bulkUpdateAssets(BulkAssetUpdateRequest(ids: group.assets.map(\.id), duplicateId: group.duplicateId))
                }
                duplicatesRevision += 1
            },
            retry: retry
        ) { return false }
        try? await apiClient.dismissDuplicateGroups(ids: choices.map(\.group.duplicateId))
        return true
    }
}
