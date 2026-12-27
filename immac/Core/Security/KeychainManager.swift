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

/// Where this copy of immac comes from.
enum AppCopy {
    /// Signed for the download page with Developer ID, not run from Xcode. The build configuration doesn't tell, because
    /// Xcode can run the Release one too.
    static let isReleased: Bool = {
        var code: SecCode?
        var requirement: SecRequirement?
        let developerID = "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13]"
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }()
}

/// Keeps sign-ins in the data protection keychain. All copies of immac from the same developer team may read them there, and macOS
/// never asks the person about it. That takes the keychain access group in the entitlements.
final class KeychainManager: Sendable {
    static let shared = KeychainManager()

    private let service: String
    private let account: String

    init(service: String = "amo.immac.credentials", account: String = "activeAccount") {
        self.service = service
        self.account = account
    }

    private var item: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    /// Where immac kept it up to 1.0.1: in the login keychain. There macOS asks the person before a copy that is signed in another
    /// way may read it, so this is only ever the item that this kind of copy has saved itself.
    private var oldItem: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: AppCopy.isReleased ? service + ".release" : service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: false
        ]
    }

    func save(_ credentials: StoredCredentials) throws {
        guard let data = try? JSONEncoder().encode(credentials) else {
            throw KeychainError.encodingFailed
        }
        // The Finder extension also works while the Mac is locked
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        var status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item.merging(attributes) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        SecItemDelete(oldItem as CFDictionary)
    }

    func load() throws -> StoredCredentials? {
        if let credentials = try load(item) { return credentials }
        guard let credentials = try load(oldItem) else { return nil }
        // Still good if it can't be moved now. The next start tries again.
        try? save(credentials)
        return credentials
    }

    private func load(_ item: [String: Any]) throws -> StoredCredentials? {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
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
        // Both, or signing out would bring the old one back
        let statuses = [oldItem, item].map { SecItemDelete($0 as CFDictionary) }
        for status in statuses where status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    /// For the self-test: puts it where immac kept it up to 1.0.1, and tells whether there is one.
    func saveOld(_ credentials: StoredCredentials) -> Bool {
        guard let data = try? JSONEncoder().encode(credentials) else { return false }
        return SecItemAdd(oldItem.merging([kSecValueData as String: data]) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    var hasOld: Bool { SecItemCopyMatching(oldItem as CFDictionary, nil) == errSecSuccess }
}
