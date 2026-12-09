import Foundation
import Security

public protocol KeychainStore: Sendable {
    func read(_ key: String) throws -> Data?
    func write(_ data: Data, for key: String) throws
    func delete(_ key: String) throws
}

public struct KeychainFailure: Error, Equatable {
    public let status: Int32
}

/// Generic passwords readable after the first unlock, so a background sync works on a locked phone, and never copied to
/// another device or a backup.
public struct SystemKeychainStore: KeychainStore {
    private let service: String

    public init(service: String) { self.service = service }

    public func read(_ key: String) throws -> Data? {
        var query = item(key)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainFailure(status: status) }
        return found as? Data
    }

    public func write(_ data: Data, for key: String) throws {
        let fresh: [CFString: Any] = [kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(item(key) as CFDictionary, fresh as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item(key).merging(fresh) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainFailure(status: status) }
    }

    public func delete(_ key: String) throws {
        let status = SecItemDelete(item(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainFailure(status: status) }
    }

    private func item(_ key: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key]
    }
}

public final class InMemoryKeychainStore: KeychainStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    public init() {}

    public func read(_ key: String) throws -> Data? { lock.withLock { items[key] } }
    public func write(_ data: Data, for key: String) throws { lock.withLock { items[key] = data } }
    public func delete(_ key: String) throws { lock.withLock { items[key] = nil } }
}

extension Pairing {
    private static let key = "pairing"

    public static func load(from keychain: any KeychainStore) throws -> Pairing? {
        try keychain.read(key).flatMap { try? JSONDecoder().decode(Pairing.self, from: $0) }
    }

    public func save(to keychain: any KeychainStore) throws {
        try keychain.write(try JSONEncoder().encode(self), for: Self.key)
    }

    public static func forget(in keychain: any KeychainStore) throws {
        try keychain.delete(key)
    }
}
