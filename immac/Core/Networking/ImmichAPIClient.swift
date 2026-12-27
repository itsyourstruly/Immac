import Foundation

enum ImmichAPIError: LocalizedError, Sendable {
    case invalidServerURL(String)
    case missingCredentials
    case unreachable(String, URLError.Code? = nil)
    case invalidResponse
    case unauthorized(String)
    case forbidden(String)
    case notFound(String)
    case httpError(statusCode: Int, message: String)
    case decodingError(String)

    var errorDescription: String? {
        switch self {
        case .invalidServerURL(let raw):
            return "Invalid server address: \(raw)"
        case .missingCredentials:
            return "Not signed in to an Immich server."
        case .unreachable(let msg, _):
            return "Could not reach server: \(msg)"
        case .invalidResponse:
            return "The server returned an unexpected response."
        case .unauthorized(let msg):
            return msg.isEmpty ? "Invalid credentials or expired session." : msg
        case .forbidden(let msg):
            return msg.isEmpty ? "Your account or API key lacks permission for this action." : msg
        case .notFound(let msg):
            return msg.isEmpty ? "The requested resource was not found on the server." : msg
        case .httpError(let code, let msg):
            return msg.isEmpty ? "Server returned HTTP \(code)." : "HTTP \(code): \(msg)"
        case .decodingError(let msg):
            return "Failed to decode server response: \(msg)"
        }
    }
}

final class UploadProgressRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [Int: @Sendable (Int64, Int64) -> Void] = [:]

    func register(taskIdentifier: Int, handler: @escaping @Sendable (Int64, Int64) -> Void) {
        lock.lock()
        handlers[taskIdentifier] = handler
        lock.unlock()
    }

    func unregister(taskIdentifier: Int) {
        lock.lock()
        handlers.removeValue(forKey: taskIdentifier)
        lock.unlock()
    }

    func report(taskIdentifier: Int, sent: Int64, total: Int64) {
        lock.lock()
        let handler = handlers[taskIdentifier]
        lock.unlock()
        handler?(sent, total)
    }
}

/// Hands the running `URLSessionTask` to a cancellation handler, which may fire before the task exists.
private final class UploadTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var isCancelled = false

    func set(_ newTask: URLSessionTask) {
        lock.lock()
        task = newTask
        let cancelNow = isCancelled
        lock.unlock()
        if cancelNow { newTask.cancel() }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let running = task
        lock.unlock()
        running?.cancel()
    }
}

final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let registry = UploadProgressRegistry()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        registry.report(
            taskIdentifier: task.taskIdentifier,
            sent: totalBytesSent,
            total: totalBytesExpectedToSend
        )
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        registry.unregister(taskIdentifier: task.taskIdentifier)
    }
}

actor ImmichAPIClient {
    private let session: URLSession
    private let uploadDelegate: UploadProgressDelegate
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    private var credentials: StoredCredentials?
    let ownChanges = OwnChanges()

    /// `protocolClasses` lets the self-test answer requests itself instead of a server.
    init(credentials: StoredCredentials? = nil, protocolClasses: [AnyClass]? = nil) {
        let config = URLSessionConfiguration.default
        if let protocolClasses { config.protocolClasses = protocolClasses }
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        // Caps a whole transfer, however well it is going, so keep it far above any real upload or download.
        // Stalled transfers are caught by each request's own timeout.
        config.timeoutIntervalForResource = 7 * 24 * 3600
        config.httpMaximumConnectionsPerHost = 12
        let delegate = UploadProgressDelegate()
        self.uploadDelegate = delegate
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        self.decoder = JSONDecoder()
        self.encoder = JSONEncoder()
        self.credentials = credentials
    }

    // MARK: - URL Normalization

    /// Normalizes user input (e.g. `photos.example.com/`, `http://nas:2283/api/`) to `<scheme>://<host>[:port]/api`.
    nonisolated static func normalizeServerURL(_ raw: String) throws -> URL {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ImmichAPIError.invalidServerURL(raw)
        }
        if !trimmed.contains("://") {
            trimmed = "https://\(trimmed)"
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.lowercased().hasSuffix("/api") {
            trimmed = String(trimmed.dropLast(4))
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = components.host, !host.isEmpty else {
            throw ImmichAPIError.invalidServerURL(raw)
        }
        components.scheme = scheme
        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = basePath.isEmpty ? "/api" : "/\(basePath)/api"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw ImmichAPIError.invalidServerURL(raw)
        }
        return url
    }

    nonisolated static func displayServerURL(from apiBaseURL: URL) -> String {
        let str = apiBaseURL.absoluteString
        if str.hasSuffix("/api") {
            return String(str.dropLast(4))
        }
        return str
    }

    // MARK: - Credential Management

    func setCredentials(_ credentials: StoredCredentials?) {
        self.credentials = credentials
    }

    func currentCredentials() -> StoredCredentials? {
        credentials
    }

    func authHeaders() -> [String: String] {
        credentials?.authHeaders ?? [:]
    }

    func webSocketURL() throws -> URL {
        guard let creds = credentials else {
            throw ImmichAPIError.missingCredentials
        }
        guard var comps = URLComponents(url: creds.serverURL, resolvingAgainstBaseURL: false) else {
            throw ImmichAPIError.invalidServerURL(creds.serverURL.absoluteString)
        }
        comps.scheme = (comps.scheme?.lowercased() == "http") ? "ws" : "wss"
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = "\(basePath)/socket.io/"
        comps.queryItems = [
            URLQueryItem(name: "EIO", value: "4"),
            URLQueryItem(name: "transport", value: "websocket")
        ]
        guard let url = comps.url else {
            throw ImmichAPIError.invalidServerURL(creds.serverURL.absoluteString)
        }
        return url
    }

    func videoPlaybackURL(assetId: String) throws -> URL {
        try endpointURL(path: "assets/\(assetId)/video/playback")
    }

    func originalAssetURL(assetId: String) throws -> URL {
        try endpointURL(path: "assets/\(assetId)/original")
    }

    func thumbnailURL(assetId: String, size: String = "thumbnail", cacheKey: String? = nil) throws -> URL {
        var query = [URLQueryItem(name: "size", value: size), URLQueryItem(name: "edited", value: "true")]
        if let cacheKey, !cacheKey.isEmpty {
            query.append(URLQueryItem(name: "c", value: cacheKey))
        }
        return try endpointURL(path: "assets/\(assetId)/thumbnail", queryItems: query)
    }

    // MARK: - Request Builder & Retries

    private func endpointURL(path: String, queryItems: [URLQueryItem] = [], baseURLOverride: URL? = nil) throws -> URL {
        guard let base = baseURLOverride ?? credentials?.serverURL else {
            throw ImmichAPIError.missingCredentials
        }
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        var url = base
        for segment in cleanPath.split(separator: "/") {
            url.appendPathComponent(String(segment))
        }
        if !queryItems.isEmpty {
            guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw ImmichAPIError.invalidServerURL(url.absoluteString)
            }
            comps.queryItems = queryItems
            guard let finalURL = comps.url else {
                throw ImmichAPIError.invalidServerURL(url.absoluteString)
            }
            return finalURL
        }
        return url
    }

    private func makeRequest(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String? = "application/json",
        baseURLOverride: URL? = nil,
        extraHeaders: [String: String] = [:],
        requiresAuth: Bool = true,
        timeout: TimeInterval = 30
    ) throws -> URLRequest {
        let url = try endpointURL(path: path, queryItems: queryItems, baseURLOverride: baseURLOverride)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        if let contentType, body != nil {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if requiresAuth {
            guard let creds = credentials else {
                throw ImmichAPIError.missingCredentials
            }
            for (k, v) in creds.authHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }
        }
        for (k, v) in extraHeaders {
            request.setValue(v, forHTTPHeaderField: k)
        }
        request.httpBody = body
        return request
    }

    private func performRaw(
        _ request: URLRequest,
        retries: Int = 3
    ) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw ImmichAPIError.invalidResponse
                }
                if (200...299).contains(http.statusCode) {
                    return (data, http)
                }
                if attempt < retries && [429, 502, 503, 504].contains(http.statusCode) {
                    attempt += 1
                    let backoff = 0.5 * pow(2.0, Double(attempt - 1)) + Double.random(in: 0...0.2)
                    try await Task.sleep(for: .seconds(backoff))
                    continue
                }
                let serverMsg = Self.extractErrorMessage(from: data)
                switch http.statusCode {
                case 401: throw ImmichAPIError.unauthorized(serverMsg)
                case 403: throw ImmichAPIError.forbidden(serverMsg)
                case 404: throw ImmichAPIError.notFound(serverMsg)
                default: throw ImmichAPIError.httpError(statusCode: http.statusCode, message: serverMsg)
                }
            } catch let apiError as ImmichAPIError {
                throw apiError
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError {
                if attempt < retries && Self.isTransientURLError(urlError) {
                    attempt += 1
                    let backoff = 0.5 * pow(2.0, Double(attempt - 1)) + Double.random(in: 0...0.2)
                    try await Task.sleep(for: .seconds(backoff))
                    continue
                }
                throw ImmichAPIError.unreachable(urlError.localizedDescription, urlError.code)
            }
        }
    }

    private func requestJSON<T: Decodable & Sendable>(
        _ type: T.Type = T.self,
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        baseURLOverride: URL? = nil,
        extraHeaders: [String: String] = [:],
        requiresAuth: Bool = true,
        retries: Int = 3,
        timeout: TimeInterval = 30
    ) async throws -> T {
        let req = try makeRequest(
            path: path,
            method: method,
            queryItems: queryItems,
            body: body,
            baseURLOverride: baseURLOverride,
            extraHeaders: extraHeaders,
            requiresAuth: requiresAuth,
            timeout: timeout
        )
        let (data, _) = try await performRaw(req, retries: retries)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw ImmichAPIError.decodingError("\(error.localizedDescription) [\(path)]")
        }
    }

    private func requestVoid(
        path: String,
        method: String = "POST",
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        retries: Int = 2
    ) async throws {
        let req = try makeRequest(path: path, method: method, queryItems: queryItems, body: body)
        _ = try await performRaw(req, retries: retries)
    }

    /// A sync may read the change before the answer to the request is here, so it is noted before and after.
    private func asOwnChange<T: Sendable>(
        to ids: [String], settlingFor time: TimeInterval = OwnChanges.detailTime, _ request: () async throws -> T
    ) async throws -> T {
        ownChanges.note(ids, settlingFor: time)
        defer { ownChanges.note(ids, settlingFor: time) }
        return try await request()
    }

    private static func extractErrorMessage(from data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = obj["message"] as? String { return message }
            if let messages = obj["message"] as? [String] { return messages.joined(separator: ", ") }
            if let err = obj["error"] as? String { return err }
        }
        return String(data: data.prefix(240), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func isTransientURLError(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .resourceUnavailable:
            return true
        default:
            return false
        }
    }

    // MARK: - Health & Authentication

    /// Finds out how to reach the server a person typed: over https if that works, else over http.
    /// Sends no sign-in, so the person can still say no to http.
    func findServer(_ address: String) async throws -> URL {
        let typed = try Self.normalizeServerURL(address)
        let secure = try Self.url(typed, scheme: "https"), plain = try Self.url(typed, scheme: "http")
        do {
            try await ping(secure)
            return secure
        } catch let secureError {
            try Task.checkCancellation()
            do {
                try await ping(plain)
                return plain
            } catch let plainError {
                throw typed == plain ? plainError : secureError
            }
        }
    }

    private static func url(_ url: URL, scheme: String) throws -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.scheme = scheme
        guard let changed = parts?.url else { throw ImmichAPIError.invalidServerURL(url.absoluteString) }
        return changed
    }

    private func ping(_ baseURL: URL) async throws {
        let answer = try await requestJSON(
            ServerPingResponse.self,
            path: "server/ping",
            baseURLOverride: baseURL,
            requiresAuth: false,
            retries: 0,
            timeout: 10
        )
        guard answer.res.lowercased() == "pong" else { throw ImmichAPIError.invalidResponse }
    }

    func fetchServerAbout() async throws -> ServerAboutDTO {
        try await requestJSON(ServerAboutDTO.self, path: "server/about", retries: 1)
    }

    /// Whether deleted items go to the trash, or are gone at once.
    func isTrashEnabled() async throws -> Bool {
        try await requestJSON(ServerFeaturesDTO.self, path: "server/features", retries: 1).trash
    }

    func login(baseURL: URL, email: String, password: String) async throws -> LoginResponse {
        let body = try encoder.encode(LoginRequest(email: email, password: password))
        return try await requestJSON(
            LoginResponse.self,
            path: "auth/login",
            method: "POST",
            body: body,
            baseURLOverride: baseURL,
            requiresAuth: false,
            retries: 0
        )
    }

    func validateToken() async throws -> Bool {
        let response = try await requestJSON(
            ValidateTokenResponse.self,
            path: "auth/validateToken",
            method: "POST",
            retries: 1
        )
        return response.authStatus
    }

    func logout() async throws {
        try await requestVoid(path: "auth/logout", method: "POST", retries: 0)
    }

    func fetchCurrentUser(baseURLOverride: URL? = nil, extraHeaders: [String: String] = [:]) async throws -> UserResponseDTO {
        try await requestJSON(
            UserResponseDTO.self,
            path: "users/me",
            baseURLOverride: baseURLOverride,
            extraHeaders: extraHeaders,
            requiresAuth: extraHeaders.isEmpty,
            retries: 1
        )
    }

    func fetchAPIKeyMe(baseURLOverride: URL? = nil, extraHeaders: [String: String] = [:]) async throws -> APIKeyResponseDTO {
        try await requestJSON(
            APIKeyResponseDTO.self,
            path: "api-keys/me",
            baseURLOverride: baseURLOverride,
            extraHeaders: extraHeaders,
            requiresAuth: extraHeaders.isEmpty,
            retries: 1
        )
    }

    func fetchServerStorage() async throws -> ServerStorageDTO {
        try await requestJSON(ServerStorageDTO.self, path: "server/storage", retries: 1)
    }

    func fetchAuthStatus() async throws -> AuthStatusDTO {
        try await requestJSON(AuthStatusDTO.self, path: "auth/status")
    }

    func unlockSession(pinCode: String) async throws {
        let body = try encoder.encode(SessionUnlockRequest(pinCode: pinCode, password: nil))
        try await requestVoid(path: "auth/session/unlock", method: "POST", body: body, retries: 0)
    }

    func lockSession() async throws {
        try await requestVoid(path: "auth/session/lock", method: "POST", retries: 0)
    }

    // MARK: - Sync v2 Stream

    func syncStream(types: [String] = SyncStreamRequest.modernTypes, reset: Bool = false) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        let body = try encoder.encode(SyncStreamRequest(types: types, reset: reset ? true : nil))
        var req = try makeRequest(path: "sync/stream", method: "POST", body: body, timeout: 120)
        req.setValue("application/jsonlines+json, application/x-ndjson, application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ImmichAPIError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
                if errorData.count > 1024 { break }
            }
            let msg = Self.extractErrorMessage(from: errorData)
            if http.statusCode == 401 { throw ImmichAPIError.unauthorized(msg) }
            if http.statusCode == 403 { throw ImmichAPIError.forbidden(msg) }
            throw ImmichAPIError.httpError(statusCode: http.statusCode, message: msg)
        }
        return (bytes, http)
    }

    func fetchSyncAcks() async throws -> [SyncAckDTO] {
        try await requestJSON([SyncAckDTO].self, path: "sync/ack", retries: 1)
    }

    func sendSyncAcks(_ acks: [String]) async throws {
        guard !acks.isEmpty else { return }
        let body = try encoder.encode(SyncAckRequest(acks: acks))
        try await requestVoid(path: "sync/ack", method: "POST", body: body, retries: 2)
    }

    func resetSyncAcks() async throws {
        try await requestVoid(path: "sync/ack", method: "DELETE", retries: 1)
    }

    // MARK: - Timeline Buckets

    func fetchTimelineBuckets(
        size: String? = nil,
        albumId: String? = nil,
        personId: String? = nil,
        tagId: String? = nil,
        isFavorite: Bool? = nil,
        isTrashed: Bool? = nil,
        isArchived: Bool? = nil,
        visibility: String? = nil,
        withStacked: Bool? = nil
    ) async throws -> [TimelineBucketInfoDTO] {
        var query: [URLQueryItem] = []
        if let size { query.append(URLQueryItem(name: "size", value: size)) }
        if let albumId { query.append(URLQueryItem(name: "albumId", value: albumId)) }
        if let personId { query.append(URLQueryItem(name: "personId", value: personId)) }
        if let tagId { query.append(URLQueryItem(name: "tagId", value: tagId)) }
        if let withStacked { query.append(URLQueryItem(name: "withStacked", value: withStacked ? "true" : "false")) }
        // Immich v3 note: omit isArchived/isTrashed when querying albumId.
        if albumId == nil {
            if let isFavorite { query.append(URLQueryItem(name: "isFavorite", value: isFavorite ? "true" : "false")) }
            if let isTrashed { query.append(URLQueryItem(name: "isTrashed", value: isTrashed ? "true" : "false")) }
            if let visibility {
                query.append(URLQueryItem(name: "visibility", value: visibility))
            } else if let isArchived {
                query.append(URLQueryItem(name: "isArchived", value: isArchived ? "true" : "false"))
            }
        }
        return try await requestJSON([TimelineBucketInfoDTO].self, path: "timeline/buckets", queryItems: query)
    }

    func fetchTimelineBucket(
        timeBucket: String,
        size: String? = nil,
        albumId: String? = nil,
        personId: String? = nil,
        tagId: String? = nil,
        isFavorite: Bool? = nil,
        isTrashed: Bool? = nil,
        isArchived: Bool? = nil,
        visibility: String? = nil,
        withStacked: Bool? = nil
    ) async throws -> TimelineBucketPayload {
        var query: [URLQueryItem] = [
            URLQueryItem(name: "timeBucket", value: timeBucket)
        ]
        if let size { query.append(URLQueryItem(name: "size", value: size)) }
        if let albumId { query.append(URLQueryItem(name: "albumId", value: albumId)) }
        if let personId { query.append(URLQueryItem(name: "personId", value: personId)) }
        if let tagId { query.append(URLQueryItem(name: "tagId", value: tagId)) }
        if let withStacked { query.append(URLQueryItem(name: "withStacked", value: withStacked ? "true" : "false")) }
        if albumId == nil {
            if let isFavorite { query.append(URLQueryItem(name: "isFavorite", value: isFavorite ? "true" : "false")) }
            if let isTrashed { query.append(URLQueryItem(name: "isTrashed", value: isTrashed ? "true" : "false")) }
            if let visibility {
                query.append(URLQueryItem(name: "visibility", value: visibility))
            } else if let isArchived {
                query.append(URLQueryItem(name: "isArchived", value: isArchived ? "true" : "false"))
            }
        }
        let req = try makeRequest(path: "timeline/bucket", queryItems: query)
        let (data, _) = try await performRaw(req)
        return try TimelineBucketPayload.decode(from: data, timeBucket: timeBucket)
    }

    // MARK: - Assets

    func fetchAsset(id: String) async throws -> AssetResponseDTO {
        try await requestJSON(AssetResponseDTO.self, path: "assets/\(id)")
    }

    func updateAsset(id: String, update: AssetUpdateRequest) async throws -> AssetResponseDTO {
        let body = try encoder.encode(update)
        return try await asOwnChange(to: [id]) { try await requestJSON(AssetResponseDTO.self, path: "assets/\(id)", method: "PUT", body: body) }
    }

    func bulkUpdateAssets(_ update: BulkAssetUpdateRequest) async throws {
        let body = try encoder.encode(update)
        try await asOwnChange(to: update.ids) { try await requestVoid(path: "assets", method: "PUT", body: body) }
    }

    func deleteAssets(ids: [String], force: Bool = false) async throws {
        let body = try encoder.encode(DeleteAssetsRequest(ids: ids, force: force))
        try await asOwnChange(to: ids) { try await requestVoid(path: "assets", method: "DELETE", body: body, retries: 1) }
    }

    /// Previews show crops and turns made in Immich.
    func fetchThumbnailData(assetId: String, size: String = "thumbnail", cacheKey: String? = nil) async throws -> Data {
        var query = [URLQueryItem(name: "size", value: size), URLQueryItem(name: "edited", value: "true")]
        if let cacheKey, !cacheKey.isEmpty {
            query.append(URLQueryItem(name: "c", value: cacheKey))
        }
        var req = try makeRequest(path: "assets/\(assetId)/thumbnail", queryItems: query)
        req.setValue("image/webp, image/jpeg, image/png, image/*, */*;q=0.8", forHTTPHeaderField: "Accept")
        let (data, _) = try await performRaw(req, retries: 2)
        return data
    }

    /// The untouched original file, or with `edited` the version with Immich's own crop and turn applied.
    func fetchOriginalData(assetId: String, edited: Bool = false) async throws -> Data {
        let query = edited ? [URLQueryItem(name: "edited", value: "true")] : []
        var req = try makeRequest(path: "assets/\(assetId)/original", queryItems: query, timeout: 180)
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        let (data, _) = try await performRaw(req, retries: 1)
        return data
    }

    /// Returns where the file was saved. An edited version can be another format than the original,
    /// so with `edited` the file name's extension follows what the server sent, unless the name was promised to someone.
    func downloadOriginalToFile(
        assetId: String, destinationURL: URL, edited: Bool = false, keepsName: Bool = false, probe: DownloadProbe? = nil
    ) async throws -> URL {
        let query = edited ? [URLQueryItem(name: "edited", value: "true")] : []
        var req = try makeRequest(path: "assets/\(assetId)/original", queryItems: query, timeout: 600)
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        let (tempURL, http) = try await download(req, probe: probe)
        var destinationURL = destinationURL
        if edited, !keepsName, let sent = http.suggestedFilename.map({ ($0 as NSString).pathExtension }), !sent.isEmpty,
           sent.lowercased() != destinationURL.pathExtension.lowercased() {
            let base = destinationURL.deletingPathExtension()
            destinationURL = base.appendingPathExtension(sent)
            // Nobody agreed to replace a file with this name
            var number = 2
            while FileManager.default.fileExists(atPath: destinationURL.path) {
                destinationURL = base.deletingLastPathComponent().appendingPathComponent("\(base.lastPathComponent) \(number).\(sent)")
                number += 1
            }
        }
        try Self.move(tempURL, to: destinationURL)
        return destinationURL
    }

    /// The format of the file that a download of the edited version would give, without downloading it.
    func editedFileExtension(assetId: String) async throws -> String? { try await editedFile(assetId: assetId)?.format }

    func editedFile(assetId: String) async throws -> (format: String, size: Int64?)? {
        let request = try makeRequest(
            path: "assets/\(assetId)/original", method: "HEAD", queryItems: [URLQueryItem(name: "edited", value: "true")], timeout: 10
        )
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.value(forHTTPHeaderField: "Content-Disposition") != nil, let name = http.suggestedFilename else { return nil }
        let format = (name as NSString).pathExtension
        return format.isEmpty ? nil : (format, http.expectedContentLength > 0 ? http.expectedContentLength : nil)
    }

    /// Downloads to a temporary file. If the server refuses, the error says why.
    private func download(_ request: URLRequest, probe: DownloadProbe?) async throws -> (URL, HTTPURLResponse) {
        let (tempURL, response) = try await session.download(for: request, delegate: probe)
        guard let http = response as? HTTPURLResponse else { throw ImmichAPIError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            let answer = try? FileHandle(forReadingFrom: tempURL).read(upToCount: 4096)
            try? FileManager.default.removeItem(at: tempURL)
            let message = Self.extractErrorMessage(from: answer ?? Data())
            switch http.statusCode {
            case 401: throw ImmichAPIError.unauthorized(message)
            case 403: throw ImmichAPIError.forbidden(message)
            case 404: throw ImmichAPIError.notFound(message)
            default: throw ImmichAPIError.httpError(statusCode: http.statusCode, message: message)
            }
        }
        return (tempURL, http)
    }

    private static func move(_ tempURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: tempURL, to: destinationURL)
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    /// Holds the edited version of photos that have one, like a single download. Servers before Immich v3 only know the originals.
    func downloadArchive(assetIds: [String], destinationURL: URL, probe: DownloadProbe? = nil) async throws -> URL {
        let body = try encoder.encode(DownloadArchiveRequest(assetIds: assetIds, edited: true))
        var req = try makeRequest(path: "download/archive", method: "POST", body: body, timeout: 600)
        req.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        let (tempURL, _) = try await download(req, probe: probe)
        try Self.move(tempURL, to: destinationURL)
        return destinationURL
    }

    func fetchDownloadInfo(assetIds: [String]) async throws -> DownloadInfoResponse {
        let body = try encoder.encode(DownloadInfoRequest(assetIds: assetIds))
        return try await requestJSON(DownloadInfoResponse.self, path: "download/info", method: "POST", body: body)
    }

    // MARK: - Edits

    /// Immich's own crop and turn for a photo. Empty when there is none, or the server is too old to have any.
    func fetchAssetEdits(id: String) async throws -> [AssetEditDTO] {
        do {
            return try await requestJSON(AssetEditsDTO.self, path: "assets/\(id)/edits").edits
        } catch ImmichAPIError.notFound, ImmichAPIError.forbidden {
            return []
        }
    }

    func setAssetEdits(id: String, edits: [AssetEditDTO]) async throws {
        try await asOwnChange(to: [id], settlingFor: OwnChanges.processingTime) { try await requestVoid(path: "assets/\(id)/edits", method: "PUT", body: try encoder.encode(AssetEditsDTO(edits: edits))) }
    }

    func removeAssetEdits(id: String) async throws {
        try await asOwnChange(to: [id], settlingFor: OwnChanges.processingTime) { try await requestVoid(path: "assets/\(id)/edits", method: "DELETE") }
    }

    /// Puts a new file in the same albums as another one, with its sidecar file.
    func copyAssetDetails(from sourceId: String, to targetId: String, includingFavoriteAndLinks: Bool) async throws {
        let body = try encoder.encode(AssetCopyRequest(
            sourceId: sourceId, targetId: targetId,
            sharedLinks: includingFavoriteAndLinks, favorite: includingFavoriteAndLinks
        ))
        try await asOwnChange(to: [targetId], settlingFor: OwnChanges.processingTime) { try await requestVoid(path: "assets/copy", method: "PUT", body: body) }
    }

    // MARK: - Uploads

    func bulkUploadCheck(_ items: [BulkUploadCheckItem]) async throws -> BulkUploadCheckResponse {
        let body = try encoder.encode(BulkUploadCheckRequest(assets: items))
        return try await requestJSON(BulkUploadCheckResponse.self, path: "assets/bulk-upload-check", method: "POST", body: body)
    }

    /// Streams a pre-built `multipart/form-data` temporary file directly from disk with zero full-file RAM buffering.
    func uploadMultipartFile(
        fileURL: URL,
        boundary: String,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> AssetUploadResponse {
        let url = try endpointURL(path: "assets")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 3600
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let creds = credentials else {
            throw ImmichAPIError.missingCredentials
        }
        for (k, v) in creds.authHeaders {
            request.setValue(v, forHTTPHeaderField: k)
        }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? NSNumber {
            request.setValue(size.stringValue, forHTTPHeaderField: "Content-Length")
        }

        let delegate = self.uploadDelegate
        let taskBox = UploadTaskBox()
        let answer: AssetUploadResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = self.session.uploadTask(with: request, fromFile: fileURL) { data, response, error in
                    if let error {
                        if (error as? URLError)?.code == .cancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        continuation.resume(throwing: ImmichAPIError.invalidResponse)
                        return
                    }
                    guard (200...299).contains(http.statusCode) else {
                        let msg = Self.extractErrorMessage(from: data ?? Data())
                        continuation.resume(throwing: ImmichAPIError.httpError(statusCode: http.statusCode, message: msg))
                        return
                    }
                    guard let data, let decoded = try? self.decoder.decode(AssetUploadResponse.self, from: data) else {
                        continuation.resume(throwing: ImmichAPIError.decodingError("assets upload"))
                        return
                    }
                    continuation.resume(returning: decoded)
                }
                delegate.registry.register(taskIdentifier: task.taskIdentifier, handler: onProgress)
                task.resume()
                taskBox.set(task)
            }
        } onCancel: {
            taskBox.cancel()
        }
        if answer.status?.lowercased() != "duplicate" { ownChanges.note([answer.id], settlingFor: OwnChanges.processingTime) }
        return answer
    }

    // MARK: - Trash

    func restoreTrashAssets(ids: [String]) async throws {
        let body = try encoder.encode(BulkAssetIdsRequest(ids: ids))
        try await asOwnChange(to: ids) { try await requestVoid(path: "trash/restore/assets", method: "POST", body: body) }
    }

    /// `ids` are the photos known to be in the Trash.
    func restoreAllTrash(_ ids: [String]) async throws {
        try await asOwnChange(to: ids) { try await requestVoid(path: "trash/restore", method: "POST") }
    }

    func emptyTrash(_ ids: [String]) async throws {
        try await asOwnChange(to: ids) { try await requestVoid(path: "trash/empty", method: "POST") }
    }

    // MARK: - Search

    func searchSmart(_ request: SmartSearchRequest) async throws -> SearchResponseDTO {
        let body = try encoder.encode(request)
        return try await requestJSON(SearchResponseDTO.self, path: "search/smart", method: "POST", body: body)
    }

    func searchMetadata(_ request: MetadataSearchRequest) async throws -> SearchResponseDTO {
        let body = try encoder.encode(request)
        return try await requestJSON(SearchResponseDTO.self, path: "search/metadata", method: "POST", body: body)
    }

    func fetchSearchCities() async throws -> [String] {
        try await requestJSON([String].self, path: "search/cities")
    }

    // MARK: - Albums

    func fetchAlbums(shared: Bool? = nil) async throws -> [AlbumDTO] {
        var query: [URLQueryItem] = []
        if let shared {
            query.append(URLQueryItem(name: "shared", value: shared ? "true" : "false"))
        }
        return try await requestJSON([AlbumDTO].self, path: "albums", queryItems: query)
    }

    func fetchAlbums(containing assetId: String) async throws -> [AlbumDTO] {
        try await requestJSON([AlbumDTO].self, path: "albums", queryItems: [URLQueryItem(name: "assetId", value: assetId)])
    }

    func fetchAlbum(id: String) async throws -> AlbumDTO {
        try await requestJSON(AlbumDTO.self, path: "albums/\(id)", queryItems: [URLQueryItem(name: "withoutAssets", value: "true")])
    }

    /// Immich v3 note: `GET /albums/{id}` omits embedded `assets`; fetch via timeline buckets.
    func fetchAlbumAssets(albumId: String) async throws -> [AssetResponseDTO] {
        try await fetchAssets(albumId: albumId)
    }

    /// Everything in an album, of a person, with a tag or in one place such as the Locked Folder.
    func fetchAssets(
        albumId: String? = nil, personId: String? = nil, tagId: String? = nil, visibility: String? = nil
    ) async throws -> [AssetResponseDTO] {
        let buckets = try await fetchTimelineBuckets(
            size: "MONTH", albumId: albumId, personId: personId, tagId: tagId, visibility: visibility
        )
        var all: [AssetResponseDTO] = []
        for bucket in buckets {
            let payload = try await fetchTimelineBucket(
                timeBucket: bucket.timeBucket, size: "MONTH", albumId: albumId, personId: personId, tagId: tagId, visibility: visibility
            )
            all.append(contentsOf: payload.normalizedAssets(timeBucket: bucket.timeBucket))
        }
        return all
    }

    func createAlbum(_ req: CreateAlbumRequest) async throws -> AlbumDTO {
        let body = try encoder.encode(req)
        let album = try await requestJSON(AlbumDTO.self, path: "albums", method: "POST", body: body)
        ownChanges.note([album.id])
        return album
    }

    func updateAlbum(id: String, update: UpdateAlbumRequest) async throws -> AlbumDTO {
        let body = try encoder.encode(update)
        return try await asOwnChange(to: [id]) { try await requestJSON(AlbumDTO.self, path: "albums/\(id)", method: "PATCH", body: body) }
    }

    func deleteAlbum(id: String) async throws {
        try await asOwnChange(to: [id]) { try await requestVoid(path: "albums/\(id)", method: "DELETE") }
    }

    func addAssetsToAlbum(albumId: String, assetIds: [String]) async throws -> [AlbumAssetResultDTO] {
        let body = try encoder.encode(AlbumAssetsRequest(ids: assetIds))
        return try await asOwnChange(to: assetIds + [albumId]) { try await requestJSON([AlbumAssetResultDTO].self, path: "albums/\(albumId)/assets", method: "PUT", body: body) }
    }

    func removeAssetsFromAlbum(albumId: String, assetIds: [String]) async throws -> [AlbumAssetResultDTO] {
        let body = try encoder.encode(AlbumAssetsRequest(ids: assetIds))
        return try await asOwnChange(to: assetIds + [albumId]) { try await requestJSON([AlbumAssetResultDTO].self, path: "albums/\(albumId)/assets", method: "DELETE", body: body) }
    }

    // MARK: - Partners & Shared Links

    func fetchPartners(direction: String = "shared-by") async throws -> [PartnerDTO] {
        try await requestJSON([PartnerDTO].self, path: "partners", queryItems: [URLQueryItem(name: "direction", value: direction)])
    }

    func fetchSharedLinks() async throws -> [SharedLinkDTO] {
        try await requestJSON([SharedLinkDTO].self, path: "shared-links")
    }

    func createSharedLink(_ req: CreateSharedLinkRequest) async throws -> SharedLinkDTO {
        let body = try encoder.encode(req)
        return try await requestJSON(SharedLinkDTO.self, path: "shared-links", method: "POST", body: body)
    }

    func updateSharedLink(id: String, req: UpdateSharedLinkRequest) async throws -> SharedLinkDTO {
        let body = try encoder.encode(req)
        return try await requestJSON(SharedLinkDTO.self, path: "shared-links/\(id)", method: "PATCH", body: body)
    }

    func deleteSharedLink(id: String) async throws {
        try await requestVoid(path: "shared-links/\(id)", method: "DELETE")
    }

    // MARK: - People & Faces

    /// Everyone who isn't hidden. The server gives them in pages.
    func fetchPeople() async throws -> [PersonDTO] {
        var people: [PersonDTO] = [], seen = Set<String>()
        for page in 1...200 {
            let answer = try await requestJSON(PeopleResponseDTO.self, path: "people", queryItems: [
                URLQueryItem(name: "withHidden", value: "false"), URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "size", value: "500")
            ])
            let new = answer.people.filter { seen.insert($0.id).inserted }
            people += new
            if answer.hasNextPage != true || new.isEmpty { break }
        }
        return people
    }

    func fetchPersonThumbnailData(personId: String) async throws -> Data {
        var req = try makeRequest(path: "people/\(personId)/thumbnail")
        req.setValue("image/*", forHTTPHeaderField: "Accept")
        let (data, _) = try await performRaw(req, retries: 2)
        return data
    }

    func updatePerson(id: String, update: PersonUpdateRequest) async throws -> PersonDTO {
        let body = try encoder.encode(update)
        return try await asOwnChange(to: [id]) { try await requestJSON(PersonDTO.self, path: "people/\(id)", method: "PUT", body: body) }
    }

    func mergePeople(targetId: String, sourceIds: [String]) async throws {
        let body = try encoder.encode(PersonMergeRequest(ids: sourceIds))
        try await asOwnChange(to: sourceIds + [targetId]) { try await requestVoid(path: "people/\(targetId)/merge", method: "POST", body: body) }
    }

    func fetchFaces(assetId: String) async throws -> [AssetFaceDTO] {
        try await requestJSON([AssetFaceDTO].self, path: "faces", queryItems: [URLQueryItem(name: "id", value: assetId)])
    }

    // MARK: - Map, Memories, Tags, Stacks, Duplicates

    func fetchMapMarkers() async throws -> [MapMarkerDTO] {
        try await requestJSON([MapMarkerDTO].self, path: "map/markers")
    }

    func fetchMemories() async throws -> [MemoryDTO] {
        try await requestJSON([MemoryDTO].self, path: "memories")
    }

    func fetchTags() async throws -> [TagDTO] {
        try await requestJSON([TagDTO].self, path: "tags")
    }

    func createTag(_ req: CreateTagRequest) async throws -> TagDTO {
        let body = try encoder.encode(req)
        return try await requestJSON(TagDTO.self, path: "tags", method: "POST", body: body)
    }

    func deleteTag(id: String) async throws {
        try await requestVoid(path: "tags/\(id)", method: "DELETE")
    }

    func tagAssets(tagId: String, assetIds: [String]) async throws -> [AlbumAssetResultDTO] {
        let body = try encoder.encode(BulkAssetIdsRequest(ids: assetIds))
        return try await asOwnChange(to: assetIds) { try await requestJSON([AlbumAssetResultDTO].self, path: "tags/\(tagId)/assets", method: "PUT", body: body) }
    }

    func untagAssets(tagId: String, assetIds: [String]) async throws -> [AlbumAssetResultDTO] {
        let body = try encoder.encode(BulkAssetIdsRequest(ids: assetIds))
        return try await asOwnChange(to: assetIds) { try await requestJSON([AlbumAssetResultDTO].self, path: "tags/\(tagId)/assets", method: "DELETE", body: body) }
    }

    func fetchStacks() async throws -> [StackDTO] {
        try await requestJSON([StackDTO].self, path: "stacks")
    }

    func fetchStack(id: String) async throws -> StackDTO {
        try await requestJSON(StackDTO.self, path: "stacks/\(id)")
    }

    /// The first asset becomes the cover.
    func createStack(assetIds: [String]) async throws {
        try await asOwnChange(to: assetIds) { try await requestVoid(path: "stacks", method: "POST", body: try encoder.encode(CreateStackRequest(assetIds: assetIds))) }
    }

    func fetchDuplicates() async throws -> [DuplicateGroupDTO] {
        try await requestJSON([DuplicateGroupDTO].self, path: "duplicates")
    }

    /// The photos stay, but no longer count as duplicates of each other.
    func dismissDuplicateGroups(ids: [String]) async throws {
        try await requestVoid(path: "duplicates", method: "DELETE", body: try encoder.encode(["ids": ids]))
    }

    func fetchLockedAssets() async throws -> [AssetResponseDTO] {
        try await fetchAssets(visibility: "locked")
    }
}
