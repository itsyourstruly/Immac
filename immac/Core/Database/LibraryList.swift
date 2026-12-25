import Foundation

/// The Library, Favorites, Archive and Trash in memory, in the order the database returns them: latest first, then by id.
enum LibraryList {
    /// The list with some photos changed, added or taken out, or `nil` if it stays the same.
    /// `records` are those of `ids` that belong in the list now.
    static func updated(_ list: [AssetRecord], replacing ids: Set<String>, with records: [AssetRecord]) -> [AssetRecord]? {
        let places = list.indices.filter { ids.contains(list[$0].id) }
        let records = records.sorted(by: isBefore)
        if places.count == records.count, zip(places, records).allSatisfy({ list[$0].id == $1.id && list[$0].localDateTime == $1.localDateTime }) {
            guard !zip(places, records).allSatisfy({ list[$0] == $1 }) else { return nil }
            var updated = list
            for (place, record) in zip(places, records) { updated[place] = record }
            return updated
        }

        var updated: [AssetRecord] = []
        updated.reserveCapacity(list.count - places.count + records.count)
        // Whole stretches between the changed places are taken over as they are
        var next = 0, leaving = places[...]
        func takeOver(until end: Int) {
            while next < end {
                let stop = min(leaving.first ?? end, end)
                updated.append(contentsOf: list[next..<stop])
                next = stop
                if leaving.first == stop, stop < end {
                    leaving.removeFirst()
                    next += 1
                }
            }
        }
        for record in records {
            // Photos that leave are still in the way with their old date, which is what the list is sorted by
            var low = next, high = list.count
            while low < high {
                let middle = (low + high) / 2
                if isBefore(list[middle], record) { low = middle + 1 } else { high = middle }
            }
            takeOver(until: low)
            updated.append(record)
        }
        takeOver(until: list.count)
        return updated
    }

    static func isBefore(_ a: AssetRecord, _ b: AssetRecord) -> Bool {
        a.localDateTime != b.localDateTime ? a.localDateTime > b.localDateTime : a.id < b.id
    }
}
