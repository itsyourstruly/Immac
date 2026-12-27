import Foundation
import Synchronization

/// Checks that the login page prefers https, and what it does when only http works.
enum ServerAddressSelfTest {
    static func run(_ check: (Bool, String) -> Void) async {
        func find(_ address: String) async -> String {
            PingServer.asked.withLock { $0 = [] }
            let client = ImmichAPIClient(protocolClasses: [PingServer.self])
            do { return try await client.findServer(address).absoluteString } catch { return ShortReason.of(error) }
        }
        var asked: [String] { PingServer.asked.withLock { $0 } }

        check(await find("both.test") == "https://both.test/api" && asked == ["https"], "https is used when it works, without asking http (\(asked))")
        check(await find("http://both.test:2283") == "https://both.test:2283/api", "also when http was typed")
        check(await find("plain.test:2283/photos") == "http://plain.test:2283/photos/api" && asked == ["https", "http"], "http is tried after https fails (\(asked))")
        check(await find("https://plain.test") == "http://plain.test/api", "also when https was typed")
        check(await find("other.test") == "Unexpected answer from the server", "Something else than Immich isn't taken for it")
        check(await find("none.test") == "Certificate problem", "When neither works, the reason is the one for https")
        check(await find("http://none.test") == "Not responding", "or for http, when that was typed")
    }
}

private final class PingServer: URLProtocol, @unchecked Sendable {
    static let asked = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let scheme = url.scheme, let host = url.host() else { return }
        Self.asked.withLock { $0.append(scheme) }
        let works = host == "both.test" || host == "other.test" || (host == "plain.test" && scheme == "http")
        guard works, url.path().hasSuffix("/api/server/ping"), request.value(forHTTPHeaderField: "Authorization") == nil,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(scheme == "https" ? .secureConnectionFailed : .cannotConnectToHost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((host == "other.test" ? #"{"res":"hello"}"# : #"{"res":"pong"}"#).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
