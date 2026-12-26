import SwiftUI

/// What the Tags or the "Add to Album" sheet was opened for. Kept as it was then, whatever is selected behind the sheet.
struct PickedItems: Identifiable, Equatable {
    let id = UUID()
    let assetIds: [String]
}

/// A tag or an album.
struct ChecklistRow: Identifiable, Equatable {
    let id: String
    let name: String
    var canChange = true
    var canDelete = true
}

/// Which of the picked items are in a row after a change, and why others aren't as asked.
struct ChecklistResult: Equatable {
    var members: Set<String>
    var problem: String?
}

/// Everything there is with a checkbox each, showing and changing where the picked items belong.
struct ChecklistSheet<Prompt: ViewModifier>: View {
    let title: String
    /// "Tag" or "Album".
    let kind: String
    let rows: [ChecklistRow]
    let assetIds: [String]
    /// Goes up when the memberships should be looked up again.
    let lookAgainCount: Int
    /// Which of the picked items are in each row. Without `isQuiet` it loads the rows too.
    let load: (_ isQuiet: Bool) async throws -> [String: Set<String>]
    let change: (_ row: ChecklistRow, _ adds: Bool, _ before: Set<String>) async throws -> ChecklistResult
    /// Makes a new row, or finds the one that has this name already, and returns it.
    let create: (_ name: String) async throws -> ChecklistRow
    /// Asks before deleting the row. Calls back with what to do, unless it was cancelled.
    let deletePrompt: (
        _ isPresented: Binding<Bool>, _ row: ChecklistRow?, _ perform: @escaping (@escaping () async throws -> Void) -> Void
    ) -> Prompt

    @Environment(\.dismiss) private var dismiss
    /// Nil until it is known.
    @State private var members: [String: Set<String>]?
    /// Rows whose change is on its way to Immich.
    @State private var saving: Set<String> = []
    @State private var selection: String?
    @State private var newName: String?
    @FocusState private var isNaming: Bool
    /// Stays set after the question, so its text doesn't change while it closes.
    @State private var rowToDelete: ChecklistRow?
    @State private var isAskingToDelete = false
    @State private var problem: String?
    @State private var searchText = ""

    private static var newRowId: String { "new" }

    private var search: String { searchText.trimmingCharacters(in: .whitespaces) }

    private var shownRows: [ChecklistRow] {
        search.isEmpty ? rows : rows.filter { $0.name.localizedStandardContains(search) }
    }

    /// The row Return switches while searching.
    private var topResult: ChecklistRow? {
        search.isEmpty || newName != nil ? nil : shownRows.first(where: \.canChange)
    }

    /// The selected row, unless the search hides it. What can't be seen can't be deleted.
    private var selectedRow: ChecklistRow? {
        shownRows.first { $0.id == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                if members == nil && problem == nil {
                    ProgressView().controlSize(.small)
                } else if assetIds.count > 1 {
                    Text("\(assetIds.count) item\(assetIds.count == 1 ? "" : "s")")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            searchField

            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    List(selection: $selection) {
                        ForEach(shownRows) { row in
                            view(for: row)
                        }
                        if newName != nil { newRow }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .onDeleteCommand { askToDelete() }
                    .onChange(of: isNaming) { _, isNaming in
                        if !isNaming { Task { await finishNaming() } }
                    }
                    .onChange(of: selection) { _, selected in
                        // Clicking another row doesn't take the focus from the name field
                        if selected != nil, newName != nil { Task { await finishNaming() } }
                    }
                    .overlay {
                        if shownRows.isEmpty && newName == nil && members != nil {
                            Text(rows.isEmpty ? "No \(kind)s" : "No Results")
                                .foregroundStyle(.secondary)
                                .allowsHitTesting(false)
                        }
                    }
                    .onChange(of: newName == nil) { _, isDone in
                        if !isDone { proxy.scrollTo(Self.newRowId, anchor: .bottom) }
                    }
                }

                ListEditBar(
                    addLabel: "New \(kind)", removeLabel: "Delete Selected \(kind)",
                    canRemove: newName != nil || selectedRow?.canDelete == true,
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
                        if await finishNaming() { dismiss() }
                    }
                }
                .buttonStyle(.borderedProminent)
                // While a name is typed, Return finishes the name instead, and in a search it doesn't close the sheet
                .keyboardShortcut(newName == nil && searchText.isEmpty ? .defaultAction : nil)
            }
        }
        .padding(20)
        .frame(width: 360)
        .task { await loadMembers() }
        .onChange(of: lookAgainCount) {
            // The rows themselves are refreshed anyway. For many photos, asking again about each would be too much.
            guard assetIds.count <= 8, members != nil, saving.isEmpty, newName == nil else { return }
            Task { await loadMembers(isQuiet: true) }
        }
        .modifier(deletePrompt($isAskingToDelete, rowToDelete) { delete in
            if let rowToDelete { Task { await perform(delete, on: rowToDelete) } }
        })
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search \(kind)s", text: $searchText)
                .textFieldStyle(.plain)
                .onSubmit {
                    if let topResult { Task { await toggle(topResult) } }
                }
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

    private func view(for row: ChecklistRow) -> some View {
        let count = members?[row.id]?.count ?? 0
        // Two values that differ show the dash for "only some of them"
        let states = [count > 0, count > 0 && count == assetIds.count]
        return HStack(spacing: 8) {
            Toggle(
                sources: states.map { state in
                    Binding(get: { state }, set: { _ in })
                },
                isOn: \.self
            ) {
                Text(row.name)
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .allowsHitTesting(false)
            .overlay {
                // The click is handled here, so a dash always turns into a check mark
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { Task { await toggle(row) } }
            }
            .accessibilityAction { Task { await toggle(row) } }
            .disabled(members == nil || !row.canChange)

            Text(row.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(row.canChange ? .primary : .secondary)
            Spacer(minLength: 0)
            if row.id == topResult?.id {
                Image(systemName: "return")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .help("Press Return to switch this \(kind.lowercased())")
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 2)
        .help(row.canChange ? "" : "You can only look at this \(kind.lowercased()), not change it.")
        .tag(row.id)
    }

    private var newRow: some View {
        HStack(spacing: 8) {
            Toggle("New \(kind.lowercased())", isOn: .constant(true))
                .labelsHidden()
                .disabled(true)
            TextField("\(kind) Name", text: Binding(get: { newName ?? "" }, set: { if newName != nil { newName = $0 } }))
                .textFieldStyle(.plain)
                .focused($isNaming)
                .onAppear { isNaming = true }
                .onSubmit { Task { await finishNaming() } }
                .onExitCommand { cancelNaming() }
        }
        .padding(.vertical, 2)
        .id(Self.newRowId)
        .selectionDisabled()
    }

    // MARK: Changes

    private func loadMembers(isQuiet: Bool = false) async {
        do {
            let found = try await load(isQuiet)
            // Unless something was changed here meanwhile
            if !isQuiet || saving.isEmpty { members = found }
        } catch is CancellationError {
        } catch {
            if !isQuiet { problem = "Couldn't load the \(kind.lowercased())s: \(error.localizedDescription)" }
        }
    }

    private func toggle(_ row: ChecklistRow) async {
        guard row.canChange, let members, saving.insert(row.id).inserted else { return }
        defer { saving.remove(row.id) }
        let before = members[row.id] ?? []
        let adds = before.count < assetIds.count
        self.members?[row.id] = adds ? Set(assetIds) : []
        problem = nil
        do {
            let result = try await change(row, adds, before)
            self.members?[row.id] = result.members
            problem = result.problem
        } catch {
            self.members?[row.id] = before
            problem = "Couldn't change \"\(row.name)\": \(error.localizedDescription)"
        }
    }

    private func startNaming() async {
        guard await finishNaming() else { return }
        selection = nil
        problem = nil
        // The new row has to stay visible once it is made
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

    /// Makes what is being typed and adds the picked items to it. Returns false if that didn't work,
    /// and true if there was nothing to make.
    @discardableResult
    private func finishNaming() async -> Bool {
        guard let typed = newName else { return true }
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        // Cleared first, because leaving the field and pressing Return both end up here
        newName = nil
        guard !name.isEmpty else { return true }
        do {
            let row = try await create(name)
            selection = row.id
            if (members?[row.id]?.count ?? 0) < assetIds.count { await toggle(row) }
            return problem == nil
        } catch {
            newName = typed
            problem = "Couldn't create \"\(name)\": \(error.localizedDescription)"
            return false
        }
    }

    private func askToDelete() {
        guard let selectedRow, selectedRow.canDelete else { return }
        rowToDelete = selectedRow
        isAskingToDelete = true
    }

    private func perform(_ delete: () async throws -> Void, on row: ChecklistRow) async {
        do {
            try await delete()
            selection = nil
            problem = nil
            members?[row.id] = nil
        } catch {
            problem = "Couldn't delete \"\(row.name)\": \(error.localizedDescription)"
        }
    }
}
