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
        .executable(name: "gatefs", targets: ["gatefs"]),
        .executable(name: "GateFSApp", targets: ["GateFSApp"]),
        .library(name: "GateFSIPC", targets: ["GateFSIPC"]),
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
            dependencies: ["GateFSEngine", "GateFSContracts", "GateFSCore", "GateFSIPC"]
        ),
        // Shared local IPC: length-prefixed JSON over a POSIX AF_UNIX socket.
        .target(name: "GateFSIPC", dependencies: ["GateFSContracts"]),
        // Read-only CLI; talks to the app over GateFSIPC.
        .executableTarget(name: "gatefs", dependencies: ["GateFSContracts", "GateFSIPC"]),
        // Menu-bar app: owns the engine and serves the CLI.
        // Resources/ holds the bundle's Info.plist and entitlements; package_app.sh reads them
        // directly, so SwiftPM must not treat them as target sources.
        .executableTarget(
            name: "GateFSApp",
            dependencies: ["GateFSContracts", "GateFSCore", "GateFSEngine", "GateFSIPC", "GateFSLocal"],
            exclude: ["Resources"]
        ),
        .testTarget(
            name: "GateFSEngineTests",
            dependencies: ["GateFSEngine", "GateFSContracts", "GateFSCore", "GateFSLocal"]
        ),
        .testTarget(
            name: "GateFSIPCTests",
            dependencies: ["GateFSIPC", "GateFSContracts"]
        ),
    ]
)
