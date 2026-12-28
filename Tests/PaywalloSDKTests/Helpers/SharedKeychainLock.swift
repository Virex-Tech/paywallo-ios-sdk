import Foundation

/// `swift test --parallel` runs each test in its own process, all on the same Keychain: the tests
/// that use the SDK's default storage would share one user and erase each other's data. They take
/// turns here. The system drops the lock if the process dies.
enum SharedKeychainLock {
    private static let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("com.paywallo.sdk.tests.keychain.lock").path
    nonisolated(unsafe) private static var descriptor: Int32 = -1

    static func acquire() async throws {
        let file = open(path, O_CREAT | O_RDWR, 0o600)
        guard file >= 0 else { throw POSIXError(.EACCES) }
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        descriptor = file
    }

    static func release() {
        close(descriptor)
        descriptor = -1
    }
}
