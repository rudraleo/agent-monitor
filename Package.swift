// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentMonitor",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "AgentMonitor", targets: ["AgentMonitor"]),
        .executable(name: "agentmon", targets: ["agentmon"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        // Readers, storage and sampling. No UI, so it runs headlessly in tests and the CLI.
        .target(
            name: "AgentMonitorCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")]
        ),
        .executableTarget(name: "AgentMonitor", dependencies: ["AgentMonitorCore"]),
        .executableTarget(name: "agentmon", dependencies: ["AgentMonitorCore"]),
        .testTarget(name: "AgentMonitorCoreTests", dependencies: ["AgentMonitorCore"]),
    ],
    swiftLanguageModes: [.v5]
)
