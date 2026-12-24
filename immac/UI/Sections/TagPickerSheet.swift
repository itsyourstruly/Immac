import SwiftUI

/// All tags with a checkbox each, showing and changing which ones the selected items have.
struct TagPickerSheet: View {
    @Bindable var appState: AppState
    let assetIds: [String]
    @Environment(\.dismiss) private var dismiss

    /// Which of the selected items have each tag. Nil until it is known.
    @State private var tagged: [String: Set<String>]?
    /// Tags whose change is on its way to Immich.
    @State private var saving: Set<String> = []
    @State private var selection: String?
    @State private var newName: String?
    @FocusState private var isNaming: Bool
    @State private var tagToDelete: TagDTO?
    @State private var problem: String?
    @State private var searchText = ""

    private static let newRow = "new"

    private var shownTags: [TagDTO] {
        let search = searchText.trimmingCharacters(in: .whitespaces)
        guard !search.isEmpty else { return appState.tags }
        return appState.tags.filter { $0.value.localizedStandardContains(search) }
    }

    /// The selected row, unless the search hides it. A tag that can't be seen can't be deleted.
    private var selectedTag: TagDTO? {
        shownTags.first { $0.id == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Tags")
                    .font(.headline)
                Spacer()
                if tagged == nil && problem == nil {
                    ProgressView().controlSize(.small)
                } else if assetIds.count > 1 {
                    Text("\(assetIds.count) items")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            searchField

            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    List(selection: $selection) {
                        ForEach(shownTags) { tag in
                            row(for: tag)
                        }
                        if newName != nil { newTagRow }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .onDeleteCommand { askToDelete() }
                    .onChange(of: isNaming) { _, isNaming in
                        if !isNaming { Task { await createTag() } }
                    }
                    .onChange(of: selection) { _, selected in
                        // Clicking another tag doesn't take the focus from the name field
                        if selected != nil, newName != nil { Task { await createTag() } }
                    }
                    .overlay {
                        if shownTags.isEmpty && newName == nil && tagged != nil {
                            Text(appState.tags.isEmpty ? "No Tags" : "No Results")
                                .foregroundStyle(.secondary)
                                .allowsHitTesting(false)
                        }
                    }
                    .onChange(of: newName == nil) { _, isDone in
                        if !isDone { proxy.scrollTo(Self.newRow, anchor: .bottom) }
                    }
                }

                ListEditBar(
                    addLabel: "New Tag", removeLabel: "Delete Selected Tag",
                    canRemove: newName != nil || selectedTag != nil,
                    onAdd: { Task { await startNaming() } },
                    onRemove: { if newName != nil { cancelNaming() } else { askToDelete() } }
                )
            }
            .editableListBox()
            .frame(height: 280)

            HStack {
                if let problem {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Done") {
                    Task {
                        if await createTag() { dismiss() }
                    }
                }
                .buttonStyle(.borderedProminent)
                // While a name is typed, Return finishes the name instead, and in a search it doesn't close the sheet
                .keyboardShortcut(newName == nil && searchText.isEmpty ? .defaultAction : nil)
            }
        }
        .padding(20)
        .frame(width: 360)
        .task { await load() }
        .confirmationDialog(
            "Delete the tag \"\(tagToDelete?.value ?? "")\"?",
            isPresented: Binding(get: { tagToDelete != nil }, set: { if !$0 { tagToDelete = nil } }),
            presenting: tagToDelete
        ) { tag in
            Button("Delete Tag", role: .destructive) { Task { await delete(tag) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It is removed from every photo and video in Immich, together with any tags inside it. The photos and videos stay.")
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search Tags", text: $searchText)
                .textFieldStyle(.plain)
            if !searchText.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") { searchText = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.5), in: Capsule())
    }

    // MARK: Rows

    private func row(for tag: TagDTO) -> some View {
        let count = tagged?[tag.id]?.count ?? 0
        // Two values that differ show the dash for "only some of them"
        let states = [count > 0, count > 0 && count == assetIds.count]
        return HStack(spacing: 8) {
            Toggle(
                sources: states.map { state in
                    Binding(get: { state }, set: { _ in })
                },
                isOn: \.self
            ) {
                Text(tag.value)
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .allowsHitTesting(false)
            .overlay {
                // The click is handled here, so a dash always turns into a check mark
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { Task { await toggle(tag) } }
            }
            .accessibilityAction { Task { await toggle(tag) } }
            .disabled(tagged == nil)

            Text(tag.value)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .tag(tag.id)
    }

    private var newTagRow: some View {
        HStack(spacing: 8) {
            Toggle("New tag", isOn: .constant(true))
                .labelsHidden()
                .disabled(true)
            TextField("Tag Name", text: Binding(get: { newName ?? "" }, set: { if newName != nil { newName = $0 } }))
                .textFieldStyle(.plain)
                .focused($isNaming)
                .onAppear { isNaming = true }
                .onSubmit { Task { await createTag() } }
                .onExitCommand { cancelNaming() }
        }
        .padding(.vertical, 2)
        .id(Self.newRow)
        .selectionDisabled()
    }

    // MARK: Changes

    private func load() async {
        do {
            appState.tags = try await appState.apiClient.fetchTags()
            let api = appState.apiClient
            var found: [String: Set<String>] = [:]
            // A few at a time, since Immich lists tags per item
            try await withThrowingTaskGroup(of: (String, [String]).self) { group in
                var waiting = assetIds.makeIterator()
                func addNext() {
                    guard let id = waiting.next() else { return }
                    group.addTask { (id, try await api.fetchAsset(id: id).tags?.map(\.id) ?? []) }
                }
                for _ in 0..<8 { addNext() }
                while let (assetId, tagIds) = try await group.next() {
                    for tagId in tagIds { found[tagId, default: []].insert(assetId) }
                    addNext()
                }
            }
            tagged = found
        } catch is CancellationError {
        } catch {
            problem = "Couldn't load the tags: \(error.localizedDescription)"
        }
    }

    private func toggle(_ tag: TagDTO) async {
        guard let before = tagged?[tag.id] ?? (tagged == nil ? nil : []), saving.insert(tag.id).inserted else { return }
        defer { saving.remove(tag.id) }
        let adds = before.count < assetIds.count
        tagged?[tag.id] = adds ? Set(assetIds) : []
        problem = nil
        do {
            if adds {
                try await appState.apiClient.tagAssets(tagId: tag.id, assetIds: assetIds)
            } else {
                try await appState.apiClient.untagAssets(tagId: tag.id, assetIds: assetIds)
            }
        } catch {
            tagged?[tag.id] = before
            problem = "Couldn't change \"\(tag.value)\": \(error.localizedDescription)"
        }
    }

    private func startNaming() async {
        guard await createTag() else { return }
        selection = nil
        problem = nil
        // The new tag has to stay visible once it is made
        searchText = ""
        newName = ""
    }

    /// The field gives up the focus before its row goes away, or the next new row wouldn't get it.
    private func cancelNaming() {
        if isNaming {
            newName = ""
            isNaming = false
        } else {
            newName = nil
        }
    }

    /// Makes the tag being typed and gives it to the selected items. Returns false if that didn't work,
    /// and true if there was nothing to make.
    @discardableResult
    private func createTag() async -> Bool {
        guard let typed = newName else { return true }
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        // Cleared first, because leaving the field and pressing Return both end up here
        newName = nil
        guard !name.isEmpty else { return true }
        do {
            let tag: TagDTO
            if let existing = appState.tags.first(where: { $0.value == name }) {
                tag = existing
            } else {
                tag = try await appState.apiClient.createTag(CreateTagRequest(name: name))
                appState.tags.append(tag)
            }
            selection = tag.id
            if (tagged?[tag.id]?.count ?? 0) < assetIds.count { await toggle(tag) }
            return problem == nil
        } catch {
            newName = typed
            problem = "Couldn't create \"\(name)\": \(error.localizedDescription)"
            return false
        }
    }

    private func askToDelete() {
        tagToDelete = selectedTag
    }

    private func delete(_ tag: TagDTO) async {
        do {
            try await appState.apiClient.deleteTag(id: tag.id)
            selection = nil
            problem = nil
            appState.tags.removeAll { $0.id == tag.id || $0.value.hasPrefix(tag.value + "/") }
            tagged?[tag.id] = nil
        } catch {
            problem = "Couldn't delete \"\(tag.value)\": \(error.localizedDescription)"
        }
    }
}
