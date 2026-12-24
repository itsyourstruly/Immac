import SwiftUI

struct DuplicatesSectionView: View {
    @Bindable var appState: AppState
    @State private var groups: [DuplicateGroupDTO] = []
    @State private var selectedKeepIds: [String: String] = [:]
    @State private var isLoading = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Duplicates")
                        .font(.title2.weight(.semibold))
                    Spacer()
                    Button {
                        Task { await loadDuplicates() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                }

                if isLoading {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                } else if groups.isEmpty {
                    ContentUnavailableView(
                        "No Duplicates Found",
                        systemImage: "checkmark.seal",
                        description: Text("Your Immich library has no pending duplicate groups.")
                    )
                    .padding(.top, 60)
                } else {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("\(group.assets.count) Similar Items")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Button("Dismiss") {
                                    Task {
                                        try? await appState.apiClient.deleteDuplicateGroup(id: group.duplicateId)
                                        groups.removeAll { $0.id == group.id }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button("Keep Selected & Trash Others") {
                                    Task { await resolve(group: group) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(!appState.capabilities.canDelete)
                            }

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    let keepId = selectedKeepIds[group.id] ?? group.assets.first?.id
                                    ForEach(group.assets) { dto in
                                        let isKeep = (dto.id == keepId)
                                        DuplicateCandidateCard(
                                            dto: dto,
                                            isSelectedToKeep: isKeep,
                                            imageCache: appState.imageCache
                                        )
                                        .onTapGesture {
                                            selectedKeepIds[group.id] = dto.id
                                        }
                                    }
                                }
                            }
                        }
                        .padding(14)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
                    }
                }
            }
            .padding(20)
        }
        .task {
            await loadDuplicates()
        }
    }

    private func loadDuplicates() async {
        isLoading = true
        defer { isLoading = false }
        if let fetched = try? await appState.apiClient.fetchDuplicates() {
            groups = fetched
            for g in fetched where selectedKeepIds[g.id] == nil {
                // Default to keeping the largest file
                let largest = g.assets.max {
                    ($0.exifInfo?.fileSizeInByte ?? 0) < ($1.exifInfo?.fileSizeInByte ?? 0)
                }
                selectedKeepIds[g.id] = largest?.id ?? g.assets.first?.id
            }
        }
    }

    private func resolve(group: DuplicateGroupDTO) async {
        guard let keepId = selectedKeepIds[group.id] ?? group.assets.first?.id else { return }
        let trashIds = group.assets.map(\.id).filter { $0 != keepId }
        if !trashIds.isEmpty {
            await appState.moveToTrash(ids: trashIds, force: false)
        }
        try? await appState.apiClient.deleteDuplicateGroup(id: group.duplicateId)
        groups.removeAll { $0.id == group.id }
        appState.showToast("Kept 1 item and trashed \(trashIds.count)")
    }
}

private struct DuplicateCandidateCard: View {
    let dto: AssetResponseDTO
    let isSelectedToKeep: Bool
    let imageCache: ImageCacheManager
    @State private var image: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let image {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Rectangle().fill(Color.primary.opacity(0.08))
                    }
                }
                .frame(width: 170, height: 140)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(isSelectedToKeep ? Color.green : Color.clear, lineWidth: 3)
                }

                Text(isSelectedToKeep ? "Keep" : "Trash")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(isSelectedToKeep ? Color.green : Color.red.opacity(0.8), in: Capsule())
                    .padding(6)
            }

            Text(dto.originalFileName ?? dto.id)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            HStack(spacing: 6) {
                if let w = dto.exifInfo?.exifImageWidth ?? dto.width,
                   let h = dto.exifInfo?.exifImageHeight ?? dto.height {
                    Text("\(w)×\(h)")
                }
                if let size = dto.exifInfo?.fileSizeInByte {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .frame(width: 170)
        .contentShape(Rectangle())
        .task(id: dto.id) {
            image = try? await imageCache.loadImage(
                assetId: dto.id,
                variant: .thumbnail,
                thumbhash: dto.thumbhash,
                maxPixelSize: 380
            )
        }
    }
}
