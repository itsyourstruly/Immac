import SwiftUI

struct DuplicatesSectionView: View {
    @Bindable var appState: AppState
    @State private var groups: [DuplicateGroupDTO] = []
    @State private var selectedKeepIds: [String: String] = [:]
    @State private var isLoading = false
    /// Goes up to look for duplicates again.
    @State private var round = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if isLoading {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                } else if groups.isEmpty {
                    EmptyPageView("No Duplicates")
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
        .toolbar {
            if !appState.isViewerVisible {
                ToolbarItem(placement: .primaryAction) {
                    Button { [round = $round] in
                        round.wrappedValue += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Look for Duplicates Again")
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .task(id: [round, appState.duplicatesRevision]) {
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
        // When the server refuses, the group stays so it can be tried again
        if !trashIds.isEmpty, await !appState.moveToTrash(
            ids: trashIds, message: "Kept 1 item and moved \(trashIds.count) to Trash",
            alsoUndo: { [appState] in
                // The group is gone once it was sorted out, so the photos are put together again
                try? await appState.apiClient.bulkUpdateAssets(
                    BulkAssetUpdateRequest(ids: group.assets.map(\.id), duplicateId: group.duplicateId)
                )
                appState.duplicatesRevision += 1
            },
            retry: { await resolve(group: group) }
        ) { return }
        try? await appState.apiClient.deleteDuplicateGroup(id: group.duplicateId)
        groups.removeAll { $0.id == group.id }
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
