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
    @State private var sharedAlbums: [AlbumDTO] = []
    @State private var partners: [PartnerDTO] = []
    @State private var sharedLinks: [SharedLinkDTO] = []
    @State private var isLoading = false

    private let columns = [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 18)]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Shared", selection: $tab) {
                    ForEach(Tab.allCases) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 380)
                Spacer()
                Button {
                    Task { await loadAll() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
            }
            .padding(16)

            Divider()

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    switch tab {
                    case .albums:
                        if sharedAlbums.isEmpty {
                            ContentUnavailableView("No Shared Albums", systemImage: "person.2", description: Text("Albums shared with or by you appear here."))
                                .padding(.top, 60)
                        } else {
                            LazyVGrid(columns: columns, spacing: 20) {
                                ForEach(sharedAlbums) { album in
                                    AlbumCardView(album: album, imageCache: appState.imageCache)
                                }
                            }
                            .padding(20)
                        }
                    case .partners:
                        if partners.isEmpty {
                            ContentUnavailableView("No Partners", systemImage: "person.2.wave.2", description: Text("Partner libraries shared with your account appear here."))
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
                            ContentUnavailableView("No Shared Links", systemImage: "link", description: Text("Public links you create in Immich appear here."))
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
                                                appState.showToast("Copied share link")
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        Button(role: .destructive) {
                                            Task {
                                                try? await appState.apiClient.deleteSharedLink(id: link.id)
                                                sharedLinks.removeAll { $0.id == link.id }
                                                appState.showToast("Deleted shared link")
                                            }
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
        .task {
            await loadAll()
        }
    }

    private func loadAll() async {
        isLoading = true
        defer { isLoading = false }
        async let a = try? appState.apiClient.fetchAlbums(shared: true)
        async let p = try? appState.apiClient.fetchPartners(direction: "shared-by")
        async let l = try? appState.apiClient.fetchSharedLinks()
        let (sa, sp, sl) = await (a, p, l)
        if let sa { sharedAlbums = sa }
        if let sp { partners = sp }
        if let sl { sharedLinks = sl }
    }
}
