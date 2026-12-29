// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "GateFS",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "GateFSContracts", targets: ["GateFSContracts"]),
        .library(name: "GateFSCore", targets: ["GateFSCore"]),
    ],
    targets: [
        .target(name: "GateFSContracts"),
        .target(name: "GateFSCore", dependencies: ["GateFSContracts"]),
        .testTarget(
            name: "GateFSCoreTests",
            dependencies: ["GateFSCore", "GateFSContracts"]
        ),
    ]
)
