import SwiftUI

struct MemoriesSectionView: View {
    @Bindable var appState: AppState
    @State private var memories: [MemoryDTO] = []
    @State private var isLoading = false

    var body: some View {
        let shown = memories
            .map { (memory: $0, records: appState.current($0.assets.map { AssetRecord(from: $0) })) }
            .filter { !$0.records.isEmpty }
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("Memories")
                    .font(.title2.weight(.semibold))

                if isLoading {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                } else if shown.isEmpty {
                    EmptyPageView("No Memories Today")
                    .padding(.top, 60)
                } else {
                    ForEach(shown, id: \.memory.id) { memory, records in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(memoryTitle(memory))
                                    .font(.headline)
                                Spacer()
                                Text("\(records.count) item(s)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(records) { asset in
                                        MemoryAssetTile(asset: asset, imageCache: appState.imageCache)
                                            .heroSourceTile(assetId: asset.id, bridge: appState.gridBridge)
                                            .onTapGesture {
                                                let rect = appState.gridBridge.rectForAsset(asset.id, includeSelectionZoom: false)
                                                appState.openViewer(assets: records, selectedAssetId: asset.id, sourceRect: rect)
                                            }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
        .task {
            isLoading = true
            await appState.loadAndFollow { changes in
                changes.hasMemories || !changes.restored.isEmpty
                    || memories.contains { $0.assets.contains { changes.updated.contains($0.id) } }
            } load: { _ in
                defer { isLoading = false }
                let list = try await appState.apiClient.fetchMemories()
                if list != memories { memories = list }
            }
        }
    }

    private func memoryTitle(_ memory: MemoryDTO) -> String {
        if let year = memory.data?.year {
            let currentYear = Calendar.current.component(.year, from: Date())
            let diff = max(1, currentYear - year)
            return "\(diff) Year\(diff == 1 ? "" : "s") Ago (\(year))"
        }
        return String(memory.memoryAt.prefix(10))
    }
}

private struct MemoryAssetTile: View {
    let asset: AssetRecord
    let imageCache: ImageCacheManager
    @State private var image: NSImage?

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else if let placeholder = ThumbHashDecoder.image(from: asset.thumbhash) {
                    Image(nsImage: placeholder)
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle().fill(Color.primary.opacity(0.08))
                }
            }
            .frame(width: 180, height: 180)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            if asset.isVideo, let dur = MediaFormatting.formatDuration(asset.duration) {
                Text(dur)
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                    .padding(6)
            }
        }
        .contentShape(Rectangle())
        .task(id: asset.id) {
            image = try? await imageCache.loadImage(
                assetId: asset.id,
                variant: .thumbnail,
                thumbhash: asset.thumbhash,
                maxPixelSize: 400
            )
        }
    }
}
