import Foundation
import CoreGraphics
import CoreImage
import AppKit
import ImageIO
import UniformTypeIdentifiers

enum SelfTestRunner {
    /// Runs without the Dock, the menu bar or the app itself, and ends in any case.
    @MainActor
    static func runAndExit() -> Never {
        // Read when macOS gets to know the process. Setting only the activation policy would be too late,
        // and the icon would show up in the Dock for a moment.
        (CFBundleGetInfoDictionary(CFBundleGetMainBundle()) as NSDictionary as? NSMutableDictionary)?["LSBackgroundOnly"] = "1"
        NSApplication.shared.setActivationPolicy(.prohibited)

        let arguments = CommandLine.arguments
        let limit = arguments.firstIndex(of: "--timeout").flatMap { arguments.indices.contains($0 + 1) ? Double(arguments[$0 + 1]) : nil } ?? 300
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: limit)
            print("SELF-TEST FAILURES: not done after \(Int(limit)) seconds")
            fflush(stdout)
            _exit(2)
        }

        var exitCode: Int32?
        Task { exitCode = await run() }
        while exitCode == nil { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        exit(exitCode ?? 1)
    }

    @MainActor
    static func run() async -> Int32 {
        var failures: [String] = []

        func check(_ condition: Bool, _ label: String) {
            if condition {
                print("[PASS] \(label)")
            } else {
                print("[FAIL] \(label)")
                failures.append(label)
            }
        }

        // "--only removal" and the like run one part
        let arguments = CommandLine.arguments
        let only = arguments.firstIndex(of: "--only").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        if only == nil || only == "core" { await runCore(check: check) }
        for part in AssetRemovalSelfTest.Part.allCases where only == nil || only == part.rawValue {
            await AssetRemovalSelfTest.run(part, check: check)
        }

        if only == nil || only == "editing" { await EditingSelfTest.run(check: check) }
        if only == nil || only == "popup" { await DropPopupSelfTest.run(check: check) }

        if only == nil || only == "transfers" { await TransferSelfTest.run(check: check) }

        if failures.isEmpty {
            print("ALL SELF-TESTS PASSED")
            return 0
        } else {
            print("SELF-TEST FAILURES: \(failures.count)")
            return 1
        }
    }

    /// Watches a real folder through everything that can happen to it.
    @MainActor
    private static func checkWatching(in parent: URL, check: (Bool, String) -> Void) async {
        let root = parent.appendingPathComponent("camera", isDirectory: true), fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        try? Data("old".utf8).write(to: root.appendingPathComponent("old.jpg"))
        guard let bookmark = try? root.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) else {
            return check(false, "A watched folder can be bookmarked")
        }
        let folder = WatchedFolder(id: UUID(), path: root.path, bookmark: bookmark)
        defer { if let url = WatchedFolderRecord.fileURL(for: folder.id) { try? fm.removeItem(at: url) } }
        var found: [String] = [], missing: Set<UUID> = [], latest = folder
        let watcher = WatchedFolders(onNewMediaDetected: { found += $0.map(\.lastPathComponent) }, onMissingChanged: { missing = $0 }, onFolderChanged: { latest = $0 })
        func wait(_ seconds: Double = 8, _ isDone: () -> Bool) async {
            let end = Date() + seconds
            while !isDone(), Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
        }
        watcher.update([folder], catchUp: true, uploadExisting: [folder.id: false])
        try? await Task.sleep(for: .seconds(1))

        // One file is written slowly, and one comes inside a folder moved here
        let slow = root.appendingPathComponent("slow.jpg")
        try? Data("0".utf8).write(to: slow)
        let outside = parent.appendingPathComponent("outside", isDirectory: true)
        try? fm.createDirectory(at: outside, withIntermediateDirectories: true)
        for name in ["moved.jpg", ".hidden.jpg", "note.txt"] { try? Data("new".utf8).write(to: outside.appendingPathComponent(name)) }
        try? fm.moveItem(at: outside, to: root.appendingPathComponent("inside"))
        var wasEarly = false
        for step in 1...4 {
            try? await Task.sleep(for: .seconds(1))
            wasEarly = wasEarly || found.contains("slow.jpg")
            if let handle = try? FileHandle(forWritingTo: slow) { handle.seekToEndOfFile(); handle.write(Data("\(step)".utf8)); try? handle.close() }
        }
        await wait { found.contains("slow.jpg") }
        check(!wasEarly && found.sorted() == ["moved.jpg", "slow.jpg"], "New files are found once, when they are complete, also inside folders moved here (\(found.sorted()))")

        for path in ["slow.jpg", "inside/moved.jpg"] { watcher.markHandled(root.appendingPathComponent(path).standardizedFileURL) }

        // Renamed, then deleted, then put back
        let renamed = parent.appendingPathComponent("renamed camera", isDirectory: true)
        try? fm.moveItem(at: root, to: renamed)
        await wait { latest.path.hasSuffix("renamed camera") }
        check(latest.path.hasSuffix("renamed camera") && missing.isEmpty, "A renamed folder is followed")
        found = []
        try? Data("after".utf8).write(to: renamed.appendingPathComponent("after.jpg"))
        await wait { !found.isEmpty }
        check(found == ["after.jpg"], "and only what is new there is uploaded (\(found))")
        let away = parent.appendingPathComponent("away"), oldBookmark = latest.bookmark
        try? fm.copyItem(at: renamed, to: away)
        try? fm.removeItem(at: renamed)
        await wait { missing == [folder.id] }
        let wasMissing = missing == [folder.id]
        found = []
        try? Data("meanwhile".utf8).write(to: away.appendingPathComponent("meanwhile.jpg"))
        try? fm.moveItem(at: away, to: renamed)
        await wait { missing.isEmpty && !found.isEmpty }
        check(wasMissing && missing.isEmpty, "A deleted folder is missing until it is put back")
        check(latest.bookmark != oldBookmark, "The access to a folder that came back is renewed")
        check(found.contains("meanwhile.jpg") && !found.contains("slow.jpg"), "and what was added meanwhile is uploaded (\(found.sorted()))")
        watcher.stopAll()
    }

    @MainActor
    private static func runCore(check: (Bool, String) -> Void) async {
        // Command-A belongs to the text while typing
        do {
            func window() -> NSWindow {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                return window
            }
            let grid = window(), other = window(), field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
            grid.contentView?.addSubview(field)
            let withoutText = AppState.selectsPhotos(in: grid, gridWindow: grid), elsewhere = AppState.selectsPhotos(in: other, gridWindow: grid)
            grid.makeFirstResponder(field)
            check(withoutText && !elsewhere && !AppState.selectsPhotos(in: grid, gridWindow: grid),
                  "Command-A selects photos only when no text field has the focus")
        }
        // The days a search is limited to
        do {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
            func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0) -> Date {
                calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
            }
            var range = DateRangeDraft(calendar: calendar, today: day(2026, 12, 24, hour: 15))
            check(range.moments.after == nil && range.moments.before == nil, "A date range starts open at both ends")
            range.choose(day(2026, 10, 25, hour: 9), as: .to)
            check(range.moments.after == nil && range.moments.before == day(2026, 10, 26).addingTimeInterval(-0.001),
                  "The last day counts to its end, also when the clocks change")
            range.choose(day(2026, 11, 2), as: .from)
            let moved = range.to == day(2026, 11, 2)
            range.choose(day(2025, 1, 5), as: .to)
            check(moved && range.from == day(2025, 1, 5), "Going past the other end moves that one along")
            range.choose(day(2027, 1, 1), as: .to)
            check(range.to == day(2026, 12, 24) && range.date(day(2026, 3, 31), movedTo: 2, of: 2024) == day(2024, 2, 29)
                    && range.date(day(2025, 12, 31), movedTo: 12, of: 2026) == day(2026, 12, 24),
                  "Another month keeps the day where it can, and nothing goes past today")
        }
        // Phase 1: URL Normalization
        do {
            let u1 = try ImmichAPIClient.normalizeServerURL("photos.example.com/")
            check(u1.absoluteString == "https://photos.example.com/api", "normalize bare host -> https + /api")

            let u2 = try ImmichAPIClient.normalizeServerURL("http://192.168.1.50:2283/api/")
            check(u2.absoluteString == "http://192.168.1.50:2283/api", "normalize http host:port/api/ -> preserve http")

            let u3 = try ImmichAPIClient.normalizeServerURL("https://immich.local/subpath/api///")
            check(u3.absoluteString == "https://immich.local/subpath/api", "normalize subpath + /api///")

            var threw = false
            do { _ = try ImmichAPIClient.normalizeServerURL("   ") } catch { threw = true }
            check(threw, "normalize empty string throws")
        } catch {
            check(false, "URL normalization threw unexpected error: \(error)")
        }

        await ServerAddressSelfTest.run(check)

        // Phase 1: Keychain Round-Trip
        do {
            let testKC = KeychainManager(service: "amo.immac.selftest", account: UUID().uuidString)
            let sample = StoredCredentials(
                serverURL: URL(string: "https://example.test/api")!,
                authMode: .apiKey,
                secret: "test-secret-12345",
                userEmail: "test@example.com",
                userName: "Tester",
                userId: "user-1"
            )
            try testKC.save(sample)
            let loaded = try testKC.load()
            check(loaded == sample, "Keychain save/load round-trip")
            check(loaded?.authHeaders["x-api-key"] == "test-secret-12345", "API key uses x-api-key header")
            try testKC.delete()
            check(try testKC.load() == nil, "Keychain delete removes item")

            check(testKC.saveOld(sample), "A sign-in from immac 1.0.1 is there")
            check(try testKC.load() == sample && !testKC.hasOld, "It is found, and moves to the newer keychain")
            check(try testKC.load() == sample, "where the next start finds it")
            try testKC.delete()
            check(testKC.saveOld(sample), "Another one that hasn't moved yet")
            try testKC.delete()
            check(try testKC.load() == nil && !testKC.hasOld, "is gone after signing out")
        } catch {
            check(false, "Keychain round-trip threw error: \(error)")
        }

        // Phase 1: DTO Decoding & Formatting (Immich v2/v3 columnar with [stackId, Int] tuple & numeric duration + legacy array)
        do {
            let columnarJSON = """
            {"id":["a1","a2"],"isImage":[true,false],"duration":[null,14500],"ratio":[1.5,0.75],"fileCreatedAt":["2026-12-20T10:00:00Z","2026-11-10T08:00:00Z"],"localOffsetHours":[-5,0],"isFavorite":[true,null],"thumbhash":["hash1",null],"stack":[["stack-uuid-1",3],null],"city":["Toronto",null]}
            """.data(using: .utf8)!
            let payload = try TimelineBucketPayload.decode(from: columnarJSON, timeBucket: "2026-12-01T00:00:00.000Z")
            let assets = payload.normalizedAssets(timeBucket: "2026-12-01T00:00:00.000Z")
            check(
                assets.count == 2 &&
                assets[0].type == .image &&
                assets[0].stack?.id == "stack-uuid-1" &&
                assets[0].stack?.assetCount == 3 &&
                assets[1].type == .video &&
                assets[1].duration == "0:14",
                "Columnar v2/v3 timeline bucket decodes stack tuples, numeric ms duration, and nulls"
            )

            let legacyJSON = """
            [{"id":"legacy-1","type":"IMAGE","localDateTime":"2026-10-01T12:00:00Z","width":4000,"height":3000,"isFavorite":true}]
            """.data(using: .utf8)!
            let legacyPayload = try TimelineBucketPayload.decode(from: legacyJSON, timeBucket: "2026-10-01T00:00:00.000Z")
            let legacyAssets = legacyPayload.normalizedAssets(timeBucket: "2026-10-01T00:00:00.000Z")
            check(legacyAssets.count == 1 && legacyAssets[0].id == "legacy-1", "Legacy array timeline bucket decodes cleanly")

            let videoSearchJSON = """
            {"assets":{"total":1,"count":1,"nextPage":2,"items":[{"id":"vid-1","type":"VIDEO","duration":"0:00:14.23000","localDateTime":"2026-12-20T12:00:00Z","exifInfo":{"orientation":1,"iso":100.0,"fileSizeInByte":5400000,"exifImageWidth":1920,"exifImageHeight":1080},"people":[{"id":"p1","name":null}],"tags":[{"id":"t1","name":"Clips","value":null}]}]}}
            """.data(using: .utf8)!
            let searchDecoded = try JSONDecoder().decode(SearchResponseDTO.self, from: videoSearchJSON)
            check(
                searchDecoded.assets.items.count == 1 &&
                searchDecoded.assets.items[0].type == .video &&
                searchDecoded.assets.nextPage == "2" &&
                searchDecoded.assets.items[0].exifInfo?.orientation == "1",
                "SearchResponseDTO tolerantly decodes Video search results with mixed numeric/null fields"
            )

            check(MediaFormatting.formatDuration("0:00:14.234") == "0:14", "Duration formatting 0:14")
            check(MediaFormatting.formatDuration("1:05:22.000") == "1:05:22", "Duration formatting 1:05:22")
            check(MediaFormatting.normalizeDuration(milliseconds: 500) == "0:01", "Sub-second ms duration formatting 0:01")
            check(MediaFormatting.normalizeDuration(milliseconds: 125000) == "2:05", "Multi-minute ms duration formatting 2:05")
            check(MediaFormatting.normalizeDuration(milliseconds: 3922000) == "1:05:22", "Hour+ ms duration formatting 1:05:22")
            check(MediaFormatting.monthDisplayTitle(from: "2026-12") == "December 2026", "Month display title December 2026")

            // Sync v2 AssetV2 video payload with numeric ms duration, uppercase visibility, float dims & empty deletedAt
            let syncVideoJSON = """
            {"id":"sync-vid-1","type":"VIDEO","originalFileName":"CLIP_01.MOV","localDateTime":"2026-12-21T18:30:00Z","deletedAt":"","isFavorite":1,"visibility":"TIMELINE","duration":14230,"thumbhash":"1QcSHQRnh493V4dIh4eXh1h4kJUI","width":1080.0,"height":1920.0}
            """.data(using: .utf8)!
            let syncVideoDTO = try JSONDecoder().decode(SyncAssetV1DTO.self, from: syncVideoJSON)
            let syncVideoRecord = AssetRecord(from: syncVideoDTO)
            check(
                syncVideoRecord.isVideo &&
                syncVideoRecord.duration == "0:14" &&
                syncVideoRecord.visibility == "timeline" &&
                !syncVideoRecord.isTrashed &&
                syncVideoRecord.isFavorite &&
                syncVideoRecord.width == 1080 &&
                syncVideoRecord.height == 1920,
                "SyncAssetV1DTO decodes Sync v2 video with numeric ms duration, uppercase visibility, and float dimensions"
            )

            // Sync v2 AssetExifV1 payload with string bigint fileSizeInByte and numeric orientation
            let syncExifJSON = """
            {"assetId":"sync-vid-1","exifImageWidth":1920.0,"exifImageHeight":1080.0,"fileSizeInByte":"104857600","orientation":6,"iso":"200","fNumber":"1.8","exposureTime":0.01}
            """.data(using: .utf8)!
            let syncExifDTO = try JSONDecoder().decode(SyncAssetExifV1DTO.self, from: syncExifJSON)
            check(
                syncExifDTO.assetId == "sync-vid-1" &&
                syncExifDTO.fileSizeInByte == 104_857_600 &&
                syncExifDTO.orientation == "6" &&
                syncExifDTO.exifImageWidth == 1920,
                "SyncAssetExifV1DTO tolerantly decodes string bigint fileSizeInByte and numeric orientation"
            )
        } catch {
            check(false, "DTO decoding threw error: \(error)")
        }

        let quota = StorageSummary.fromQuota(used: 500_000_000, total: 2_000_000_000)
        check(quota.isQuotaBased && abs(quota.fraction - 0.25) < 0.001, "Quota storage summary fraction")

        let serverDTO = ServerStorageDTO(diskSize: "2 TiB", diskUse: "1 TiB", diskAvailable: "1 TiB", diskSizeRaw: 2000, diskUseRaw: 1000, diskAvailableRaw: 1000, diskUsagePercentage: 50)
        let serverSum = StorageSummary.fromServer(serverDTO)
        check(!serverSum.isQuotaBased && abs(serverSum.fraction - 0.5) < 0.001, "Server storage fallback summary")

        // Phase 2: GRDB WAL Mode, 1,000-row batch upsert, staleness & tombstones
        let tempDBDir = FileManager.default.temporaryDirectory.appendingPathComponent("immac-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDBDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDBDir) }

        do {
            let dbURL = tempDBDir.appendingPathComponent("test.sqlite")
            let db = try DatabaseManager(at: dbURL)
            let mode = try db.journalMode().lowercased()
            check(mode == "wal", "GRDB SQLite journal_mode is WAL (\(mode))")

            let batch = (0..<1000).map { i -> AssetRecord in
                let month = String(format: "%02d", (i % 12) + 1)
                return AssetRecord(
                    id: "asset-\(i)",
                    type: i % 10 == 0 ? "VIDEO" : "IMAGE",
                    originalFileName: "IMG_\(i).JPG",
                    localDateTime: "2026-\(month)-15T12:00:00Z",
                    updatedAt: "2026-12-20T12:00:00Z",
                    width: i % 3 == 0 ? 3000 : 4000,
                    height: i % 3 == 0 ? 4000 : 3000,
                    duration: i % 10 == 0 ? "0:00:14.000" : nil,
                    isFavorite: i % 50 == 0
                )
            }
            try db.upsertAssets(batch)
            let count = try db.fetchAssetCount()
            check(count == 1000, "GRDB 1,000-row batch upsert count == 1000")

            // Tombstone prevents stale re-upsert
            try db.deleteAssets(ids: ["asset-42"], recordTombstone: true)
            let staleRetry = AssetRecord(
                id: "asset-42",
                localDateTime: "2026-01-15T12:00:00Z",
                updatedAt: "2020-01-01T00:00:00Z"
            )
            try db.upsertAssets([staleRetry])
            check(try db.fetchAsset(id: "asset-42") == nil, "GRDB tombstone blocks stale upload event")

            // Stale updatedAt does not overwrite newer record
            let older = AssetRecord(
                id: "asset-10",
                originalFileName: "STALE.JPG",
                localDateTime: "2026-01-15T12:00:00Z",
                updatedAt: "2025-01-01T00:00:00Z"
            )
            try db.upsertAssets([older])
            check(try db.fetchAsset(id: "asset-10")?.originalFileName == "IMG_10.JPG", "GRDB updatedAt guard ignores stale upsert")

            // Timeline fetch includes both photos and videos (including uppercase TIMELINE visibility) & EXIF orientation swap
            let videoWithUpperVis = AssetRecord(
                id: "vid-upper-vis",
                type: "VIDEO",
                originalFileName: "MOVIE.MP4",
                localDateTime: "2026-12-22T10:00:00Z",
                width: 4,
                height: 3,
                duration: "0:14",
                visibility: "TIMELINE"
            )
            try db.upsertAssets([videoWithUpperVis])
            try db.applyExifUpdates([
                SyncAssetExifV1DTO(assetId: "vid-upper-vis", exifImageWidth: 1920, exifImageHeight: 1080, orientation: "6")
            ])
            let timelineRows = try db.fetchTimelineAssets()
            let fetchedVideo = timelineRows.first(where: { $0.id == "vid-upper-vis" })
            let videoCount = timelineRows.filter(\.isVideo).count
            check(
                fetchedVideo != nil &&
                fetchedVideo?.width == 1080 &&
                fetchedVideo?.height == 1920 &&
                videoCount >= 100,
                "GRDB timeline includes videos (case-insensitive visibility) and applies EXIF quarter-turn orientation (\(videoCount) videos)"
            )
        } catch {
            check(false, "GRDB test threw error: \(error)")
        }

        // Phase 2: ThumbHash Decoder
        // Standard sample ThumbHash (21 bytes)
        let sampleThumbHash = "1QcSHQRnh493V4dIh4eXh1h4kJUI"
        let thumbImg = ThumbHashDecoder.image(from: sampleThumbHash)
        check(thumbImg != nil && thumbImg!.size.width > 0 && thumbImg!.size.height > 0, "ThumbHashDecoder produces valid NSImage")

        // Phase 2: CGImageSource downsampling + Two-Tier Cache & LRU Eviction
        do {
            let syntheticPNG = makeSyntheticPNGData(width: 800, height: 600)
            check(syntheticPNG != nil, "Synthetic 800x600 PNG generated")
            if let png = syntheticPNG {
                let downsampled = ImageDecoder.decodeDownsampledImage(data: png, maxPixelSize: 200)
                let cg = downsampled?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                let pixelW = cg?.width ?? 0
                let pixelH = cg?.height ?? 0
                check(pixelW == 200 && pixelH == 150, "CGImageSource downsampled 800x600 -> \(pixelW)x\(pixelH) (nsSize=\(Int(downsampled?.size.width ?? 0))x\(Int(downsampled?.size.height ?? 0)))")

                let cacheDir = tempDBDir.appendingPathComponent("cache", isDirectory: true)
                let cache = ImageCacheManager(api: ImmichAPIClient(), directoryOverride: cacheDir, maxDiskGB: 1.0)
                for idx in 0..<6 {
                    await cache.storeRawData(png, assetId: "c-\(idx)", variant: .thumbnail, thumbhash: "th\(idx)")
                }
                let beforeBytes = await cache.diskUsageBytes()
                await cache.enforceDiskQuotaIfNeeded(targetBytesOverride: max(1, beforeBytes / 2))
                let afterBytes = await cache.diskUsageBytes()
                check(beforeBytes > 0 && afterBytes < beforeBytes, "Disk cache LRU eviction reduces bytes (\(beforeBytes) -> \(afterBytes))")

                await checkViewerImages(png, in: cacheDir, check: check)

                await cache.purgeMemoryCache()
                await cache.clearAllCaches()
                check(await cache.diskUsageBytes() == 0, "Clear cache removes all disk files")

                // The size is counted once, then kept up to date without reading the folder again
                let countedDir = tempDBDir.appendingPathComponent("cache-counted", isDirectory: true)
                let first = ImageCacheManager(api: ImmichAPIClient(), directoryOverride: countedDir)
                for idx in 0..<3 { await first.storeRawData(png, assetId: "k-\(idx)", variant: .thumbnail, thumbhash: nil) }
                let counted = ImageCacheManager(api: ImmichAPIClient(), directoryOverride: countedDir, maxDiskGB: 0.1)
                for idx in 2..<6 { await counted.storeRawData(png + png, assetId: "k-\(idx)", variant: .thumbnail, thumbhash: nil) }
                for _ in 0..<100 where await counted.countedDiskBytes == nil { try? await Task.sleep(for: .milliseconds(20)) }
                await counted.storeRawData(png, assetId: "k-5", variant: .thumbnail, thumbhash: nil)
                let onDisk = await counted.diskUsageBytes()
                check(await counted.countedDiskBytes == onDisk && onDisk == Int64(png.count * 9), "The cache size stays right while files are added and replaced")
                let large = Data(count: 30_000_000)
                for idx in 0..<4 { await counted.storeRawData(large, assetId: "big-\(idx)", variant: .preview, thumbhash: nil) }
                await counted.trimmingEnded()
                let trimmed = await counted.diskUsageBytes()
                check(await counted.countedDiskBytes == trimmed && trimmed <= 107_374_182 && trimmed >= 60_000_000, "A cache over its limit is trimmed by itself")
            }
        }

        // Phase 3: JustifiedPhotoLayoutEngine (5,000 mixed-aspect assets, grouped & ungrouped)
        let fiveKAssets: [AssetRecord] = (0..<5000).map { i in
            let month = String(format: "%02d", 12 - (i / 420) % 12)
            let year = 2026 - (i / 5040)
            let widths = [4000, 3000, 6000, 1920, 1080, 3000]
            let heights = [3000, 4000, 2000, 1080, 1920, 3000]
            return AssetRecord(
                id: "lay-\(i)",
                type: i % 15 == 0 ? "VIDEO" : "IMAGE",
                localDateTime: "\(year)-\(month)-\(String(format: "%02d", (i % 28) + 1))T10:00:00Z",
                width: widths[i % widths.count],
                height: heights[i % heights.count]
            )
        }

        for grouped in [true, false] {
            let layout = JustifiedPhotoLayoutEngine.computeLayout(
                assets: fiveKAssets,
                containerWidth: 1200,
                targetRowHeight: 200,
                groupByMonth: grouped
            )
            var totalPlaced = 0
            var anyInvalid = false
            var anyOverlap = false
            for section in layout.sections {
                totalPlaced += section.itemFrames.count
                for i in 0..<section.itemFrames.count {
                    let f = section.itemFrames[i]
                    if f.width <= 0 || f.height <= 0 || f.maxX > 1200.5 {
                        anyInvalid = true
                    }
                    if i > 0 {
                        let prev = section.itemFrames[i - 1]
                        if abs(prev.minY - f.minY) < 1 && f.minX < prev.maxX - 0.5 {
                            anyOverlap = true
                        }
                    }
                }
            }
            var monotonicMonths = true
            for i in 1..<layout.monthMarkers.count {
                if layout.monthMarkers[i].offsetY < layout.monthMarkers[i - 1].offsetY {
                    monotonicMonths = false
                }
            }
            let modeLabel = grouped ? "grouped" : "ungrouped"
            check(totalPlaced == 5000 && !anyInvalid && !anyOverlap, "JustifiedLayout 5,000 items (\(modeLabel)): placed=\(totalPlaced), valid=\(!anyInvalid), nonOverlapping=\(!anyOverlap)")
            if grouped {
                check(monotonicMonths && layout.monthMarkers.count >= 12, "JustifiedLayout grouped month markers monotonic (\(layout.monthMarkers.count))")
            }
        }

        // Square 1:1 mode (matchAspect = false) & discrete +1/-1 column zoom steps
        let sampleTwenty = Array(fiveKAssets.prefix(20))
        let sq5 = JustifiedPhotoLayoutEngine.computeLayout(
            assets: sampleTwenty,
            containerWidth: 1024,
            targetRowHeight: 200,
            groupByMonth: false,
            matchAspect: false,
            targetColumns: 5
        )
        let sq4 = JustifiedPhotoLayoutEngine.computeLayout(
            assets: sampleTwenty,
            containerWidth: 1024,
            targetRowHeight: 200,
            groupByMonth: false,
            matchAspect: false,
            targetColumns: 4
        )
        let first5 = sq5.sections.first?.itemFrames.first ?? .zero
        let first4 = sq4.sections.first?.itemFrames.first ?? .zero
        let row5Count = sq5.sections.first?.itemFrames.filter { abs($0.minY - first5.minY) < 1 }.count ?? 0
        let row4Count = sq4.sections.first?.itemFrames.filter { abs($0.minY - first4.minY) < 1 }.count ?? 0
        check(
            row5Count == 5 &&
            row4Count == 4 &&
            abs(first5.width - first5.height) <= 1.5 &&
            abs(first4.width - first4.height) <= 1.5 &&
            first4.width > first5.width + 20,
            "Square 1:1 layout & zoom step: 5-col (\(Int(first5.width))x\(Int(first5.height))) -> 4-col (\(Int(first4.width))x\(Int(first4.height)))"
        )

        // Phase 4: HeroGeometry aspect-fit math
        let landscapeFit = HeroGeometry.fittedRect(aspectRatio: 16.0 / 9.0, in: CGSize(width: 1000, height: 800), padding: 20)
        check(abs(landscapeFit.width - 960) < 0.5 && abs(landscapeFit.height - 540) < 0.5 && abs(landscapeFit.midX - 500) < 0.5, "HeroGeometry landscape aspect-fit centered")

        let portraitFit = HeroGeometry.fittedRect(aspectRatio: 2.0 / 3.0, in: CGSize(width: 1000, height: 800), padding: 20)
        check(abs(portraitFit.height - 760) < 0.5 && abs(portraitFit.width - (760 * 2.0 / 3.0)) < 0.5 && abs(portraitFit.midY - 400) < 0.5, "HeroGeometry portrait aspect-fit centered")

        let midRect = HeroGeometry.interpolate(
            from: CGRect(x: 100, y: 200, width: 150, height: 100),
            to: CGRect(x: 50, y: 100, width: 900, height: 600),
            progress: 0.5
        )
        check(abs(midRect.origin.x - 75) < 0.1 && abs(midRect.width - 525) < 0.1, "HeroGeometry rect interpolation midpoint accurate")

        // Selection-aware layout: single-select expands, multi-select tightens margins & guarantees zero overlap
        let sampleRowAssets = (0..<12).map { i in
            AssetRecord(id: "sel-\(i)", localDateTime: "2026-12-20T12:00:00Z", width: 4000, height: 3000)
        }
        let baseSelLayout = JustifiedPhotoLayoutEngine.computeLayout(
            assets: sampleRowAssets,
            containerWidth: 1000,
            targetRowHeight: 180,
            groupByMonth: false,
            selectedIds: []
        )
        let singleSelLayout = JustifiedPhotoLayoutEngine.computeLayout(
            assets: sampleRowAssets,
            containerWidth: 1000,
            targetRowHeight: 180,
            groupByMonth: false,
            selectedIds: ["sel-1"]
        )
        let baseFrame1 = baseSelLayout.sections[0].itemFrames[1]
        let singleFrame1 = singleSelLayout.sections[0].itemFrames[1]
        check(singleFrame1 == baseFrame1, "Single selection preserves exact tile frame for in-place centered layer scale")

        // Cursor-anchored zoom keeps the pixel under the cursor stationary
        let pan = HeroGeometry.cursorAnchoredPan(
            cursor: CGPoint(x: 700, y: 400),
            imageCenter: CGPoint(x: 500, y: 400),
            currentPan: .zero,
            currentScale: 1.0,
            newScale: 2.0,
            fittedSize: CGSize(width: 1000, height: 800),
            viewportSize: CGSize(width: 1000, height: 800)
        )
        check(abs(pan.width - (-200)) < 0.5 && abs(pan.height) < 0.5, "Cursor-anchored zoom keeps cursor pixel stationary (pan=\(pan))")

        let multiSelLayout = JustifiedPhotoLayoutEngine.computeLayout(
            assets: sampleRowAssets,
            containerWidth: 1000,
            targetRowHeight: 180,
            groupByMonth: false,
            selectedIds: ["sel-0", "sel-1", "sel-2", "sel-5", "sel-6"]
        )
        let multiFrames = multiSelLayout.sections[0].itemFrames
        var multiOverlaps = false
        for i in 0..<multiFrames.count {
            for j in (i + 1)..<multiFrames.count {
                if multiFrames[i].intersects(multiFrames[j]) {
                    multiOverlaps = true
                }
            }
        }
        check(!multiOverlaps && multiFrames[0].minX == JustifiedPhotoLayoutEngine.multiSelectHorizontalInset, "Multi-select reduces side margins and guarantees zero tile overlap")
        // Only two selected neighbors move apart
        let picked: Set = [0, 1, 2, 5, 6]
        let gaps = multiFrames.indices.dropLast().compactMap { i -> (isWide: Bool, width: CGFloat)? in
            let gap = multiFrames[i + 1].minX - multiFrames[i].maxX
            return gap > 0 ? (picked.contains(i) && picked.contains(i + 1), gap) : nil
        }
        let normalGap = JustifiedPhotoLayoutEngine.defaultSpacing
        check(gaps.contains { $0.isWide } && gaps.contains { !$0.isWide } && gaps.allSatisfy { $0.isWide ? $0.width == normalGap + 4 : $0.width == normalGap },
              "Selected photos next to each other get more space, all others keep theirs (\(gaps.map { Int($0.width) }))")
        let lastFrames = [multiFrames, baseSelLayout.sections[0].itemFrames].map { frames in frames.filter { abs($0.midY - frames[1].midY) < 20 }.map(\.maxX).max() ?? 0 }
        check(lastFrames == [996, 988], "and a row with selected photos still ends at the edge (\(lastFrames))")

        // Phase 5: Streaming SHA-1 & Disk-Streamed Multipart Builder
        do {
            let sampleFile = tempDBDir.appendingPathComponent("hello.bin")
            try "hello immich".data(using: .utf8)!.write(to: sampleFile)
            let hex = try StreamingUploadBuilder.computeSHA1Hex(fileURL: sampleFile)
            check(hex == "9e8236eb0d4844854155136a6678b97b7404c4c1", "Streaming SHA-1 hex matches expected digest (\(hex))")

            let (multipartURL, boundary) = try StreamingUploadBuilder.buildMultipartFile(
                sourceFileURL: sampleFile,
                deviceAssetId: "dev-1",
                deviceId: "immac-test",
                fileCreatedAt: Date(timeIntervalSince1970: 1700000000),
                fileModifiedAt: Date(timeIntervalSince1970: 1700000000),
                filename: "hello.jpg",
                mimeType: "image/jpeg"
            )
            let multipartText = try String(contentsOf: multipartURL, encoding: .utf8)
            check(
                multipartText.contains("name=\"assetData\"; filename=\"hello.jpg\"") &&
                multipartText.contains("hello immich") &&
                multipartText.contains("--\(boundary)--"),
                "Disk-streamed multipart payload contains headers, body, and terminator"
            )
            check(!multipartText.contains("name=\"duration\""), "Multipart payload leaves video duration to the server")

            // A folder opens but can't be read, which must fail rather than produce an empty upload
            var unreadableThrew = false
            do { _ = try StreamingUploadBuilder.computeSHA1Base64(fileURL: tempDBDir) } catch { unreadableThrew = true }
            check(unreadableThrew, "Hashing an unreadable file throws")

            let (livePartURL, _) = try StreamingUploadBuilder.buildMultipartFile(
                sourceFileURL: sampleFile, deviceAssetId: "dev-2", deviceId: "immac-test",
                fileCreatedAt: Date(), fileModifiedAt: Date(), filename: "live.heic", mimeType: "image/heic",
                extraFields: [(name: "livePhotoVideoId", value: "video-1")]
            )
            let livePartText = try String(contentsOf: livePartURL, encoding: .utf8)
            check(livePartText.contains("name=\"livePhotoVideoId\"\r\n\r\nvideo-1\r\n"), "Live Photo upload links its motion clip")
            try FileManager.default.removeItem(at: livePartURL)

            let watched = tempDBDir.appendingPathComponent("watched", isDirectory: true)
            try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
            let watchedPhoto = watched.appendingPathComponent("a.png")
            try Data("one".utf8).write(to: watchedPhoto)
            var watchedRecord = WatchedFolderRecord(folderPath: watched.path)
            watchedRecord.handled = WatchedFolderRecord.signatures(in: watched)
            let recordURL = tempDBDir.appendingPathComponent("watched-folder.json")
            watchedRecord.save(to: recordURL)
            let reloaded = WatchedFolderRecord.load(for: watched, from: recordURL)
            check(reloaded == watchedRecord && reloaded?.handled.count == 1, "Watched folder record survives a relaunch")
            try Data("replaced".utf8).write(to: watchedPhoto)
            check(WatchedFolderRecord.signatures(in: watched) != reloaded?.handled, "A replaced file in the watched folder counts as new")
            check(WatchedFolderRecord.load(for: tempDBDir, from: recordURL) == nil, "Another folder has no saved record")

            let renamed = tempDBDir.appendingPathComponent("renamed", isDirectory: true)
            try FileManager.default.moveItem(at: watched, to: renamed)
            let followed = WatchedFolderRecord.load(movedTo: renamed, from: recordURL)
            check(
                followed?.handled.count == 1 && followed?.handled.keys.first?.hasSuffix("/renamed/a.png") == true,
                "A renamed watched folder keeps its record"
            )

            // The bookmark leads nowhere, like that of a deleted folder
            var missingFolders: Set<UUID> = []
            let lostFolder = WatchedFolder(id: UUID(), path: watched.path, bookmark: Data())
            let watcher = WatchedFolders(onNewMediaDetected: { _ in }, onMissingChanged: { missingFolders = $0 }, onFolderChanged: { _ in })
            watcher.update([lostFolder], catchUp: true)
            check(missingFolders == [lostFolder.id], "A watched folder that is gone is reported as missing")
            watcher.update([], catchUp: true)
            check(missingFolders.isEmpty, "Removing a missing watched folder clears it")
            watcher.stopAll()
            await checkWatching(in: tempDBDir, check: check)

            var savedOrder = [SidebarItem(.trash), SidebarItem(.library), SidebarItem(.trash)]
            savedOrder[1].isEnabled = false
            let order = SidebarItem.normalized(savedOrder)
            check(order.count == SidebarItem.defaultOrder.count && order[0].section == .trash && order[1].section == .library && !order[1].isEnabled, "Saved sidebar order keeps its choices and gains missing pages")
            check(SidebarItem.normalized([]) == SidebarItem.defaultOrder, "Sidebar starts in the default order")

            var beforeUtilities = [SidebarItem(.library), SidebarItem(.tags), SidebarItem(SidebarGroup.explore), SidebarItem(.people)]
            beforeUtilities[1].isEnabled = false
            let migrated = SidebarItem.normalized(beforeUtilities)
            check(
                migrated.count == SidebarItem.defaultOrder.count && migrated.suffix(3).map(\.id) == ["utilities", "duplicates", "tags"]
                    && migrated.last?.isEnabled == false,
                "Orders saved before Utilities gain it, with Duplicates and Tags inside"
            )

            let area = CGRect(x: 0, y: 0, width: 1440, height: 860)
            check(DropPopupLayout.edge(near: CGPoint(x: 700, y: 400), in: area) == nil, "Upload popup stays hidden away from screen edges")
            let edgeCursors = [CGPoint(x: 5, y: 400), CGPoint(x: 1400, y: 300), CGPoint(x: 700, y: 850), CGPoint(x: 700, y: 40), CGPoint(x: 2, y: 2)]
            check(edgeCursors.allSatisfy { cursor in
                guard let point = DropPopupLayout.edge(near: cursor, in: area) else { return false }
                return area.contains(point) && DropPopupLayout.distance(point, cursor) > DropPopupLayout.diameter / 2
            }, "Upload popup appears beside the cursor at every edge, never under it")

            let middle = CGPoint(x: 700, y: 400)
            let sides = DropPopupCursorSide.allCases.map { DropPopupLayout.beside(cursor: middle, side: $0, in: area) }
            check(sides[0].x < 700 && sides[1].x > 700 && sides[2].y > 400 && sides[3].y < 400 && sides[4] == middle,
                  "Upload popup goes on the chosen side of the cursor")
            check(DropPopupLayout.beside(cursor: CGPoint(x: 1435, y: 400), side: .right, in: area).x < 1435 - DropPopupLayout.diameter / 2,
                  "Upload popup switches sides when there is no room")

            // Following a drag
            check(abs(DropPopupPace.looks.reduce(0, +) - 2) < 0.01 && DropPopupPace.looks == DropPopupPace.looks.sorted(), "A drag without media is looked at for about two seconds")
            func pause(_ shown: Bool, _ trigger: DropPopupTrigger, _ distance: CGFloat, _ reported: Bool = false) -> Double {
                DropPopupPace.pause(isShown: shown, trigger: trigger, distance: distance, isReleaseReported: reported)
            }
            check(pause(false, .approaching, 600) == 0.5 && pause(false, .approaching, 100) == 0.2 && pause(false, .approaching, .infinity) == 0.5,
                  "Looking for the cursor speeds up near a place that brings up the popup")
            check(pause(true, .immediately, 0, true) == 1 && pause(true, .immediately, 0) <= 0.25 && pause(true, .approaching, 0) <= 0.25,
                  "A popup on screen notices the release soon")
            let icon = CGPoint(x: 1200, y: 820)
            check(DropPopupLayout.distanceToTrigger(from: CGPoint(x: 1200, y: 400), spots: [icon], edgesOf: nil) == 260
                && DropPopupLayout.distanceToTrigger(from: CGPoint(x: 1200, y: 700), spots: [icon], edgesOf: nil) == 0
                && DropPopupLayout.distanceToTrigger(from: CGPoint(x: 700, y: 400), spots: [icon], edgesOf: area) == 300
                && DropPopupLayout.distanceToTrigger(from: middle, spots: [], edgesOf: nil) == .infinity,
                  "The distance to the popup is measured from the icon and the edges in use")

            // Placing the popup
            var placed = DropPopupPosition()
            check(placed.center(display: "A", area: area) == CGPoint(x: 720, y: 430), "The upload popup is placed in the center at first")
            placed.save(CGPoint(x: 5000, y: -50), display: "A", area: area)
            let corner = placed.center(display: "A", area: area)
            let whole = CGRect(x: corner.x - 32, y: corner.y - 32, width: 64, height: 64)
            check(area.contains(whole) && corner.x > 1380 && corner.y < 60, "A place off the screen is moved inside it")
            let smaller = CGRect(x: -1000, y: 200, width: 1000, height: 600)
            let moved = placed.center(display: "A", area: smaller)
            check(smaller.contains(CGRect(x: moved.x - 32, y: moved.y - 32, width: 64, height: 64)) && moved.x > -60, "The place survives a new resolution")
            placed.save(CGPoint(x: 300, y: 400), display: "B", area: area)
            let places = try JSONDecoder().decode(DropPopupPosition.self, from: JSONEncoder().encode(placed))
            let restoredPlace = places.center(display: "B", area: area)
            check(
                places == placed && DropPopupLayout.distance(restoredPlace, CGPoint(x: 300, y: 400)) < 0.01
                    && places.center(display: "A", area: area) == corner && places.center(display: "gone", area: area) == restoredPlace,
                "Each display keeps its place, and a new one uses the latest"
            )

            // What macOS reports about watched folders
            func change(_ path: String, _ flags: Int...) -> FolderEvents.Change.Kind? {
                FolderEvents.change(at: path, flags: UInt32(flags.reduce(0, |)), root: "/a/b")?.kind
            }
            let isFile = kFSEventStreamEventFlagItemIsFile, isDir = kFSEventStreamEventFlagItemIsDir
            let created = kFSEventStreamEventFlagItemCreated, removed = kFSEventStreamEventFlagItemRemoved
            check(change("/a/b/x.jpg", created, isFile) == .file && change("/a/b/c", created, isDir) == .folder
                && change("/a/b/c", removed, isDir) == nil && change("/a/b/.x/y.jpg", created, isFile) == nil
                && change("/a/b", kFSEventStreamEventFlagRootChanged) == .root && change("/a/b", removed, isDir) == .root
                && change("/a/b/c", kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagKernelDropped) == .unknown,
                  "Reports about files, folders, lost folders and dropped reports are told apart")

            // When to sync
            let now = Date()
            func after(_ seconds: Double) -> Date { now + seconds }
            var pace = SyncPace()
            let firstWait = pace.wait(at: now, isInHurry: false)
            pace.syncEnded(at: now)
            check(firstWait == 0.3 && abs(pace.wait(at: after(1), isInHurry: false) - 4) < 0.001 && abs(pace.wait(at: after(0.5), isInHurry: true) - 1) < 0.001
                && pace.wait(at: after(60), isInHurry: false) == 0.3, "The first change syncs at once, and those that follow wait for each other")

            var delay = ReconnectDelay()
            let delays = (0..<7).map { _ in delay.take() }
            delay.reset()
            check(delays == [2, 4, 8, 16, 32, 60, 60] && delay.take() == 2, "Attempts to reconnect are further and further apart")

            var catchUp = CatchUp()
            catchUp.connected(at: now)
            let asksOnConnect = catchUp.ask(at: now)
            catchUp.syncStarted(at: after(0.3))
            let isBeingFetched = catchUp.isBeingFetched
            catchUp.syncEnded(startedAt: after(0.3), succeeded: true)
            check(asksOnConnect && isBeingFetched && !catchUp.isOwed && !catchUp.ask(at: after(5)), "Waking, reconnecting and unlocking lead to one sync")
            check(catchUp.ask(at: after(60)), "Unlocking later syncs again")
            catchUp.syncStarted(at: after(61))
            catchUp.disconnected()
            catchUp.connected(at: after(62))
            let asksAgain = catchUp.ask(at: after(62))
            catchUp.syncEnded(startedAt: after(61), succeeded: true)
            check(asksAgain && catchUp.isOwed, "A sync from before the connection came back doesn't count, however recent")
            catchUp.syncStarted(at: after(63))
            catchUp.syncEnded(startedAt: after(63), succeeded: false)
            check(catchUp.isOwed && catchUp.ask(at: after(64)), "A failed catch-up is still due")

            // The realtime connection
            typealias Client = ImmichWebSocketClient
            check(Client.silenceLimit(fromOpenPacket: "0{\"sid\":\"x\",\"pingInterval\":10000,\"pingTimeout\":5000}") == .seconds(15)
                && Client.silenceLimit(fromOpenPacket: "0{}") == .seconds(45), "The server says how long it may stay silent")
            check(Client.needsSync(event: "42[\"on_album_update\",\"id\"]") && Client.needsSync(event: "42[\"on_notification\",{\"type\":\"AlbumInvite\"}]")
                && !Client.needsSync(event: "42[\"on_notification\",{\"type\":\"JobFailed\"}]") && !Client.needsSync(event: "42[\"on_config_update\"]"),
                  "Changes to photos and albums lead to a sync, other events don't")

            for _ in 0..<20 {
                let motion = SyncIcon.Motion.random()
                let steps = (0..<400).map { motion.drift(at: Double($0) / 20) - motion.drift(at: Double($0 + 1) / 20) }
                let breaths = (0..<400).map { motion.breath(at: Double($0) / 20) }
                if !steps.allSatisfy({ $0 > 0 }) || steps.max()! < steps.min()! * 1.5 || breaths.contains(where: { abs($0) > 1 }) {
                    check(false, "Sync glow varies its speed without turning back (\(motion))")
                }
            }
            check(SyncIcon.Motion.random() != SyncIcon.Motion.random(), "Sync glow moves differently every time")

            let stopTime = Date()
            let finishing = SyncIcon.Phase.finishing(since: stopTime, from: 100, succeeded: true)
            let finishAngles = (0...20).map {
                SyncIcon.angle(in: finishing, at: stopTime.addingTimeInterval(SyncIcon.finishDuration * Double($0) / 20))
            }
            let finishSteps = zip(finishAngles.dropFirst(), finishAngles).map { $0 - $1 }
            check(finishAngles[0] == 100 && abs(finishAngles[20] - 720) < 0.001 && finishSteps.allSatisfy { $0 > 0 }
                  && finishSteps.max()! > finishSteps[0] * 1.5, "Sync icon speeds up, then stops upright")
            let beforeArrows = stopTime.addingTimeInterval(SyncIcon.arrowDelay)
            check(
                abs(SyncIcon.angle(in: finishing, at: beforeArrows) - (100 + SyncIcon.speed * SyncIcon.arrowDelay)) < 0.001
                    && SyncIcon.glowBoost(in: finishing, at: beforeArrows) > 60 && SyncIcon.glow(in: finishing, at: beforeArrows).green > 0.5,
                "The sync glow turns green and speeds up before the arrows do"
            )

            func batchItem(_ status: UploadItemStatus, _ progress: Double) -> UploadQueueItem {
                UploadQueueItem(id: UUID(), fileURL: URL(fileURLWithPath: "/a.jpg"), filename: "a.jpg", fileSize: 1, progress: progress, status: status)
            }
            let running = UploadBatchProgress([batchItem(.completed, 1), batchItem(.uploading, 0.5)])
            let ended = UploadBatchProgress([batchItem(.duplicate, 1), batchItem(.failed("x"), 0.2)])
            check(running.fraction == 0.75 && !running.isFinished, "Upload popup shows combined progress")
            check(ended.isFinished && ended.hasFailures, "Upload popup reports a failed upload")

            let steps = (0...1000).map { MenuBarIcon.step(for: Double($0) / 1000) }
            check(
                steps[0] > 0 && steps[1000] == MenuBarIcon.fillSteps && steps[999] < MenuBarIcon.fillSteps && zip(steps.dropFirst(), steps).allSatisfy { 0...1 ~= $0 - $1 },
                "The icon fills in small steps and starts visibly"
            )
            var item = UploadQueueItem(id: UUID(), fileURL: URL(fileURLWithPath: "/a.jpg"), filename: "a.jpg", fileSize: 1)
            var failures = UploadFailures()
            func unseen(_ status: UploadItemStatus, isListOpen: Bool = false) -> Int {
                item.status = status
                failures.update([item], isListOpen: isListOpen)
                return failures.unseen.count
            }
            check(
                unseen(.cancelled) == 0 && unseen(.duplicate) == 0 && unseen(.failed("x")) == 1 && unseen(.failed("x")) == 1
                    && unseen(.failed("x"), isListOpen: true) == 0 && unseen(.failed("x")) == 0
                    && unseen(.queued) == 0 && unseen(.failed("x")) == 1 && unseen(.queued) == 0,
                "A failed upload counts until the list is opened or it is tried again; cancelled and skipped ones never do"
            )
            // Drawn away from the main thread, as the system may do
            let looks = await Task.detached {
                // Completely full looks like files being held over it
                let looks = (steps[0]..<MenuBarIcon.fillSteps).map(MenuBarIcon.Look.filling) + [.idle, .dropTarget, .done, .failed, .disconnected, .missingFolder, .updated, .upToDate]
                return looks.map { Self.pixels(of: MenuBarIcon(look: $0).image()) }
            }.value
            let lightAndDark = [MenuBarIcon.Look.filling(9), .disconnected, .missingFolder, .updated, .upToDate].allSatisfy {
                Self.pixels(of: MenuBarIcon(look: $0).image()) != Self.pixels(of: MenuBarIcon(look: $0, isDark: true).image())
            }
            check(Set(looks).count == looks.count && lightAndDark, "Every state of the menu bar icon looks different, and follows a light or dark menu bar")
            check(MenuBarIcon(look: .idle).image().isTemplate && !MenuBarIcon(look: .done).image().isTemplate, "The idle icon takes the menu bar's own color")

            let storage = StorageSummary.fromQuota(used: 5, total: 10)
            let restoredStorage = try JSONDecoder().decode(StorageSummary.self, from: JSONEncoder().encode(storage))
            check(restoredStorage == storage, "Saved storage figures are restored at launch")

            let moveBody = String(decoding: try JSONEncoder().encode(BulkAssetUpdateRequest(ids: ["a"], visibility: AssetDestination.library.rawValue)), as: UTF8.self)
            check(moveBody.contains("\"visibility\":\"timeline\"") && !moveBody.contains("isFavorite"), "Move to Library sends only the visibility")

            let trashedDuplicate = try JSONDecoder().decode(BulkUploadCheckResponse.self, from: Data(#"{"results":[{"id":"x","action":"reject","reason":"duplicate","assetId":"a1","isTrashed":true},{"id":"y","action":"accept"}]}"#.utf8))
            check(trashedDuplicate.results[0].isTrashed == true && trashedDuplicate.results[1].isTrashed == nil, "Duplicate check reports trashed copies")

            let v2Album = try JSONDecoder().decode(AlbumDTO.self, from: Data(#"{"id":"al","albumName":"A","ownerId":"me","albumUsers":[{"role":"viewer","user":{"id":"friend","name":"F"}}]}"#.utf8))
            check(v2Album.role(for: "me") == "owner" && v2Album.role(for: "friend") == "viewer" && v2Album.role(for: "other") == nil, "Album role from Immich v2 ownerId")
            let v3Album = try JSONDecoder().decode(AlbumDTO.self, from: Data(#"{"id":"al","albumName":"A","albumUsers":[{"role":"owner","user":{"id":"friend","name":"F"}},{"role":"editor","user":{"id":"me","name":"M"}}]}"#.utf8))
            check(v3Album.role(for: "friend") == "owner" && v3Album.role(for: "me") == "editor", "Album role from Immich v3+ albumUsers")

            let clearRating = String(decoding: try JSONEncoder().encode(AssetUpdateRequest(rating: 0)), as: UTF8.self)
            check(clearRating == "{\"rating\":null}", "Clearing a rating sends null, not 0 (\(clearRating))")
            let favoriteOnly = String(decoding: try JSONEncoder().encode(AssetUpdateRequest(isFavorite: true)), as: UTF8.self)
            check(favoriteOnly == "{\"isFavorite\":true}", "Unedited fields are left out of asset updates (\(favoriteOnly))")
            try FileManager.default.removeItem(at: multipartURL)
            check(!FileManager.default.fileExists(atPath: multipartURL.path), "Temp multipart file cleaned up")
        } catch {
            check(false, "Streaming upload test threw error: \(error)")
        }

        // Text selection over photos: two lines, "Hello world" above "Second", in a 1000 x 1000 view.
        func textLine(_ text: String, top: CGFloat, words: [(CGFloat, CGFloat)]) -> RecognizedLine {
            var remaining = words
            return RecognizedLine(
                text: text,
                topLeft: CGPoint(x: words.first!.0, y: top), topRight: CGPoint(x: words.last!.1, y: top),
                bottomLeft: CGPoint(x: words.first!.0, y: top - 0.05), bottomRight: CGPoint(x: words.last!.1, y: top - 0.05),
                imageSize: CGSize(width: 1000, height: 1000)
            ) { _ in
                let word = remaining.removeFirst()
                return (CGPoint(x: word.0, y: top - 0.025), CGPoint(x: word.1, y: top - 0.025))
            }
        }
        let textArea = CGSize(width: 1000, height: 1000)
        var textSelection = PhotoTextSelection()
        textSelection.lines = [
            textLine("Hello world", top: 0.9, words: [(0.1, 0.3), (0.4, 0.6)]),
            textLine("Second", top: 0.8, words: [(0.1, 0.3)])
        ]
        let hello = textSelection.lines[0]
        check(hello.boundaries.count == 12 && hello.boundaries == hello.boundaries.sorted(), "Every character in a photo's text has a position")
        let afterHe = CGPoint(x: hello.corners(of: 0..<2, in: textArea)[1].x, y: 875)
        let afterWor = CGPoint(x: hello.corners(of: 0..<9, in: textArea)[1].x, y: 875)
        textSelection.begin(at: afterHe, in: textArea, unit: .character)
        textSelection.extend(to: afterWor, in: textArea)
        check(textSelection.text == "llo wor", "Dragging selects part of a word (\(textSelection.text))")
        textSelection.extend(to: CGPoint(x: 900, y: 775), in: textArea)
        check(textSelection.text == "llo world\nSecond", "Dragging continues onto the next line (\(textSelection.text))")
        textSelection.begin(at: CGPoint(x: 500, y: 875), in: textArea, unit: .word)
        check(textSelection.text == "world", "Double-click selects a word (\(textSelection.text))")
        check(textSelection.line(at: CGPoint(x: 800, y: 500), in: textArea) == nil, "Empty parts of a photo are not text")

        // Small print found late still goes where it sits: left column first, each from the top.
        let columns = [
            textLine("L1", top: 0.90, words: [(0.05, 0.40)]), textLine("L3", top: 0.70, words: [(0.05, 0.40)]),
            textLine("R1", top: 0.90, words: [(0.55, 0.90)]), textLine("R2", top: 0.80, words: [(0.55, 0.90)]),
            textLine("L2", top: 0.80, words: [(0.05, 0.40)])
        ]
        let order = PhotoTextRecognizer.inReadingOrder(columns, imageSize: textArea).map(\.text).joined(separator: " ")
        check(order == "L1 L2 L3 R1 R2", "Photo text is in reading order (\(order))")

        let looseColumns = [
            textLine("L1", top: 0.90, words: [(0.05, 0.40)]), textLine("R1", top: 0.90, words: [(0.55, 0.90)]),
            textLine("R2", top: 0.78, words: [(0.55, 0.80)]), textLine("L2", top: 0.75, words: [(0.05, 0.30)]),
            textLine("R3", top: 0.60, words: [(0.55, 0.90)]), textLine("L3", top: 0.45, words: [(0.05, 0.40)]),
            textLine("R4", top: 0.30, words: [(0.55, 0.85)]), textLine("L4", top: 0.15, words: [(0.05, 0.40)])
        ]
        let looseOrder = PhotoTextRecognizer.inReadingOrder(looseColumns, imageSize: textArea).map(\.text).joined(separator: " ")
        check(looseOrder == "L1 L2 L3 L4 R1 R2 R3 R4", "Wide gaps don't split a column of text (\(looseOrder))")
        let heading = textLine("Heading", top: 0.98, words: [(0.05, 0.90)]), footer = textLine("Footer", top: 0.07, words: [(0.05, 0.90)])
        let headingOrder = PhotoTextRecognizer.inReadingOrder([footer] + looseColumns + [heading], imageSize: textArea).map(\.text).joined(separator: " ")
        check(headingOrder == "Heading L1 L2 L3 L4 R1 R2 R3 R4 Footer", "A heading over two columns comes first (\(headingOrder))")

        // Photo edits
        let photoSize = CGSize(width: 4000, height: 3000)
        var cropTurn = PhotoEdit()
        cropTurn.crop = CGRect(x: 0.25, y: 0, width: 0.5, height: 0.5)
        cropTurn.turnClockwise()
        cropTurn.flip()
        let steps = cropTurn.immichEdits(for: photoSize) ?? []
        check(
            steps == [.crop(x: 1000, y: 0, width: 2000, height: 1500), .rotate(angle: 90), .mirror(axis: "horizontal")],
            "Crop, turn and flip become Immich's own edits (\(steps))"
        )
        check(PhotoEdit(immichEdits: steps, source: photoSize) == cropTurn, "Immich's edits open again as they were saved")
        var fourTurns = cropTurn
        for _ in 0..<4 { fourTurns.turnClockwise() }
        fourTurns.flip()
        fourTurns.flip()
        check(fourTurns.immichEdits(for: photoSize) == steps, "Four turns and two flips change nothing")

        var tilted = PhotoEdit()
        tilted.straighten = 10
        check(tilted.immichEdits(for: photoSize) == nil, "A straightened photo needs a new file")
        let visible = tilted.visibleCrop(of: photoSize)
        let radians = 10 * Double.pi / 180
        let cornersInside = [(visible.minX, visible.minY), (visible.maxX, visible.minY), (visible.minX, visible.maxY), (visible.maxX, visible.maxY)].allSatisfy { x, y in
            let dx = (x - 0.5) * 4000, dy = (y - 0.5) * 3000
            return abs(dx * cos(radians) + dy * sin(radians)) <= 2000.5 && abs(dy * cos(radians) - dx * sin(radians)) <= 1500.5
        }
        check(cornersInside && visible.width < 1, "Straightening trims the empty corners")
        let square = PhotoEdit().crop(PhotoEdit.wholePhoto, dragging: .init(x: 1, y: 1), by: CGSize(width: -0.5, height: -0.5), ratio: 1, in: photoSize)
        check(abs(square.width * 4000 - square.height * 3000) < 0.01, "A locked shape keeps its proportions")

        for (handle, delta) in [(PhotoEdit.Handle(x: 1, y: 0), CGSize(width: -0.1, height: 0)), (.init(x: -1, y: 1), CGSize(width: 0.1, height: -0.2))] {
            for ratio in [nil, 4.0 / 3] as [CGFloat?] {
                let both = PhotoEdit().crop(PhotoEdit.wholePhoto, dragging: handle, by: delta, ratio: ratio, symmetric: true, in: photoSize)
                check(
                    abs(both.midX - 0.5) < 1e-9 && abs(both.midY - 0.5) < 1e-9 && abs(both.width - 0.8) < 1e-9,
                    "A symmetrical drag moves both sides (\(both))"
                )
            }
        }

        var leaning = PhotoEdit()
        leaning.vertical = 45
        leaning.horizontal = -45
        let corners = [(0.0, 0.0), (4000, 0), (0, 3000), (4000, 3000)].compactMap { leaning.perspective(in: photoSize)?.move(CGPoint(x: $0.0, y: $0.1)) }
        check(
            corners.count == 4 && corners[0].x <= 0 && corners[0].y <= 0 && corners[1].x >= 4000 && corners[2].y >= 3000 && corners[3].x >= 4000,
            "Perspective always covers the frame (\(corners))"
        )
        check(corners.count == 4 && 2000 - corners[0].x > corners[3].x - 2000, "Vertical enlarges the top, and Horizontal below zero the left")
        check(leaning.immichEdits(for: photoSize) == nil, "Perspective needs a new file")
        var leaningTurned = leaning
        for _ in 0..<4 { leaningTurned.turnClockwise() }
        leaningTurned.flip()
        leaningTurned.flip()
        check(leaningTurned == leaning, "Perspective turns and flips with the photo")

        // Video
        var clip = VideoClip()
        clip.trimStart(to: 3, in: 10)
        clip.trimEnd(to: 7, in: 10)
        check(clip.range(in: 10) == 3...7, "Trimming keeps the part between the handles")
        clip.trimStart(to: 9, in: 10)
        check(abs(clip.start - 6.5) < 1e-9, "The handles can't cross")
        clip.trimStart(to: -2, in: 10)
        clip.trimEnd(to: 12, in: 10)
        check(clip == VideoClip(), "Handles back at the ends are no change")

        // Selecting with Shift and Command
        let gridItems = (0..<6).map { index in
            var item = AssetRecord(id: "g\(index)", localDateTime: "2026-12-20T12:00:00Z")
            if index == 2 || index == 4 { item.type = "VIDEO" }
            return item
        }
        var grid = GridSelection()
        check(grid.extend(to: "g3", in: ["g1"], items: gridItems, sameTypeOnly: false) == ["g1", "g2", "g3"], "Shift selects everything in between")
        check(grid.extend(to: "g0", in: ["g1", "g2", "g3"], items: gridItems, sameTypeOnly: false) == ["g0", "g1"], "Shift again moves the end of the range")
        check(grid.extend(to: "g5", in: ["g0", "g1"], items: gridItems, sameTypeOnly: true) == ["g1", "g3", "g5"], "Shift and Command select only the first item's type")
        grid = GridSelection()
        let toggled = grid.toggle("g4", in: ["g0"])
        check(toggled == ["g0", "g4"] && grid.extend(to: "g5", in: toggled, items: gridItems, sameTypeOnly: false) == ["g0", "g4", "g5"], "A range starts at the last item added with Command")
        check(grid.toggle("g4", in: ["g0", "g4", "g5"]) == ["g0", "g5"], "Command takes an item out again")

        // Dragging several photos out
        check(
            SharingHelper.uniqueFileNames(["IMG_1.HEIC", "b.jpg", "img_1.heic", "IMG_1.HEIC", "IMG_1 2.heic", "clip", "clip"])
                == ["IMG_1.HEIC", "b.jpg", "img_1 3.heic", "IMG_1 4.HEIC", "IMG_1 2.heic", "clip", "clip 2"],
            "Photos dragged together get different file names"
        )
        let isFlippedOffMain = await Task.detached { [host = PhotoGridHostView(frame: .zero)] in host.isFlipped }.value
        check(isFlippedOffMain, "The photo grid can be measured from any thread, as AppKit does when several photos are dragged")

        // Looking closer
        let closer = PhotoEditSession(asset: AssetRecord(id: "zoom", localDateTime: "2026-12-20T12:00:00Z"))
        closer.stageSize = CGSize(width: 800, height: 600)
        closer.zoom(by: 4)
        check(closer.zoom == 1, "Zoom waits until the photo is ready")
        check(!closer.hasChanges, "Zooming is not an edit")

        // Color
        for adjustment in PhotoColor.Adjustment.allCases {
            for value in [adjustment.range.lowerBound, adjustment.range.upperBound] where value != 0 {
                var last: Float = -1, rises = true
                let pass = PhotoColor.Pass([adjustment: value], strength: 1)
                for step in 0...150 {
                    let level = pass.apply(SIMD3(repeating: Float(step) / 100)).x
                    if level < last - 1e-5 { rises = false }
                    last = level
                }
                check(rises, "\(adjustment.rawValue) \(Int(value)) never swaps light and dark")
            }
        }
        let middleGray = SIMD3<Float>(repeating: 0.5)
        check(PhotoColor.Pass([.exposure: 50], strength: 1).apply(middleGray).x > 0.6, "Exposure brightens")
        let warmed = PhotoColor.Pass([.warmth: 50], strength: 1).apply(middleGray)
        check(warmed.x > warmed.z, "Warmth moves from blue to red")
        let grayed = PhotoColor.Pass([.saturation: -100], strength: 1).apply(SIMD3(0.9, 0.2, 0.4))
        check(abs(grayed.x - grayed.z) < 1e-5, "Removing saturation leaves gray")
        var tinted = PhotoEdit()
        tinted.color[.tint] = 10
        check(tinted.immichEdits(for: photoSize) == nil, "Color changes need a new file")
        tinted.color[.tint] = 0
        check(tinted == PhotoEdit(), "A slider back at zero is no change")
        check(
            PhotoColorPreview.automatic(levels: [0.05, 0.1, 0.2, 0.3, 0.4])[.exposure] > 0
                && PhotoColorPreview.automatic(levels: [0.6, 0.8, 0.9, 0.95, 1])[.exposure] < 0,
            "Auto brightens dark photos and tones down bright ones"
        )

        let editJSON = String(decoding: (try? JSONEncoder().encode(AssetEditDTO.rotate(angle: 90))) ?? Data(), as: UTF8.self)
        check(editJSON.contains("\"action\":\"rotate\"") && editJSON.contains("\"parameters\":{\"angle\":90}"), "Edits are sent in Immich's format (\(editJSON))")

        let quitting = PhotoEditSession(asset: AssetRecord(id: "quit", localDateTime: "2026-12-20T12:00:00Z"))
        let quietQuit = quitting.quitWarning == nil
        quitting.update { $0.flip() }
        let asksToDiscard = quitting.quitWarning == "Discard your changes to this photo?"
        quitting.savingMessage = "Saving…"
        check(quietQuit && asksToDiscard && quitting.quitWarning == "Your edit is still being saved.", "Quitting asks only when an edit would be lost")

        // Exported pixels: the synthetic photo's marked corner must land where the edit puts it.
        do {
            let context = CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 10, width: 10, height: 10)) // top left
            let png = NSMutableData()
            let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, context.makeImage()!, nil)
            CGImageDestinationFinalize(destination)

            var turned = PhotoEdit()
            turned.turnClockwise()
            let output = try await PhotoExporter.export(png as Data, edit: turned, fileName: "test.png")
            let bitmap = NSBitmapImageRep(data: output.data)
            let topRight = bitmap?.colorAt(x: 15, y: 3), topLeft = bitmap?.colorAt(x: 4, y: 3)
            check(bitmap?.pixelsWide == 20 && bitmap?.pixelsHigh == 40, "A quarter turn swaps the exported photo's sides")
            check((topRight?.redComponent ?? 0) > 0.8 && (topLeft?.blueComponent ?? 0) > 0.8, "A clockwise turn moves the top left corner to the top right")
            check(output.fileName == "test_edited.png", "Edited files get their own name")

            var gray = PhotoEdit()
            gray.color.filter = .mono
            gray.vertical = 20
            let grayBitmap = NSBitmapImageRep(data: try await PhotoExporter.export(png as Data, edit: gray, fileName: "test.png").data)
            let pixel = grayBitmap?.colorAt(x: 30, y: 15), edge = grayBitmap?.colorAt(x: 39, y: 0)
            check(
                grayBitmap?.pixelsWide == 40 && abs((pixel?.redComponent ?? 0) - (pixel?.blueComponent ?? 1)) < 0.03 && (edge?.alphaComponent ?? 0) > 0.99,
                "Filters and perspective are in the exported file"
            )

            // An HDR photo that is three times brighter than white, in orange.
            let bright = CIImage(color: CIColor(red: 3, green: 1.5, blue: 0.6, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!)!)
                .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
            let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
            let hdrFile = CIContext().heifRepresentation(
                of: bright.applyingFilter("CIColorClamp"), format: .RGBA8, colorSpace: displayP3, options: [.hdrImage: bright]
            ) ?? Data()
            var vivid = PhotoEdit()
            vivid.color[.saturation] = 10
            let hdrOutput = CIImage(data: try await PhotoExporter.export(hdrFile, edit: vivid, fileName: "hdr.heic").data, options: [.expandToHDR: true])
            let light = hdrOutput.map(Self.middlePixel) ?? .zero
            check((hdrOutput?.contentHeadroom ?? 0) > 2 && light.x > 2.5 && light.x > light.z * 2, "Color changes keep HDR highlights and their color (\(light))")
        } catch {
            check(false, "Photo export threw error: \(error)")
        }
    }

    /// Linear light, where 1 is white.
    private static func middlePixel(of image: CIImage) -> SIMD4<Float> {
        var pixel = SIMD4<Float>.zero
        CIContext().render(
            image, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: image.extent.midX, y: image.extent.midY, width: 1, height: 1),
            format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        )
        return pixel
    }

    private nonisolated static func pixels(of image: NSImage) -> Data {
        // As on a Retina display
        let (width, height) = (Int(image.size.width * 2), Int(image.size.height * 2))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return Data() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        return context.data.map { Data(bytes: $0, count: width * height * 4) } ?? Data()
    }

    /// Which picture the viewer shows first, and how large it gets.
    @MainActor private static func checkViewerImages(_ png: Data, in directory: URL, check: (Bool, String) -> Void) async {
        let cache = ImageCacheManager(api: ImmichAPIClient(), directoryOverride: directory), bridge = GridGeometryBridge()
        func photo(_ id: String) -> AssetRecord {
            AssetRecord(id: id, ownerId: "me", localDateTime: "2026-05-01T12:00:00.000Z", width: 800, height: 600, thumbhash: "1QcSHQRnh493V4dIh4eXh1h4kJUI")
        }
        func side(_ image: NSImage?) -> Int { image.map(ViewerPixels.longestSide) ?? 0 }

        for id in ["shown", "stored"] { await cache.storeRawData(png, assetId: id, variant: .thumbnail, thumbhash: photo(id).thumbhash) }
        let tile = NSImage(size: NSSize(width: 320, height: 240))
        bridge.thumbnailProvider = { $0.id == "shown" ? tile : nil }
        let images = ViewerImages(cache: cache, bridge: bridge)
        let shown = images.immediate(for: photo("shown")), stored = images.immediate(for: photo("stored")), unknown = images.immediate(for: photo("unknown"))
        check(shown.image === tile && shown.quality == 1, "A photo opens with the picture its tile shows, also when the cache no longer has it")
        check(stored.quality == 1 && side(stored.image) == 640, "Without a tile, a photo opens with the thumbnail on disk (\(side(stored.image)))")
        check(unknown.quality == 0 && unknown.image != nil, "The blurred placeholder is only for photos without any thumbnail")

        for id in ["shown", "stored"] { await cache.storeRawData(png, assetId: id, variant: .preview, thumbhash: photo(id).thumbhash) }
        let small = await images.loadPreview(for: photo("shown"), pixels: 400), again = await images.loadPreview(for: photo("shown"), pixels: 300)
        let larger = await images.loadPreview(for: photo("shown"), pixels: 1600), whole = await images.loadPreview(for: photo("shown"), pixels: 4000)
        check(side(small) == 400 && small === again && side(larger) == 800 && larger === whole, "The preview is loaded again only when a larger one is needed and there is one")
        check(images.immediate(for: photo("shown")).quality == 2, "A loaded preview is shown right away")
        _ = await images.loadPreview(for: photo("stored"), pixels: 400)
        images.keep(only: [photo("stored")])
        try? await Task.sleep(for: .milliseconds(900))
        check(whole?.representations.isEmpty == true && !(images.immediate(for: photo("stored")).image?.representations.isEmpty ?? true),
              "and their pixels are freed, whoever still holds the picture")
        check(images.immediate(for: photo("shown")).quality == 1 && images.immediate(for: photo("stored")).quality == 2, "Photos that are no longer next to the one on screen leave memory")

        let photoSize = CGSize(width: 8064, height: 6048), window = CGSize(width: 1200, height: 900)
        let fit = ViewerPixels.needed(for: photoSize, filling: window, scale: 2), zoomed = ViewerPixels.needed(for: photoSize, filling: window, zoom: 2.5, scale: 2)
        check(fit == 2400 && ViewerPixels.atFitSize(fit) == 2816 && ViewerPixels.atFitSize(100) == ViewerPixels.smallest, "A photo gets the pixels of the window and screen, with a little to spare")
        check(zoomed == 6000 && ViewerPixels.original(zoomedTo: 3000) == 4096 && ViewerPixels.original(zoomedTo: zoomed) == 6144
              && ViewerPixels.original(zoomedTo: 7000) == ViewerPixels.largest, "The original is as large as the zoom asks for")
        check(ViewerPixels.needed(for: CGSize(width: 10000, height: 1000), filling: CGSize(width: 1000, height: 200), scale: 1) == 2000, "A panorama counts with the part that is cut off")

        if let decoded = ImageDecoder.decodeDownsampledImage(data: png, maxPixelSize: 800), let sRGB = CGColorSpace(name: CGColorSpace.sRGB) {
            let matched = ImageDecoder.matched(to: sRGB, decoded)
            func color(_ image: NSImage, _ x: Int, _ y: Int) -> NSColor? {
                image.cgImage(forProposedRect: nil, context: nil, hints: nil).flatMap { NSBitmapImageRep(cgImage: $0).colorAt(x: x, y: y)?.usingColorSpace(.sRGB) }
            }
            let isSame = [(10, 10), (400, 300), (790, 590)].allSatisfy { x, y in
                guard let a = color(decoded, x, y), let b = color(matched, x, y) else { return false }
                return max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent)) < 0.02
            }
            check(matched !== decoded && matched.size == decoded.size && isSame, "The picture for the screen has the same size and colors")
        }

        let memory = MemoryImageCache(costLimitBytes: 40 * 250 * 188 * 4)
        for index in 0..<30 {
            guard let image = ImageDecoder.decodeDownsampledImage(data: png, maxPixelSize: 250) else { break }
            memory.set(image, forKey: "\(index) small", of: "\(index)")
        }
        let kept = (0..<30).count { memory.latest(of: "\($0)") != nil }
        check(kept == 30, "Thumbnails count with their real size, so those that fit stay in memory (\(kept) of 30)")
    }

    static func makeSyntheticPNGData(width: Int, height: Int) -> Data? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.4, blue: 0.2, alpha: 1.0))
        ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        guard let cgImage = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
