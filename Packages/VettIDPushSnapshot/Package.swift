// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VettIDPushSnapshot",
    // macOS so that `swift test` runs the formats, the generation rules and the keeper without a simulator.
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "VettIDPushSnapshot", targets: ["VettIDPushSnapshot"]),
    ],
    targets: [
        // The push snapshot (IOS-PLAN §6.9, 0.1.98): the files the app writes and the notification service extension reads.
        // Foundation, CryptoKit and Security only, so that the extension links it without VettIDVault or VettIDData.
        .target(name: "VettIDPushSnapshot"),
        .testTarget(name: "VettIDPushSnapshotTests", dependencies: ["VettIDPushSnapshot"]),
    ]
)
