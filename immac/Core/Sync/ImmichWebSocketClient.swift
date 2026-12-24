import Foundation

/// Engine.IO v4 / Socket.IO v4 WebSocket client connecting to `/api/socket.io/?EIO=4&transport=websocket`
/// with header auth. Routes server push events into a 600ms debounced delta sync.
actor ImmichWebSocketClient {
    private let api: ImmichAPIClient
    private let onStatusChanged: @MainActor @Sendable (ConnectionMode) -> Void
    private let onDebouncedSyncEvent: @MainActor @Sendable () -> Void

    private var socketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var shouldRun = false
    private var reconnectAttempt = 0
    private let session = URLSession(configuration: .default)

    private static let relevantEvents: Set<String> = [
        "AssetUploadReadyV2",
        "on_upload_success",
        "on_asset_delete",
        "on_asset_trash",
        "on_asset_restore",
        "on_asset_update",
        "on_asset_stack_update",
        "AssetDeleteV1",
        "AssetUpdateV1"
    ]

    init(
        api: ImmichAPIClient,
        onStatusChanged: @escaping @MainActor @Sendable (ConnectionMode) -> Void,
        onDebouncedSyncEvent: @escaping @MainActor @Sendable () -> Void
    ) {
        self.api = api
        self.onStatusChanged = onStatusChanged
        self.onDebouncedSyncEvent = onDebouncedSyncEvent
    }

    func start() {
        guard !shouldRun else { return }
        shouldRun = true
        reconnectAttempt = 0
        Task { await connect() }
    }

    func stop() {
        shouldRun = false
        reconnectTask?.cancel()
        reconnectTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        debounceTask?.cancel()
        debounceTask = nil
        socketTask?.cancel(with: .normalClosure, reason: nil)
        socketTask = nil
        let cb = onStatusChanged
        Task { @MainActor in cb(.polling) }
    }

    private func connect() async {
        guard shouldRun else { return }
        guard let url = try? await api.webSocketURL() else {
            await notifyStatus(.disconnected)
            return
        }
        let headers = await api.authHeaders()
        guard !headers.isEmpty else {
            await notifyStatus(.disconnected)
            return
        }

        var request = URLRequest(url: url)
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }

        let task = session.webSocketTask(with: request)
        self.socketTask = task
        task.resume()

        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task)
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled && shouldRun {
            do {
                let message = try await task.receive()
                switch message {
                case .string(let text):
                    await handleFrame(text, on: task)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        await handleFrame(text, on: task)
                    }
                @unknown default:
                    break
                }
            } catch {
                guard shouldRun else { return }
                await notifyStatus(.polling)
                scheduleReconnect()
                return
            }
        }
    }

    private func handleFrame(_ frame: String, on task: URLSessionWebSocketTask) async {
        // Engine.IO v4 OPEN packet (`0{...}`) -> respond with Socket.IO CONNECT (`40`)
        if frame.hasPrefix("0") {
            try? await task.send(.string("40"))
            return
        }
        // Engine.IO v4 PING (`2`) -> respond with PONG (`3`)
        if frame == "2" {
            try? await task.send(.string("3"))
            return
        }
        // Socket.IO CONNECT ack (`40{...}`)
        if frame.hasPrefix("40") {
            reconnectAttempt = 0
            await notifyStatus(.websocketConnected)
            return
        }
        // Socket.IO EVENT (`42["eventName", payload]`)
        if frame.hasPrefix("42") {
            let jsonText = String(frame.dropFirst(2))
            if let data = jsonText.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
               let eventName = arr.first as? String {
                if Self.relevantEvents.contains(eventName) {
                    scheduleDebouncedSync()
                }
            }
        }
    }

    private func scheduleDebouncedSync() {
        debounceTask?.cancel()
        let callback = onDebouncedSyncEvent
        debounceTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                callback()
            }
        }
    }

    private func scheduleReconnect() {
        reconnectTask?.cancel()
        guard shouldRun else { return }
        reconnectAttempt += 1
        let delay = min(60.0, 2.0 * pow(2.0, Double(min(reconnectAttempt, 5))))
        reconnectTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled && self.shouldRun else { return }
            await self.connect()
        }
    }

    private func notifyStatus(_ mode: ConnectionMode) async {
        let cb = onStatusChanged
        await MainActor.run {
            cb(mode)
        }
    }
}
