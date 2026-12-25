import Foundation

/// Engine.IO v4 / Socket.IO v4 WebSocket client connecting to `/api/socket.io/?EIO=4&transport=websocket`
/// with header auth. Reports every server event that a sync should follow. `AppState` decides when to connect again.
actor ImmichWebSocketClient {
    private let api: ImmichAPIClient
    private let onConnected: @MainActor @Sendable () -> Void
    private let onServerChanged: @MainActor @Sendable () -> Void

    private var socketTask: URLSessionWebSocketTask?
    private let session = URLSession(configuration: .default)
    private var lastHeard = ContinuousClock.now
    /// The longest the server may stay silent. It sends a ping regularly, and says how often when the connection opens.
    private var silenceLimit = ImmichWebSocketClient.openingLimit

    /// How long the server may take to open the connection.
    private static let openingLimit = Duration.seconds(20)
    private static let checkLimit = Duration.seconds(5)

    private static let relevantEvents: Set<String> = [
        "AssetUploadReadyV1",
        "AssetUploadReadyV2",
        "AssetEditReadyV1",
        "AssetEditReadyV2",
        "on_album_update",
        "ResourceEventV1",
        "on_asset_hidden",
        "on_upload_success",
        "on_asset_delete",
        "on_asset_trash",
        "on_asset_restore",
        "on_asset_update",
        "on_asset_stack_update",
        "AssetDeleteV1",
        "AssetUpdateV1"
    ]

    /// Someone shared an album or changed a shared one. Other notifications aren't about photos.
    private static let relevantNotifications: Set<String> = ["AlbumInvite", "AlbumUpdate"]

    init(
        api: ImmichAPIClient,
        onConnected: @escaping @MainActor @Sendable () -> Void,
        onServerChanged: @escaping @MainActor @Sendable () -> Void
    ) {
        self.api = api
        self.onConnected = onConnected
        self.onServerChanged = onServerChanged
    }

    /// Connects once, and returns when the connection has ended or couldn't be made.
    func run() async {
        socketTask?.cancel(with: .goingAway, reason: nil)
        guard let url = try? await api.webSocketURL() else { return }
        let headers = await api.authHeaders()
        guard !headers.isEmpty, !Task.isCancelled else { return }

        var request = URLRequest(url: url)
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        let task = session.webSocketTask(with: request)
        socketTask = task
        silenceLimit = Self.openingLimit
        lastHeard = .now
        task.resume()
        let watchdog = Task { await closeWhenSilent(task) }

        await withTaskCancellationHandler {
            await receiveLoop(task: task)
        } onCancel: {
            task.cancel(with: .normalClosure, reason: nil)
        }
        watchdog.cancel()
        task.cancel(with: .normalClosure, reason: nil)
        if socketTask === task { socketTask = nil }
    }

    func close() {
        socketTask?.cancel(with: .normalClosure, reason: nil)
    }

    /// Asks the server for a sign of life, and closes the connection when there is none. After sleep or a change of
    /// networks, a dead connection otherwise looks fine for a while. Returns whether the connection works.
    func check() async -> Bool {
        guard let task = socketTask else { return false }
        let (answers, answer) = AsyncStream.makeStream(of: Bool.self)
        task.sendPing { @Sendable error in answer.yield(error == nil) }
        let limit = Task {
            try? await Task.sleep(for: Self.checkLimit)
            answer.yield(false)
        }
        defer { limit.cancel() }
        var isAlive = false
        for await value in answers { isAlive = value; break }
        if !isAlive { task.cancel(with: .goingAway, reason: nil) }
        return isAlive
    }

    private func closeWhenSilent(_ task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            let deadline = lastHeard + silenceLimit
            guard deadline > .now else { return task.cancel(with: .goingAway, reason: nil) }
            // Keeps counting while the Mac sleeps
            try? await Task.sleep(until: deadline, tolerance: .seconds(1), clock: .continuous)
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled, let message = try? await task.receive() {
            lastHeard = .now
            let text: String? = switch message {
            case .string(let text): text
            case .data(let data): String(data: data, encoding: .utf8)
            @unknown default: nil
            }
            guard let text else { continue }
            guard await handleFrame(text, on: task) else { return }
        }
    }

    /// Returns false when the server ends the connection.
    private func handleFrame(_ frame: String, on task: URLSessionWebSocketTask) async -> Bool {
        // Engine.IO v4 OPEN packet (`0{...}`) -> respond with Socket.IO CONNECT (`40`)
        if frame.hasPrefix("0") {
            silenceLimit = Self.silenceLimit(fromOpenPacket: frame)
            try? await task.send(.string("40"))
        }
        // Engine.IO v4 PING (`2`) -> respond with PONG (`3`)
        else if frame == "2" {
            try? await task.send(.string("3"))
        }
        // Socket.IO CONNECT ack (`40{...}`)
        else if frame.hasPrefix("40") {
            await onConnected()
        }
        // Socket.IO EVENT (`42["eventName", payload]`)
        else if frame.hasPrefix("42") {
            if Self.needsSync(event: frame) { await onServerChanged() }
        }
        // Engine.IO CLOSE, Socket.IO DISCONNECT and CONNECT_ERROR
        else if frame == "1" || frame.hasPrefix("41") || frame.hasPrefix("44") {
            return false
        }
        return true
    }

    static func silenceLimit(fromOpenPacket frame: String) -> Duration {
        struct Packet: Decodable { var pingInterval, pingTimeout: Double? }
        let packet = try? JSONDecoder().decode(Packet.self, from: Data(frame.dropFirst().utf8))
        // What Socket.IO servers use unless told otherwise
        return .milliseconds(max(packet?.pingInterval ?? 25_000, 1000) + max(packet?.pingTimeout ?? 20_000, 1000))
    }

    static func needsSync(event frame: String) -> Bool {
        guard let message = try? JSONSerialization.jsonObject(with: Data(frame.dropFirst(2).utf8)) as? [Any],
              let name = message.first as? String else { return false }
        if name == "on_notification" {
            let type = (message.dropFirst().first as? [String: Any])?["type"] as? String
            return type.map(relevantNotifications.contains) ?? false
        }
        return relevantEvents.contains(name)
    }
}
