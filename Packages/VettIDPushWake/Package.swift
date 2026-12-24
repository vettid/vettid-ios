// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VettIDPushWake",
    defaultLocalization: "en",
    // macOS so that `swift test` runs the wake's logic without a simulator.
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "VettIDPushWake", targets: ["VettIDPushWake"]),
    ],
    dependencies: [
        .package(path: "../VettIDCrypto"),
        .package(path: "../VettIDRelay"),
        .package(path: "../VettIDPushSnapshot"),
        .package(path: "../VettIDNotify"),
        .package(path: "../VettIDData"),
        .package(path: "../VettIDVault"),
        .package(path: "../VettIDKeys"),
    ],
    targets: [
        // The notification service extension's work (PUSH-GATEWAY §11.2, IOS-PLAN §6.9): read the push snapshot, collect from the
        // relay without acking, open what was collected in memory, apply the Content rules, and hand over one notification.
        .target(
            name: "VettIDPushWake",
            dependencies: [
                .product(name: "VettIDCrypto", package: "VettIDCrypto"),
                .product(name: "VettIDRelay", package: "VettIDRelay"),
                .product(name: "VettIDPushSnapshot", package: "VettIDPushSnapshot"),
                .product(name: "VettIDNotify", package: "VettIDNotify"),
                .product(name: "VettIDData", package: "VettIDData"),
                .product(name: "VettIDVault", package: "VettIDVault"),
                .product(name: "VettIDKeys", package: "VettIDKeys"),
            ],
            resources: [.process("Resources/Localizable.xcstrings")]
        ),
        .testTarget(
            name: "VettIDPushWakeTests",
            dependencies: [
                "VettIDPushWake",
                .product(name: "VettIDCrypto", package: "VettIDCrypto"),
                .product(name: "VettIDRelay", package: "VettIDRelay"),
                .product(name: "VettIDPushSnapshot", package: "VettIDPushSnapshot"),
                .product(name: "VettIDNotify", package: "VettIDNotify"),
                .product(name: "VettIDData", package: "VettIDData"),
                .product(name: "VettIDVault", package: "VettIDVault"),
            ]
        ),
    ]
)
