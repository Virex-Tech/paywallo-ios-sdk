import XCTest
import PaywalloTestKeychainGuard
@testable import PaywalloSDK

/// Called by the C constructor when the test bundle loads, before any test and any singleton.
@_cdecl("paywallo_install_test_keychain")
public func paywalloInstallTestKeychain() {
    NativeStorage.keychain = MockKeychain()
    SystemKeychain.allowsAccess = {
        fputs("[keychain-guard] blocked a call to the system Keychain\n", stderr)
        XCTFail("A test reached the system Keychain: use MockKeychain")
        return false
    }
}

final class KeychainGuardTests: XCTestCase {

    func testEveryStorageRunsOnTheMock() async {
        paywallo_test_keychain_guard_anchor()
        guard NativeStorage.keychain is MockKeychain else { return XCTFail("the mock Keychain is not installed") }

        let stored = await NativeStorage.shared.secureSet("guard-probe", value: "1")
        let read = await NativeStorage.shared.secureGet("guard-probe")
        await NativeStorage.shared.secureRemove("guard-probe")

        XCTAssertTrue(stored)
        XCTAssertEqual(read, "1")
    }

    func testSystemKeychainIsBlockedInTests() {
        XCTExpectFailure("the guard has to fail a test that reaches the system Keychain")
        var item: CFTypeRef?
        let status = SystemKeychain().copyMatching([:], &item)
        XCTAssertEqual(status, errSecInteractionNotAllowed)
    }
}
