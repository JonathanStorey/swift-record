// swift-tools-version: 6.3

import PackageDescription

// Swift 6 language mode (full data-race checking) is the default for these tools.
// The upcoming features below opt in to what later language modes will require.
let swiftSettings: [SwiftSetting] = [
    // Existential types must be written `any P`.
    .enableUpcomingFeature("ExistentialAny"),
    // Imports are `internal` unless marked `public import`, so dependencies never leak into the public API by accident.
    .enableUpcomingFeature("InternalImportsByDefault"),
    // Members are only visible from modules this file actually imports.
    .enableUpcomingFeature("MemberImportVisibility"),
    // Nonisolated async functions run on the caller's actor instead of hopping to the global executor.
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    // Protocol conformances of actor-isolated types are inferred to be isolated to that actor.
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "swift-record",
    platforms: [
        .macOS(.v26),
        .iOS(.v26),
        .tvOS(.v26),
        .watchOS(.v26),
        .visionOS(.v26),
    ],
    products: [
        .library(name: "SwiftRecords", targets: ["SwiftRecords"]),
    ],
    dependencies: [
        // Until swift-database is tagged, then `from:` that tag. TEMPORARY: the branch of swift-database PR 54, which adds
        // SwiftDatabaseTesting, back to main once it merges.
        .package(url: "https://github.com/JonathanStorey/swift-database", branch: "claude/project-thread-5fyq9x"),
        .package(url: "https://github.com/JonathanStorey/swift-versioning", from: "0.6.0"),
    ],
    targets: [
        .target(
            name: "SwiftRecords",
            dependencies: [
                .product(name: "SwiftDatabase", package: "swift-database"),
                .product(name: "Versioning", package: "swift-versioning"),
            ],
            // A guide to the server's sync scenarios, not a source file.
            exclude: ["Server/README.md"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SwiftRecordsTests",
            dependencies: [
                "SwiftRecords",
                .product(name: "SwiftDatabase", package: "swift-database"),
                .product(name: "SwiftDatabaseTesting", package: "swift-database"),
                .product(name: "Versioning", package: "swift-versioning"),
            ],
            swiftSettings: swiftSettings
        ),
    ]
)
