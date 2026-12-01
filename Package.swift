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
    name: "swift-database",
    platforms: [
        .macOS(.v26),
        .iOS(.v26),
        .tvOS(.v26),
        .watchOS(.v26),
        .visionOS(.v26),
    ],
    products: [
        .library(name: "SwiftDatabase", targets: ["SwiftDatabase"]),
        .library(name: "SwiftDatabaseCloudKit", targets: ["SwiftDatabaseCloudKit"]),
        .library(name: "SwiftDatabaseCouchDB", targets: ["SwiftDatabaseCouchDB"]),
    ],
    dependencies: [
        // Until swift-versioning #81 (number formats) is tagged, then back to `from:` that tag.
        .package(url: "https://github.com/JonathanStorey/swift-versioning", branch: "claude/schema-number-formats"),
    ],
    targets: [
        .systemLibrary(
            name: "CSQLite",
            pkgConfig: "sqlite3",
            providers: [.apt(["libsqlite3-dev"]), .brew(["sqlite"])]
        ),
        .target(
            name: "SwiftDatabase",
            dependencies: [
                "CSQLite",
                .product(name: "Versioning", package: "swift-versioning"),
            ],
            swiftSettings: swiftSettings
        ),
        // Empty where CloudKit is unavailable, such as on Linux.
        .target(
            name: "SwiftDatabaseCloudKit",
            dependencies: [
                "SwiftDatabase",
                .product(name: "Versioning", package: "swift-versioning"),
            ],
            swiftSettings: swiftSettings
        ),
        .target(
            name: "SwiftDatabaseCouchDB",
            dependencies: [
                "SwiftDatabase",
                .product(name: "Versioning", package: "swift-versioning"),
            ],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SwiftDatabaseCouchDBTests",
            dependencies: [
                "SwiftDatabase",
                "SwiftDatabaseCouchDB",
                .product(name: "Versioning", package: "swift-versioning"),
            ],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SwiftDatabaseCloudKitTests",
            dependencies: [
                "SwiftDatabase",
                "SwiftDatabaseCloudKit",
                .product(name: "Versioning", package: "swift-versioning"),
            ],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SwiftDatabaseTests",
            dependencies: [
                "SwiftDatabase",
                "CSQLite",
                .product(name: "Versioning", package: "swift-versioning"),
            ],
            swiftSettings: swiftSettings
        ),
    ]
)
