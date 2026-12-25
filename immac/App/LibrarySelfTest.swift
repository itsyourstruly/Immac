import AppKit
import Synchronization

/// Checks that following a sync photo by photo ends with the same lists and the same grid as loading everything again.
extension AssetRemovalSelfTest {
    static func checkLibrary(_ app: AppState, _ check: (Bool, String) -> Void) async {
        guard let database = app.database else { return check(false, "The library checks have a database") }
        var random = SeededRandom(state: 20)
        try? database.deleteAssets(ids: app.timelineAssets.map(\.id), recordTombstone: false)
        app.reloadFromDatabase()
        app.credentials = await app.apiClient.currentCredentials()
        await app.performDeltaSync() // The first one starts from nothing

        // The same photo can come up again and again, as it would with real changes
        let ids = (0..<900).map { String(format: "p%04d", $0) }
        let stacks = (0..<12).map { "stack-\($0)" }
        func photo(_ id: String) -> String {
            // A third share one moment, where only the id decides the order
            let month = Int.random(in: 1...12, using: &random), day = Int.random(in: 1...3, using: &random) * 9
            let date = Bool.random(using: &random) ? String(format: "2026-%02d-%02dT10:00:00.000Z", month, day) : "2026-05-01T12:00:00.000Z"
            return StandInServer.line("AssetV2", [
                "id": id, "ownerId": "me", "type": Int.random(in: 0..<8, using: &random) == 0 ? "VIDEO" : "IMAGE",
                "localDateTime": date, "width": Int.random(in: 60...200, using: &random), "height": 100,
                "isFavorite": Int.random(in: 0..<4, using: &random) == 0,
                "visibility": ["timeline", "timeline", "timeline", "timeline", "archive", "locked", "hidden"].randomElement(using: &random)!,
                "deletedAt": Int.random(in: 0..<7, using: &random) == 0 ? "2026-12-24T00:00:00.000Z" : NSNull(),
                "stackId": Int.random(in: 0..<6, using: &random) == 0 ? stacks.randomElement(using: &random)! : NSNull()
            ])
        }
        func send(_ lines: [String]) async {
            StandInServer.state.withLock { $0.syncLines = lines }
            await app.performDeltaSync()
        }
        func difference() -> String? {
            func same(_ shown: [AssetRecord], _ stored: [AssetRecord]?) -> Bool { shown == stored }
            if !same(app.timelineAssets, try? database.fetchTimelineAssets()) { return "Library" }
            if !same(app.favoriteAssets, try? database.fetchTimelineAssets(favoritesOnly: true)) { return "Favorites" }
            if !same(app.archivedAssets, try? database.fetchArchivedAssets()) { return "Archive" }
            if !same(app.trashedAssets, try? database.fetchTrashedAssets()) { return "Trash" }
            if app.stackPrimaryMap != (try? database.fetchStackPrimaryMap()) { return "stacks" }
            return nil
        }

        await send(ids.prefix(600).map(photo))
        let page = Page(LibraryGrid(app: app, groupByMonth: true))
        await wait { page.shownCount > 0 && page.shownCount == app.activeDisplayedGridAssets.count }
        check(page.shownCount > 200 && !app.trashedAssets.isEmpty && !app.archivedAssets.isEmpty && !app.favoriteAssets.isEmpty, "A library to change at random (\(page.shownCount) photos)")
        var wrongLists: [String] = [], wrongGrids: [Int] = [], moved: [Int] = [], compared = 0
        let started = Date()
        for round in 0..<120 {
            let anchorY = CGFloat.random(in: 0...1500, using: &random)
            page.scroll(to: round.isMultiple(of: 3) ? 0 : anchorY)
            try? await Task.sleep(for: .milliseconds(10))
            let dates = Dictionary(uniqueKeysWithValues: app.timelineAssets.map { ($0.id, $0.localDateTime) })
            let before = page.visibleIds.map { ($0, page.position(of: $0)) }, isAtTop = page.scrollY < 1

            let count = round.isMultiple(of: 10) ? Int.random(in: 100...250, using: &random) : Int.random(in: 1...8, using: &random)
            var lines = (0..<count).map { _ in photo(ids.randomElement(using: &random)!) }
            switch Int.random(in: 0..<6, using: &random) {
            case 0: lines.append(StandInServer.line("AssetDeleteV1", ["assetId": ids.randomElement(using: &random)!]))
            case 1: lines.append(StandInServer.line("StackDeleteV1", ["stackId": stacks.randomElement(using: &random)!]))
            case 2, 3:
                let stack = stacks.randomElement(using: &random)!
                let cover = app.timelineAssets.first { $0.stackId == stack }?.id ?? ids[0]
                lines.append(StandInServer.line("StackV1", ["id": stack, "ownerId": "me", "primaryAssetId": cover]))
            case 4: app.toggleStackExpanded(stacks.randomElement(using: &random)!)
            default: break
            }
            lines.shuffle(using: &random)
            await send(lines)
            if let list = difference() { wrongLists.append("\(list) in round \(round)") }

            let kept = app.activeDisplayedGridAssets, expected = kept.map(\.id)
            app.expandedStackIds = app.expandedStackIds // Works the page out again
            if app.activeDisplayedGridAssets != kept { wrongLists.append("The kept page in round \(round)") }
            await wait(seconds: 1) { page.consistentIds(selected: []).map(Set.init) == Set(expected) }
            // Months come one after the other, each in the list's own order
            let order = Dictionary(uniqueKeysWithValues: app.activeDisplayedGridAssets.enumerated().map { ($1.id, ($1.monthKey, $0)) })
            let sorted = expected.sorted { order[$0]!.0 != order[$1]!.0 ? order[$0]!.0 > order[$1]!.0 : order[$0]!.1 < order[$1]!.1 }
            if page.consistentIds(selected: []) != sorted { wrongGrids.append(round) }
            let newDates = Dictionary(uniqueKeysWithValues: app.timelineAssets.map { ($0.id, $0.localDateTime) })
            if !isAtTop, count <= 8, page.scrollY > 1, let (id, position) = before.first(where: { order[$0.0] != nil && newDates[$0.0] == dates[$0.0] }), let position,
               page.scrollY + 701 < page.contentHeight {
                compared += 1
                if page.position(of: id).map({ abs($0 - position) > 1.5 }) ?? true { moved.append(round) }
            }
        }
        check(wrongLists.isEmpty, "120 random syncs leave the same lists as loading everything again (\(wrongLists.prefix(3)))")
        check(wrongGrids.isEmpty, "and a grid with the right months, places, hearts and sizes (\(wrongGrids.prefix(5)), \(String(format: "%.1f", -started.timeIntervalSinceNow)) s)")
        check(moved.isEmpty && compared > 20, "What is being looked at stays in place when photos come and go above it (\(moved.prefix(5)) of \(compared))")

        let withVideos = app.activeDisplayedGridAssets
        app.settings.showVideosInLibrary = false
        let withoutVideos = app.activeDisplayedGridAssets
        app.settings.showVideosInLibrary = true
        check(withVideos.contains(where: \.isVideo) && withoutVideos == withVideos.filter { !$0.isVideo } && app.activeDisplayedGridAssets == withVideos,
              "Hiding videos changes the Library at once")
        let months = (1...12).map { MediaFormatting.monthDisplayTitle(from: String(format: "2026-%02d", $0)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        check(months == formatter.monthSymbols.map { "\($0) 2026" }, "Months have their names")

        // Photos only this list knows show whether it was loaded again
        let marker = AssetRecord(id: "zz-only-here", ownerId: "me", localDateTime: "1999-01-01T00:00:00.000Z", width: 100, height: 100)
        app.timelineAssets.append(marker)
        await send([photo(ids[3])])
        let stayed = app.timelineAssets.last == marker
        await send((0..<2100).map { StandInServer.line("AssetV2", ["id": "many-\($0)", "ownerId": "me", "type": "IMAGE", "localDateTime": "2025-02-01T12:00:00.000Z", "width": 100, "height": 100, "isFavorite": false, "visibility": "timeline"]) })
        check(stayed && app.timelineAssets.last != marker && difference() == nil, "A small sync changes only its photos, a big one loads the library again (\(app.timelineAssets.count))")
        app.credentials = nil
    }
}

/// The same numbers in every run, so a failure can be looked into.
private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
