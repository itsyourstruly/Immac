import SwiftUI

struct DuplicatesSectionView: View {
    @Bindable var appState: AppState
    @State private var groups: [DuplicateGroupDTO] = []
    @State private var selectedKeepIds: [String: String] = [:]
    @State private var isLoading = false
    @State private var isTrashing = false
    @State private var confirmTrashAll = false
    @State private var isPermanent = false
    /// Goes up to look for duplicates again.
    @State private var round = 0

    /// All photos but the ones to keep.
    private var trashCount: Int { groups.reduce(0) { $0 + max(0, $1.assets.count - 1) } }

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
                                        try? await appState.apiClient.dismissDuplicateGroups(ids: [group.duplicateId])
                                        groups.removeAll { $0.id == group.id }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button("Keep Selected & Trash Others") {
                                    Task { await resolve([choice(for: group)].compactMap { $0 }) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(!appState.capabilities.canDelete || isTrashing)
                            }

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    let keepId = choice(for: group)?.keepId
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
                .withoutGlass()

                if trashCount > 0 {
                    ToolbarItem(placement: .primaryAction) {
                        Button(role: .destructive) { [appState, isPermanent = $isPermanent, isShown = $confirmTrashAll] in
                            Task { await Self.askToTrashAll(appState, isPermanent: isPermanent, isShown: isShown) }
                        } label: {
                            HStack(spacing: 4) {
                                Text("(\(trashCount.formatted()))")
                                    .monospacedDigit()
                                Image(systemName: "trash")
                            }
                            .toolbarIconColor(.red)
                        }
                        .help("Trash All Duplicates")
                        .disabled(!appState.capabilities.canDelete || isLoading || isTrashing)
                    }
                    .withoutGlass()
                }
            }
        }
        .confirmationDialog(
            trashCount == 1 ? "Trash 1 duplicate?" : "Trash all \(trashCount.formatted()) duplicates?",
            isPresented: $confirmTrashAll,
            titleVisibility: .visible
        ) {
            Button(isPermanent ? "Delete Permanently" : "Trash All Duplicates", role: .destructive) {
                Task { await resolve(groups.compactMap(choice)) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(isPermanent
                ? "The item marked Keep in each group stays. Your server's trash is turned off, so all others are deleted for good."
                : "The item marked Keep in each group stays. All others move to Trash.")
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
        }
    }

    private func choice(for group: DuplicateGroupDTO) -> DuplicateChoice? { DuplicateChoice(group, picked: selectedKeepIds[group.id]) }

    private func resolve(_ choices: [DuplicateChoice]) async {
        isTrashing = true
        defer { isTrashing = false }
        // When the server refuses, the groups stay so it can be tried again
        guard await appState.trashDuplicates(choices, retry: { await resolve(choices) }) else { return }
        let done = Set(choices.map(\.group.id))
        groups.removeAll { done.contains($0.id) }
    }

    /// Without a trash on the server the photos would be gone for good, and the question has to say so.
    private static func askToTrashAll(_ appState: AppState, isPermanent: Binding<Bool>, isShown: Binding<Bool>) async {
        do {
            isPermanent.wrappedValue = try await !appState.apiClient.isTrashEnabled()
            isShown.wrappedValue = true
        } catch {
            appState.showToast("Couldn't reach the server: \(error.localizedDescription)")
        }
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
