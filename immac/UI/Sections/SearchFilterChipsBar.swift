import SwiftUI

struct SearchFilterChipsBar: View {
    @Bindable var appState: AppState
    @State private var showDatePopover: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            ForEach(SearchModeChip.allCases) { mode in
                Button {
                    appState.searchMode = mode
                    Task { await appState.performSearch() }
                } label: {
                    Text(mode.rawValue)
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .tint(appState.searchMode == mode ? .accentColor : nil)
                .controlSize(.small)
            }

            Divider()
                .frame(height: 16)

            Toggle(isOn: Binding(
                get: { appState.searchVideosOnly },
                set: {
                    appState.searchVideosOnly = $0
                    Task { await appState.performSearch() }
                }
            )) {
                Label("Videos", systemImage: "video")
                    .font(.caption.weight(.medium))
            }
            .toggleStyle(.button)
            .controlSize(.small)

            Toggle(isOn: Binding(
                get: { appState.searchFavoritesOnly },
                set: {
                    appState.searchFavoritesOnly = $0
                    Task { await appState.performSearch() }
                }
            )) {
                Label("Favorites", systemImage: "heart")
                    .font(.caption.weight(.medium))
            }
            .toggleStyle(.button)
            .tint(.red)
            .controlSize(.small)

            if !appState.people.isEmpty {
                Menu {
                    Button("Any Person") {
                        appState.searchPersonId = nil
                        Task { await appState.performSearch() }
                    }
                    Divider()
                    ForEach(appState.people.prefix(40)) { person in
                        Button(person.name.isEmpty ? "Unnamed Person" : person.name) {
                            appState.searchPersonId = person.id
                            Task { await appState.performSearch() }
                        }
                    }
                } label: {
                    Label(activePersonName ?? "People", systemImage: "person")
                        .font(.caption.weight(.medium))
                }
                .controlSize(.small)
            }

            if !appState.cities.isEmpty {
                Menu {
                    Button("Any Place") {
                        appState.searchCity = nil
                        Task { await appState.performSearch() }
                    }
                    Divider()
                    ForEach(appState.cities.prefix(50), id: \.self) { city in
                        Button(city) {
                            appState.searchCity = city
                            Task { await appState.performSearch() }
                        }
                    }
                } label: {
                    Label(appState.searchCity ?? "Places", systemImage: "mappin.and.ellipse")
                        .font(.caption.weight(.medium))
                }
                .controlSize(.small)
            }

            // Native macOS Graphical Calendar Dropdown Popover (outside ScrollView so popover always anchors reliably!)
            Button {
                showDatePopover.toggle()
            } label: {
                Label(dateLabel, systemImage: "calendar")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .tint((appState.searchDateAfter != nil || appState.searchDateBefore != nil) ? .accentColor : nil)
            .controlSize(.small)
            .popover(isPresented: $showDatePopover, arrowEdge: .bottom) {
                DateRangePicker(
                    draft: DateRangeDraft(from: appState.searchDateAfter, to: appState.searchDateBefore), oldestYear: oldestYear
                ) { range in
                    (appState.searchDateAfter, appState.searchDateBefore) = range.moments
                    showDatePopover = false
                    Task { await appState.performSearch() }
                }
            }

            Spacer(minLength: 0)

            if !appState.searchQueryOrFiltersEmpty {
                Button("Clear") {
                    appState.clearSearch()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .task { appState.refreshShownLists() }
    }

    private var activePersonName: String? {
        guard let id = appState.searchPersonId,
              let person = appState.people.first(where: { $0.id == id }) else { return nil }
        return person.name.isEmpty ? "Unnamed" : person.name
    }

    /// The year of the oldest photo or video in the library.
    private var oldestYear: Int {
        let thisYear = Calendar.current.component(.year, from: Date())
        let oldest = (appState.timelineAssets + appState.archivedAssets).lazy.map(\.localDateTime).filter { !$0.isEmpty }.min()
        return min(oldest.flatMap { Int($0.prefix(4)) } ?? thisYear, thisYear)
    }

    private var dateLabel: String {
        func text(_ date: Date) -> String {
            let isThisYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
            return date.formatted(isThisYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
        }
        return switch (appState.searchDateAfter, appState.searchDateBefore) {
        case let (after?, before?): "\(text(after)) – \(text(before))"
        case let (after?, nil): "From \(text(after))"
        case let (nil, before?): "Until \(text(before))"
        case (nil, nil): "Date Range"
        }
    }
}
