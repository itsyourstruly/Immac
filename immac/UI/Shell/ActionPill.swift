import SwiftUI

/// Tells at the bottom of the page what happened. Clicking it undoes that, or does what else its icon shows under the mouse.
struct ActionPillLayer: View {
    let appState: AppState
    @State private var pin = ""
    @State private var keyMonitor: Any?

    var body: some View {
        VStack {
            Spacer()
            if let pill = appState.pill {
                ActionPill(appState: appState, pill: pill)
                    .padding(.horizontal, 20)
                    .padding(.bottom, (appState.selectedAssetIds.isEmpty || appState.isViewerVisible) ? 20 : 80)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity)
        .alert("Enter Your PIN Code", isPresented: Binding(
            get: { appState.isAskingForPin },
            // The button that closes it may only be handled afterwards
            set: { if !$0 { Task { appState.answerPin(nil) } } }
        )) {
            SecureField("PIN Code", text: $pin)
            Button("Undo") { appState.answerPin(pin) }
            Button("Cancel", role: .cancel) { appState.answerPin(nil) }
        } message: {
            Text("Immich needs it to take items out of the Locked Folder again.")
        }
        .onChange(of: appState.isAskingForPin) { pin = "" }
        .onAppear {
            guard keyMonitor == nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [appState] event in
                guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
                      event.charactersIgnoringModifiers?.lowercased() == "z",
                      appState.canUndo(in: event.window) else { return event }
                if !event.isARepeat { appState.undoLastChange() }
                return nil
            }
        }
        .onDisappear {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            appState.pillHoverChanged(false)
            appState.answerPin(nil)
        }
    }
}

private struct ActionPill: View {
    let appState: AppState
    let pill: Pill
    @State private var isHovered = false

    /// Undoing comes first, and then what else there is.
    private var actions: [PillAction] {
        let undo = pill.undo.map { step in
            PillAction(title: "Undo \(step.title) (⌘Z)", icon: "arrow.uturn.backward") { appState.undo(step) }
        }
        return (undo.map { [$0] } ?? []) + pill.actions
    }

    var body: some View {
        HStack(spacing: 8) {
            if let first = actions.first {
                Button { appState.run(first, of: pill) } label: {
                    label(icon: isHovered ? first.icon : pill.icon)
                        .contentShape(Rectangle())
                }
                .help(first.title)
                .accessibilityHint(first.title)
                ForEach(actions.dropFirst(), id: \.title) { action in
                    Button { appState.run(action, of: pill) } label: {
                        Image(systemName: action.icon)
                            .foregroundStyle(isHovered ? .primary : .secondary)
                            .contentShape(Rectangle())
                    }
                    .help(action.title)
                    .accessibilityLabel(action.title)
                }
            } else {
                label(icon: pill.icon)
            }
        }
        .buttonStyle(.plain)
        .font(.caption.weight(.medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: Capsule())
        .pointerStyle(actions.isEmpty ? nil : .link)
        .onHover { hovering in
            isHovered = hovering
            appState.pillHoverChanged(hovering)
        }
        // Clicks go through a message without anything to do
        .allowsHitTesting(!actions.isEmpty)
    }

    private func label(icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(icon == "arrow.uturn.backward" ? AnyShapeStyle(.blue) : icon == pill.icon ? color : AnyShapeStyle(.primary))
                .frame(width: 16)
                .contentTransition(.symbolEffect(.replace, options: .speed(4)))
                .animation(.easeOut(duration: 0.1), value: icon)
            Text(pill.text)
        }
    }

    private var color: AnyShapeStyle {
        switch pill.icon {
        case "checkmark.circle.fill": AnyShapeStyle(.green)
        case "exclamationmark.triangle.fill": AnyShapeStyle(.orange)
        case "heart.fill": AnyShapeStyle(.red)
        default: AnyShapeStyle(.secondary)
        }
    }
}
