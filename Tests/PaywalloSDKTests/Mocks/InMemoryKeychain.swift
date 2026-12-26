import Foundation
import Security

/// Keeps every test away from the Mac's Keychain. The four functions below carry the C names
/// `NativeStorage` calls, and a symbol defined inside the binary wins over the one in
/// Security.framework, so the SDK code under test is unchanged and nothing can ask for a
/// password. Check with `nm -u <binary> | grep _SecItem`: it must print nothing.
private final class InMemoryKeychain: @unchecked Sendable {
    static let shared = InMemoryKeychain()

    private let lock = NSLock()
    private var items: [String: Data] = [:]

    /// `nil` for a synced item: a binary without the iCloud entitlement cannot reach that slot.
    private func slot(_ query: NSDictionary) -> String? {
        if query[kSecAttrSynchronizable] as? Bool == true { return nil }
        return "\(query[kSecAttrService] ?? "")|\(query[kSecAttrAccount] ?? "")"
    }

    func read(_ query: NSDictionary) -> (OSStatus, Data?) {
        guard let slot = slot(query) else { return (errSecMissingEntitlement, nil) }
        lock.lock()
        defer { lock.unlock() }
        guard let data = items[slot] else { return (errSecItemNotFound, nil) }
        return (errSecSuccess, data)
    }

    func write(_ query: NSDictionary, _ data: Data?, existing: Bool) -> OSStatus {
        guard let slot = slot(query) else { return errSecMissingEntitlement }
        lock.lock()
        defer { lock.unlock() }
        guard (items[slot] != nil) == existing else { return existing ? errSecItemNotFound : errSecDuplicateItem }
        items[slot] = data
        return errSecSuccess
    }
}

@_cdecl("SecItemCopyMatching")
func inMemoryCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    let (status, data) = InMemoryKeychain.shared.read(query)
    if let data = data { result?.pointee = data as CFData }
    return status
}

@_cdecl("SecItemAdd")
func inMemoryAdd(_ attributes: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    InMemoryKeychain.shared.write(attributes, (attributes as NSDictionary)[kSecValueData] as? Data, existing: false)
}

@_cdecl("SecItemUpdate")
func inMemoryUpdate(_ query: CFDictionary, _ changes: CFDictionary) -> OSStatus {
    InMemoryKeychain.shared.write(query, (changes as NSDictionary)[kSecValueData] as? Data, existing: true)
}

@_cdecl("SecItemDelete")
func inMemoryDelete(_ query: CFDictionary) -> OSStatus {
    InMemoryKeychain.shared.write(query, nil, existing: true)
}
