import AppKit

/// What to add to the grid and take out of it to get from one layout to the next.
struct GridChanges {
    private(set) var removedSections = IndexSet()
    private(set) var addedSections = IndexSet()
    /// Places in the old layout, outside the removed sections.
    private(set) var removed: Set<IndexPath> = []
    /// Places in the new layout, outside the added sections.
    private(set) var added: Set<IndexPath> = []

    var isEmpty: Bool { removedSections.isEmpty && addedSections.isEmpty && removed.isEmpty && added.isEmpty }

    private static let most = 300

    /// `nil` when loading the grid again is the simpler way.
    init?(from old: JustifiedGridLayoutResult, to new: JustifiedGridLayoutResult) {
        guard !old.sections.isEmpty, !new.sections.isEmpty, old.groupByMonth == new.groupByMonth,
              // A photo that is in a list twice has one place only
              old.assetIndexPaths.count == old.sections.reduce(0, { $0 + $1.items.count }),
              new.assetIndexPaths.count == new.sections.reduce(0, { $0 + $1.items.count }) else { return nil }
        let oldMonths = Dictionary(old.sections.map { ($0.monthKey, $0.sectionIndex) }) { first, _ in first }
        let newMonths = Dictionary(new.sections.map { ($0.monthKey, $0.sectionIndex) }) { first, _ in first }
        removedSections = IndexSet(old.sections.filter { newMonths[$0.monthKey] == nil }.map(\.sectionIndex))
        addedSections = IndexSet(new.sections.filter { oldMonths[$0.monthKey] == nil }.map(\.sectionIndex))
        guard removedSections.count + addedSections.count < 50 else { return nil }

        var lastSection = -1
        for section in new.sections {
            guard let oldIndex = oldMonths[section.monthKey] else { continue }
            guard oldIndex > lastSection else { return nil }
            lastSection = oldIndex
            let oldSection = old.sections[oldIndex]
            var a = 0, b = 0
            while a < oldSection.items.count || b < section.items.count {
                if a < oldSection.items.count, b < section.items.count, oldSection.items[a].id == section.items[b].id {
                    a += 1
                    b += 1
                    continue
                }
                if a < oldSection.items.count, new.assetIndexPaths[oldSection.items[a].id]?.section != section.sectionIndex {
                    removed.insert(IndexPath(item: a, section: oldIndex))
                    a += 1
                } else if b < section.items.count, old.assetIndexPaths[section.items[b].id]?.section != oldIndex {
                    added.insert(IndexPath(item: b, section: section.sectionIndex))
                    b += 1
                } else if a < oldSection.items.count, b < section.items.count {
                    return nil // In another order
                }
                guard removed.count + added.count <= Self.most else { return nil }
            }
        }
    }
}
