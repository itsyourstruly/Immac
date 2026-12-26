import SwiftUI

/// Shows the selection bar of a page, where clicking an icon turns it off and dragging moves it.
struct SelectionBarSettings: View {
    let settings: AppSettings
    @State private var page = SelectionBarPage.library

    var body: some View {
        let layout = settings.selectionBar(of: page)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Selection Bar")
                    .font(.headline)
                Spacer()
                Picker("Page", selection: $page) {
                    ForEach(SelectionBarPage.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                Button("Apply to All") { settings.applySelectionBarToAll(from: page) }
                    .disabled(!settings.canApplySelectionBarToAll(from: page))
                    .help("Use this order, and which icons are off, on every page that has the same icons")
                Button("Reset") {
                    withAnimation(.snappy(duration: 0.2)) { settings.setSelectionBar(SelectionBarLayout(page), of: page) }
                }
                .disabled(layout == SelectionBarLayout(page))
            }
            Text("Click an icon to turn it off or on. Drag to reorder.")
                .font(.caption)
                .foregroundStyle(.secondary)

            SelectionBarEditor(layout: layout) { settings.setSelectionBar($0, of: page) }
                .id(page)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
    }
}

private struct SelectionBarEditor: View {
    let layout: SelectionBarLayout
    let save: (SelectionBarLayout) -> Void

    /// While an icon is dragged. Saved once it is let go.
    @State private var drag: Drag?

    private struct Drag {
        let action: SelectionBarAction
        let start: Int
        var target: Int
        var distance: CGFloat = 0
    }

    private static let step = SelectionBarIcon.size + SelectionBarIcon.spacing
    private static let animation = Animation.snappy(duration: 0.2)

    /// The order itself only changes at the end. Until then the others just move aside.
    private func offset(at index: Int) -> CGFloat {
        guard let drag else { return 0 }
        if index == drag.start { return drag.distance }
        if index > drag.start, index <= drag.target { return -Self.step }
        if index < drag.start, index >= drag.target { return Self.step }
        return 0
    }

    var body: some View {
        SelectionBarFrame(selectedCount: 3) {
            ForEach(layout.order) { action in
                icon(for: action, at: layout.order.firstIndex(of: action) ?? 0)
            }
        } close: {
            SelectionBarIcon.close
                .foregroundStyle(EditableIcon.gray)
                .accessibilityHidden(true)
        }
    }

    private func icon(for action: SelectionBarAction, at index: Int) -> some View {
        let isDragged = drag?.action == action, offset = offset(at: index)
        return EditableIcon(action: action, isOn: !layout.hidden.contains(action))
            .scaleEffect(isDragged ? 1.15 : 1)
            .offset(x: offset)
            .animation(isDragged ? nil : Self.animation, value: offset)
            .zIndex(isDragged ? 1 : 0)
            .onTapGesture { toggle(action) }
            .gesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .onChanged { move(action, by: $0.translation.width) }
                    .onEnded { _ in drop() }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(action.title)
            .accessibilityValue(layout.hidden.contains(action) ? "Off" : "On")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { toggle(action) }
            .accessibilityAction(named: "Move Left") { shift(action, by: -1) }
            .accessibilityAction(named: "Move Right") { shift(action, by: 1) }
    }

    private func toggle(_ action: SelectionBarAction) {
        var layout = layout
        layout.hidden.formSymmetricDifference([action])
        withAnimation(.easeOut(duration: 0.1)) { save(layout) }
    }

    private func move(_ action: SelectionBarAction, by distance: CGFloat) {
        guard let start = layout.order.firstIndex(of: action), drag == nil || drag?.action == action else { return }
        // It can't leave the icons
        let distance = min(max(distance, -CGFloat(start) * Self.step), CGFloat(layout.order.count - 1 - start) * Self.step)
        drag = Drag(action: action, start: start, target: start + Int((distance / Self.step).rounded()), distance: distance)
    }

    private func drop() {
        guard let drag else { return }
        var layout = layout
        layout.order.remove(at: drag.start)
        layout.order.insert(drag.action, at: drag.target)
        withAnimation(Self.animation) {
            save(layout)
            self.drag = nil
        }
    }

    private func shift(_ action: SelectionBarAction, by step: Int) {
        var layout = layout
        guard let index = layout.order.firstIndex(of: action), layout.order.indices.contains(index + step) else { return }
        layout.order.swapAt(index, index + step)
        save(layout)
    }
}

private struct EditableIcon: View {
    let action: SelectionBarAction
    let isOn: Bool
    /// Like macOS draws the buttons of the real bar.
    static let gray = Color.primary.opacity(0.7)

    @State private var isHovered = false

    var body: some View {
        SelectionBarIcon(action: action)
            .foregroundStyle(Self.gray)
            .environment(\.barIconColor, Self.gray)
            .environment(\.isBarButtonHovered, isHovered)
            .opacity(isOn ? 1 : 0.3)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .help(action.title + (isOn ? "" : " (Off)"))
    }
}
