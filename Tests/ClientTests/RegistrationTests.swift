import AgentProviders
import XCTest

private final class Fixture: BaseProvider, ProviderImplementation {
    override var bundledExecutables: [String] { ["Fixture.app/Contents/MacOS/fixture"] }
    let catalogArguments = ["list"]
    func initializeCatalog(_ send: CatalogSender) throws { try send(["method": "list"]) }
    func catalogPage(_ obj: [String: Any], send: CatalogSender) throws -> CatalogPage? {
        CatalogPage(rows: [obj])
    }
    func option(_ row: [String: Any]) -> ModelOption? { ModelOption(id: "test", name: "Test") }
    override func arguments(model: String?, effort: String?) -> [String] { [model ?? "auto"] }
    func structuredArguments(model: String?, effort: String?, thread: String) -> [String] {
        ["run"] + arguments(model: model, effort: effort)
    }
}

final class RegistrationTests: XCTestCase {
    func testExternalRegistrationAndPathPriority() throws {
        let registry = ProviderRegistry(all: [Fixture("Fixture"), ClaudeProvider()])
        XCTAssertEqual(registry.names, ["Fixture", "Claude"])
        let provider = try XCTUnwrap(registry.find("fIxTuRe"))
        XCTAssertEqual(provider.structuredArguments(model: nil, effort: nil, thread: ""), ["run", "auto"])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let env = ["PATH": home.path]
        for name in ["fixture", "custom"] {
            try FileManager.default.createSymbolicLink(atPath: home.path + "/" + name, withDestinationPath: "/bin/sh")
        }
        XCTAssertEqual(ProviderDiscovery.locate("Fixture", home: home.path, environment: env,
            previousPath: home.path + "/custom", registry: registry), home.path + "/custom")
        XCTAssertEqual(ProviderDiscovery.locate("Fixture", home: home.path, environment: env,
            previousPath: home.path + "/missing", registry: registry), home.path + "/fixture")
        XCTAssertNil(ProviderDiscovery.locate("Fixture", home: home.path, environment: env))
    }

    func testBuiltIns() throws {
        XCTAssertEqual(ProviderRegistry.shared.names, ["Codex", "Claude", "NHAgent"])
        let claude = ClaudeProvider()
        XCTAssertEqual(claude.option(["value": "default"])?.id, "")
        XCTAssertEqual(claude.option(["value": "default"])?.efforts, [])
        XCTAssertNil(CodexProvider().option(["model": "hidden", "hidden": true]))
        XCTAssertEqual(CodexProvider().structuredArguments(model: "m", effort: "high", thread: "t"), ["app-server"])
        let args = claude.structuredArguments(model: "m", effort: "high", thread: "t")
        XCTAssertTrue(args.contains("--include-partial-messages"))
        XCTAssertEqual(args.suffix(6), ["--resume", "t", "--model", "m", "--effort", "high"])
    }
}
