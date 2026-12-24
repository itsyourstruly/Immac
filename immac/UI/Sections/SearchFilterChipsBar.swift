import SwiftUI

struct SearchFilterChipsBar: View {
    @Bindable var appState: AppState
    @State private var showDatePopover: Bool = false
    @State private var editingEndDate: Bool = false
    @State private var draftStartDate: Date = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var draftEndDate: Date = Date()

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
                draftStartDate = appState.searchDateAfter ?? Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
                draftEndDate = appState.searchDateBefore ?? Date()
                showDatePopover.toggle()
            } label: {
                Label(dateLabel, systemImage: "calendar")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .tint((appState.searchDateAfter != nil || appState.searchDateBefore != nil) ? .accentColor : nil)
            .controlSize(.small)
            .popover(isPresented: $showDatePopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Boundary", selection: $editingEndDate) {
                        Text("From: \(draftStartDate.formatted(date: .abbreviated, time: .omitted))").tag(false)
                        Text("To: \(draftEndDate.formatted(date: .abbreviated, time: .omitted))").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if editingEndDate {
                        DatePicker(
                            "End Date",
                            selection: $draftEndDate,
                            displayedComponents: .date
                        )
                        .datePickerStyle(.graphical)
                        .labelsHidden()
                    } else {
                        DatePicker(
                            "Start Date",
                            selection: $draftStartDate,
                            displayedComponents: .date
                        )
                        .datePickerStyle(.graphical)
                        .labelsHidden()
                    }

                    Divider()

                    HStack {
                        Button("Clear") {
                            appState.searchDateAfter = nil
                            appState.searchDateBefore = nil
                            showDatePopover = false
                            Task { await appState.performSearch() }
                        }
                        .buttonStyle(.bordered)

                        Spacer()

                        Button("Apply") {
                            let start = min(draftStartDate, draftEndDate)
                            let end = max(draftStartDate, draftEndDate)
                            appState.searchDateAfter = Calendar.current.startOfDay(for: start)
                            appState.searchDateBefore = Calendar.current.date(bySettingHour: 23, minute: 59, second: 59, of: end) ?? end
                            showDatePopover = false
                            Task { await appState.performSearch() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(14)
                .frame(width: 290)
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
    }

    private var activePersonName: String? {
        guard let id = appState.searchPersonId,
              let person = appState.people.first(where: { $0.id == id }) else { return nil }
        return person.name.isEmpty ? "Unnamed" : person.name
    }

    private var dateLabel: String {
        if let after = appState.searchDateAfter, let before = appState.searchDateBefore {
            return "\(after.formatted(.dateTime.month(.abbreviated).day())) – \(before.formatted(.dateTime.month(.abbreviated).day()))"
        }
        if let after = appState.searchDateAfter {
            return "From \(after.formatted(.dateTime.month(.abbreviated).day()))"
        }
        if let before = appState.searchDateBefore {
            return "Until \(before.formatted(.dateTime.month(.abbreviated).day()))"
        }
        return "Date Range"
    }
}
