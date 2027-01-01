import AgentProviders
import Foundation
import Swarm

public typealias Approval = @Sendable (String, ProviderMessage) async throws -> Bool

public struct ToolRegistry {
    public var tools = [FunctionTool]()
    public init(workspace: URL?, mcp: [String], terminal: Bool, approve: @escaping Approval) throws {
        if let workspace, !terminal {
            let root = Workspace(root: workspace)
            for (name, description, fields) in Workspace.definitions {
                let parameters = fields.map { ToolParameter(name: $0, description: $0, type: .string) }
                tools.append(
                    FunctionTool(
                        name: name, description: description, parameters: parameters,
                        executionSemantics: .init(sideEffectLevel: .externalMutation, retryPolicy: .unsafe)
                    ) { args in
                        let input = try args.raw.mapValues { value -> String in
                            guard let s = value.stringValue else { throw POSIXError(.EINVAL) }
                            return s
                        }
                        guard Set(input.keys) == Set(fields), try await approve(name, input) else {
                            throw POSIXError(.EPERM)
                        }
                        try Task.checkCancellation()
                        return .string(try root.call(name, input))
                    })
            }
        }
        if !mcp.isEmpty {
            let client = try MCP(mcp)
            for row in try client.catalog() {
                guard let name = row["name"] as? String, let schema = row["inputSchema"] as? ProviderMessage,
                    !tools.contains(where: { $0.name == name })
                else { continue }
                let info = row["description"] as? String ?? name
                tools.append(
                    FunctionTool(
                        name: name, description: info, parameters: MCP.parameters(schema),
                        executionSemantics: .init(sideEffectLevel: .externalMutation, retryPolicy: .unsafe)
                    ) { args in
                        let input = try ProviderJSON.object(args.raw) as? ProviderMessage ?? [:]
                        // Terminal Kit owns pane grants and passive waits. It authorizes each call at the socket.
                        if !terminal {
                            guard try await approve(name, input) else { throw POSIXError(.EPERM) }
                        }
                        try Task.checkCancellation()
                        let result = try client.request("tools/call", ["name": name, "arguments": input])
                        guard result["isError"] as? Bool != true else { throw POSIXError(.EIO) }
                        let content = result["content"] as? [ProviderMessage] ?? []
                        return .string(content.compactMap { $0["text"] as? String }.joined(separator: "\n"))
                    })
            }
        }
    }
}

public struct Workspace: Sendable {
    let root: URL
    public init(root: URL) { self.root = root.standardizedFileURL.resolvingSymlinksInPath() }
    static let definitions: [(String, String, [String])] = [
        ("list_files", "List a directory relative to the workspace", ["path"]),
        ("read_file", "Read a UTF-8 file", ["path"]),
        ("create_file", "Create a new UTF-8 file", ["path", "content"]),
        ("edit_file", "Replace a unique exact match in a file", ["path", "before", "after"]),
        ("review_patch", "Preview an exact replacement without writing", ["path", "before", "after"]),
        ("apply_patch", "Apply a reviewed exact replacement", ["path", "before", "after"]),
        ("find_files", "Search for a file by name", ["query"]),
        ("search_content", "Find literal text in files", ["query"]),
        ("git_inspect", "Inspect status, log, branch or diff", ["operation"]),
        (
            "shell", "Run a shell command as the execution account in this directory. Commands can access other paths.",
            ["command"]
        ),
    ]
    private func target(_ path: String) throws -> URL {
        guard !path.hasPrefix("/"), !path.contains("\0"), !path.split(separator: "/").contains("..") else {
            throw POSIXError(.EPERM)
        }
        var url = root
        for part in path.split(separator: "/") where part != "." {
            url.appendPathComponent(String(part))
            var info = stat()
            if lstat(url.path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFDIR || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1)
                else { throw POSIXError(.EPERM) }
            } else if errno != ENOENT {
                throw POSIXError(.EPERM)
            }
        }
        return url
    }
    private func read(_ url: URL) throws -> String {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 262144 else {
            throw POSIXError(.EFBIG)
        }
        return try String(contentsOf: url, encoding: .utf8)
    }
    func call(_ name: String, _ args: [String: String]) throws -> String {
        let url = try target(args["path"] ?? ".")
        switch name {
        case "list_files":
            return try FileManager.default.contentsOfDirectory(atPath: url.path).sorted().prefix(500).joined(
                separator: "\n")
        case "read_file": return try read(url)
        case "create_file":
            try Data(args["content"]!.utf8).write(to: url, options: .withoutOverwriting)
            return "Created"
        case "edit_file", "review_patch", "apply_patch":
            let prior = try read(url)
            let before = args["before"]!
            let after = args["after"]!
            guard !before.isEmpty, prior.components(separatedBy: before).count == 2 else { throw POSIXError(.EINVAL) }
            if name == "review_patch" { return "- " + before + "\n+ " + after }
            try prior.replacingOccurrences(of: before, with: after).write(to: url, atomically: true, encoding: .utf8)
            return "Changed"
        case "find_files", "search_content":
            guard
                let entries = FileManager.default.enumerator(
                    at: root, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)
            else { throw POSIXError(.EIO) }
            var hits = [String]()
            for case let file as URL in entries {
                try Task.checkCancellation()
                let path = String(file.path.dropFirst(root.path.count + 1))
                guard let safe = try? target(path) else { continue }
                if name == "find_files"
                    ? path.contains(args["query"]!) : ((try? read(safe))?.contains(args["query"]!) == true)
                {
                    hits.append(path)
                }
                if hits.count == 100 { break }
            }
            return hits.joined(separator: "\n")
        case "git_inspect":
            guard let op = args["operation"], ["status", "log", "branch", "diff"].contains(op) else {
                throw POSIXError(.EPERM)
            }
            return try run(
                "/usr/bin/git",
                ["--no-pager", "-c", "core.fsmonitor=false", op]
                    + (op == "log" ? ["-20", "--oneline"] : op == "diff" ? ["--no-ext-diff", "--no-textconv"] : []))
        case "shell": return try run("/bin/sh", ["-c", args["command"]!])
        default: throw ProviderFailure("Unsupported tool.")
        }
    }
    func run(_ path: String, _ args: [String]) throws -> String {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.currentDirectoryURL = root
        p.arguments = args
        p.environment = [
            "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": NSHomeDirectory(),
            "GIT_TERMINAL_PROMPT": "0",
        ]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        var data = Data()
        while true {
            let bytes = try receive(pipe.fileHandleForReading)
            if bytes.isEmpty { break }
            guard data.count + bytes.count <= 262144 else { throw POSIXError(.EFBIG) }
            data.append(bytes)
        }
        p.waitUntilExit()
        return "Exit \(p.terminationStatus)\n" + String(decoding: data, as: UTF8.self)
    }
}

private func receive(_ reader: FileHandle) throws -> Data {
    while true {
        try Task.checkCancellation()
        var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let n = poll(&fd, 1, 100)
        if n > 0 { return reader.availableData }
        if n < 0 && errno != EINTR { throw POSIXError(.EIO) }
    }
}

private final class MCP: @unchecked Sendable {
    private let p = Process(), input = Pipe(), output = Pipe(), lock = NSLock()
    private var data = Data()
    init(_ command: [String]) throws {
        guard command[0].hasPrefix("/") else { throw POSIXError(.EINVAL) }
        p.executableURL = URL(fileURLWithPath: command[0])
        p.arguments = Array(command.dropFirst())
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        try p.run()
    }
    deinit {
        try? input.fileHandleForWriting.close()
        if p.isRunning { p.terminate() }
    }
    func catalog() throws -> [ProviderMessage] {
        _ = try request(
            "initialize",
            ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "NHAgent", "version": "1"]])
        try send(ProviderSession.message("notifications/initialized"))
        guard let rows = try request("tools/list", [:])["tools"] as? [ProviderMessage] else {
            throw POSIXError(.EPROTO)
        }
        return rows
    }
    func send(_ message: ProviderMessage) throws {
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: message) + Data([10]))
    }
    func request(_ method: String, _ params: ProviderMessage) throws -> ProviderMessage {
        lock.lock()
        defer { lock.unlock() }
        let id = UUID().uuidString
        try send(ProviderSession.message(method, params, id: id))
        while true {
            if let end = data.firstIndex(of: 10) {
                let line = Data(data[..<end])
                data.removeSubrange(...end)
                guard let obj = try JSONSerialization.jsonObject(with: line) as? ProviderMessage else {
                    throw POSIXError(.EPROTO)
                }
                guard obj["id"] as? String == id else { continue }
                guard let result = obj["result"] as? ProviderMessage else { throw POSIXError(.EPROTO) }
                return result
            }
            let bytes = try receive(output.fileHandleForReading)
            guard !bytes.isEmpty, data.count + bytes.count < 4_194_304 else { throw POSIXError(.EIO) }
            data.append(bytes)
        }
    }
    static func parameters(_ schema: ProviderMessage) -> [ToolParameter] {
        let required = schema["required"] as? [String] ?? []
        return (schema["properties"] as? [String: ProviderMessage] ?? [:]).sorted { $0.key < $1.key }.map { key, row in
            let type: ToolParameter.ParameterType
            switch row["type"] as? String {
            case "integer": type = .int
            case "number": type = .double
            case "boolean": type = .bool
            case "array": type = .array(elementType: .any)
            case "object": type = .object(properties: parameters(row))
            default: type = (row["enum"] as? [String]).map { .oneOf($0) } ?? .string
            }
            return ToolParameter(
                name: key, description: row["description"] as? String ?? key, type: type,
                isRequired: required.contains(key))
        }
    }
}
