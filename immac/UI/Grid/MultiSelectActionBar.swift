import SwiftUI

/// The bar at the bottom of a page for the selected photos.
struct MultiSelectActionBar: View {
    let selectedCount: Int
    let actions: [SelectionBarAction]
    /// Whether everything selected is a favorite.
    let isFavorite: Bool
    let isEnabled: (SelectionBarAction) -> Bool
    /// For everything but downloading and sharing.
    let perform: (SelectionBarAction) -> Void
    let onDownloadArchive: () -> Void
    let onDownloadOriginal: () -> Void
    let onShare: (NSView?) -> Void
    let onClearSelection: () -> Void

    @State private var shareAnchorView: NSView?
    @State private var showDownloadPopover: Bool = false

    var body: some View {
        SelectionBarFrame(selectedCount: selectedCount) {
            ForEach(actions) { button(for: $0) }
        } close: {
            Button(action: onClearSelection) {
                SelectionBarIcon.close
            }
            .modifier(BarButton())
            .help("Clear Selection (Esc)")
        }
    }

    @ViewBuilder
    private func button(for action: SelectionBarAction) -> some View {
        switch action {
        case .download:
            Button { showDownloadPopover.toggle() } label: { SelectionBarIcon(action: action) }
                .modifier(BarButton())
                .help(action.title)
                .disabled(!isEnabled(action))
                .popover(isPresented: $showDownloadPopover, arrowEdge: .top) {
                    DownloadFormatPopover(
                        onArchive: {
                            showDownloadPopover = false
                            onDownloadArchive()
                        },
                        onOriginal: {
                            showDownloadPopover = false
                            onDownloadOriginal()
                        }
                    )
                }
        case .share:
            Button { onShare(shareAnchorView) } label: { SelectionBarIcon(action: action) }
                .modifier(BarButton())
                .help(action.title)
                .background(AnchorViewProbe { shareAnchorView = $0 })
        default:
            Button(role: action == .trash || action == .deletePermanently ? .destructive : nil) {
                perform(action)
            } label: {
                SelectionBarIcon(action: action, isFavorite: isFavorite)
            }
            .modifier(BarButton())
            .help(action != .favorite ? action.title : isFavorite ? "Remove from Favorites (F)" : "Add to Favorites (F)")
            .accessibilityLabel(action != .favorite ? action.title : isFavorite ? "Remove from Favorites" : "Add to Favorites")
            .disabled(!isEnabled(action))
        }
    }
}

/// How the bar looks around its icons, on a page and in Settings.
struct SelectionBarFrame<Icons: View, Close: View>: View {
    let selectedCount: Int
    @ViewBuilder let icons: Icons
    @ViewBuilder let close: Close

    var body: some View {
        HStack(spacing: SelectionBarIcon.spacing) {
            Text("\(selectedCount) Selected")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .padding(.leading, 8)
                .padding(.trailing, 4)

            Divider()
                .frame(height: 18)

            icons
            close
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: Capsule())
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
    }
}

struct SelectionBarIcon: View {
    let action: SelectionBarAction
    var isFavorite = false

    static let size: CGFloat = 26
    static let spacing: CGFloat = 6

    @Environment(\.isEnabled) private var isEnabled

    static var close: some View { Image(systemName: "xmark").frame(width: size, height: size) }

    var body: some View {
        icon.frame(width: Self.size, height: Self.size)
    }

    @ViewBuilder
    private var icon: some View {
        switch action {
        case .lock: HoverIcon(name: "lock", first: .red)
        case .unlock: HoverIcon(name: "lock.open", first: .red)
        case .unarchive: HoverIcon(name: "tray.and.arrow.up", first: .red)
        case .removeFromAlbum: HoverIcon(name: "rectangle.stack.slash", first: .red)
        case .addToAlbum: HoverIcon(name: "rectangle.stack.badge.plus", first: .blue)
        case .tag: HoverIcon(name: "tag", first: .blue)
        case .download: HoverIcon(name: "arrow.down.circle", second: .blue)
        case .favorite where isFavorite: Image(systemName: "heart.fill").foregroundStyle(.red)
        case .favorite: HoverIcon(name: "heart", first: .red)
        case .share: HoverIcon(name: "square.and.arrow.up", second: .blue)
        case .trash: HoverIcon(name: "trash", first: .red)
        case .restore: always("arrow.uturn.backward", .blue)
        case .deletePermanently: always("trash", .red)
        }
    }

    private func always(_ name: String, _ color: Color) -> some View {
        Image(systemName: name).foregroundStyle(isEnabled ? AnyShapeStyle(color) : AnyShapeStyle(.tertiary))
    }
}

extension EnvironmentValues {
    @Entry var isBarButtonHovered = false
    /// For icons outside of a button. Inside one, they take its color.
    @Entry var barIconColor: Color?
}

/// Tells the icon in a button when the mouse is over it. macOS draws such a button itself, and inside it nothing notices the mouse.
private struct BarButton: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .buttonStyle(.borderless)
            .environment(\.isBarButtonHovered, isHovered)
            .onHover { isHovered = $0 }
    }
}

/// An icon in a `BarButton` that shows some of its parts in color under the mouse. Which part is the first or second is up to the symbol.
private struct HoverIcon: View {
    let name: String
    var first: Color?
    var second: Color?

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isBarButtonHovered) private var isHovered
    @Environment(\.barIconColor) private var plainColor

    private var isColored: Bool { isHovered && isEnabled && (first ?? second) != nil }

    /// The other parts keep the color of the button, which `Color.primary` isn't.
    private func style(_ color: Color?) -> AnyShapeStyle { (color ?? plainColor).map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary) }

    var body: some View {
        // Both are always there, so nothing moves and the icon looks like any other without the mouse
        ZStack {
            Image(systemName: name)
                .opacity(isColored ? 0 : 1)
            Image(systemName: name)
                .symbolRenderingMode(.palette)
                .foregroundStyle(style(first), style(second))
                .opacity(isColored ? 1 : 0)
                .accessibilityHidden(true)
        }
        .animation(.easeOut(duration: 0.1), value: isColored)
        .frame(width: 26, height: 26)
    }
}

struct AnchorViewProbe: NSViewRepresentable {
    let onReady: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            onReady(view)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            onReady(nsView)
        }
    }
}
