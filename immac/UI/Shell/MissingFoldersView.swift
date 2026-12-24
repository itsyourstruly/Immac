import SwiftUI

/// Names the watched folders that are missing, above the storage bar.
struct MissingFoldersView: View {
    let folders: [WatchedFolder]
    let onSelect: (Set<UUID>) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private static let maxLines = 3
    /// The system's yellow is too pale to read on a light sidebar.
    private static let deepYellow = Color(red: 0.56, green: 0.40, blue: 0)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if folders.count > Self.maxLines {
                line(Text("\(folders.count) folders"), folders: folders)
            } else {
                ForEach(folders) { folder in
                    line(Text((folder.path as NSString).lastPathComponent), folders: [folder])
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.top, 10)
    }

    private func line(_ name: Text, folders: [WatchedFolder]) -> some View {
        Button {
            onSelect(Set(folders.map(\.id)))
        } label: {
            HStack(spacing: 0) {
                name
                    .truncationMode(.middle)
                Text(" missing")
                    .fixedSize()
            }
            .lineLimit(1)
            .font(.caption.weight(.medium))
            .foregroundStyle(colorScheme == .dark ? Color.yellow : Self.deepYellow)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(folders.map(\.path).joined(separator: "\n"))
        .accessibilityHint("Opens the watched folders in Settings")
        .transition(.opacity)
    }
}
