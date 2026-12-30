// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PaywalloSDK",
    platforms: [
        .iOS(.v16),
        .macOS(.v12)
    ],
    products: [
        .library(
            name: "PaywalloSDK",
            targets: ["PaywalloSDK"]
        )
    ],
    targets: [
        .target(
            name: "PaywalloSDK",
            path: "Sources/PaywalloSDK"
        ),
        // Test-only: swaps the Keychain for a mock before any test runs.
        .target(
            name: "PaywalloTestKeychainGuard",
            path: "Tests/KeychainGuard"
        ),
        .testTarget(
            name: "PaywalloSDKTests",
            dependencies: ["PaywalloSDK", "PaywalloTestKeychainGuard"],
            path: "Tests/PaywalloSDKTests",
            resources: [.copy("Vectors")]
        )
    ]
)
