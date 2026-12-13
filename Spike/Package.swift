// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RelationshipSpike",
    platforms: [.macOS(.v15), .iOS(.v18)],
    targets: [
        .target(name: "RelationshipSpike"),
        .testTarget(name: "RelationshipSpikeTests", dependencies: ["RelationshipSpike"]),
    ]
)
