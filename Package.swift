// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AgentProviders",
    platforms: [.macOS(.v14)],
    products: [.library(name: "AgentProviders", targets: ["AgentProviders"])],
    targets: [
        .target(name: "AgentProviders"),
        .testTarget(name: "ClientTests", dependencies: ["AgentProviders"])
    ]
)
