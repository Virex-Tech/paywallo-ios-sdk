import XCTest
@testable import PaywalloSDK

final class StoreEnvironmentTests: XCTestCase {

    private var originalDetect: (@Sendable () async -> Environment)!

    override func setUp() async throws {
        try await super.setUp()
        originalDetect = PaywalloClient.shared.detectStoreEnvironment
        await PaywalloClient.shared.fullReset()
    }

    override func tearDown() async throws {
        await PaywalloClient.shared.fullReset()
        await PendingRetry.shared.clear()
        PaywalloClient.shared.detectStoreEnvironment = originalDetect
        try await super.tearDown()
    }

    private func initialize(environment: Environment? = nil, storeSaysSandbox: Bool) async throws {
        PaywalloClient.shared.detectStoreEnvironment = {
            await StoreEnvironment.detect(isSandboxAppTransaction: { storeSaysSandbox })
        }
        try await PaywalloClient.shared.initialize(PaywalloInitConfig(
            appKey: "pk_test_environment",
            apiUrl: "http://127.0.0.1:9",
            debug: false,
            environment: environment,
            autoStartSession: false,
            notifications: false,
            skan: false
        ))
    }

    private func makeBundle(files: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("paywallo-\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for file in files {
            try Data().write(to: root.appendingPathComponent(file))
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    // App Review: store-signed build, no local signal, StoreKit answers "sandbox".
    func testInit_appReviewBuild_reportsSandbox() async throws {
        try await initialize(storeSaysSandbox: true)
        XCTAssertEqual(PaywalloClient.shared.getEnvironment(), .sandbox)
    }

    func testInit_productionPurchaser_reportsProduction() async throws {
        try await initialize(storeSaysSandbox: false)
        XCTAssertEqual(PaywalloClient.shared.getEnvironment(), .production)
    }

    func testInit_configuredEnvironment_winsOverDetection() async throws {
        try await initialize(environment: .production, storeSaysSandbox: true)
        XCTAssertEqual(PaywalloClient.shared.getEnvironment(), .production)
    }

    func testDetect_slowAppStore_staysProductionWithoutWaitingForIt() async {
        let started = Date()
        let environment = await StoreEnvironment.detect(isSandboxAppTransaction: {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            return true
        })
        XCTAssertEqual(environment, .production)
        XCTAssertLessThan(Date().timeIntervalSince(started), 30)
    }

    func testDetect_embeddedMobileProvision_isSandbox() async throws {
        let bundle = try XCTUnwrap(Bundle(url: makeBundle(files: ["embedded.mobileprovision"])))
        let environment = await StoreEnvironment.detect(bundle: bundle, isSandboxAppTransaction: { false })
        XCTAssertEqual(environment, .sandbox)
    }

    func testDetect_sandboxReceipt_isSandbox() async throws {
        let bundle = try XCTUnwrap(SandboxReceiptBundle(url: makeBundle(files: [])))
        let environment = await StoreEnvironment.detect(bundle: bundle, isSandboxAppTransaction: { false })
        XCTAssertEqual(environment, .sandbox)
    }
}

/// TestFlight: the receipt is named `sandboxReceipt`, which a test bundle cannot produce on disk.
private final class SandboxReceiptBundle: Bundle, @unchecked Sendable {
    override var appStoreReceiptURL: URL? { URL(fileURLWithPath: "/receipts/sandboxReceipt") }
}
