import SwiftUI

/// Editing tools for the open photo, in the sidebar on the right.
struct PhotoEditSidebar: View {
    @Bindable var session: PhotoEditSession
    @Bindable var appState: AppState

    @AppStorage("editorCropOpen") private var showsCrop = false
    @AppStorage("editorRotateOpen") private var showsRotate = false
    @AppStorage("editorFiltersOpen") private var showsFilters = false
    @AppStorage("editorAdjustOpen") private var showsAdjust = false
    @AppStorage("editorSpeedOpen") private var showsSpeed = false
    /// Where the pointer was when a slider was pressed.
    @State private var sliderPress: CGPoint = .zero

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Text("Edit")
                    .font(.headline)
                if !session.asset.isVideo {
                    Button { toggleMarkup() } label: {
                        Image(systemName: session.isMarkingUp ? "pencil.tip.crop.circle.fill" : "pencil.tip.crop.circle")
                            .foregroundStyle(session.isMarkingUp ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    }
                    .help("Markup")
                    .accessibilityLabel("Markup")
                    .accessibilityAddTraits(session.isMarkingUp ? .isSelected : [])
                    .disabled(!session.isReady || session.isSaving)
                }
                Spacer()
                Button { session.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .help("Undo (⌘Z)")
                    .disabled(!session.canUndo)
                Button { session.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                    .help("Redo (⇧⌘Z)")
                    .disabled(!session.canRedo)
            }
            .buttonStyle(.borderless)

            if let error = session.loadError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Try Again") {
                    Task { await session.load(from: appState.apiClient) }
                }
            } else if !session.isReady {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Opening the original…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                tools
                    .disabled(session.isSaving)
            }

            if !session.isReady { Spacer(minLength: 0) }

            if session.asset.livePhotoVideoId != nil {
                Text("The edit is saved as a still photo. The Live Photo stays under it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            footer
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .confirmationDialog(session.discardQuestion, isPresented: $session.isConfirmingDiscard) {
            Button("Discard Changes", role: .destructive) { appState.discardPhotoEdit() }
            Button("Keep Editing", role: .cancel) {}
        }
    }

    private var tools: some View {
        VStack(spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    section("Crop", isOpen: cropOpen) { shapes }
                    Divider()
                    section("Rotate and Flip", isOpen: $showsRotate) { rotation }
                    Divider()
                    if session.video != nil {
                        section("Speed and Volume", isOpen: $showsSpeed) { speedAndVolume }
                    } else {
                        section("Filters", isOpen: $showsFilters) { filters }
                        Divider()
                        section("Adjust", isOpen: $showsAdjust) { adjustments }
                        Divider()
                        section("Repair", isOpen: repairOpen) { repair }
                        Divider()
                        section("Background", isOpen: $session.isBackgroundOpen) { background }
                    }
                }
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.automatic)
            .padding(.horizontal, -16)

            if session.video != nil {
                Button { Task { await appState.saveVideoFrame() } } label: {
                    Label(session.isSavingFrame ? "Saving Frame…" : "Save Frame as Photo", systemImage: "camera")
                        .font(.callout)
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .help("Adds the frame you see to your library as a new photo")
                .disabled(session.isSavingFrame)
            }

            HStack {
                Text("Hold to Compare")
                    .font(.callout)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(session.isComparing ? 0.16 : 0.06), in: Capsule())
                    .contentShape(Capsule())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in session.isComparing = true }
                            .onEnded { _ in session.isComparing = false }
                    )
                Spacer()
                Button("Reset") { session.reset() }
                    .disabled(session.edit == PhotoEdit())
            }
        }
    }

    private var shapes: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
            ForEach(PhotoEditSession.Shape.allCases) { shape in
                chip(shape.rawValue, isOn: session.shape == shape) { session.choose(shape) }
            }
            Button { session.swapShapeDirection() } label: {
                Image(systemName: session.isTall ? "rectangle.portrait" : "rectangle")
                    .frame(maxWidth: .infinity, minHeight: 26)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .help("Switch Between Tall and Wide")
            .disabled(session.shape.ratio == nil || session.shape == .square)
        }
        .help("Hold Shift or Command while dragging to crop both sides")
    }

    /// The crop handles come back with the Crop section.
    private var cropOpen: Binding<Bool> {
        Binding { showsCrop } set: { isOpen in
            showsCrop = isOpen
            if isOpen {
                session.setMarkingUp(false)
                session.setRepairing(false)
            }
        }
    }

    /// Painting starts with opening the section and ends with closing it.
    private var repairOpen: Binding<Bool> {
        Binding { session.isRepairing } set: { isOpen in
            if isOpen { showsCrop = false }
            session.setRepairing(isOpen)
        }
    }

    private var repair: some View {
        VStack(alignment: .leading, spacing: 8) {
            slider("Brush Size", value: $session.brushSize, range: PhotoEditSession.brushSizes, resetTo: 24, decimals: 0, isEdit: false)
                .help("Smaller with [ and larger with ]")
            note("Paint over a spot or speck to remove it. Zoom in for small ones. It looks for a matching place nearby, or Option-click one yourself.")
            if session.repairSource != nil {
                chip("Find the Place Automatically", isOn: false) { session.repairSource = nil }
            }
            if let problem = session.repairProblem { note(problem) }
        }
    }

    private func toggleMarkup() {
        if !session.isMarkingUp { withAnimation(.spring(duration: 0.25, bounce: 0)) { showsCrop = false } }
        session.setMarkingUp(!session.isMarkingUp)
    }

    @ViewBuilder
    private var background: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let current = session.edit.background {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 2), spacing: 6) {
                    chip("Transparent", isOn: current.fill == .transparent) { session.fillBackground(with: .transparent) }
                    chip("White", isOn: current.fill == .white) { session.fillBackground(with: .white) }
                    chip("Black", isOn: current.fill == .black) { session.fillBackground(with: .black) }
                    chip("Blur", isOn: current.fill == .blur) { session.fillBackground(with: .blur) }
                }
                ColorPicker("Color", selection: backgroundColor, supportsOpacity: false)
                    .font(.callout)
                if session.canPickSubjects { note("Click a subject in the photo to leave it out or bring it back.") }
                chip("Restore Background", isOn: false) { session.restoreBackground() }
            } else if session.isFindingSubjects {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for the subject…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 26)
            } else {
                chip("Remove Background", isOn: false) { Task { await session.removeBackground() } }
                if let problem = session.backgroundProblem { note(problem) }
            }
        }
    }

    private var backgroundColor: Binding<Color> {
        Binding {
            guard case let .color(color) = session.edit.background?.fill else { return .blue }
            return Color(.displayP3, red: color.x, green: color.y, blue: color.z)
        } set: { newValue in
            guard let color = NSColor(newValue).usingColorSpace(.displayP3) else { return }
            session.fillBackground(with: .color(SIMD3(color.redComponent, color.greenComponent, color.blueComponent)))
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var rotation: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                iconButton("rotate.left", "Rotate Left") { session.turn(clockwise: false) }
                iconButton("rotate.right", "Rotate Right") { session.turn(clockwise: true) }
                iconButton("arrow.left.and.right.righttriangle.left.righttriangle.right", "Flip") { session.flip() }
            }
            .disabled(!session.canTurn)
            .help(session.canTurn ? "" : "Photos with marks can be turned on macOS 27 and later")
            angleSlider("Straighten", \.straighten)
            angleSlider("Vertical", \.vertical)
                .help("Enlarges the top or the bottom")
            angleSlider("Horizontal", \.horizontal)
                .help("Enlarges the left or the right side")
            if session.isMarkingUp, session.edit.vertical != 0 || session.edit.horizontal != 0 || (!PhotoMarkup.canMove && session.edit.straighten != 0) {
                note("The photo is shown without perspective while you draw. Your marks follow it afterwards.")
            }
        }
    }

    private var speedAndVolume: some View {
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 6), spacing: 6) {
                ForEach(VideoClip.speeds, id: \.self) { speed in
                    chip("\(speed.formatted())×", isOn: session.edit.clip.speed == speed) { session.setSpeed(speed) }
                }
            }
            slider("Volume", value: binding(\.clip.volume) { $0.rounded() }, range: 0...100, resetTo: 100, decimals: 0)
            chip("Mute", isOn: session.edit.clip.volume == 0) { session.toggleMute() }
        }
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    filterButton(nil)
                    ForEach(PhotoColor.Filter.allCases) { filterButton($0) }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 2)
            }
            .padding(.horizontal, -16)

            if session.edit.color.filter != nil {
                slider("Strength", value: binding(\.color.filterStrength) { $0.rounded() }, range: 0...100, resetTo: 100, decimals: 0)
            }
        }
    }

    private func filterButton(_ filter: PhotoColor.Filter?) -> some View {
        let isOn = session.edit.color.filter == filter
        return Button { session.choose(filter) } label: {
            VStack(spacing: 4) {
                Group {
                    if let preview = session.filterPreviews[filter] {
                        Image(decorative: preview, scale: 1)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color.primary.opacity(0.06)
                    }
                }
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(isOn ? Color.accentColor : .primary.opacity(0.08), lineWidth: isOn ? 2.5 : 1)
                )
                Text(filter?.rawValue ?? "None")
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(isOn ? .primary : .secondary)
            }
            .frame(width: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var adjustments: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { Task { await session.adjustAutomatically() } } label: {
                Label("Auto", systemImage: "wand.and.stars")
                    .font(.callout)
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .help("Adjust Light and Color Automatically")

            ForEach(PhotoColor.Adjustment.allCases) { adjustment in
                slider(
                    adjustment.rawValue, value: binding(\.color[adjustment]) { abs($0) < 2 ? 0 : $0.rounded() },
                    range: adjustment.range, resetTo: 0, decimals: 0
                )
            }
        }
    }

    private var footer: some View {
        HStack {
            if let message = session.savingMessage {
                ProgressView().controlSize(.small)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Button("Cancel") { appState.cancelPhotoEdit() }
                Spacer()
                Menu {
                    Button("Save as Copy") { Task { await appState.savePhotoEdit(asCopy: true) } }
                } label: {
                    Text("Save")
                } primaryAction: {
                    Task { await appState.savePhotoEdit(asCopy: false) }
                }
                .menuStyle(.button)
                .buttonStyle(.borderedProminent)
                .fixedSize()
                .disabled(!session.isReady || !session.hasChanges)
            }
        }
        .frame(minHeight: 28)
    }

    /// Snaps to zero when close to it, so it is easy to get back to.
    private func angleSlider(_ title: String, _ value: WritableKeyPath<PhotoEdit, Double>) -> some View {
        slider(
            title, value: binding(value) { abs($0) < 0.6 ? 0 : ($0 * 10).rounded() / 10 },
            range: -45...45, resetTo: 0, decimals: 1
        )
    }

    private func binding(_ value: WritableKeyPath<PhotoEdit, Double>, rounding: @escaping (Double) -> Double) -> Binding<Double> {
        Binding {
            session.edit[keyPath: value]
        } set: { newValue in
            session.update { $0[keyPath: value] = rounding(newValue) }
        }
    }

    private func slider(
        _ title: String, value: Binding<Double>, range: ClosedRange<Double>, resetTo start: Double, decimals: Int, isEdit: Bool = true
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.callout)
                .lineLimit(1)
                .frame(width: 72, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if isEdit { session.beginChange() }
                    value.wrappedValue = start
                    if isEdit { session.endChange() }
                }
            Slider(value: value, in: range) { isEditing in
                if isEditing {
                    sliderPress = NSApp.currentEvent?.locationInWindow ?? .zero
                    if isEdit { session.beginChange() }
                } else {
                    // A double-click goes back to the default. The slider keeps its clicks to itself, so count them here.
                    if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount == 2,
                       hypot(event.locationInWindow.x - sliderPress.x, event.locationInWindow.y - sliderPress.y) < 4 {
                        value.wrappedValue = start
                    }
                    if isEdit { session.endChange() }
                }
            }
            .controlSize(.small)
            .accessibilityLabel(title)
            Text(value.wrappedValue, format: .number.precision(.fractionLength(decimals)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
    }

    private func section(_ title: String, isOpen: Binding<Bool>, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.spring(duration: 0.25, bounce: 0)) { isOpen.wrappedValue.toggle() }
            } label: {
                HStack {
                    Text(title)
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isOpen.wrappedValue ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen.wrappedValue ? "Expanded" : "Collapsed")

            if isOpen.wrappedValue {
                content()
                    .transition(.opacity)
            }
        }
    }

    private func chip(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(isOn ? Color.white : .primary)
                .frame(maxWidth: .infinity, minHeight: 26)
                .background(isOn ? Color.accentColor : Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func iconButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(maxWidth: .infinity, minHeight: 30)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}
