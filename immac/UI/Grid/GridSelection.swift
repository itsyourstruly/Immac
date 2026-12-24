import Foundation

/// Works out what a click with Shift or Command held selects.
///
/// Shift selects everything from the first item to the clicked one, and clicking again moves that
/// end. What was selected with Command before stays selected.
struct GridSelection {
    private var anchor: String?
    /// The selection when the anchor was set, which a range adds to.
    private var base: Set<String> = []
    /// What the last click here led to. A different selection means something else changed it since.
    private var result: Set<String> = []

    mutating func toggle(_ id: String, in selected: Set<String>) -> Set<String> {
        result = selected.symmetricDifference([id])
        base = result
        anchor = result.contains(id) ? id : nil
        return result
    }

    /// `items` are all items in the order they are shown. With `sameTypeOnly`, a range that starts
    /// at a video selects only videos, and one that starts at a photo only photos.
    mutating func extend(to id: String, in selected: Set<String>, items: [AssetRecord], sameTypeOnly: Bool) -> Set<String> {
        if selected != result || anchor.map(selected.contains) != true {
            anchor = items.first { selected.contains($0.id) }?.id
            base = selected
        }
        guard let end = items.firstIndex(where: { $0.id == id }) else { return selected }
        guard let start = anchor.flatMap({ anchor in items.firstIndex { $0.id == anchor } }) else {
            anchor = id
            base = [id]
            result = [id]
            return result
        }
        let isVideo = items[start].isVideo
        let range = items[min(start, end)...max(start, end)].filter { !sameTypeOnly || $0.isVideo == isVideo }
        result = base.union(range.map(\.id))
        return result
    }
}
