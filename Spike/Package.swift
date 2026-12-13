// swift-tools-version: 6.0
import CompilerPluginSupport
import PackageDescription

let package = Package(
    name: "RelationshipSpike",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "RelationshipSpike", targets: ["RelationshipSpike"])],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax", "603.0.0"..<"605.0.0"),
        .package(url: "https://github.com/JonathanStorey/swift-versioning", branch: "main"),
    ],
    targets: [
        .macro(name: "RelationshipSpikeMacros", dependencies: [
            .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
            .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
        ]),
        .target(name: "RelationshipSpike", dependencies: [
            "RelationshipSpikeMacros",
            .product(name: "Versioning", package: "swift-versioning"),
        ]),
        .testTarget(name: "RelationshipSpikeTests", dependencies: [
            "RelationshipSpike",
            .product(name: "Versioning", package: "swift-versioning"),
        ]),
    ]
)
