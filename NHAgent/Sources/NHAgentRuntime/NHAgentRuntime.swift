import AgentProviders
import Foundation
import NHAgentCore

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

private final class Server: @unchecked Sendable {
    let runtime: Runtime
    let queue = DispatchQueue(label: "NHAgent.output")
    var active: Task<Void, Never>?
    var initialized = false
    init(_ runtime: Runtime) { self.runtime = runtime }
    func send(_ packet: ProviderMessage) {
        queue.sync {
            if let bytes = try? JSONSerialization.data(withJSONObject: packet) {
                try? FileHandle.standardOutput.write(contentsOf: bytes + Data([10]))
            }
        }
    }
    func error(_ id: Any, _ message: String, code: Int = -32000) {
        send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }
    func serve() async {
        var submitted = Set<String>()
        while let line = readLine() {
            guard line.utf8.count <= 4_194_304,
                let packet = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? ProviderMessage,
                packet["jsonrpc"] as? String == "2.0", let method = packet["method"] as? String
            else {
                error(NSNull(), "Invalid JSON-RPC request.", code: -32600)
                continue
            }
            let params = packet["params"] as? ProviderMessage ?? [:]
            let id = packet["id"] ?? NSNull()
            guard initialized || method == "initialize" else {
                error(id, "Initialize protocol version 1 first.")
                continue
            }
            if [
                "approval/respond", "approval/revoke", "session/pause", "session/resume", "session/cancel",
                "session/interrupt",
            ].contains(method) {
                if ["session/cancel", "session/interrupt"].contains(method) {
                    queue.sync { active?.cancel() }
                } else {
                    await runtime.permissions.control(method, params)
                }
                if packet["id"] != nil { send(["jsonrpc": "2.0", "id": id, "result": true]) }
                continue
            }
            guard packet["id"] != nil else { continue }
            if queue.sync(execute: { active != nil }) {
                error(id, "Turn in progress.")
                continue
            }
            if method == "session/run" || method == "inference/test" {
                guard let key = (id as? String).map({ "s:" + $0 }) ?? (id as? Int).map({ "n:" + String($0) }),
                    submitted.insert(key).inserted
                else {
                    error(id, "Invalid or repeated turn ID.")
                    continue
                }
                queue.sync { active = Task.detached { [self] in await respond(method, params, id) } }
            } else {
                await respond(method, params, id)
            }
        }
        let task = queue.sync { active }
        task?.cancel()
        await task?.value
    }
    func respond(_ method: String, _ params: ProviderMessage, _ id: Any) async {
        do {
            let value = try await runtime.handle(method, params) { [self] in send($0) }
            if method == "initialize" { initialized = true }
            queue.sync { active = nil }
            send(["jsonrpc": "2.0", "id": id, "result": value])
        } catch {
            queue.sync { active = nil }
            self.error(id, Task.isCancelled ? "Cancelled." : Runtime.failure(error))
        }
    }
}

@main struct Main {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        umask(0o077)
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--version"] {
            print("nh-agent " + Runtime.version)
            return
        }
        do {
            if args.first == "supervise", args.count == 3, let id = UUID(uuidString: args[1]), let rev = Int(args[2]) {
                try Runtime().supervise(id, revision: rev)
                return
            }
            let terminal = args.first == "terminal"
            guard terminal || args.first == "rpc" else { exit(64) }
            var mcp = [String]()
            if let i = args.firstIndex(of: "--mcp"), i + 1 < args.count { mcp.append(args[i + 1]) }
            if let i = args.firstIndex(of: "--mcp-args"), i + 1 < args.count {
                mcp += try JSONDecoder().decode([String].self, from: Data(args[i + 1].utf8))
            }
            let runtime = try Runtime(mcp: mcp, terminal: terminal)
            if terminal {
                guard !mcp.isEmpty else { exit(64) }
                let prompt = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                var params: ProviderMessage = ["prompt": prompt]
                if let i = args.firstIndex(of: "--model"), i + 1 < args.count { params["model"] = args[i + 1] }
                if let i = args.firstIndex(of: "--session"), i + 1 < args.count { params["session"] = args[i + 1] }
                let reply = try await runtime.handle("session/run", params, emit: { _ in }) as? ProviderMessage
                guard let output = reply?["output"] as? String else { exit(1) }
                print(output)
            } else {
                await Server(runtime).serve()
            }
        } catch { exit(1) }
    }
}
