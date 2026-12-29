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
        .library(name: "GateFSEngine", targets: ["GateFSEngine"]),
        .executable(name: "gatefs-lab", targets: ["gatefs-lab"]),
    ],
    targets: [
        .target(name: "GateFSContracts"),
        .target(name: "GateFSCore", dependencies: ["GateFSContracts"]),
        .target(name: "GateFSStore", dependencies: ["GateFSContracts"]),
        .target(name: "GateFSLocal", dependencies: ["GateFSContracts"]),
        .target(
            name: "GateFSEngine",
            dependencies: ["GateFSContracts", "GateFSCore", "GateFSStore", "GateFSLocal"]
        ),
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
        .executableTarget(
            name: "gatefs-lab",
            dependencies: ["GateFSEngine", "GateFSContracts", "GateFSCore"]
        ),
        .testTarget(
            name: "GateFSEngineTests",
            dependencies: ["GateFSEngine", "GateFSContracts", "GateFSCore", "GateFSLocal"]
        ),
    ]
)
