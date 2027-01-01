// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AgentProviders",
    platforms: [.macOS(.v14)],
    products: [.library(name: "AgentProviders", targets: ["AgentProviders"]), .executable(name: "agent-provider-test", targets: ["AgentProviderTestCLI"])],
    targets: [
        .target(name: "AgentProviders"),
        .executableTarget(name: "AgentProviderTestCLI", dependencies: ["AgentProviders"]),
        .testTarget(name: "ClientTests", dependencies: ["AgentProviders"])
    ]
)
