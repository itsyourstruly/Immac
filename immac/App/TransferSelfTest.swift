import AppKit
import Synchronization

/// Checks what the menu bar and the sync icon say about uploads, downloads and syncs.
/// Answers come from `StandInServer`, or with "--server http://localhost:8000" from a real one made for this,
/// which also shows how uploads progress. The menu is never opened, and nothing appears in the menu bar.
@MainActor
enum TransferSelfTest {
    static func run(check: (Bool, String) -> Void) async {
        checkRuns(check)
        checkLines(check)
        checkSyncActivity(check)
        checkNews(check)
        await checkApp(check)
    }

    // MARK: - Progress and speed

    private static func checkRuns(_ check: (Bool, String) -> Void) {
        func part(_ phase: TransferPart.Phase, _ fraction: Double = 0) -> TransferPart {
            TransferPart(id: UUID(), fraction: fraction, phase: phase)
        }
        func change(_ part: inout TransferPart, _ phase: TransferPart.Phase, _ fraction: Double = 0) {
            part.phase = phase
            part.fraction = fraction
        }
        func shown(_ run: TransferRun) -> Double { run.fraction ?? -1 }

        var queue = [part(.succeeded)]
        var run = TransferRun(queue)
        check(run.state == .idle, "Files finished earlier leave the menu bar icon alone")
        queue += [part(.running, 0.5), part(.running)]
        run.update(queue)
        let atStart = shown(run), countAtStart = (run.current, run.total)
        change(&queue[1], .succeeded)
        change(&queue[2], .running, 0.5)
        run.update(queue)
        let halfway = shown(run), countHalfway = (run.current, run.total)
        queue += (0..<50).map { _ in part(.running) }
        run.update(queue)
        let withMore = shown(run)
        change(&queue[2], .succeeded)
        run.update(queue)
        check(
            atStart == 0 && abs(halfway - 2.0 / 3) < 1e-9 && withMore == halfway && shown(run) > halfway && shown(run) < 0.7,
            "Adding files never moves the progress back"
        )
        check(countAtStart == (1, 2) && countHalfway == (2, 2) && (run.current, run.total) == (3, 52), "Files are counted from the first one, without earlier ones")
        run.update(Array(queue.dropFirst(3)))
        check((run.current, run.total) == (3, 52), "Clearing finished files from the list doesn't change the count")
        for index in queue.indices.dropFirst(3) { change(&queue[index], index.isMultiple(of: 2) ? .failed : .succeeded) }
        run.update(queue)
        run.update(queue)
        check(run.state == .done, "The end of files that partly worked shows as done, until it has been seen")
        run.acknowledge()
        run.update(queue)
        check(run.state == .idle, "The menu bar icon goes back to normal")
        let failed = queue.firstIndex { $0.phase == .failed }!
        change(&queue[failed], .running)
        run.update(queue)
        let retrying = shown(run)
        change(&queue[failed], .failed)
        run.update(queue)
        check(retrying == 0 && run.state == .idle, "Files that all failed don't show as done")
        run.update(queue + [part(.running, 0.4)])
        run.update(queue + [part(.cancelled, 0.4)])
        check(run.state == .idle, "Cancelled files don't show as done")

        var speed = SpeedMeter()
        for step in 0...20 { speed.add(0, at: Double(step) * 0.5) }
        let beforeStart = speed.bitsPerSecond
        speed.add(312_500, at: 10.5)
        let tooEarly = speed.bitsPerSecond
        // 5 Mbps on average, in uneven steps
        var total: Int64 = 312_500, readings: [Double] = []
        for step in 1...30 {
            total += step.isMultiple(of: 2) ? 500_000 : 125_000
            speed.add(total, at: 10.5 + Double(step) * 0.5)
            if step > 4, let reading = speed.bitsPerSecond { readings.append(reading / 1_000_000) }
        }
        check(beforeStart == nil && tooEarly == nil && readings.count == 26 && readings.allSatisfy { 4.2...5.8 ~= $0 },
              "The speed is smooth, and left out until it is known (\(readings.min() ?? 0) to \(readings.max() ?? 0))")
        for step in 1...20 { speed.add(total, at: 25.5 + Double(step) * 0.5) }
        check(speed.bitsPerSecond == nil, "No speed is shown while nothing moves")
        check(
            [5_200_000, 380_000, 12_700, 97_900_000, 1_240_000_000].map(SpeedMeter.text) == ["5 Mbps", "0.4 Mbps", nil, "98 Mbps", "1.2 Gbps"],
            "Speeds are written shortly"
        )
    }

    // MARK: - Texts

    private static func checkLines(_ check: (Bool, String) -> Void) {
        var activity = MenuBarActivity()
        func texts() -> [String] { activity.lines.map(\.text) }
        check(texts().isEmpty, "The menu has no status lines when there is nothing to say")
        activity.upload = .init(current: 3, total: 5, fraction: 0.42, bitsPerSecond: 5_000_000)
        activity.download = .init(current: 1, total: 2, fraction: 0.07)
        activity.isSyncing = true
        check(texts() == ["Uploading 3/5  42%  5 Mbps", "Downloading 1/2  \u{2007}7%"], "Uploads and downloads each have a line (\(texts()))")
        activity.uploadFailures = ["Server storage is full", "Server storage is full"]
        activity.downloadFailures = ["Not responding", "Connection lost"]
        activity.missingFolders = ["Camera"]
        activity.server = .lost(reason: "This Mac is offline")
        check(activity.lines.map(\.kind) == [.server, .uploading, .downloading, .uploadFailed], "At most four lines, the most important first")
        activity.upload = nil
        activity.download = nil
        check(
            texts() == ["Can't reach the server: This Mac is offline", "2 uploads failed: Server storage is full",
                        "2 downloads failed for different reasons", "Camera missing"],
            "Problems are told with their reason (\(texts()))"
        )
        activity = MenuBarActivity(server: .signedOut, missingFolders: ["a", "b", "c"], isSyncing: true)
        check(texts() == ["Signed out", "3 folders missing", "Syncing…"], "Signed out, several missing folders and syncing")
        let long = MenuBarActivity.fitted("A folder with a very long name that goes on and on and on, for far too long missing")
        check(long.hasPrefix("A folder") && long.hasSuffix("missing") && long.contains("…") && MenuBarActivity.width(of: long) <= 320, "Long names lose their middle (\(long))")

        let labels: [(MenuBarStatus, String)] = [
            (.running(.upload, 0.55), "Uploading, 55%"), (.running(.download, 0.55), "Downloading, 55%"),
            (.running([.upload, .download], 0.55), "Uploading and downloading, 55%"), (.failed(uploads: 1, downloads: 0), "1 upload failed"),
            (.failed(uploads: 0, downloads: 2), "2 downloads failed"), (.failed(uploads: 2, downloads: 1), "2 uploads and 1 download failed"),
            (.done(.download), "Download complete"), (.missingFolder("Camera missing"), "Camera missing"), (.disconnected, "Can't reach the server"),
            (.upToDate, "Up to date")
        ]
        check(labels.allSatisfy { $0.label == $1 }, "The menu bar icon says what it shows")

        let reasons: [(any Error, String)] = [
            (ImmichAPIError.httpError(statusCode: 400, message: "Quota has been exceeded!"), "Storage quota is full"),
            (ImmichAPIError.httpError(statusCode: 500, message: "ENOSPC: no space left on device, write"), "Server storage is full"),
            (ImmichAPIError.httpError(statusCode: 413, message: "<html>"), "File is too large for the server"),
            (ImmichAPIError.httpError(statusCode: 502, message: "<html>"), "Server isn't responding"),
            (ImmichAPIError.httpError(statusCode: 400, message: "<html>"), "Server error (400)"),
            (ImmichAPIError.unreachable("x", .cannotFindHost), "Address not found"),
            (URLError(.networkConnectionLost), "Connection lost"),
            (CocoaError(.fileWriteOutOfSpace), "This Mac's disk is full")
        ]
        check(reasons.allSatisfy { ShortReason.of($0) == $1 }, "Reasons are short (\(reasons.map { ShortReason.of($0.0) }))")
    }

    // MARK: - Sync icon

    /// Plays events against a clock of its own, with syncs like the app makes them.
    private struct Rehearsal {
        var activity = SyncActivity()
        var now = Date(timeIntervalSinceReferenceDate: 0)
        var starts = 0, greens = 0, plainEnds = 0, syncs = 0
        var spinTime = 0.0
        private var spinStart = Date.distantPast
        var syncTime = 0.3

        mutating func apply(_ change: (inout SyncActivity, Date) -> Void) {
            let old = activity.state
            change(&activity, now)
            guard activity.state != old else { return }
            switch activity.state {
            case .spinning:
                starts += 1
                spinStart = now
            case .finishing(_, let succeeded):
                if succeeded { greens += 1 } else { plainEnds += 1 }
                spinTime = now.timeIntervalSince(spinStart)
            case .idle: break
            }
        }

        mutating func wait(until time: Double) {
            let end = Date(timeIntervalSinceReferenceDate: time)
            while let next = activity.nextCheck, next <= end {
                now = max(now, next)
                apply { $0.advance(to: $1) }
            }
            now = max(now, end)
        }

        mutating func sync(at time: Double, isAsked: Bool = false, succeeds: Bool = true, hasNews: Bool = false) {
            wait(until: time)
            if isAsked { apply { $0.syncAsked(at: $1) } }
            apply { $0.syncStarted(at: $1) }
            syncs += 1
            wait(until: time + syncTime)
            apply { $0.syncEnded(succeeded: succeeds, hasNews: hasNews, at: $1) }
        }

        /// Events, and the syncs that fetch several of them at once.
        mutating func events(at times: [Double], hasNews: Bool = true) {
            var times = times[...], lastSync = -10.0
            while let first = times.first {
                let start = max(first + 0.3, lastSync + 1.5)
                while let time = times.first, time <= start {
                    wait(until: time)
                    apply { $0.eventArrived(at: $1) }
                    times.removeFirst()
                }
                sync(at: start, hasNews: hasNews)
                lastSync = start + syncTime
            }
        }

        var summary: String { "\(starts) blue, \(greens) green, \(plainEnds) plain, \(syncs) syncs, \(String(format: "%.1f", spinTime)) s" }
        func shows(_ starts: Int, _ greens: Int, _ plainEnds: Int = 0) -> Bool {
            self.starts == starts && self.greens == greens && self.plainEnds == plainEnds && activity.state == .idle
        }
    }

    private static func checkSyncActivity(_ check: (Bool, String) -> Void) {
        var one = Rehearsal()
        one.apply { $0.uploadsStarted(at: $1) }
        one.wait(until: 1)
        one.apply { $0.uploadsEnded(hasFailures: false, at: $1) }
        one.sync(at: 1.05)
        one.events(at: [1.9, 2.8, 3.9, 4.7, 5.9, 7.0])
        one.wait(until: 60)
        check(one.shows(1, 1), "One upload and the six events after it are one spin with one green finish (\(one.summary))")

        var twenty = Rehearsal()
        twenty.apply { $0.uploadsStarted(at: $1) }
        twenty.events(at: (0..<60).map { 1 + Double($0) * 0.45 })
        twenty.wait(until: 30)
        twenty.apply { $0.uploadsEnded(hasFailures: false, at: $1) }
        twenty.sync(at: 30.05)
        twenty.events(at: (0..<12).map { 31 + Double($0) * 0.5 })
        twenty.wait(until: 90)
        check(twenty.shows(1, 1), "Twenty uploads are one spin with one green finish (\(twenty.summary))")

        var trickle = Rehearsal()
        trickle.events(at: (0..<600).map(Double.init))
        trickle.wait(until: 700)
        check(trickle.shows(1, 1) && trickle.spinTime < 23, "An endless trickle spins once, for a limited time (\(trickle.summary))")
        trickle.sync(at: 720, hasNews: true)
        trickle.wait(until: 740)
        check(trickle.shows(2, 2), "After a quiet while, a new change shows again (\(trickle.summary))")

        var failing = Rehearsal()
        failing.sync(at: 0, isAsked: true, succeeds: false)
        failing.wait(until: 10)
        let syncFailed = failing.shows(1, 0, 1)
        failing.apply { $0.uploadsStarted(at: $1) }
        failing.wait(until: 12)
        failing.apply { $0.uploadsEnded(hasFailures: true, at: $1) }
        failing.sync(at: 12.1)
        failing.wait(until: 30)
        check(syncFailed && failing.shows(2, 0, 2), "Failed syncs and uploads never end green (\(failing.summary))")
        failing.sync(at: 60, isAsked: true)
        failing.wait(until: 70)
        check(failing.shows(3, 1, 2), "A sync that works again does (\(failing.summary))")

        var asked = Rehearsal()
        asked.syncTime = 0.05
        asked.sync(at: 0, isAsked: true)
        asked.wait(until: 10)
        check(asked.shows(1, 1) && asked.spinTime >= 1.2, "Sync Now spins and finishes green, also when nothing changed (\(asked.summary))")

        var background = Rehearsal()
        for minute in 0..<20 { background.sync(at: Double(minute) * 60) }
        background.wait(until: 1300)
        check(background.shows(0, 0), "Background syncs that find nothing aren't shown (\(background.summary))")
        background.syncTime = 5
        background.sync(at: 1400)
        background.wait(until: 1500)
        check(background.shows(1, 1), "A long one is (\(background.summary))")

        var late = Rehearsal()
        late.sync(at: 0, isAsked: true)
        late.wait(until: 2) // Finishing by now
        let isFinishing = late.greens == 1
        late.apply { $0.uploadsStarted(at: $1) }
        let isUndisturbed = late.starts == 1
        late.wait(until: 6)
        let isUploading = late.activity.state.isSpinning
        late.apply { $0.uploadsEnded(hasFailures: false, at: $1) }
        late.sync(at: 6.1)
        late.wait(until: 10.5)
        late.events(at: [10.6, 12])
        late.wait(until: 60)
        check(isFinishing && isUndisturbed && isUploading && late.shows(2, 2), "An upload during the green finish waits for its end, and late events don't cause another one (\(late.summary))")
    }

    // MARK: - The app

    private static func checkNews(_ check: (Bool, String) -> Void) {
        /// When the icon appears and goes, for news at these moments.
        func shown(_ times: [Double], canShow: Bool = true) -> [ClosedRange<Double>] {
            var news = LibraryNews(), ranges: [ClosedRange<Double>] = []
            let start = Date()
            for time in times {
                if let last = ranges.last, last.upperBound <= time { news.end() }
                let wasShown = news.isShown
                news.arrive(at: start + time, canShow: canShow)
                guard news.isShown else { continue }
                let from = wasShown ? ranges.removeLast().lowerBound : time
                ranges.append(from...(time + LibraryNews.showTime))
            }
            return ranges
        }
        check(shown([0]) == [0...3] && shown([0, 1, 2.5, 5]) == [0...8], "News shows for three seconds, and stays while more arrives")
        check(shown([0, 5.6, 11.2, 16.8]) == [0...3] && shown([0, 5.6, 20]) == [0...3, 20...23], "A long row of changes shows it once, and later ones again")
        check(shown([0, 1], canShow: false).isEmpty, "Something more important hides it")
        var asked = LibraryNews()
        asked.arrive(at: Date(), canShow: true)
        asked.end()
        asked.arrive(at: Date(), canShow: true, isAskedFor: true, hasChanges: false)
        check(asked.isShown && !asked.hasChanges, "A sync someone asked for always shows, also without changes")
        check(LibraryNews.restTime > SyncPace.gap(isInHurry: false) + 1, "The pause between syncs doesn't end a row")
    }

    private static func checkApp(_ check: (Bool, String) -> Void) async {
        _ = NSApplication.shared // Sets up the run loop for menus
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("immac-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "immac-selftest-\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let arguments = CommandLine.arguments
        let server = arguments.firstIndex(of: "--server").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        guard let database = try? DatabaseManager(at: folder.appendingPathComponent("library.sqlite")) else {
            return check(false, "The transfer checks could be set up")
        }
        StandInServer.state.withLock { $0 = StandInServer.State(files: ["a": 900_000, "b": 300_000, "c": 600_000, "d": 1_500_000]) }
        let api = ImmichAPIClient(
            credentials: StoredCredentials(serverURL: URL(string: (server ?? "http://stand-in.test") + "/api")!, authMode: .apiKey, secret: "none", userId: "me"),
            protocolClasses: server == nil ? [StandInServer.self] : nil
        )
        let app = AppState(settings: AppSettings(defaults: UserDefaults(suiteName: suite)!), api: api, database: database)
        app.isCheckingSession = false
        app.credentials = await api.currentCredentials()

        var opened: [String] = [], shownInFinder: [URL] = []
        let controller = StatusBarController(
            appState: app, onOpenWindow: { opened.append("window") }, onOpenSettings: { opened.append("settings") },
            showInFinder: { shownInFinder.append($0) }
        )
        controller.startFollowing()
        let menu = controller.menu
        func lines() -> [String] {
            controller.menuWillOpen(menu)
            defer { controller.menuDidClose(menu) }
            return menu.items.filter { $0.tag > 0 || $0.action == Selector(("handleLine:")) }.filter { !$0.isHidden }.map(\.title)
        }
        func click(_ kind: MenuBarActivity.Kind) {
            guard let item = menu.items.first(where: { $0.action == Selector(("handleLine:")) && $0.tag == kind.rawValue }),
                  item.isEnabled, let action = item.action else { return }
            _ = item.target?.perform(action, with: item)
        }
        func isDone() -> Bool { if case .done = controller.status { true } else { false } }

        /// What was shown while something ran.
        func watch(_ kind: MenuBarStatus.Kinds, seconds: Double = 15) async -> (fractions: [Double], lines: [String]) {
            var fractions: [Double] = [], seen: [String] = []
            let end = Date().addingTimeInterval(seconds)
            while Date() < end, !isDone() {
                if case .running(kind, let fraction) = controller.status { fractions.append(fraction) }
                for line in lines() where seen.last != line { seen.append(line) }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return (fractions, seen)
        }
        func isSteady(_ fractions: [Double]) -> Bool {
            Set(fractions).count >= 5 && zip(fractions.dropFirst(), fractions).allSatisfy { $0 >= $1 }
        }

        check(controller.status == .idle && lines().isEmpty && menu.items.count { $0.isSeparatorItem && !$0.isHidden } == 2, "The menu is as short as before while nothing happens")

        // Downloads, one of them of unknown size
        func asset(_ id: String, _ size: Int64?) -> AssetRecord {
            var asset = AssetRecord(id: id, ownerId: "me", localDateTime: "2026-05-01T12:00:00.000Z", width: 100, height: 100)
            asset.originalFileName = "\(id).jpg"
            asset.fileSizeInByte = size
            return asset
        }
        let target = folder.appendingPathComponent("Target", isDirectory: true)
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let download = Task { await app.downloadOriginals([asset("a", 900_000), asset("b", 300_000), asset("c", nil)], to: target) }
        let downloads = await watch(.download)
        await download.value
        func size(_ name: String) -> Int { ((try? FileManager.default.attributesOfItem(atPath: target.appendingPathComponent(name).path))?[.size] as? Int) ?? 0 }
        check(["a.jpg", "b.jpg", "c.jpg"].map(size) == [900_000, 300_000, 600_000], "The downloaded files are complete")
        check(isSteady(downloads.fractions), "The icon follows the bytes of a download and never goes back (\(Set(downloads.fractions).count) steps)")
        check(
            downloads.lines.contains { $0.hasPrefix("Downloading 1/3  ") } && downloads.lines.contains { $0.hasPrefix("Downloading 3/3  ") }
                && downloads.lines.contains { $0.hasSuffix(" Mbps") },
            "The menu counts them and shows the speed (\(downloads.lines.last { $0.hasSuffix(" Mbps") } ?? "none"))"
        )
        check(controller.status == .done(.download), "Downloads end with the check mark")
        await wait(seconds: 5) { controller.status == .idle }
        check(controller.status == .idle, "And then the icon is back to normal")

        // The server doesn't say how large they are, and no size is known
        StandInServer.state.withLock { $0.hidesSize = true }
        let unknown = Task { await app.downloadOriginals([asset("b", nil), asset("b", nil), asset("c", nil)], to: target) }
        if server == nil {
            let counted = await watch(.download)
            check(Set(counted.fractions.map { Int($0 * 3 + 0.01) }).isSubset(of: [0, 1, 2]) && counted.fractions.contains { abs($0 - 1.0 / 3) < 0.01 }, "Files of unknown size are counted instead")
        }
        await unknown.value
        StandInServer.state.withLock { $0.hidesSize = false }
        await wait(seconds: 5) { controller.status == .idle }

        // Cancelled, and failed
        let destination = folder.appendingPathComponent("d.jpg")
        let cancelled = Task { await app.downloadOriginal(asset("d", 1_500_000), to: destination) }
        await wait { controller.status != .idle }
        click(.downloading)
        cancelled.cancel()
        await cancelled.value
        await wait { controller.status == .idle }
        check(controller.status == .idle && app.downloads.failures.isEmpty, "A cancelled download isn't a failure")
        let failure = server == nil ? "a" : "refused"
        StandInServer.state.withLock { $0.failure = (500, "ENOSPC: no space left on device") }
        await app.downloadOriginals([asset(failure, nil), asset("b", nil)], to: target)
        await wait { controller.status != .idle }
        let failedLines = lines()
        check(
            controller.status == .failed(uploads: 0, downloads: 2) && failedLines == ["2 downloads failed: Server storage is full"],
            "A failed download says why (\(failedLines))"
        )
        click(.downloadFailed)
        await wait { controller.status == .idle }
        check(controller.status == .idle && lines().isEmpty, "Clicking its line dismisses it")

        // Dragged out together, and only one of them is taken at first
        StandInServer.state.withLock { $0.failure = nil }
        let promises = ["c", "d"].map { SharingHelper.makeFilePromiseProvider(for: asset($0, 600_000), appState: app) }
        SharingHelper.prepareToDragTogether(promises.map { NSDraggingItem(pasteboardWriter: $0) })
        let isDropped = expectation(promises, in: target)
        let dragged = await watch(.download)
        await wait { isDropped.isDone }
        check(isDropped.isDone && isSteady(dragged.fractions) && dragged.lines.contains { $0.hasPrefix("Downloading 1/2  ") }, "Photos dragged out count as one download (\(dragged.lines.first ?? "none"))")

        // Preparing to share or copy
        let quick = app.downloads.add([DownloadFile()], showAfter: .seconds(1))[0]
        _ = try? await app.downloads.run(quick) { _ in target }
        try? await Task.sleep(for: .milliseconds(1300))
        let hidesQuick = app.downloads.parts.isEmpty
        let slow = app.downloads.add([DownloadFile(size: 10)], showAfter: .milliseconds(200))[0]
        _ = try? await app.downloads.run(slow) { _ in try await Task.sleep(for: .milliseconds(600)); return target }
        check(hidesQuick && app.downloads.parts.count == 1, "Sharing and copying only show when they take long")
        await wait(seconds: 5) { controller.status == .idle }

        // A sync with something from another device
        let isIdleBefore = controller.status == .idle, shownAt = Date()
        app.onLibraryNews?()
        let showsNews = controller.status == .updated && controller.status.label == "Library updated"
        try? await Task.sleep(for: .seconds(1.5))
        app.onLibraryNews?()
        try? await Task.sleep(for: .seconds(2))
        let staysOn = controller.status == .updated
        await wait(seconds: 5) { controller.status == .idle }
        let length = Date().timeIntervalSince(shownAt)
        check(isIdleBefore && showsNews && staysOn && length > 4.4 && length < 5.5, "The icon tells about news for three seconds after the last of it (\(String(format: "%.1f", length)) s)")

        // Uploads, with a download at the same time
        let sources = (0..<3).map { folder.appendingPathComponent("upload-\($0).jpg") }
        // The system takes the first few megabytes of an upload at once
        let uploadSize = server == nil ? 10_000 : 12_000_000
        for (index, source) in sources.enumerated() { try? Data(repeating: UInt8(index), count: uploadSize).write(to: source) }
        var states: [SyncActivity.State] = [], syncStarts = 0, wasSyncing = false
        let recorder = Task {
            while !Task.isCancelled {
                if states.last != app.syncState { states.append(app.syncState) }
                if app.isSyncing, !wasSyncing { syncStarts += 1 }
                wasSyncing = app.isSyncing
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        app.uploadManager.enqueue(urls: sources)
        if server == nil {
            await wait(seconds: 5) { isDone() }
        } else {
            let uploads = await watch(.upload)
            check(isSteady(uploads.fractions), "The icon follows the bytes of an upload and never goes back (\(Set(uploads.fractions).count) steps)")
            check(uploads.lines.contains { $0.hasPrefix("Uploading 1/3  ") && $0.hasSuffix(" Mbps") }, "The menu shows an upload's count and speed (\(uploads.lines))")
        }
        app.onLibraryNews?()
        check(controller.status == .done(.upload) && app.uploadManager.items.allSatisfy { $0.status == .completed }, "Uploads end with the check mark")
        for gap in [0.7, 0.9, 1.1, 0.8, 1.2, 1.0] {
            try? await Task.sleep(for: .seconds(gap))
            app.serverChanged()
        }
        await wait(seconds: 10) { app.syncState == .idle }
        recorder.cancel()
        await recorder.value
        let spins = states.count { $0.isSpinning }
        let ends = states.compactMap { state -> Bool? in if case .finishing(_, let succeeded) = state { succeeded } else { nil } }
        check(spins == 1 && ends.count == 1 && ends[0] == (server == nil), "In the app, uploads and six events later are one spin (\(syncStarts) syncs, \(spins) blue, \(ends))")

        let both = Task { await app.downloadOriginals([asset("a", 900_000), asset("d", 1_500_000)], to: target) }
        try? await Task.sleep(for: .milliseconds(300))
        if server != nil {
            app.uploadManager.enqueue(urls: sources)
            let together = await watch([.upload, .download])
            check(isSteady(together.fractions) && together.lines.contains { $0.hasPrefix("Uploading") } && together.lines.contains { $0.hasPrefix("Downloading") },
                  "Uploads and downloads together have two lines and one steady icon (\(Set(together.fractions).count) steps)")
        }

        // While a menu is open, the run loop is in this mode, where the app's own timers have to go on
        controller.menuWillOpen(menu)
        app.settings.watchedFolders = [WatchedFolder(id: UUID(), path: "/Volumes/Card/Camera", bookmark: Data())]
        app.missingWatchedFolders = Set(app.settings.watchedFolders.map(\.id))
        let before = menu.items.filter { !$0.isHidden }.map(\.title)
        runLikeAnOpenMenu(seconds: 1.2)
        let after = menu.items.filter { !$0.isHidden }.map(\.title)
        check(!before.contains("Camera missing") && after.contains("Camera missing"), "Lines follow along while the menu is open")
        await both.value
        await wait(seconds: 10) { isDone() }
        await wait { menu.items.contains { !$0.isHidden && $0.title == "Download complete" } }
        check(menu.items.contains { !$0.isHidden && $0.title == "Download complete" }, "A line that has ended stays until the menu is closed")
        controller.menuDidClose(menu)
        await wait(seconds: 5) { controller.status == .missingFolder("Camera missing") }
        check(controller.status == .missingFolder("Camera missing") && lines() == ["Camera missing"], "Then the icon tells about the missing folder")
        app.onLibraryNews?()
        check(controller.status == .missingFolder("Camera missing"), "and keeps doing so when a sync brings something")

        // Clicks, without any window
        opened = []
        click(.missingFolder)
        check(opened == ["settings"] && app.settingsTab == .folder && app.selectedWatchedFolders == app.missingWatchedFolders, "A missing folder opens its settings")
        click(.downloading)
        check(shownInFinder.count == 1 || shownInFinder.isEmpty && app.downloads.placeInFinder == nil, "Downloads open in Finder, unless they went to a hidden folder")
        opened = []
        StandInServer.state.withLock { $0.failure = (400, "Quota has been exceeded!") }
        if server == nil {
            try? Data(repeating: 9, count: 1000).write(to: sources[0])
            app.uploadManager.enqueue(urls: [sources[0]])
            await wait(seconds: 5) { if case .failed = controller.status { true } else { false } }
            check(controller.status == .failed(uploads: 1, downloads: 0) && lines().first == "1 upload failed: Storage quota is full", "A failed upload comes before a missing folder and says why (\(lines()))")
            click(.uploadFailed)
            await wait(seconds: 5) { app.showUploadPopover }
            await wait { controller.status == .missingFolder("Camera missing") }
            check(opened == ["window"] && app.showUploadPopover && controller.status == .missingFolder("Camera missing"), "Clicking it opens the app with the upload list")

            // The server goes away
            app.showUploadPopover = false
            StandInServer.state.withLock { $0.isDown = true }
            await app.checkServer()
            await wait(seconds: 8) { controller.status == .disconnected }
            check(controller.status == .disconnected && lines() == ["Can't reach the server: Server isn't responding", "Camera missing"], "A lost server comes first, with the reason (\(lines()))")
        }
        controller.stopFollowing()
        check(app.onLibraryNews == nil, "Without the icon nobody asks for news")
    }

    private static func runLikeAnOpenMenu(seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .eventTracking, before: end) }
    }

    @MainActor private final class Drop { var isDone = false }

    /// Asks for the promised files the way Finder does.
    private static func expectation(_ promises: [NSFilePromiseProvider], in folder: URL) -> Drop {
        let drop = Drop()
        let group = DispatchGroup()
        for (index, promise) in promises.enumerated() {
            guard let delegate = promise.delegate as? AssetFilePromiseDelegate else { continue }
            group.enter()
            nonisolated(unsafe) let promise = promise
            delegate.operationQueue(for: promise).addOperation {
                delegate.filePromiseProvider(promise, writePromiseTo: folder.appendingPathComponent("dragged-\(index).jpg")) { error in
                    if error == nil { group.leave() }
                }
            }
        }
        group.notify(queue: .main) { MainActor.assumeIsolated { drop.isDone = true } }
        return drop
    }

    private static func wait(seconds: Double = 3, until isDone: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !isDone(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }
}
