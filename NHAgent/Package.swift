// swift-tools-version: 6.2
import PackageDescription

let client = Target.Dependency.product(name: "AgentProviders", package: "AgentProviders")
let swarm = Target.Dependency.product(name: "Swarm", package: "Swarm")
let package = Package(
    name: "NHAgent",
    platforms: [.macOS(.v26)],
    products: [.executable(name: "nh-agent", targets: ["NHAgentRuntime"])],
    dependencies: [
        .package(name: "AgentProviders", path: ".."),
        .package(url: "https://github.com/christopherkarani/Swarm.git", exact: "0.6.6", traits: [])
    ],
    targets: [
        .target(name: "NHConfiguration", dependencies: [client]),
        .target(name: "NHInference", dependencies: ["NHConfiguration", client, swarm]),
        .target(name: "NHTools", dependencies: [client, swarm]),
        .target(name: "NHAgentCore", dependencies: ["NHConfiguration", "NHInference", "NHTools", client, swarm]),
        .executableTarget(name: "NHAgentRuntime", dependencies: ["NHAgentCore", client]),
        .testTarget(name: "RuntimeTests", dependencies: ["NHAgentCore", "NHConfiguration", "NHInference", "NHTools", client])
    ], swiftLanguageModes: [.v5]
)
