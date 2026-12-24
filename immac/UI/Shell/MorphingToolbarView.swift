import SwiftUI
import AppKit

/// Clean floating viewer action bar mounted inside the fullscreen media viewer overlay.
/// Uses a single native Liquid Glass capsule with borderless buttons (never stacked glass-on-glass).
struct MorphingToolbarView: View {
    @Bindable var appState: AppState
    let namespace: Namespace.ID
    let isViewerActive: Bool
    let uploadPopoverContent: () -> AnyView
    let onViewerShare: (NSView?) -> Void

    @State private var viewerShareAnchor: NSView?

    var body: some View {
        if isViewerActive, let asset = appState.currentViewerAsset {
            HStack(spacing: 4) {
                Button {
                    onViewerShare(viewerShareAnchor)
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .help("Share")
                .background(AnchorViewProbe { viewerShareAnchor = $0 })

                Button {
                    Task { await appState.downloadOriginalWithSavePanel(asset: asset) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .help("Download Original")
                .disabled(!appState.capabilities.canDownload)

                Button(role: .destructive) {
                    Task { await appState.moveToTrash(ids: [asset.id]) }
                } label: {
                    Image(systemName: "trash")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .help("Move to Trash (Delete)")
                .disabled(!appState.capabilities.canDelete)

                Button {
                    Task { await appState.toggleFavorite(ids: [asset.id]) }
                } label: {
                    Image(systemName: asset.isFavorite ? "heart.fill" : "heart")
                        .foregroundStyle(asset.isFavorite ? .red : .primary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .help("Favorite (F)")
                .disabled(!appState.capabilities.canUpdate)

                Button {
                    withAnimation(.spring(duration: 0.25, bounce: 0.0)) {
                        appState.showInspector.toggle()
                    }
                } label: {
                    Image(systemName: appState.showInspector ? "info.circle.fill" : "info.circle")
                        .foregroundStyle(appState.showInspector ? Color.accentColor : .primary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .help("Info Inspector (I)")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .glassEffect(.regular, in: Capsule())
        }
    }
}
