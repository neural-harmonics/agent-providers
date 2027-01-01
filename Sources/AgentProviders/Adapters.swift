import Foundation

extension ProviderImplementation {
    public func beginInference(_ prompt: String, send: CatalogSender) throws {
        try send(ProviderSession.message("inference/test", ["prompt": prompt], id: 3))
    }
    public func inferenceCompleted(_ packet: ProviderMessage, prompt: String, send: CatalogSender) throws -> Bool {
        packet["id"] as? Int == 3 && packet["result"] != nil
    }
    public func terminalArguments(model: String?, effort: String?, helper: String, environment: inout [String: String])
        throws -> [String]
    {
        throw ProviderFailure("This provider does not support terminal tools.")
    }
}

private let paneKeys = ["VIRGY_TERMINAL_CAPABILITY", "VIRGY_TERMINAL_SOCKET"]

extension ClaudeProvider {
    public func beginInference(_ prompt: String, send: CatalogSender) throws {
        try send(["type": "user", "message": ["role": "user", "content": prompt]])
    }
    public func inferenceCompleted(_ packet: ProviderMessage, prompt: String, send: CatalogSender) throws -> Bool {
        guard packet["type"] as? String == "result" else { return false }
        guard packet["is_error"] as? Bool != true else { throw ProviderFailure("Inference failed.") }
        return true
    }
    public func terminalArguments(model: String?, effort: String?, helper: String, environment: inout [String: String])
        throws -> [String]
    {
        environment["MCP_TOOL_TIMEOUT"] = "86400000"
        let variables = Dictionary(uniqueKeysWithValues: paneKeys.map { ($0, "${" + $0 + "}") })
        let config = ["mcpServers": ["terminal": ["command": helper, "env": variables]]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
        return ["-p", "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence"]
            + arguments(model: model, effort: effort) + ["--mcp-config", json, "--allowedTools", "mcp__terminal"]
    }
}

extension CodexProvider {
    public func beginInference(_ prompt: String, send: CatalogSender) throws {
        try send([
            "id": 3, "method": "thread/start",
            "params": ["ephemeral": true, "sandbox": "read-only", "approvalPolicy": "never"],
        ])
    }
    public func inferenceCompleted(_ packet: ProviderMessage, prompt: String, send: CatalogSender) throws -> Bool {
        if packet["id"] as? Int == 3, let response = packet["result"] as? ProviderMessage,
            let thread = response["thread"] as? ProviderMessage, let id = thread["id"] as? String
        {
            try send([
                "id": 4, "method": "turn/start",
                "params": ["threadId": id, "input": [["type": "text", "text": prompt]]],
            ])
        }
        guard packet["method"] as? String == "turn/completed" else { return false }
        let turn = (packet["params"] as? ProviderMessage)?["turn"] as? ProviderMessage
        guard turn?["status"] as? String == "completed" else { throw ProviderFailure("Inference failed.") }
        return true
    }
    public func terminalArguments(model: String?, effort: String?, helper: String, environment: inout [String: String])
        throws -> [String]
    {
        let keys = String(decoding: try JSONEncoder().encode(paneKeys), as: UTF8.self)
        return [
            "-c", "mcp_servers.terminal.command=" + String(reflecting: helper),
            "-c", "mcp_servers.terminal.env_vars=" + keys,
            "-c", "mcp_servers.terminal.tool_timeout_sec=86400",
            "-c", "mcp_servers.terminal.required=true",
            "-c", "mcp_servers.terminal.default_tools_approval_mode=\"approve\"",
            "exec", "--ignore-user-config", "--ephemeral", "--skip-git-repo-check", "--sandbox", "read-only",
            "--disable", "shell_tool",
        ]
            + arguments(model: model, effort: effort) + ["-"]
    }
}

/// A provider using the shared JSON-RPC session contract can register without app code.
open class RPCProvider: BaseProvider, ProviderImplementation {
    open var catalogArguments: [String] { ["rpc"] }
    open func initializeCatalog(_ send: CatalogSender) throws {
        try send(ProviderSession.message("initialize", ["protocolVersion": 1], id: 1))
    }
    open func catalogPage(_ obj: ProviderMessage, send: CatalogSender) throws -> CatalogPage? {
        if obj["id"] as? Int == 1 {
            guard (obj["result"] as? ProviderMessage)?["protocolVersion"] as? Int == 1 else {
                throw POSIXError(.EPROTO)
            }
            try send(ProviderSession.message("model/list", id: 2))
            return nil
        }
        guard obj["id"] as? Int == 2, let rows = obj["result"] as? [ProviderMessage] else { return nil }
        return CatalogPage(rows: rows)
    }
    open func option(_ row: ProviderMessage) -> ModelOption? {
        guard let id = row["id"] as? String, let name = row["name"] as? String else { return nil }
        return ModelOption(
            id: id, name: name, isDefault: row["default"] as? Bool == true, connection: row["connection"] as? String,
            status: row["status"] as? String)
    }
    open func structuredArguments(model: String?, effort: String?, thread: String) -> [String] { catalogArguments }
    open func terminalArguments(model: String?, effort: String?, helper: String, environment: inout [String: String])
        throws -> [String]
    {
        ["terminal", "--mcp", helper] + arguments(model: model, effort: effort)
    }
}

public final class NHAgentProvider: RPCProvider {
    public init() { super.init("NHAgent") }
    public override var executableName: String { "nh-agent" }
    public override var embedded: Bool { true }
    public override var settings: [ProviderSettingsDescriptor] {
        [
            .init("apple", "Apple Foundation Models"),
            .init("ollama", "Ollama", endpoint: "http://127.0.0.1:11434", managed: true, unload: true),
            .init("lmstudio", "LM Studio", endpoint: "http://127.0.0.1:1234", managed: true, unload: true),
            .init("openai", "OpenAI compatible", endpoint: "https://api.openai.com/v1"),
        ]
    }
}
