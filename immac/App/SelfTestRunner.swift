import Foundation
import CoreGraphics
import AppKit
import ImageIO
import UniformTypeIdentifiers

enum SelfTestRunner {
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

                await cache.purgeMemoryCache()
                await cache.clearAllCaches()
                check(await cache.diskUsageBytes() == 0, "Clear cache removes all disk files")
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
                durationSeconds: nil,
                mimeType: "image/jpeg"
            )
            let multipartText = try String(contentsOf: multipartURL, encoding: .utf8)
            check(
                multipartText.contains("name=\"assetData\"; filename=\"hello.jpg\"") &&
                multipartText.contains("hello immich") &&
                multipartText.contains("--\(boundary)--"),
                "Disk-streamed multipart payload contains headers, body, and terminator"
            )
            try FileManager.default.removeItem(at: multipartURL)
            check(!FileManager.default.fileExists(atPath: multipartURL.path), "Temp multipart file cleaned up")
        } catch {
            check(false, "Streaming upload test threw error: \(error)")
        }

        if failures.isEmpty {
            print("ALL SELF-TESTS PASSED")
            return 0
        } else {
            print("SELF-TEST FAILURES: \(failures.count)")
            return 1
        }
    }

    private static func makeSyntheticPNGData(width: Int, height: Int) -> Data? {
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
