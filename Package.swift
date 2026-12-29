// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "GateFS",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "GateFSContracts", targets: ["GateFSContracts"]),
        .library(name: "GateFSCore", targets: ["GateFSCore"]),
        .library(name: "GateFSStore", targets: ["GateFSStore"]),
        .library(name: "GateFSLocal", targets: ["GateFSLocal"]),
    ],
    targets: [
        .target(name: "GateFSContracts"),
        .target(name: "GateFSCore", dependencies: ["GateFSContracts"]),
        .target(name: "GateFSStore", dependencies: ["GateFSContracts"]),
        .target(name: "GateFSLocal", dependencies: ["GateFSContracts"]),
        .testTarget(
            name: "GateFSCoreTests",
            dependencies: ["GateFSCore", "GateFSContracts"]
        ),
        .testTarget(
            name: "GateFSStoreTests",
            dependencies: ["GateFSStore", "GateFSContracts"]
        ),
        .testTarget(
            name: "GateFSLocalTests",
            dependencies: ["GateFSLocal", "GateFSContracts"]
        ),
    ]
)
