import SwiftUI
import AppKit

struct AccountPopoverView: View {
    @Bindable var appState: AppState
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Circle()
                    .fill(Color.accentColor.opacity(0.2))
                    .frame(width: 40, height: 40)
                    .overlay {
                        Text(initials)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text(appState.currentUser?.name ?? appState.credentials?.userName ?? "Account")
                        .font(.subheadline.weight(.semibold))
                    Text(appState.currentUser?.email ?? appState.credentials?.userEmail ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                if let url = appState.credentials?.serverURL {
                    HStack(spacing: 6) {
                        Image(systemName: "server.rack")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text(ImmichAPIClient.displayServerURL(from: url))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                HStack(spacing: 6) {
                    Circle()
                        .fill(appState.connectionMode.color)
                        .frame(width: 8, height: 8)
                        .frame(width: 16)
                    Text(appState.connectionMode.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let version = appState.serverVersion {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text("Server v\(version)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if appState.credentials?.authMode == .apiKey {
                    HStack(spacing: 6) {
                        Image(systemName: "key")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text(appState.capabilities.isRestricted ? "API Key (Restricted)" : "API Key (Full Access)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Divider()

            HStack {
                Button {
                    appState.showAccountPopover = false
                    openSettings()
                } label: {
                    Label("Settings…", systemImage: "gearshape")
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Sign Out", role: .destructive) {
                    appState.showAccountPopover = false
                    Task { await appState.signOut() }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(14)
        .frame(width: 280)
        .task { await appState.loadServerVersion() }
    }

    private var initials: String {
        let name = appState.currentUser?.name ?? appState.credentials?.userName ?? "IM"
        let parts = name.split(separator: " ").prefix(2)
        let letters = parts.compactMap { $0.first }.map { String($0).uppercased() }.joined()
        return letters.isEmpty ? "IM" : letters
    }
}
