import SwiftUI

/// The first and last day being chosen for a search. Either can be left open.
struct DateRangeDraft: Equatable {
    private(set) var from: Date?
    private(set) var to: Date?
    var calendar = Calendar.current
    var today = Date()

    enum End { case from, to }

    subscript(end: End) -> Date? { end == .from ? from : to }

    /// Choosing a day past the other end moves that one along.
    mutating func choose(_ date: Date, as end: End) {
        let day = calendar.startOfDay(for: min(date, today))
        switch end {
        case .from:
            from = day
            if let to, to < day { self.to = day }
        case .to:
            to = day
            if let from, from > day { self.from = day }
        }
    }

    mutating func clear(_ end: End) {
        if end == .from { from = nil } else { to = nil }
    }

    /// The same day in another month and year, or that month's last one, but nothing after today.
    func date(_ date: Date, movedTo month: Int, of year: Int) -> Date {
        var parts = DateComponents(year: year, month: month, day: 1)
        guard let first = calendar.date(from: parts), let days = calendar.range(of: .day, in: .month, for: first) else { return date }
        parts.day = min(calendar.component(.day, from: date), days.count)
        return min(calendar.date(from: parts) ?? first, calendar.startOfDay(for: today))
    }

    /// The very first and last moment of the range.
    var moments: (after: Date?, before: Date?) {
        (from.map { calendar.startOfDay(for: $0) },
         to.flatMap { calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: $0)) }?.addingTimeInterval(-0.001))
    }

    init(from: Date? = nil, to: Date? = nil, calendar: Calendar = .current, today: Date = Date()) {
        (self.calendar, self.today) = (calendar, today)
        if let from { choose(from, as: .from) }
        if let to { choose(to, as: .to) }
    }
}

/// Two calendars side by side, for the first and the last day of a search.
struct DateRangePicker: View {
    @State private var draft: DateRangeDraft
    private let oldestYear: Int
    private let onApply: (DateRangeDraft) -> Void

    init(draft: DateRangeDraft, oldestYear: Int, onApply: @escaping (DateRangeDraft) -> Void) {
        _draft = State(initialValue: draft)
        self.oldestYear = oldestYear
        self.onApply = onApply
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 20) {
                DayPicker(title: "From", end: .from, draft: $draft, oldestYear: oldestYear)
                Divider()
                DayPicker(title: "To", end: .to, draft: $draft, oldestYear: oldestYear)
            }
            .fixedSize()

            Divider()

            HStack {
                Button("Clear Both") {
                    draft.clear(.from)
                    draft.clear(.to)
                    onApply(draft)
                }
                .buttonStyle(.bordered)
                Spacer()
                Button("Apply") { onApply(draft) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .fixedSize()
    }
}

private struct DayPicker: View {
    let title: String
    let end: DateRangeDraft.End
    @Binding var draft: DateRangeDraft
    let oldestYear: Int
    /// Which month the calendar shows while no day is chosen.
    @State private var resting = Date()
    /// Goes up to show the calendar anew, after the month was changed in the menus.
    @State private var turns = 0

    private var chosen: Date? { draft[end] }
    private var shown: Date { chosen ?? resting }
    private var calendar: Calendar { draft.calendar }
    private var month: Int { calendar.component(.month, from: shown) }
    private var year: Int { calendar.component(.year, from: shown) }
    private var thisYear: Int { calendar.component(.year, from: draft.today) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.headline)
                Text(chosen?.formatted(date: .abbreviated, time: .omitted) ?? "Any")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer(minLength: 0)
                // "Set" takes the marked day, in case the calendar ignores a press on a day it already marks
                Button(chosen == nil ? "Set" : "Clear") {
                    if chosen == nil { draft.choose(shown, as: end) } else { draft.clear(end) }
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .accessibilityLabel(chosen == nil ? "Set \(title) to the marked day" : "Clear \(title)")
            }

            HStack(spacing: 6) {
                Picker("Month", selection: Binding(get: { month }, set: { show(month: $0, year: year) })) {
                    ForEach(Array(calendar.standaloneMonthSymbols.enumerated()), id: \.offset) { index, name in
                        Text(name).tag(index + 1)
                            .selectionDisabled(year == thisYear && index + 1 > calendar.component(.month, from: draft.today))
                    }
                }
                Picker("Year", selection: Binding(get: { year }, set: { show(month: month, year: $0) })) {
                    ForEach(Array((min(oldestYear, year)...max(thisYear, year)).reversed()), id: \.self) { year in
                        Text(verbatim: "\(year)").tag(year)
                    }
                }
                .fixedSize()
            }
            .labelsHidden()
            .controlSize(.small)

            DatePicker(title, selection: Binding(get: { shown }, set: { draft.choose($0, as: end) }), in: ...draft.today, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
                .id(turns)
                // The calendar always marks a day, which must not look chosen while there is none
                .saturation(chosen == nil ? 0 : 1)
                .opacity(chosen == nil ? 0.45 : 1)
                .frame(maxWidth: .infinity)
        }
        .fixedSize()
        .onChange(of: chosen) { old, new in
            // Cleared, it stays at the month it showed
            if new == nil, let old { resting = old }
        }
    }

    private func show(month: Int, year: Int) {
        let date = draft.date(shown, movedTo: month, of: year)
        if chosen == nil { resting = date } else { draft.choose(date, as: end) }
        turns += 1
    }
}
