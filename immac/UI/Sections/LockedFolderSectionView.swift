import SwiftUI

struct LockedFolderSectionView: View {
    @Bindable var appState: AppState
    @State private var isUnlocked = false
    @State private var pinCode = ""
    @State private var loadedAssets: [AssetRecord] = []
    private var lockedAssets: [AssetRecord] { appState.current(loadedAssets, in: [.locked]) }
    @State private var isBusy = false
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if isUnlocked {
                VStack(spacing: 0) {
                    HStack {
                        Label("Locked Folder Unlocked", systemImage: "lock.open.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            Task { await lockVault() }
                        } label: {
                            Label("Lock Vault", systemImage: "lock.fill")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(14)
                    Divider()

                    if isLoading {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if lockedAssets.isEmpty {
                        EmptyPageView("Locked Folder is Empty")
                    } else {
                        PhotoGridCollectionView(
                            assets: lockedAssets,
                            groupByMonth: appState.settings.groupByMonth,
                            targetRowHeight: CGFloat(appState.settings.gridRowHeight),
                            matchAspect: appState.settings.matchAspectRatio,
                            targetColumns: appState.settings.gridColumns,
                            stackCounts: [:],
                            expandedStackIds: [],
                            imageCache: appState.imageCache,
                            apiClient: appState.apiClient,
                            bridge: appState.gridBridge,
                            selectedAssetIds: $appState.selectedAssetIds,
                            isTrashMode: false,
                            onOpenAsset: { asset, rect in
                                appState.openViewer(assets: lockedAssets, selectedAssetId: asset.id, sourceRect: rect)
                            },
                            onToggleStack: { _ in },
                            onToggleFavorite: { assets in Task { await appState.toggleFavorite(assets) } },
                            onDeleteOrTrash: { ids in Task { await appState.moveToTrash(ids: ids) } },
                            onRestore: { _ in },
                            onCopyAssets: { SharingHelper.copyAssetsToPasteboard($0, apiClient: appState.apiClient, appState: appState) },
                            onShareAssets: { assets, anchor in SharingHelper.shareAssets(assets, anchorView: anchor, apiClient: appState.apiClient, appState: appState) },
                            onDownloadOriginal: { asset in Task { await appState.downloadOriginalWithSavePanel(asset: asset) } },
                            onAddToAlbum: { _ in },
                            onTagAssets: { _ in },
                            onScrollChanged: { _, _, _, _ in },
                            onLayoutUpdated: { _ in },
                            onMoveTo: appState.moveHandler
                        )
                    }
                }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "lock.rectangle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("Locked Folder")
                        .font(.title2.weight(.semibold))
                    Text("Enter your Immich PIN code to unlock this private vault.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    SecureField("PIN Code", text: $pinCode)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .onSubmit { Task { await unlockVault() } }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    Button(isBusy ? "Unlocking…" : "Unlock") {
                        Task { await unlockVault() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isBusy || pinCode.isEmpty)
                }
                .padding(32)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: isUnlocked) {
            guard isUnlocked else { return }
            await appState.loadAndFollow { changes in
                changes.assets.values.contains { $0.place == .locked } || loadedAssets.contains { changes.updated.contains($0.id) }
            } load: { isQuiet in
                try await loadAssets(isQuiet: isQuiet)
            }
        }
        .onDisappear {
            if isUnlocked {
                Task { await lockVault() }
            }
        }
    }

    private func unlockVault() async {
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await appState.apiClient.unlockSession(pinCode: pinCode)
            pinCode = ""
            isLoading = true
            isUnlocked = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadAssets(isQuiet: Bool) async throws {
        defer { isLoading = false }
        do {
            let assets = try await appState.apiClient.fetchLockedAssets().map {
                var record = AssetRecord(from: $0)
                record.visibility = AssetDestination.locked.rawValue
                return record
            }.sorted { $0.localDateTime > $1.localDateTime }
            guard isUnlocked, !Task.isCancelled else { return }
            if assets != loadedAssets { loadedAssets = assets }
        } catch {
            if !isQuiet, !Task.isCancelled { appState.showToast("Couldn't load the Locked Folder: \(error.localizedDescription)") }
            throw error
        }
    }

    private func lockVault() async {
        try? await appState.apiClient.lockSession()
        isUnlocked = false
        loadedAssets = []
        pinCode = ""
    }
}
