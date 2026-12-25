import SwiftUI

/// All tags with a checkbox each, showing and changing which ones the picked items have.
struct TagPickerSheet: View {
    @Bindable var appState: AppState
    let assetIds: [String]

    var body: some View {
        ChecklistSheet(
            title: "Tags", kind: "Tag",
            rows: appState.tags.map { ChecklistRow(id: $0.id, name: $0.value) },
            assetIds: assetIds, lookAgainCount: appState.lookAgainCount,
            load: { isQuiet in
                if !isQuiet, let error = await appState.loadList(.tags) { throw error }
                let api = appState.apiClient
                return try await AppState.memberships(of: assetIds) { try await api.fetchAsset(id: $0).tags?.map(\.id) ?? [] }
            },
            change: { tag, adds, _ in
                if adds {
                    try await appState.apiClient.tagAssets(tagId: tag.id, assetIds: assetIds)
                } else {
                    try await appState.apiClient.untagAssets(tagId: tag.id, assetIds: assetIds)
                }
                return ChecklistResult(members: adds ? Set(assetIds) : [])
            },
            create: { name in
                let tag: TagDTO
                if let existing = appState.tags.first(where: { $0.value == name }) {
                    tag = existing
                } else {
                    tag = try await appState.apiClient.createTag(CreateTagRequest(name: name))
                    appState.tags.append(tag)
                }
                return ChecklistRow(id: tag.id, name: tag.value)
            }
        ) { isPresented, row, perform in
            TagDeletePrompt(isPresented: isPresented, tag: row) { tag in
                perform {
                    try await appState.apiClient.deleteTag(id: tag.id)
                    appState.tags.removeAll { $0.id == tag.id || $0.value.hasPrefix(tag.name + "/") }
                }
            }
        }
    }
}

private struct TagDeletePrompt: ViewModifier {
    @Binding var isPresented: Bool
    let tag: ChecklistRow?
    let onDelete: (ChecklistRow) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete the tag \"\(tag?.name ?? "")\"?",
            isPresented: $isPresented,
            presenting: tag
        ) { tag in
            Button("Delete Tag", role: .destructive) { onDelete(tag) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It is removed from every photo and video in Immich, together with any tags inside it. The photos and videos stay.")
        }
    }
}
