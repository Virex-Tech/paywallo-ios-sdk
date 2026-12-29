import Foundation
import Security

/// The Keychain calls `NativeStorage` makes. Internal so the test target can swap them out.
protocol KeychainBackend {
    func copyMatching(_ query: [String: Any], _ item: inout CFTypeRef?) -> OSStatus
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

struct SystemKeychain: KeychainBackend {
    // why: the test target answers false here, so a forgotten mock never prompts on a developer's Mac.
    static var allowsAccess: () -> Bool = { true }

    func copyMatching(_ query: [String: Any], _ item: inout CFTypeRef?) -> OSStatus {
        guard Self.allowsAccess() else { return errSecInteractionNotAllowed }
        return SecItemCopyMatching(query as CFDictionary, &item)
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        guard Self.allowsAccess() else { return errSecInteractionNotAllowed }
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus {
        guard Self.allowsAccess() else { return errSecInteractionNotAllowed }
        return SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        guard Self.allowsAccess() else { return errSecInteractionNotAllowed }
        return SecItemDelete(query as CFDictionary)
    }
}
