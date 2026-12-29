// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentMonitor",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "AgentMonitor", targets: ["AgentMonitor"]),
        .executable(name: "agentmon", targets: ["agentmon"]),
        .executable(name: "AgentMonitorWidget", targets: ["AgentMonitorWidget"]),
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
        // What the widget and Shortcuts share with the app.
        .target(name: "AgentMonitorGlance"),
        .executableTarget(name: "AgentMonitor", dependencies: ["AgentMonitorCore", "AgentMonitorGlance"]),
        // Scripts/extras.sh puts this in an app extension, which starts in a function of the system's.
        .executableTarget(
            name: "AgentMonitorWidget", dependencies: ["AgentMonitorGlance"],
            swiftSettings: [.unsafeFlags(["-application-extension"])],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]
        ),
        .executableTarget(name: "agentmon", dependencies: ["AgentMonitorCore"]),
        .testTarget(name: "AgentMonitorCoreTests", dependencies: ["AgentMonitorCore", "AgentMonitorGlance"]),
    ],
    swiftLanguageModes: [.v5]
)
