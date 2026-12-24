import Foundation

/// One file on its way to or from Immich.
struct TransferPart: Equatable {
    enum Phase { case running, succeeded, failed, cancelled }

    let id: UUID
    /// Its share of the whole, compared with 1 for an ordinary file.
    var weight = 1.0
    var fraction: Double
    var phase: Phase
}

/// How far the current transfers are, from the first file until everything is done.
struct TransferRun: Equatable {
    enum State: Equatable {
        case idle
        case running(Double)
        /// Everything is finished, and at least one file made it.
        case done
    }

    private(set) var state: State = .idle
    /// Finished before this run, so they don't count.
    private var earlier: Set<UUID> = []
    /// Finished in this run, also when they have been cleared from the list since.
    private var finished: Set<UUID> = []
    private var runningCount = 0
    private var hasSuccess = false
    /// What was shown, and left to do, when files were last added. The rest is divided over the files
    /// left at that moment, so adding files slows it down instead of moving it back.
    private var baseFraction = 0.0
    private var baseRemaining = 0.0
    private var lastRemaining = 0.0

    /// Starts out ignoring files that are already finished.
    init(_ parts: [TransferPart] = []) {
        earlier = Set(parts.filter { $0.phase != .running }.map(\.id))
        update(parts)
    }

    var fraction: Double? {
        if case .running(let fraction) = state { return fraction }
        return nil
    }

    var total: Int { finished.count + runningCount }
    /// The file being worked on, counted from 1.
    var current: Int { min(finished.count + 1, total) }

    mutating func update(_ parts: [TransferPart]) {
        var remaining = 0.0
        var ended: Set<UUID> = []
        runningCount = 0
        for part in parts {
            guard part.phase != .running else {
                runningCount += 1
                remaining += part.weight * (1 - min(max(part.fraction, 0), 1))
                // Trying a failed file again makes it part of this run
                earlier.remove(part.id)
                finished.remove(part.id)
                continue
            }
            ended.insert(part.id)
            guard !earlier.contains(part.id), part.phase != .cancelled else { continue }
            finished.insert(part.id)
            if part.phase == .succeeded { hasSuccess = true }
        }

        guard runningCount > 0 else {
            if hasSuccess {
                state = .done
            } else if state != .done {
                state = .idle
            }
            earlier = ended
            finished = []
            hasSuccess = false
            (baseFraction, baseRemaining, lastRemaining) = (0, 0, 0)
            return
        }

        let shown = fraction ?? 0
        if remaining > lastRemaining {
            baseFraction = shown
            baseRemaining = remaining
        }
        lastRemaining = remaining
        let share = baseRemaining > 0 ? 1 - remaining / baseRemaining : 0
        state = .running(min(max(shown, baseFraction + (1 - baseFraction) * share), 1))
    }

    /// Goes back to normal after the finished state has been shown for a while.
    mutating func acknowledge() {
        if state == .done { state = .idle }
    }
}

/// Measures how fast bytes are moving, averaged over a few seconds.
struct SpeedMeter {
    private static let window: TimeInterval = 5
    private var samples: [(time: TimeInterval, bytes: Int64)] = []

    /// `total` is everything moved so far.
    mutating func add(_ total: Int64, at time: TimeInterval) {
        // Waiting before the first byte, or while a file is prepared, doesn't count
        if samples.allSatisfy({ $0.bytes == total }) { samples = [] }
        samples.append((time, total))
        while samples.count > 2, samples[1].time <= time - Self.window { samples.removeFirst() }
    }

    mutating func reset() { samples = [] }

    /// `nil` until there is enough to go by, and while nothing moves.
    var bitsPerSecond: Double? {
        guard let first = samples.first, let last = samples.last, last.time - first.time >= 1, last.bytes > first.bytes else { return nil }
        return Double(last.bytes - first.bytes) * 8 / (last.time - first.time)
    }

    /// For example "5 Mbps".
    static func text(_ bitsPerSecond: Double) -> String? {
        let mbps = bitsPerSecond / 1_000_000
        if mbps >= 999.5 { return String(format: "%.1f Gbps", mbps / 1000) }
        if mbps >= 0.95 { return "\(Int(mbps.rounded())) Mbps" }
        return mbps >= 0.05 ? String(format: "%.1f Mbps", mbps) : nil
    }
}

/// Says in a few words why something didn't work, for places with room for one line.
enum ShortReason {
    static func of(_ error: any Error) -> String {
        switch error {
        case ImmichAPIError.unreachable(_, let code):
            return code.flatMap(of) ?? "Can't reach the server"
        case ImmichAPIError.unauthorized, ImmichAPIError.missingCredentials:
            return "Signed out"
        case ImmichAPIError.forbidden(let message):
            return of(status: 403, message: message)
        case ImmichAPIError.notFound:
            return "Not found on the server"
        case ImmichAPIError.httpError(let status, let message):
            return of(status: status, message: message)
        case ImmichAPIError.invalidResponse, ImmichAPIError.decodingError:
            return "Unexpected answer from the server"
        case let error as URLError:
            return of(error.code) ?? error.localizedDescription
        case let error as CocoaError where error.code == .fileWriteOutOfSpace:
            return "This Mac's disk is full"
        case let error as CocoaError where error.code == .fileWriteNoPermission || error.code == .fileWriteVolumeReadOnly:
            return "Can't save in that folder"
        case let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile:
            return "File not found"
        default:
            return error.localizedDescription
        }
    }

    static func of(_ code: URLError.Code) -> String? {
        switch code {
        case .notConnectedToInternet, .dataNotAllowed: return "This Mac is offline"
        case .cannotFindHost, .dnsLookupFailed: return "Address not found"
        case .cannotConnectToHost, .timedOut: return "Not responding"
        case .networkConnectionLost: return "Connection lost"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid: return "Certificate problem"
        case .cannotCreateFile, .cannotWriteToFile, .cannotCloseFile, .cannotMoveFile: return "Couldn't save the file"
        default: return nil
        }
    }

    private static func of(status: Int, message: String) -> String {
        let text = message.lowercased()
        if text.contains("quota") { return "Storage quota is full" }
        if status == 507 || text.contains("no space") || text.contains("enospc") { return "Server storage is full" }
        switch status {
        case 401: return "Signed out"
        case 403: return "Not allowed for this account"
        case 404: return "Not found on the server"
        case 413: return "File is too large for the server"
        case 502, 503, 504: return "Server isn't responding"
        case 500...: return "Server error (\(status))"
        // A web page from a proxy says nothing useful
        default: return message.isEmpty || message.hasPrefix("<") ? "Server error (\(status))" : message
        }
    }
}
