import Foundation

#if canImport(StoreKit) && os(iOS)
import StoreKit
#endif

/// Environment reported when the app does not set `config.environment`.
/// Same rule as the React Native SDK: build signals first, then StoreKit.
enum StoreEnvironment {
    // why: init waits for this answer, so a slow App Store reply must not hold it.
    static let timeoutMs = 1000

    static func detect(
        bundle: Bundle = .main,
        isSandboxAppTransaction: @escaping @Sendable () async -> Bool = StoreEnvironment.verifiedSandboxAppTransaction
    ) async -> Environment {
        if bundle.url(forResource: "embedded", withExtension: "mobileprovision") != nil
            || bundle.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
        {
            return .sandbox
        }

        // why: App Review can run the store-signed build with neither signal above.
        let answer = SandboxAnswer()
        await withDeadline(timeoutMs: timeoutMs) {
            if await isSandboxAppTransaction() { await answer.confirm() }
        }
        return await answer.isSandbox ? .sandbox : .production
    }

    // why: the server records purchases as sandbox on our word alone, so only a verified "sandbox"
    // counts. Never call `AppTransaction.refresh()` here: it can show a sign-in prompt.
    @Sendable static func verifiedSandboxAppTransaction() async -> Bool {
        // why: iOS only, as in the React Native SDK; macOS keeps reporting production.
        #if canImport(StoreKit) && os(iOS)
        if #available(iOS 16.0, *),
           let result = try? await AppTransaction.shared,
           case .verified(let appTransaction) = result
        {
            return appTransaction.environment == .sandbox
        }
        #endif
        return false
    }
}

private actor SandboxAnswer {
    private(set) var isSandbox = false
    func confirm() { isSandbox = true }
}
