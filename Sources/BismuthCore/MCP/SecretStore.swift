import Foundation
import Security

/// Holds secret values (tokens, API keys) by account name. Values never appear in logs or error text.
public protocol SecretStore: Sendable {
    func value(for account: String) -> String?
    func set(_ value: String, for account: String) throws
    func remove(_ account: String) throws
    /// Whether a value is stored, without reading it.
    func contains(_ account: String) -> Bool
}

extension SecretStore {
    public func contains(_ account: String) -> Bool { value(for: account) != nil }
}

public enum SecretStoreError: Error, LocalizedError, Equatable {
    case keychain(status: Int32)

    public var errorDescription: String? {
        switch self {
        case .keychain(let status): "The Keychain refused the request (status \(status))."
        }
    }
}

/// Account names for MCP secrets.
public enum MCPSecrets {
    /// `"<uuid>/env/<KEY>"` or `"<uuid>/header/<Name>"`.
    public static func account(server: UUID, kind: String, key: String) -> String {
        "\(server.uuidString)/\(kind)/\(key)"
    }
}

/// Generic-password items in the login Keychain, readable after the first unlock.
public struct KeychainSecretStore: SecretStore {
    public static let defaultService = "Bismuth MCP"
    private let service: String

    public init(service: String = KeychainSecretStore.defaultService) {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func value(for account: String) -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func contains(_ account: String) -> Bool {
        var request = query(account)
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(request as CFDictionary, nil) == errSecSuccess
    }

    public func set(_ value: String, for account: String) throws {
        let data = Data(value.utf8)
        let update = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw SecretStoreError.keychain(status: update) }
        var add = query(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status: status) }
    }

    public func remove(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.keychain(status: status)
        }
    }
}

/// In-memory store for tests.
public final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    public init() {}

    public var accounts: Set<String> { lock.withLock { Set(values.keys) } }

    public func value(for account: String) -> String? { lock.withLock { values[account] } }

    public func set(_ value: String, for account: String) throws { lock.withLock { values[account] = value } }

    public func remove(_ account: String) throws { lock.withLock { _ = values.removeValue(forKey: account) } }

    public func contains(_ account: String) -> Bool { lock.withLock { values[account] != nil } }
}
