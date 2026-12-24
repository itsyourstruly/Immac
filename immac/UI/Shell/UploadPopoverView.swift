import SwiftUI
import AppKit

struct UploadPopoverView: View {
    @Bindable var uploadManager: UploadManager
    let onSelectMedia: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Upload")
                    .font(.headline)
                Spacer()
                if uploadManager.items.contains(where: { $0.status.isFinished }) {
                    Button("Clear Finished") {
                        uploadManager.clearFinished()
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Button {
                onSelectMedia()
            } label: {
                Label("Select Media…", systemImage: "plus.rectangle.on.folder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            if uploadManager.items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.up.doc")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text("Drag & drop photos, videos, or folders anywhere on the window.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            } else {
                Divider()
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(uploadManager.items) { item in
                            UploadQueueRow(
                                item: item,
                                onCancel: { uploadManager.cancelItem(id: item.id) },
                                onRetry: { uploadManager.retryItem(id: item.id) }
                            )
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .padding(14)
        .frame(width: 320)
    }
}

private struct UploadQueueRow: View {
    let item: UploadQueueItem
    let onCancel: () -> Void
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let thumb = item.thumbnail {
                    Image(nsImage: thumb)
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .overlay {
                            Image(systemName: "photo")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .frame(width: 38, height: 38)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(item.filename)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if item.status == .uploading {
                    ProgressView(value: item.progress)
                        .progressViewStyle(.linear)
                }

                HStack(spacing: 6) {
                    Text(item.status.label)
                        .font(.caption2)
                        .foregroundStyle(statusColor)
                        .lineLimit(1)
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            if item.status.isActive || item.status == .queued {
                Button {
                    onCancel()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            } else if case .failed = item.status {
                Button {
                    onRetry()
                } label: {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            } else if item.status == .completed {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        }
        .padding(.vertical, 2)
    }

    private var statusColor: Color {
        switch item.status {
        case .completed: return .green
        case .duplicate: return .secondary
        case .failed: return .red
        case .cancelled: return .secondary
        default: return .secondary
        }
    }
}
