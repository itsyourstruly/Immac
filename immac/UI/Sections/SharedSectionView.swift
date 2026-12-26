import SwiftUI

struct SharedSectionView: View {
    @Bindable var appState: AppState

    enum Tab: String, CaseIterable, Identifiable {
        case albums = "Shared Albums"
        case partners = "Partners"
        case links = "Shared Links"
        var id: String { rawValue }
    }

    @State private var tab: Tab = .albums
    @State private var selectedAlbum: AlbumDTO?
    @State private var loadedAlbums: [AlbumDTO] = []
    private var sharedAlbums: [AlbumDTO] { loadedAlbums.filter { !appState.hiddenIds.contains($0.id) } }
    @State private var partners: [PartnerDTO] = []
    @State private var loadedLinks: [SharedLinkDTO] = []
    private var sharedLinks: [SharedLinkDTO] { loadedLinks.filter { !appState.hiddenIds.contains($0.id) } }
    @State private var isLoading = false

    private let columns = [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 18)]

    init(appState: AppState) {
        self.appState = appState
        _tab = State(initialValue: appState.remembered(\.sharedTab))
        _selectedAlbum = State(initialValue: appState.remembered(\.sharedAlbum))
    }

    var body: some View {
        Group {
            if let album = selectedAlbum {
                AlbumDetailView(
                    appState: appState,
                    album: album,
                    backTitle: "Shared",
                    onBack: { selectedAlbum = nil },
                    onChanged: { await loadSharedAlbums() }
                )
                .id(album.id)
            } else {
                overview
            }
        }
        .onChange(of: tab, initial: true) { appState.pageMemory.sharedTab = tab }
        .onChange(of: selectedAlbum, initial: true) { appState.pageMemory.sharedAlbum = selectedAlbum }
        .task {
            await appState.loadAndFollow { changes in
                changes.hasAlbumEdits || !changes.albums.isEmpty || !changes.assets.isEmpty || !changes.othersUpdated.isEmpty
            } load: { isQuiet in
                if isQuiet { await loadSharedAlbums() } else { await loadAll() }
            }
        }
        .onChange(of: appState.albumContentsRevision) {
            Task { await loadSharedAlbums() }
        }
        .onChange(of: appState.askedSyncs) {
            Task { await loadAll(isQuiet: true) }
        }
    }

    private var overview: some View {
        Group {
            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    switch tab {
                    case .albums:
                        if sharedAlbums.isEmpty {
                            EmptyPageView("No Shared Albums")
                                .padding(.top, 60)
                        } else {
                            LazyVGrid(columns: columns, spacing: 20) {
                                ForEach(sharedAlbums) { album in
                                    AlbumCardView(album: album, imageCache: appState.imageCache)
                                        .onTapGesture {
                                            appState.selectedAssetIds.removeAll()
                                            selectedAlbum = album
                                        }
                                }
                            }
                            .padding(20)
                        }
                    case .partners:
                        if partners.isEmpty {
                            EmptyPageView("No Partners")
                                .padding(.top, 60)
                        } else {
                            LazyVStack(spacing: 10) {
                                ForEach(partners) { partner in
                                    HStack(spacing: 12) {
                                        Circle()
                                            .fill(Color.accentColor.opacity(0.2))
                                            .frame(width: 40, height: 40)
                                            .overlay {
                                                Text(String(partner.name.prefix(1)).uppercased())
                                                    .font(.headline)
                                            }
                                        VStack(alignment: .leading) {
                                            Text(partner.name).font(.subheadline.weight(.semibold))
                                            if let email = partner.email {
                                                Text(email).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Text(partner.inTimeline == true ? "In Timeline" : "Hidden")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(12)
                                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                                }
                            }
                            .padding(20)
                        }
                    case .links:
                        if sharedLinks.isEmpty {
                            EmptyPageView("No Shared Links")
                                .padding(.top, 60)
                        } else {
                            LazyVStack(spacing: 10) {
                                ForEach(sharedLinks) { link in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(link.description?.isEmpty == false ? link.description! : (link.album?.albumName ?? "Shared Link"))
                                                .font(.subheadline.weight(.semibold))
                                            HStack(spacing: 8) {
                                                Text(link.type)
                                                    .font(.caption2.weight(.medium))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.primary.opacity(0.08), in: Capsule())
                                                if link.allowDownload == true {
                                                    Text("Downloadable").font(.caption2).foregroundStyle(.secondary)
                                                }
                                                if let expires = link.expiresAt {
                                                    Text("Expires \(expires.prefix(10))").font(.caption2).foregroundStyle(.secondary)
                                                }
                                            }
                                        }
                                        Spacer()
                                        Button("Copy Link") {
                                            if let base = appState.credentials?.serverURL {
                                                let urlStr = "\(ImmichAPIClient.displayServerURL(from: base))/share/\(link.key)"
                                                NSPasteboard.general.clearContents()
                                                NSPasteboard.general.setString(urlStr, forType: .string)
                                                appState.showToast("Copied share link", icon: "link")
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        Button(role: .destructive) {
                                            let name = link.description.flatMap { $0.isEmpty ? nil : $0 } ?? link.album?.albumName
                                            appState.deleteSharedLink(id: link.id, name: name)
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                    .padding(12)
                                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                                }
                            }
                            .padding(20)
                        }
                    }
                }
            }
        }
        .toolbar {
            if !appState.isViewerVisible {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Picker("Shared", selection: $tab) {
                            ForEach(Tab.allCases) { t in
                                Text(t.rawValue).tag(t)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } label: {
                        Image(systemName: "person.2.crop.square.stack")
                    }
                    .help(tab.rawValue)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
    }

    private func loadSharedAlbums() async {
        // Immich v3+ ignores the `shared` query and returns every album, so filter here too.
        if let list = try? await appState.apiClient.fetchAlbums(shared: true) {
            let shared = list.filter { $0.shared != false }
            if shared != loadedAlbums { loadedAlbums = shared }
            if let album = selectedAlbum, let latest = shared.first(where: { $0.id == album.id }) { selectedAlbum = latest }
        }
    }

    private func loadAll(isQuiet: Bool = false) async {
        if !isQuiet { isLoading = true }
        defer { isLoading = false }
        async let a: Void = loadSharedAlbums()
        async let p = try? appState.apiClient.fetchPartners(direction: "shared-by")
        async let l = try? appState.apiClient.fetchSharedLinks()
        let (_, sp, sl) = await (a, p, l)
        if let sp { partners = sp }
        if let sl { loadedLinks = sl }
    }
}
