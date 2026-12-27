// swift-tools-version: 5.10
// VoxtKit: the iOS app's logic (VoxtKit) and screens (VoxtUI), over the Go
// core shared with the macOS app (CVoxtCore: libvoxtcore.a, built by
// ../scripts/build-core.sh). `swift test` on a Mac links build/macos's
// library; the app's project links the iOS ones (../App/project.yml).
import Foundation
import PackageDescription

let macLibraries = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../build/macos").standardized.path

// Experimental local models, off by default: VOXT_LOCAL=1 builds VoxtLocal
// (on-device ASR and 4B clean-up). Without it the package is unchanged.
let local = ProcessInfo.processInfo.environment["VOXT_LOCAL"] == "1"
// Lightweight keyboard/IME-only test mode (skips Go core & Apple-Silicon-only targets):
// `VOXT_IME_ONLY=1 swift test` runs VoxtIMETests + benchmarks on any macOS host in seconds.
let imeOnly = ProcessInfo.processInfo.environment["VOXT_IME_ONLY"] == "1"
let localTargets: [Target] = (!imeOnly && local) ? [
    .target(name: "VoxtLocal", dependencies: ["VoxtKit", "VoxtBridge"]),
] : []

let coreProducts: [Product] = imeOnly ? [
    .library(name: "VoxtDesign", targets: ["VoxtDesign"]),
    .library(name: "VoxtBridge", targets: ["VoxtBridge"]),
    .library(name: "VoxtIME", targets: ["VoxtIME"]),
    .library(name: "VoxtKeyboard", targets: ["VoxtKeyboard"]),
] : [
    .library(name: "VoxtDesign", targets: ["VoxtDesign"]),
    .library(name: "VoxtBridge", targets: ["VoxtBridge"]),
    .library(name: "VoxtKit", targets: ["VoxtKit"]),
    .library(name: "VoxtUI", targets: ["VoxtUI"]),
    .library(name: "VoxtIME", targets: ["VoxtIME"]),
    // The keyboard extension's: no Go core, to stay small.
    .library(name: "VoxtKeyboard", targets: ["VoxtKeyboard"]),
] + (local ? [.library(name: "VoxtLocal", targets: ["VoxtLocal"])] : [])

let coreTargets: [Target] = [
    // Pure SwiftUI design tokens and shared components (no Go core),
    // usable by both the app (VoxtUI) and the keyboard extension (VoxtKeyboard).
    .target(name: "VoxtDesign"),
    .target(
        name: "VoxtBridge",
        linkerSettings: [
            .linkedLibrary("sqlite3"),
        ]
    ),
    .target(name: "VoxtIME", resources: [.process("Resources")]),
    .target(name: "VoxtKeyboard", dependencies: ["VoxtBridge", "VoxtDesign", "VoxtIME"], resources: [.process("Resources")]),
    .testTarget(
        name: "VoxtIMETests",
        dependencies: [
            "VoxtIME",
            "VoxtBridge",
            "VoxtDesign",
            "VoxtKeyboard",
        ]
    ),
] + (imeOnly ? [] : [
    .target(
        name: "CVoxtCore",
        linkerSettings: [
            .linkedLibrary("voxtcore"),
            .linkedLibrary("resolv"),
            .linkedLibrary("sqlite3", .when(platforms: [.iOS])),
            .linkedFramework("CoreFoundation"),
            .linkedFramework("Security"),
            .unsafeFlags(["-L", macLibraries], .when(platforms: [.macOS])),
        ]
    ),
    .target(
        name: "VoxtKit",
        dependencies: [
            "CVoxtCore",
            "VoxtBridge",
            .product(name: "KotoLiveActivityKit", package: "kotocore"),
            .product(name: "KotoSessionKit", package: "kotocore"),
        ],
        linkerSettings: [
            .linkedLibrary("sqlite3"),
        ]
    ),
    .target(
        name: "VoxtUI",
        dependencies: [
            "VoxtKit",
            "VoxtBridge",
            "VoxtDesign",
            .product(name: "KotoLiveActivityKit", package: "kotocore"),
            .product(name: "KotoSessionKit", package: "kotocore"),
        ],
        resources: [.process("Resources")]
    ),
    .testTarget(
        name: "VoxtKitTests",
        dependencies: [
            "VoxtKit",
            "VoxtUI",
            "VoxtBridge",
            "VoxtIME",
            "VoxtKeyboard",
            "VoxtDesign",
            .product(name: "KotoLiveActivityKit", package: "kotocore"),
            .product(name: "KotoSessionKit", package: "kotocore"),
        ] + (local ? ["VoxtLocal"] : [])
    ),
])

let package = Package(
    name: "VoxtKit",
    defaultLocalization: "en",
    // The local models need Core ML state (iOS 18, macOS 15); the default build keeps iOS 17.
    platforms: (!imeOnly && local) ? [.iOS("18.0"), .macOS("15.0")] : [.iOS(.v17), .macOS(.v14)],
    products: coreProducts,
    dependencies: imeOnly ? [] : [
        .package(url: "https://github.com/jt-wang/kotocore.git", exact: "0.7.0"),
    ],
    targets: coreTargets + localTargets
)
