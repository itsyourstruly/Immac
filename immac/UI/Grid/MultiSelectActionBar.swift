import SwiftUI

struct MultiSelectActionBar: View {
    let selectedCount: Int
    let isTrashMode: Bool
    let canDelete: Bool
    let canUpdate: Bool
    var canDownload: Bool = true
    var canAddToAlbum: Bool = true
    var canTag: Bool = true
    var extra: SelectionBarExtra?
    var onExtra: () -> Void = {}
    let onFavorite: () -> Void
    let onAddToAlbum: () -> Void
    let onTag: () -> Void
    let onDownloadArchive: () -> Void
    let onDownloadOriginal: () -> Void
    let onShare: (NSView?) -> Void
    let onTrashOrRestore: () -> Void
    let onClearSelection: () -> Void

    @State private var shareAnchorView: NSView?
    @State private var showDownloadPopover: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Text("\(selectedCount) Selected")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .padding(.leading, 8)
                .padding(.trailing, 4)

            Divider()
                .frame(height: 18)

            if isTrashMode {
                Button {
                    onTrashOrRestore()
                } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canDelete)
            } else {
                if let extra {
                    Button(action: onExtra) {
                        Image(systemName: extra.systemImage)
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.borderless)
                    .help(extra.title)
                }

                // Order: Add to Album, Tag, Download, Favorite, Share, Trash, X
                if canAddToAlbum {
                    Button {
                        onAddToAlbum()
                    } label: {
                        Image(systemName: "rectangle.stack.badge.plus")
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.borderless)
                    .help("Add to Album")
                }

                if canTag {
                    Button {
                        onTag()
                    } label: {
                        Image(systemName: "tag")
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.borderless)
                    .help("Tags")
                }

                Button {
                    showDownloadPopover.toggle()
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.borderless)
                .help("Download")
                .disabled(!canDownload)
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

                Button {
                    onFavorite()
                } label: {
                    Image(systemName: "heart")
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.borderless)
                .help("Toggle Favorite (F)")
                .disabled(!canUpdate)

                Button {
                    onShare(shareAnchorView)
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.borderless)
                .help("Share")
                .background(AnchorViewProbe { shareAnchorView = $0 })

                Button(role: .destructive) {
                    onTrashOrRestore()
                } label: {
                    Image(systemName: "trash")
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.borderless)
                .help("Move to Trash")
                .disabled(!canDelete)
            }

            Button {
                onClearSelection()
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.borderless)
            .help("Clear Selection (Esc)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: Capsule())
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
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
