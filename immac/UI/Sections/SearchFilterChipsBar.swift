import SwiftUI

struct SearchFilterChipsBar: View {
    @Bindable var appState: AppState
    @State private var showDatePopover: Bool = false
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        HStack(spacing: 14) {
            Menu {
                Picker("Search by", selection: searching($appState.searchMode)) {
                    ForEach(SearchModeChip.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                icon("line.3.horizontal.decrease")
            }
            .help("Search by \(appState.searchMode.rawValue)")
            .accessibilityLabel("Search by")
            .accessibilityValue(appState.searchMode.rawValue)

            Button { searching($appState.searchVideosOnly).wrappedValue.toggle() } label: {
                icon(appState.searchVideosOnly ? "video.fill" : "video", color: appState.searchVideosOnly ? .blue : nil)
            }
            .help("Videos Only")
            .accessibilityLabel("Videos Only")
            .accessibilityAddTraits(appState.searchVideosOnly ? .isSelected : [])

            if appState.searchScope.kind != .favorites {
                Button { searching($appState.searchFavoritesOnly).wrappedValue.toggle() } label: {
                    icon(appState.searchFavoritesOnly ? "heart.fill" : "heart", color: appState.searchFavoritesOnly ? .red : nil)
                }
                .help("Favorites Only")
                .accessibilityLabel("Favorites Only")
                .accessibilityAddTraits(appState.searchFavoritesOnly ? .isSelected : [])
            }

            if !appState.people.isEmpty {
                Menu {
                    Button("Any Person") { searching($appState.searchPersonId).wrappedValue = nil }
                    Divider()
                    ForEach(appState.people.prefix(40)) { person in
                        Button(person.name.isEmpty ? "Unnamed" : person.name) {
                            searching($appState.searchPersonId).wrappedValue = person.id
                        }
                    }
                } label: {
                    icon(appState.searchPersonId == nil ? "person" : "person.fill", color: appState.searchPersonId == nil ? nil : .blue)
                }
                .help(activePersonName.map { "Person: \($0)" } ?? "People")
                .accessibilityLabel("People")
                .accessibilityValue(activePersonName ?? "Any Person")
            }

            if !appState.cities.isEmpty {
                Menu {
                    Button("Any Place") { searching($appState.searchCity).wrappedValue = nil }
                    Divider()
                    ForEach(appState.cities.prefix(50), id: \.self) { city in
                        Button(city) { searching($appState.searchCity).wrappedValue = city }
                    }
                } label: {
                    icon("mappin.and.ellipse", color: appState.searchCity == nil ? nil : .blue)
                }
                .help(appState.searchCity.map { "Place: \($0)" } ?? "Places")
                .accessibilityLabel("Places")
                .accessibilityValue(appState.searchCity ?? "Any Place")
            }

            Button { showDatePopover.toggle() } label: {
                // There is no filled calendar
                icon("calendar", color: hasDates ? .blue : nil)
            }
            .help(hasDates ? "Dates: \(dateLabel)" : dateLabel)
            .accessibilityLabel("Date Range")
            .accessibilityValue(hasDates ? dateLabel : "Any Date")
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
                Button { appState.clearSearch() } label: { icon("xmark") }
                    .help("Clear Search")
                    .accessibilityLabel("Clear Search")
            }
        }
        .buttonStyle(.plain)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        // Outside the toolbar, macOS doesn't gray icons in a window in the background
        .opacity(appearsActive ? 1 : 0.4)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .task { appState.refreshShownLists() }
    }

    private var hasDates: Bool { appState.searchDateAfter != nil || appState.searchDateBefore != nil }

    private func icon(_ name: String, color: Color? = nil) -> some View {
        Image(systemName: name)
            .font(.system(size: 14))
            .toolbarIconColor(color)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
    }

    /// Searches again with the changed option.
    private func searching<Value>(_ option: Binding<Value>) -> Binding<Value> {
        Binding { option.wrappedValue } set: { newValue in
            option.wrappedValue = newValue
            Task { await appState.performSearch() }
        }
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
