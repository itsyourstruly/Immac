import SwiftUI

/// Something the pill at the bottom of the window offers to do.
struct PillAction {
    let title: String
    let icon: String
    /// Goes to another page, which isn't possible while a photo is being edited.
    var leavesPage = false
    let run: @MainActor () -> Void

    static func tryAgain(_ run: @escaping @MainActor () async -> Void) -> PillAction {
        PillAction(title: "Try Again", icon: "arrow.clockwise") { Task { await run() } }
    }

    static func show(_ title: String, icon: String = "arrow.up.forward", _ run: @escaping @MainActor () async -> Void) -> PillAction {
        PillAction(title: title, icon: icon, leavesPage: true) { Task { await run() } }
    }
}

/// The way back from a change.
struct UndoStep: Identifiable {
    let id = UUID()
    /// What was done, as in "Undo Move to Trash".
    let title: String
    /// Returns what to tell afterwards.
    let run: @MainActor () async throws -> String
}

/// Why a change stays as it is. Trying again wouldn't help.
struct UndoProblem: LocalizedError {
    let errorDescription: String?

    static let changedMeanwhile = UndoProblem(errorDescription: "It was changed or deleted in the meantime.")
}

/// The message at the bottom of the window.
struct Pill: Identifiable {
    let id = UUID()
    let text: String
    let icon: String
    var undo: UndoStep?
    var actions: [PillAction] = []
    var duration: TimeInterval
    /// What couldn't be deleted.
    var about: Set<String> = []

    var hasAction: Bool { undo != nil || !actions.isEmpty }
}

/// Taken off its page, but not deleted on the server until the pill is gone.
struct WaitingDeletion {
    /// The same as its undo step's.
    let id: UUID
    let name: String
    let hides: Set<String>
    /// Returns what to tell afterwards.
    let send: @MainActor () async throws -> String
}

struct DeletionProblem: LocalizedError {
    let errorDescription: String?
}

extension AppState {
    static let undoTime: TimeInterval = 6

    var statusToast: String? { pill?.text }

    /// - Parameter waits: Lets a pill with something to click finish first.
    func showToast(
        _ message: String, icon: String? = nil, duration: TimeInterval? = nil, revealFileURL: URL? = nil,
        undo: UndoStep? = nil, actions: [PillAction] = [], waits: Bool = false
    ) {
        var actions = actions
        if let revealFileURL {
            actions.append(PillAction(title: "Show in Finder", icon: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([revealFileURL])
            })
        }
        let hasAction = undo != nil || !actions.isEmpty
        let icon = icon ?? (message.hasPrefix("Couldn't") ? "exclamationmark.triangle.fill" : revealFileURL != nil ? "checkmark.circle.fill" : "info.circle")
        show(
            Pill(text: message, icon: icon, undo: undo, actions: actions, duration: max(duration ?? 3, hasAction ? Self.undoTime : 0)),
            afterCurrent: waits
        )
    }

    private func show(_ new: Pill, afterCurrent: Bool = false) {
        if afterCurrent, pill?.hasAction == true {
            waitingPills.append(new)
            return
        }
        // The pill is needed for something else, so what waits for its end is deleted now
        if waitingDeletion?.id != new.undo?.id { sendWaitingDeletion() }
        // The mouse may not be noticed leaving a pill that ignores it
        if !new.hasAction { isPillHovered = false }
        withAnimation(.easeOut(duration: 0.16)) { pill = new }
        if let undo = new.undo { lastUndo = undo }
        startPillTimer(new.duration)
    }

    /// It never goes away under the mouse, nor behind a sheet, where it can't be clicked.
    private var isPillHeld: Bool {
        pill?.hasAction == true && (isPillHovered || albumPicker != nil || tagPicker != nil)
    }

    private func startPillTimer(_ seconds: TimeInterval) {
        pillTask?.cancel()
        pillEnd = Date() + seconds
        guard pill != nil, !isPillHeld else { return }
        pillTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { endPill() }
        }
    }

    /// After a sheet in front of it was closed.
    func startPillAgain() {
        if let pill { startPillTimer(pill.duration) }
    }

    func pillHoverChanged(_ isHovered: Bool) {
        // One that is just going away doesn't count
        guard isHovered != isPillHovered, !isHovered || pill?.hasAction == true else { return }
        isPillHovered = isHovered
        if isHovered { pillTask?.cancel() } else { startPillTimer(max(2.5, pillEnd.timeIntervalSinceNow)) }
    }

    private func hidePill() {
        pillTask?.cancel()
        isPillHovered = false
        withAnimation(.easeIn(duration: 0.2)) { pill = nil }
    }

    private func showNextPill() {
        if pill == nil, !waitingPills.isEmpty { show(waitingPills.removeFirst()) }
    }

    /// The pill's time is up.
    func endPill() {
        hidePill()
        sendWaitingDeletion()
        showNextPill()
    }

    /// Once only, also when it is clicked twice.
    func run(_ action: PillAction, of clicked: Pill) {
        guard pill?.id == clicked.id else { return }
        if action.leavesPage, photoEditor != nil {
            return showToast("Close the editor first")
        }
        hidePill()
        action.run()
        showNextPill()
    }

    /// Nothing is left of the pill, its undo or a waiting deletion, which isn't carried out.
    func dropPill() {
        accountRound += 1
        waitingDeletion = nil
        lastUndo = nil
        waitingPills = []
        membershipChanges = [:]
        hiddenIds = []
        answerPin(nil)
        hidePill()
    }

    // MARK: - Undo

    func undoLastChange() {
        if let lastUndo { undo(lastUndo) }
    }

    func undo(_ step: UndoStep) {
        // Once only, however it is asked for
        guard lastUndo?.id == step.id else { return }
        lastUndo = nil
        if pill?.undo?.id == step.id { hidePill() }
        if let deletion = waitingDeletion, deletion.id == step.id {
            waitingDeletion = nil
            hiddenIds.subtract(deletion.hides)
            refreshShownLists()
            return showToast("Kept \(deletion.name)", icon: "arrow.uturn.backward")
        }
        Task { await carryOut(step) }
    }

    private func carryOut(_ step: UndoStep) async {
        let round = accountRound
        let notice = Task {
            try await Task.sleep(for: .milliseconds(600))
            guard round == accountRound else { return }
            show(Pill(text: "Undoing…", icon: "arrow.uturn.backward", duration: 60))
        }
        defer { notice.cancel() }
        do {
            let message = try await step.run()
            guard round == accountRound else { return }
            notice.cancel()
            showToast(message, icon: "arrow.uturn.backward")
            if isShowingResults { await performSearch() }
        } catch {
            guard round == accountRound else { return }
            notice.cancel()
            if error is CancellationError {
                // The PIN wasn't entered, so it can still be undone
                if lastUndo == nil { lastUndo = step }
                if pill?.text == "Undoing…" { hidePill() }
            } else if error is UndoProblem {
                showToast("Couldn't undo: \(error.localizedDescription)")
            } else {
                showToast("Couldn't undo: \(error.localizedDescription)", actions: [.tryAgain { await self.carryOut(step) }])
            }
        }
    }

    /// Immich refuses a request for many items when a single one is gone. This leaves such items out and returns the others.
    static func withoutRefused(_ ids: [String], _ request: ([String]) async throws -> Void) async throws -> [String] {
        var waiting = ids.isEmpty ? [] : [ids], done: [String] = [], refusals = 0
        while let part = waiting.popLast() {
            do {
                try await request(part)
                done += part
            } catch {
                switch error {
                case ImmichAPIError.httpError(statusCode: 400, _), ImmichAPIError.notFound: refusals += 1
                default: throw error
                }
                guard refusals <= 40 else { throw error }
                if part.count > 1 {
                    let half = part.count / 2
                    waiting += [Array(part[..<half]), Array(part[half...])]
                } else if ids.count == 1 {
                    throw error
                }
            }
        }
        return done
    }

    nonisolated static func items(_ count: Int) -> String { "\(count) item\(count == 1 ? "" : "s")" }

    /// For names in a sentence, which must not make the pill wider than the window.
    nonisolated static func quoted(_ name: String) -> String {
        "\"\(name.count > 40 ? name.prefix(38) + "…" : name[...])\""
    }

    /// "Restored 3 items", or how many of them.
    nonisolated static func undone(_ done: Int, of total: Int, _ text: (String) -> String) throws -> String {
        guard done > 0 else { throw UndoProblem.changedMeanwhile }
        return done == total ? text(items(total)) : text("\(done) of \(items(total))") + ". The rest changed in the meantime."
    }

    // MARK: - Deleting once the pill is gone

    func deleteLater(_ name: String, _ text: String, hiding ids: Set<String>, send: @escaping @MainActor () async throws -> String) {
        sendWaitingDeletion()
        // An earlier attempt has nothing left to try again
        waitingPills.removeAll { !$0.about.isDisjoint(with: ids) }
        let step = UndoStep(title: "Delete \(name)") { "" }
        waitingDeletion = WaitingDeletion(id: step.id, name: name, hides: ids, send: send)
        hiddenIds.formUnion(ids)
        show(Pill(text: text, icon: "trash", undo: step, duration: Self.undoTime))
    }

    /// Whoever takes the deletion first, this or its undo, is the only one to have it.
    func sendWaitingDeletion() {
        guard let deletion = waitingDeletion else { return }
        waitingDeletion = nil
        if lastUndo?.id == deletion.id { lastUndo = nil }
        let round = accountRound
        Task { await send(deletion, round: round) }
    }

    /// Not carried out, as when immac quits.
    func dropWaitingDeletion() {
        guard let deletion = waitingDeletion else { return }
        waitingDeletion = nil
        if lastUndo?.id == deletion.id { lastUndo = nil }
        hiddenIds.subtract(deletion.hides)
        hidePill()
    }

    private func send(_ deletion: WaitingDeletion, round: Int) async {
        guard round == accountRound else { return }
        do {
            let message = try await deletion.send()
            guard round == accountRound else { return }
            // They stay hidden, as a list asked for earlier may still have them
            refreshShownLists()
            show(Pill(text: message, icon: "trash", duration: 3), afterCurrent: true)
        } catch {
            guard round == accountRound else { return }
            hiddenIds.subtract(deletion.hides)
            staleLists.formUnion([.albums, .tags])
            refreshShownLists()
            let text = error is DeletionProblem ? error.localizedDescription : "Couldn't delete \(deletion.name): \(error.localizedDescription)"
            let again = PillAction.tryAgain {
                self.hiddenIds.formUnion(deletion.hides)
                await self.send(deletion, round: round)
            }
            show(Pill(text: text, icon: "exclamationmark.triangle.fill", actions: [again], duration: Self.undoTime, about: deletion.hides), afterCurrent: true)
        }
    }

    /// Deletes an album once the pill is gone, after moving `contents` to the trash. The album is kept when that fails.
    func deleteAlbum(_ album: AlbumDTO, movingToTrash contents: [String] = []) {
        let name = Self.quoted(album.albumName), id = album.id
        let round = accountRound
        var waiting = contents, moved = 0
        selectedAssetIds.removeAll()
        deleteLater(name, "Deleting \(name)" + (contents.isEmpty ? "" : " and \(Self.items(contents.count))"), hiding: [id]) { [self] in
            if !waiting.isEmpty {
                let ids = waiting.filter(isCurrent)
                guard !ids.contains(where: isBeingRemoved) else {
                    throw DeletionProblem(errorDescription: "\(name) was kept, because some of its items are still being moved.")
                }
                do {
                    if !ids.isEmpty { try await delete(ids, force: false) }
                } catch {
                    throw DeletionProblem(errorDescription: "\(name) was kept, because its items couldn't be moved to the trash: \(error.localizedDescription)")
                }
                (waiting, moved) = ([], ids.count)
            }
            guard round == accountRound else { throw CancellationError() }
            do {
                try await apiClient.deleteAlbum(id: id)
            } catch where !contents.isEmpty {
                throw DeletionProblem(errorDescription: "The items were moved to the trash, but \(name) couldn't be deleted: \(error.localizedDescription)")
            }
            staleLists.insert(.albums)
            return "Deleted \(name)" + (moved == 0 ? "" : " and moved \(Self.items(moved)) to Trash")
        }
    }

    /// Immich deletes the tags inside it as well.
    func deleteTag(id: String, name: String) {
        let ids = tags.filter { $0.id == id || $0.value.hasPrefix(name + "/") }.map(\.id)
        deleteLater("the tag \(Self.quoted(name))", "Deleting the tag \(Self.quoted(name))", hiding: Set(ids + [id])) { [self] in
            try await apiClient.deleteTag(id: id)
            staleLists.insert(.tags)
            return "Deleted the tag \(Self.quoted(name))"
        }
    }

    func deleteSharedLink(id: String, name: String?) {
        let link = name.map { "the link to \(Self.quoted($0))" } ?? "the shared link"
        deleteLater(link, "Deleting \(link)", hiding: [id]) { [self] in
            try await apiClient.deleteSharedLink(id: id)
            return "Deleted \(link)"
        }
    }

    // MARK: - The PIN of the Locked Folder

    /// Photos in the Locked Folder can only be changed after entering the PIN. Returns whether it was needed.
    func unlockForUndo() async throws -> Bool {
        if try await apiClient.fetchAuthStatus().isElevated == true { return false }
        answerPin(nil)
        let pin = await withCheckedContinuation { continuation in
            pinAnswer = continuation
            isAskingForPin = true
        }
        guard let pin, !pin.isEmpty else { throw CancellationError() }
        try await apiClient.unlockSession(pinCode: pin)
        return true
    }

    func answerPin(_ pin: String?) {
        let answer = pinAnswer
        pinAnswer = nil
        if isAskingForPin { isAskingForPin = false }
        answer?.resume(returning: pin)
    }
}
