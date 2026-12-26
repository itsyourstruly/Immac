import SwiftUI
import AppKit

struct UploadPopoverView: View {
    @Bindable var uploadManager: UploadManager
    /// All uploads together.
    let run: TransferRun
    let onSelectMedia: () -> Void
    let onRestore: (UUID, String) -> Void
    let onShowInLibrary: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if uploadManager.items.isEmpty {
                Button(action: onSelectMedia) {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.badge.plus")
                            .font(.title2)
                            .foregroundStyle(.blue)
                        Text("Click to select media, or drag & drop photos, videos, or folders anywhere on the window.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                    .padding(.horizontal, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Select Media")
            } else {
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
                Divider()
                if let fraction = run.fraction {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Uploading \(run.current) of \(run.total) · \(Int(fraction * 100))%")
                            .font(.caption.weight(.medium).monospacedDigit())
                        ProgressView(value: fraction)
                            .progressViewStyle(.linear)
                    }
                }
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(uploadManager.items) { item in
                            UploadQueueRow(
                                item: item,
                                onCancel: { uploadManager.cancelItem(id: item.id) },
                                onRetry: { uploadManager.retryItem(id: item.id) },
                                onRestore: { onRestore(item.id, $0) },
                                onShowInLibrary: onShowInLibrary
                            )
                        }
                    }
                }
                .frame(maxHeight: 280)

                if let title = uploadManager.albumButtonTitle {
                    HStack {
                        if let error = uploadManager.albumError {
                            Text(error)
                                .font(.caption2)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                        }
                        Spacer()
                        Button {
                            Task { await uploadManager.addFinishedToAlbum() }
                        } label: {
                            Label(title, systemImage: "rectangle.stack.badge.plus")
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .controlSize(.small)
                        .disabled(uploadManager.isAddingToAlbum)
                    }
                }
            }
        }
        .padding(uploadManager.items.isEmpty ? 0 : 14)
        .frame(width: 320)
    }
}

private struct UploadQueueRow: View {
    let item: UploadQueueItem
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onRestore: (String) -> Void
    let onShowInLibrary: (String) -> Void

    @State private var isHovering = false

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
                HStack(spacing: 4) {
                    Text(item.filename)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.liveVideoURL != nil {
                        Image(systemName: "livephoto")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .help("Live Photo")
                    }
                }

                if item.status == .uploading {
                    ProgressView(value: item.progress)
                        .progressViewStyle(.linear)
                }

                HStack(spacing: 6) {
                    if isHovering, item.status == .duplicate, let assetId = item.uploadedAssetId {
                        Button(item.isDuplicateTrashed ? "Restore from trash?" : "Show in library") {
                            if item.isDuplicateTrashed { onRestore(assetId) } else { onShowInLibrary(assetId) }
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.blue)
                    } else {
                        Text(item.isDuplicateTrashed ? "Skipped, in Trash" : item.status.label)
                            .font(.caption2)
                            .foregroundStyle(statusColor)
                            .lineLimit(1)
                    }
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
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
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
