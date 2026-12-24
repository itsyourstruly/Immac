import SwiftUI

struct SidebarView: View {
    @Bindable var appState: AppState

    private let primarySections: [SidebarSection] = [.library, .albums, .favorites, .shared, .trash]
    private let utilitySections: [SidebarSection] = [.people, .places, .memories, .tags, .duplicates, .lockedFolder]

    var body: some View {
        List(selection: $appState.selectedSection) {
            Section {
                ForEach(primarySections) { section in
                    Label(section.title, systemImage: section.systemImage)
                        .tag(section)
                }
            }

            Section {
                DisclosureGroup("Explore", isExpanded: $appState.utilitiesExpanded) {
                    ForEach(utilitySections) { section in
                        Label(section.title, systemImage: section.systemImage)
                            .tag(section)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            StorageBarView(
                summary: appState.storageSummary,
                isLoading: appState.isLoadingStorage
            )
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
        }
        .navigationSplitViewColumnWidth(min: 200, ideal: 225, max: 280)
    }
}
