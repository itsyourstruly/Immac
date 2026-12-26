import SwiftUI

struct SidebarView: View {
    static let maxWidth: CGFloat = 300

    @Bindable var appState: AppState
    @Environment(\.openSettings) private var openSettings

    private struct PageGroup: Identifiable {
        let group: SidebarGroup?
        var pages: [SidebarSection] = []
        var id: String { group?.rawValue ?? "top" }
    }

    /// Enabled pages in the order set in Settings, split at each group heading. Groups with no pages are left out.
    private var pageGroups: [PageGroup] {
        var groups = [PageGroup(group: nil)]
        for item in appState.settings.sidebarItems {
            if let group = item.group {
                groups.append(PageGroup(group: group))
            } else if item.isEnabled, let page = item.section, appState.isAvailable(page) {
                groups[groups.count - 1].pages.append(page)
            }
        }
        return groups.filter { !$0.pages.isEmpty }
    }

    private var missingFolders: [WatchedFolder] {
        appState.settings.watchedFolders.filter { appState.missingWatchedFolders.contains($0.id) }
    }

    var body: some View {
        List(selection: $appState.selectedSection) {
            ForEach(pageGroups) { pageGroup in
                Section {
                    if let group = pageGroup.group {
                        DisclosureGroup(appState.settings.title(of: group), isExpanded: expansion(of: group)) {
                            rows(for: pageGroup.pages)
                        }
                    } else {
                        rows(for: pageGroup.pages)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        // A bar rather than an inset, so pages fade out behind it instead of showing through the text
        .bottomBar {
            VStack(spacing: 0) {
                if !missingFolders.isEmpty {
                    MissingFoldersView(folders: missingFolders) { ids in
                        appState.settingsTab = .folder
                        appState.selectedWatchedFolders = ids
                        openSettings()
                    }
                    .transition(.opacity)
                }
                if appState.settings.showServerStorage {
                    StorageBarView(
                        summary: appState.storageSummary,
                        isLoading: appState.isLoadingStorage
                    )
                }
            }
            .animation(.easeInOut(duration: 0.25), value: missingFolders)
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
        }
        // The panel on the right opens as wide as this, but never narrower than its controls need (SidePanelSlide.widths)
        .navigationSplitViewColumnWidth(min: 180, ideal: 240, max: Self.maxWidth)
    }

    private func rows(for pages: [SidebarSection]) -> some View {
        ForEach(pages) { page in
            Label(page.title, systemImage: page.systemImage)
                .tag(page)
        }
    }

    private func expansion(of group: SidebarGroup) -> Binding<Bool> {
        Binding(
            get: { appState.expandedSidebarGroups.contains(group) },
            set: { isExpanded in
                if isExpanded {
                    appState.expandedSidebarGroups.insert(group)
                } else {
                    appState.expandedSidebarGroups.remove(group)
                }
            }
        )
    }
}
