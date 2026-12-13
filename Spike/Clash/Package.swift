// swift-tools-version: 6.0
import PackageDescription

// Each target spells the view side differently; CI builds each on its own and reports which compile.
let package = Package(
    name: "Clash",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [.package(path: "..")],
    targets: [
        .target(name: "Plain", dependencies: [.product(name: "RelationshipSpike", package: "Spike")]),
        .target(name: "Generic", dependencies: [.product(name: "RelationshipSpike", package: "Spike")]),
    ]
)
