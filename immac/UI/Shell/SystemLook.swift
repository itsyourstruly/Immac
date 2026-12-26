import SwiftUI

/// What looks different before macOS 26, which brought the glass. Everything else in the app looks the same on both.
extension View {
    /// The glass behind bars and buttons that lie over photos. Before macOS 26 it is frosted.
    /// - Parameter isAlwaysDark: Whether the frosted one stays dark in light mode too, for white icons.
    @ViewBuilder
    func barBackground(in shape: some Shape, isInteractive: Bool = false, isAlwaysDark: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(isInteractive ? .regular.interactive() : .regular, in: shape)
        } else {
            background { FrostedBackground(shape: shape, isAlwaysDark: isAlwaysDark) }
        }
    }

    /// A bar below a list, which the rows fade out behind. Before macOS 26 it has a frosted background instead.
    @ViewBuilder
    func bottomBar(@ViewBuilder content: () -> some View) -> some View {
        if #available(macOS 26.0, *) {
            safeAreaBar(edge: .bottom, spacing: 0, content: content)
        } else {
            safeAreaInset(edge: .bottom, spacing: 0) {
                content().background(.bar)
            }
        }
    }
}

private struct FrostedBackground<S: Shape>: View {
    let shape: S
    let isAlwaysDark: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        shape.fill(.regularMaterial)
            .overlay { shape.stroke(.primary.opacity(0.12), lineWidth: 0.5) }
            .environment(\.colorScheme, isAlwaysDark ? .dark : colorScheme)
    }
}

extension ToolbarContent {
    /// Without the glass that macOS 26 puts behind toolbar buttons. Before that there is none.
    @ToolbarContentBuilder
    func withoutGlass() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

/// Symbols that macOS 15 doesn't have. They would be missing there without any error.
enum SystemSymbol {
    static var removeFromAlbum: String {
        if #available(macOS 26.0, *) { "rectangle.stack.slash" } else { "rectangle.stack.badge.minus" }
    }
}
