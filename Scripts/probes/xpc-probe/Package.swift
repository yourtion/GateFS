// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "gatefs-xpc-probe",
    platforms: [.macOS(.v26)],
    targets: [
        .target(name: "ProbeProtocol"),
        .executableTarget(name: "ProbeServer", dependencies: ["ProbeProtocol"]),
        .executableTarget(name: "ProbeClient", dependencies: ["ProbeProtocol"]),
    ]
)
