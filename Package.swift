// swift-tools-version: 6.3

import CompilerPluginSupport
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
        // The oldest releases with the Swift runtime `isolated deinit` needs. `Mutex` and typed throws need the 18.0
        // releases, as swift-versioning does.
        .macOS("15.4"),
        .iOS("18.4"),
        .tvOS("18.4"),
        .watchOS("11.4"),
        .visionOS("2.4"),
    ],
    products: [
        .library(name: "SwiftDatabase", targets: ["SwiftDatabase"]),
        // Sync scenarios any server can run from its tests, and an in-memory server that passes them.
        .library(name: "SwiftDatabaseTesting", targets: ["SwiftDatabaseTesting"]),
    ],
    dependencies: [
        // Main until the Context is complete, then the next tag.
        .package(url: "https://github.com/JonathanStorey/swift-versioning", branch: "claude/project-thread-dva330"),  // TEMPORARY: versioning PR 102; back to main once it merges
        // The `@Relationship` macro. 603 is Swift 6.3's, the oldest toolchain this package builds with.
        .package(url: "https://github.com/swiftlang/swift-syntax", "603.0.0"..<"605.0.0"),
    ],
    targets: [
        // No `pkgConfig`: on a Mac with Homebrew's sqlite it adds Homebrew's macOS-only library to every build, so an
        // iOS app fails to link. Apple's SDKs ship SQLite, and Linux finds libsqlite3-dev in the default paths.
        .systemLibrary(
            name: "CSQLite",
            providers: [.apt(["libsqlite3-dev"])]
        ),
        .target(
            name: "SwiftDatabase",
            dependencies: [
                "CSQLite",
                "SwiftDatabaseMacros",
                .product(name: "Versioning", package: "swift-versioning"),
            ],
            // How `@References` and `@Reference` work, kept beside their code.
            exclude: ["References.md"],
            swiftSettings: swiftSettings,
            // The module map's `link "sqlite3"` autolinks for SwiftPM, but an Xcode app target can drop it.
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(
            name: "SwiftDatabaseTesting",
            dependencies: ["SwiftDatabase"],
            swiftSettings: swiftSettings
        ),
        .macro(
            name: "SwiftDatabaseMacros",
            dependencies: [
                .product(name: "SwiftDiagnostics", package: "swift-syntax"),
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
            ],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SwiftDatabaseMacrosTests",
            dependencies: [
                "SwiftDatabaseMacros",
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacroExpansion", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacrosGenericTestSupport", package: "swift-syntax"),
            ],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SwiftDatabaseTests",
            dependencies: [
                "SwiftDatabase",
                "SwiftDatabaseTesting",
                "CSQLite",
                .product(name: "Versioning", package: "swift-versioning"),
            ],
            swiftSettings: swiftSettings
        ),
    ]
)
