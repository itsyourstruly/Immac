import Foundation
import Security

enum AuthMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case sessionToken = "session"
    case apiKey = "apiKey"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .sessionToken: return "Email & Password"
        case .apiKey: return "API Key"
        }
    }
}

struct StoredCredentials: Codable, Sendable, Equatable {
    var serverURL: URL
    var authMode: AuthMode
    var secret: String
    var userEmail: String?
    var userName: String?
    var userId: String?

    var authHeaders: [String: String] {
        switch authMode {
        case .sessionToken:
            return ["Authorization": "Bearer \(secret)"]
        case .apiKey:
            return ["x-api-key": secret]
        }
    }
}

enum KeychainError: LocalizedError, Sendable {
    case encodingFailed
    case decodingFailed
    case unexpectedStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Failed to encode credentials for Keychain storage."
        case .decodingFailed:
            return "Failed to decode credentials from Keychain storage."
        case .unexpectedStatus(let status):
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown error"
            return "Keychain error (\(status)): \(message)"
        }
    }
}

final class KeychainManager: Sendable {
    static let shared = KeychainManager()

    private let service: String
    private let account: String

    /// Copies run from Xcode are signed in another way than released ones, and macOS asks the person before one of the two
    /// may read what the other has saved. So each keeps a sign-in of its own.
    static func service(_ name: String) -> String {
        #if DEBUG
        name
        #else
        name + ".release"
        #endif
    }

    init(service: String = KeychainManager.service("amo.immac.credentials"), account: String = "activeAccount") {
        self.service = service
        self.account = account
    }

    func save(_ credentials: StoredCredentials) throws {
        guard let data = try? JSONEncoder().encode(credentials) else {
            throw KeychainError.encodingFailed
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw KeychainError.unexpectedStatus(updateStatus)
        }
    }

    func load() throws -> StoredCredentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard let data = result as? Data,
              let credentials = try? JSONDecoder().decode(StoredCredentials.self, from: data) else {
            throw KeychainError.decodingFailed
        }
        return credentials
    }

    func delete() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}
