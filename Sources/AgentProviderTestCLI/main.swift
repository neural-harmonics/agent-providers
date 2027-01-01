import AgentProviders
import Foundation

struct Result: Codable {
    let session: String
    let output: String
    let tools: Int
}

func report(_ value: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting =
        args.contains("--json") ? [.sortedKeys] : [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    print(String(decoding: try encoder.encode(value), as: UTF8.self))
}
let args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--" + name), i + 1 < args.count, !args[i + 1].hasPrefix("--") else { return nil }
    return args[i + 1]
}
func run() throws {
    let registry = ProviderRegistry.shared
    let command = args.first ?? "help"
    if command == "help" || command == "--help" {
        print(
            """
            agent-provider-test providers | engines | connections | models | chat | exec | qualify
              add --connection NAME --engine apple|ollama|lmstudio|openai [--endpoint URL] [--model MODEL]
              edit|duplicate|disable|enable|remove|test|start|restart|stop|unload --connection NAME
              [--remote] [--credential-env NAME] [--on-demand] [--idle SECONDS]
              qualify --task tools --connection NAME [--model MODEL]
              [--provider NAME] [--runtime PATH] [--ssh ALIAS] [--json]
              [--prompt TEXT] [--session UUID] [--workspace PATH] [--mcp PATH] [--approval ask|allow|deny|session]
              sessions | clear (--session UUID | --older-than-days N | --all) [--dry-run] [--yes]

            Conversation memory
              NHAgent saves context on the execution host so you can resume a conversation.
              Archiving in Virgy keeps the transcript and leaves NHAgent memory in place.
              Use sessions to review memory on this host or add --ssh ALIAS for another host.
              Use clear to permanently forget context and free space. App transcripts, terminal
              history, engine settings and credentials stay intact. Preview with --dry-run.
              Bulk cleanup covers idle CLI sessions. Use --yes to confirm in scripts.
              In chat, use /session for the ID, /clear to forget this conversation and revoke
              its grants, /revoke for grants alone or /exit to leave memory available.
            """)
        return
    }
    func locate(_ provider: AgentProvider) -> String? {
        if let path = ProviderDiscovery.locate(provider.id) { return path }
        guard provider.embedded else { return nil }
        let dev = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("NHAgent/.build/debug/" + provider.executableName).path
        return FileManager.default.isExecutableFile(atPath: dev) ? dev : nil
    }
    if command == "providers" {
        if args.contains("--manifest") {
            // A static protocol list for hosts that cannot link Swift. Never include machine paths or credentials.
            try report(registry.all.map { ["id": $0.id, "binary": $0.executableName,
                "driver": $0 is RPCProvider ? "rpc" : $0.id.lowercased()] })
        } else {
            try report(registry.all.map { ["provider": $0.id, "path": locate($0) ?? "unavailable"] })
        }
        return
    }
    guard let adapter = registry.find(option("provider") ?? "NHAgent") else {
        throw ProviderFailure("Unknown provider.")
    }
    let challenge = command == "qualify" && option("task") == "tools"
    guard option("task") == nil || challenge else { throw POSIXError(.EINVAL) }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let file = String(UUID().uuidString.prefix(8)) + ".txt"
    let marker = String(UUID().uuidString.prefix(8))
    if challenge {
        guard adapter is RPCProvider, option("workspace") == nil, option("ssh") == nil,
            option("mcp") == nil, option("session") == nil
        else {
            throw ProviderFailure("The two-step challenge uses a temporary local workspace.")
        }
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    defer { if challenge { try? FileManager.default.removeItem(at: folder) } }
    if challenge { try Data(marker.utf8).write(to: folder.appendingPathComponent(file)) }
    let transport: ProviderTransport
    if let host = option("ssh") {
        guard host.range(of: "^[A-Za-z0-9_][A-Za-z0-9_.@:-]*$", options: .regularExpression) != nil,
            option("mcp") == nil
        else { throw POSIXError(.EINVAL) }
        let binary = option("runtime") ?? adapter.executableName
        guard binary.range(of: "^[a-zA-Z0-9_/][a-zA-Z0-9_./-]*$", options: .regularExpression) != nil else {
            throw POSIXError(.EINVAL)
        }
        transport = ProviderTransport { arguments in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            var remote = "exec " + binary + " " + arguments.joined(separator: " ")
            if let path = option("workspace") {
                guard path.hasPrefix("/") else { throw POSIXError(.EINVAL) }
                remote = "cd '" + path.replacingOccurrences(of: "'", with: "'\\''") + "' && " + remote
            }
            p.arguments =
                (option("ssh-config").map { ["-F", $0] } ?? []) + [
                    "-T", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oClearAllForwardings=yes",
                    "-oForwardAgent=no", "--", host, remote,
                ]
            return (p, {})
        }
    } else {
        guard let path = option("runtime") ?? locate(adapter) else { throw ProviderFailure("Provider not installed.") }
        transport = ProviderTransport { arguments in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = arguments
            if challenge {
                p.currentDirectoryURL = folder
            } else if let workspace = option("workspace") {
                p.currentDirectoryURL = URL(fileURLWithPath: workspace)
            }
            return (p, {})
        }
    }
    guard adapter is RPCProvider else {
        guard ["models", "qualify"].contains(command) else {
            throw ProviderFailure("This adapter supports models and qualify.")
        }
        let (p, cleanup) = try transport.start(adapter.catalogArguments)
        try report(
            CatalogClient.load(
                adapter, process: p, inferencePrompt: command == "qualify" ? "Reply OK." : nil, cleanup: cleanup
            ).map(\.id))
        return
    }
    let interactive = command == "chat" && isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1
        && !args.contains("--json")
    func status(_ text: String) {
        if interactive { FileHandle.standardError.write(Data(text.utf8)) }
    }
    status("Connecting to \(adapter.id)…\n")
    let rpc = try ProviderSession(
        transport: transport, arguments: adapter.catalogArguments + (option("mcp").map { ["--mcp", $0] } ?? []))
    let name = option("connection")
    func selected() throws -> ProviderConfiguration {
        let values = try rpc.list().filter { name == nil || $0.name == name || $0.id.uuidString == name }
        guard values.count == 1 else { throw ProviderFailure("Choose one connection.") }
        return values[0]
    }
    switch command {
    case "sessions", "clear": try sessionCommand(rpc, clear: command == "clear")
    case "connections": try report(rpc.list())
    case "engines":
        let inventory: [EngineInventory] = try rpc.request("engine/discover")
        try report(inventory)
    case "add", "edit", "duplicate", "disable", "enable":
        var c: ProviderConfiguration
        if command == "add" {
            guard let engine = adapter.settings.first(where: { $0.id == option("engine") }), let name else {
                throw POSIXError(.EINVAL)
            }
            c = .init(name: name, provider: adapter.id, engine: engine.id, endpoint: engine.endpoint ?? "")
            if engine.endpoint == nil { c.model = "system" }
            if engine.id == "openai" { c.local = false }
        } else {
            c = try selected()
        }
        if command == "duplicate" { c = c.duplicate() }
        if command == "disable" || command == "enable" { c.enabled = command == "enable" }
        if let key = option("credential-env") {
            c.authentication = "environment"
            c.credentialReference = key
        }
        if let key = option("keychain") {
            c.authentication = "keychain"
            c.credentialReference = key
        }
        if let rev = option("revision").flatMap(Int.init) { c.revision = rev }
        c.model = option("model") ?? c.model
        c.name = option("name") ?? c.name
        c.endpoint = option("endpoint") ?? c.endpoint
        if args.contains("--remote") { c.local = false }
        if args.contains("--on-demand") { c.startOnDemand = true }
        c.idleSeconds = option("idle").flatMap(Int.init) ?? c.idleSeconds
        try report(rpc.save(c))
    case "remove":
        try rpc.remove(selected())
        try report(true)
    case "models", "test":
        let models: [ProviderModel] = try rpc.request(
            "engine/test", ["configuration": try ProviderJSON.object(selected())])
        try report(models)
    case "start", "stop", "restart", "unload":
        let c = try selected()
        let ok: Bool = try rpc.request(
            "engine/" + command, ["configuration": try ProviderJSON.object(c), "model": option("model") ?? c.model])
        try report(ok)
    case "exec", "qualify", "chat":
        if challenge {
            var steps = [String]()
            var params: ProviderMessage = [
                "workspace": true, "client": "cli",
                "prompt":
                    "Use list_files with path . to find the only file. Then use read_file on that filename. Reply with only the contents.",
            ]
            params["connection"] = name
            params["model"] = option("model")
            let result: Result = try rpc.request("session/run", params, timeout: 90) { event in
                guard case .approval(let id, let packet) = event, let p = packet["params"] as? ProviderMessage else {
                    return
                }
                let tool = p["tool_name"] as? String ?? ""
                let path = (p["input"] as? ProviderMessage)?["path"] as? String
                let valid =
                    (steps.isEmpty && tool == "list_files" && [".", "./", ""].contains(path ?? "?"))
                    || (steps == ["list_files"] && tool == "read_file" && (path == file || path == "./" + file))
                if valid { steps.append(tool) }
                try? rpc.notify("approval/respond", ["id": id, "decision": valid ? "allow" : "deny"])
            }
            let passed =
                steps == ["list_files", "read_file"] && result.tools == 2
                && result.output.trimmingCharacters(in: .whitespacesAndNewlines) == marker
            struct Measurement: Encodable {
                let multistep: Bool
                let approved: [String]
                let calls: Int
                let exactAnswer: Bool
            }
            try report(Measurement(multistep: passed, approved: steps, calls: result.tools,
                exactAnswer: result.output.trimmingCharacters(in: .whitespacesAndNewlines) == marker))
            if !passed { throw ProviderFailure("Model did not finish the two-step challenge.") }
            return
        }
        var session = option("session")
        var model = option("model")
        if command == "chat", let session, rpc.installation?.sessionCleanup == true {
            let _: Bool = try rpc.request("session/open", ["session": session])
        }
        if interactive {
            if session == nil {
                let matches = try rpc.list().filter {
                    $0.enabled && (name == nil || $0.name == name || $0.id.uuidString == name)
                }
                guard matches.count == 1 else {
                    let reason = name.map { "No enabled connection named ‘\($0)’ in this library." }
                        ?? "Choose one enabled connection with --connection NAME."
                    throw ProviderFailure(
                        reason + " Run \(CommandLine.arguments[0]) connections and check NH_AGENT_HOME.")
                }
                status("\(adapter.id) · \(matches[0].name)\n")
            }
            status("Type a message and press Enter. /session shows the ID, /clear forgets saved context, /exit quits.\n")
        }
        repeat {
            status("You> ")
            let prompt =
                command == "chat" ? readLine() : option("prompt") ?? (command == "qualify" ? "Reply with OK." : nil)
            guard let prompt else {
                if command == "chat" {
                    status("\n")
                    break
                }
                throw POSIXError(.EINVAL)
            }
            if command == "chat" {
                let line = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                if line == "/exit" || line == "/quit" { break }
                if line == "/session" {
                    if args.contains("--json") { try report(["session": session]) }
                    else { print(session ?? "No saved messages yet.") }
                    continue
                }
                if line == "/clear" {
                    guard interactive else { throw ProviderFailure("Use clear --session UUID for noninteractive cleanup.") }
                    guard let id = session else { status("No saved messages yet.\n"); continue }
                    guard let entry = try rpc.savedSessions().first(where: { $0.id == id }) else {
                        throw ProviderFailure("Session not found on this host.")
                    }
                    guard confirmClear("this chat’s saved history and grants on " + (option("ssh") ?? "this host")) else {
                        status("Cancelled.\n")
                        continue
                    }
                    try rpc.clearSession(entry)
                    session = nil
                    model = entry.selection
                    status("Cleared. The next message starts a new session with the same model.\n")
                    continue
                }
            }
            if prompt == "/revoke" {
                try rpc.notify("approval/revoke")
                status("Session permissions revoked.\n")
                continue
            }
            var params: ProviderMessage = ["prompt": prompt, "workspace": option("workspace") != nil]
            params["session"] = session
            params["resume"] = session != nil
            params["client"] = "cli"
            params["keepOpen"] = command == "chat"
            params["connection"] = session == nil ? name : nil
            params["model"] = session == nil ? model : nil
            status("Waiting for \(adapter.id)…\n")
            let result: Result = try rpc.request("session/run", params, timeout: 86400) { event in
                if case .approval(let id, let packet) = event {
                    var decision = option("approval") ?? "ask"
                    if decision == "ask" {
                        let detail = (try? JSONSerialization.data(withJSONObject: packet["params"] ?? [:])) ?? Data()
                        FileHandle.standardError.write(
                            Data("Approve \(String(decoding:detail,as:UTF8.self)) [allow/session/deny]? ".utf8))
                        decision = readLine() ?? "deny"
                    }
                    try? rpc.notify("approval/respond", ["id": id, "decision": decision])
                }
            }
            session = result.session
            if args.contains("--json") || command == "qualify" {
                try report(result)
            } else {
                status("\(adapter.id)> ")
                print(result.output)
                if interactive { fflush(stdout) }
            }
        } while command == "chat"
    default: throw ProviderFailure("Unknown command. See --help.")
    }
}

#if os(Linux)
    signal(SIGPIPE, SIG_IGN)
#endif
do { try run() } catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
