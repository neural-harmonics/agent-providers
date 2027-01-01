import AgentProviders
import Foundation
import NHConfiguration

/// One supervisor holds the owner lock and its own child handle. No PID file is trusted.
public struct Lifecycle {
    let config: ProviderConfiguration
    let library: Library
    let prefix: String
    public init(_ c: ProviderConfiguration, _ library: Library) {
        config = c
        self.library = library
        prefix = "engine-\(URL(string:c.endpoint)?.port ?? (c.endpoint.hasPrefix("https") ? 443 : 80))"
    }
    func file(_ suffix: String) -> URL { library.file(prefix + "." + suffix) }
    public static func executable(_ engine: String) -> String? {
        guard ["ollama", "lmstudio"].contains(engine) else { return nil }
        let name = engine == "ollama" ? "ollama" : "lms"
        let paths =
            [
                "/opt/homebrew/bin", "/usr/local/bin", "/Applications/Ollama.app/Contents/Resources",
                NSHomeDirectory() + "/.lmstudio/bin", NSHomeDirectory() + "/.cache/lm-studio/bin",
            ] + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return paths.filter { $0.hasPrefix("/") }.map { $0 + "/" + name }.first(
            where: FileManager.default.isExecutableFile)
    }
    public var managed: Bool {
        guard config.local, let data = try? Data(contentsOf: file("owner")), data == Data(config.endpoint.utf8) else {
            return false
        }
        return (try? FileLease(file("owner.lock"), wait: false)) == nil
    }
    public func lease() throws -> FileLease? {
        guard config.engine != "apple" else { return nil }
        return try FileLease(file("clients"), shared: true, wait: false)
    }
    public func perform(_ action: String, model: String = "") async throws {
        try Library.validate(config)
        guard config.local, ["ollama", "lmstudio"].contains(config.engine) else {
            throw ProviderFailure("External engine.")
        }
        let serial = try FileLease(file("actions"), wait: action == "start")
        defer { withExtendedLifetime(serial) {} }
        if action == "unload" {
            let exclusive = try FileLease(file("clients"), wait: false)
            defer { withExtendedLifetime(exclusive) {} }
            try await EngineConnection(config).unload(model)
            return
        }
        guard ["start", "stop", "restart"].contains(action) else { throw ProviderFailure("Unknown lifecycle action.") }
        if action != "start" {
            guard managed else { throw ProviderFailure("Externally managed engine. No action taken.") }
            let exclusive = try FileLease(file("clients"), wait: false)
            defer { withExtendedLifetime(exclusive) {} }
            try Data().write(to: file("stop"), options: .atomic)
            for _ in 0..<100 where managed { try await Task.sleep(nanoseconds: 100_000_000) }
            guard !managed else { throw ProviderFailure("Engine shutdown not confirmed.") }
            if action == "stop" { return }
        }
        if (try? await EngineConnection(config).models()) != nil { return }
        guard Self.executable(config.engine) != nil,
            let url = URL(string: config.endpoint), url.scheme == "http", url.port != nil,
            ["127.0.0.1", "localhost"].contains(url.host), url.path.isEmpty
        else {
            throw ProviderFailure("Managed start requires an installed service with a local HTTP port.")
        }
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["supervise", config.id.uuidString, String(config.revision)]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        for _ in 0..<(config.timeout * 10) {
            try await Task.sleep(nanoseconds: 100_000_000)
            if managed, (try? await EngineConnection(config).models()) != nil { return }
            if !process.isRunning { break }
        }
        throw ProviderFailure("Could not confirm engine startup.")
    }
    public func supervise() throws {
        try Library.validate(config)
        guard config.local, let port = URL(string: config.endpoint)?.port,
            let binary = Self.executable(config.engine)
        else { throw ProviderFailure("Missing local service.") }
        let owner = try FileLease(file("owner.lock"), wait: false)
        defer { withExtendedLifetime(owner) {} }
        try? FileManager.default.removeItem(at: file("stop"))
        if config.engine == "lmstudio" {
            try superviseStudio(binary: binary, port: port)
            return
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: binary)
        child.arguments = ["serve"]
        child.environment = [
            "HOME": NSHomeDirectory(), "PATH": "/usr/local/bin:/usr/bin:/bin", "OLLAMA_HOST": "127.0.0.1:\(port)",
        ]
        try child.run()
        defer {
            if child.isRunning {
                child.terminate()
                child.waitUntilExit()
            }
            try? FileManager.default.removeItem(at: file("owner"))
        }
        try Data(config.endpoint.utf8).write(to: file("owner"), options: .atomic)
        var idle = 0
        while child.isRunning {
            Thread.sleep(forTimeInterval: 0.25)
            if FileManager.default.fileExists(atPath: file("stop").path) { return }
            if config.idleSeconds > 0 {
                if let free = try? FileLease(file("clients"), wait: false) {
                    idle += 1
                    if idle >= config.idleSeconds * 4 {
                        child.terminate()
                        child.waitUntilExit()
                        withExtendedLifetime(free) {}
                        return
                    }
                } else {
                    idle = 0
                }
            }
        }
    }
}

extension Lifecycle {
    /// The LM Studio CLI starts a service outside its process group. Stop only
    /// while the original listening socket is identifiable on this account.
    private func superviseStudio(binary: String, port: Int) throws {
        let inspector = ["/usr/sbin/lsof", "/usr/bin/lsof", "/sbin/lsof"].first(
            where: FileManager.default.isExecutableFile)
        guard let inspector else { throw ProviderFailure("LM Studio lifecycle requires lsof.") }
        func invoke(_ path: String, _ arguments: [String]) throws -> Data {
            let p = Process()
            let out = Pipe()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = arguments
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            try p.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { if p.isRunning { p.terminate() } }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw ProviderFailure("Service command failed.") }
            return data
        }
        func status() throws -> ProviderMessage {
            let data = try invoke(binary, ["server", "status", "--json"])
            guard let result = try JSONSerialization.jsonObject(with: data) as? ProviderMessage else {
                throw POSIXError(.EPROTO)
            }
            return result
        }
        func listener() -> Data? {
            guard
                let data = try? invoke(
                    inspector, ["-nP", "-a", "-u", String(getuid()), "-iTCP:\(port)", "-sTCP:LISTEN", "-FpfcDin"]),
                let text = String(data: data, encoding: .utf8), text.contains("127.0.0.1:\(port)"),
                text.split(separator: "\n").contains(where: {
                    $0.hasPrefix("D0x") || ($0.hasPrefix("i") && $0.count > 2)
                })
            else { return nil }
            return data
        }
        let service = try FileLease(library.file("studio.lock"), wait: false)
        defer { withExtendedLifetime(service) {} }
        guard try status()["running"] as? Bool == false, listener() == nil else {
            throw ProviderFailure("LM Studio is externally managed.")
        }
        _ = try invoke(binary, ["server", "start", "--port", String(port), "--bind", "127.0.0.1"])
        guard let fingerprint = listener(), try status()["port"] as? Int == port else {
            throw ProviderFailure("Could not establish service ownership.")
        }
        try Data(config.endpoint.utf8).write(to: file("owner"), options: .atomic)
        defer { try? FileManager.default.removeItem(at: file("owner")) }
        var idle = 0
        while listener() == fingerprint {
            Thread.sleep(forTimeInterval: 1)
            let stopping = FileManager.default.fileExists(atPath: file("stop").path)
            let unused = try? FileLease(file("clients"), wait: false)
            idle = unused == nil ? 0 : idle + 1
            if stopping || (config.idleSeconds > 0 && idle >= config.idleSeconds) {
                defer { withExtendedLifetime(unused) {} }
                guard try status()["port"] as? Int == port, listener() == fingerprint else { return }
                _ = try invoke(binary, ["server", "stop"])
                return
            }
        }
    }
}
