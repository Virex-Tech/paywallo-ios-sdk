import Foundation
import Security
@testable import PaywalloSDK

public final class MockKeychain {
    private var store: [String: Data] = [:]
    public var setCalls: [(key: String, data: Data)] = []
    public var getCalls: [String] = []
    public var removeCalls: [String] = []
    fileprivate let lock = NSLock()

    public init() {}

    public func set(_ data: Data, forKey key: String) -> Bool {
        setCalls.append((key: key, data: data))
        store[key] = data
        return true
    }

    public func set(_ string: String, forKey key: String) -> Bool {
        return set(Data(string.utf8), forKey: key)
    }

    public func get(forKey key: String) -> Data? {
        getCalls.append(key)
        return store[key]
    }

    public func getString(forKey key: String) -> String? {
        guard let data = get(forKey: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func remove(forKey key: String) -> Bool {
        removeCalls.append(key)
        store.removeValue(forKey: key)
        return true
    }

    public func removeAll() {
        store.removeAll()
    }

    public var allKeys: [String] {
        Array(store.keys)
    }
}

extension MockKeychain: KeychainBackend {
    // why: a synchronizable item is another slot, as in the real Keychain.
    private func slot(_ query: [String: Any]) -> String {
        let service = query[kSecAttrService as String] as? String ?? ""
        let account = query[kSecAttrAccount as String] as? String ?? ""
        return "\(service)|\(account)|\(query[kSecAttrSynchronizable as String] != nil)"
    }

    public func copyMatching(_ query: [String: Any], _ item: inout CFTypeRef?) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        guard let data = get(forKey: slot(query)) else { return errSecItemNotFound }
        item = data as CFData
        return errSecSuccess
    }

    public func add(_ attributes: [String: Any]) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        let key = slot(attributes)
        guard get(forKey: key) == nil else { return errSecDuplicateItem }
        _ = set(attributes[kSecValueData as String] as? Data ?? Data(), forKey: key)
        return errSecSuccess
    }

    public func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        let key = slot(query)
        guard get(forKey: key) != nil else { return errSecItemNotFound }
        _ = set(attributes[kSecValueData as String] as? Data ?? Data(), forKey: key)
        return errSecSuccess
    }

    public func delete(_ query: [String: Any]) -> OSStatus {
        lock.lock()
        defer { lock.unlock() }
        let key = slot(query)
        guard get(forKey: key) != nil else { return errSecItemNotFound }
        _ = remove(forKey: key)
        return errSecSuccess
    }
}
