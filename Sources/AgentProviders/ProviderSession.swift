import Foundation

public typealias ProviderMessage = [String: Any]

/// Transports supply an unstarted child. The caller retains control of SSH validation and teardown.
public struct ProviderTransport {
    public let start: ([String]) throws -> (Process, () -> Void)
    public init(_ start: @escaping ([String]) throws -> (Process, () -> Void)) { self.start = start }
    public init(executable: String) {
        self.init { arguments in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            return (process, {})
        }
    }
}

public enum ProviderEvent {
    case started(String)
    case text(String)
    case approval(String, ProviderMessage)
    case tool(String, String, String)
    case completed(String)
    case failure(String)
}

/// Line-delimited JSON-RPC. Only one caller may read a session at a time.
public final class ProviderSession: ProviderConfigurationStore {
    let process: Process
    private let cleanup: () -> Void
    private let input = Pipe(), output = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    public private(set) var installation: ProviderInstallation?
    public init(transport: ProviderTransport, arguments: [String] = ["rpc"]) throws {
        (process, cleanup) = try transport.start(arguments)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        #if os(macOS)
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif
        let info: ProviderInstallation = try request("initialize", ["protocolVersion": 1], timeout: 30)
        guard info.protocolVersion == 1 else { throw ProviderFailure("Unsupported runtime protocol.") }
        installation = info
    }
    deinit {
        try? input.fileHandleForWriting.close()
        cleanup()
        if process.isRunning { process.terminate() }
    }

    public static func message(_ method: String, _ params: ProviderMessage = [:], id: Any? = nil) -> ProviderMessage {
        var result: ProviderMessage = ["jsonrpc": "2.0", "method": method, "params": params]
        result["id"] = id
        return result
    }

    public func notify(_ method: String, _ params: ProviderMessage = [:]) throws {
        try write(Self.message(method, params))
    }
    private func write(_ object: ProviderMessage) throws {
        lock.lock()
        defer { lock.unlock() }
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: object) + Data([10]))
    }

    public func request<T: Decodable>(
        _ method: String, _ params: ProviderMessage = [:],
        timeout: TimeInterval = 60, event: (ProviderEvent) -> Void = { _ in }
    ) throws -> T {
        let id = UUID().uuidString
        try Task.checkCancellation()
        try write(Self.message(method, params, id: id))
        var received = false
        defer {
            if !received && (method == "session/run" || method == "inference/test") { try? notify("session/cancel") }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let reader = output.fileHandleForReading
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            if let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<end])
                buffer.removeSubrange(...end)
                guard let packet = try JSONSerialization.jsonObject(with: line) as? ProviderMessage,
                    packet["jsonrpc"] as? String == "2.0"
                else { throw POSIXError(.EPROTO) }
                if packet["id"] as? String == id {
                    received = true
                    if let error = packet["error"] as? ProviderMessage {
                        throw ProviderFailure(error["message"] as? String ?? "Runtime request failed.")
                    }
                    guard let value = packet["result"] else { throw POSIXError(.EPROTO) }
                    return try ProviderJSON.decode(value)
                }
                if let value = Self.event(packet) { event(value) }
                continue
            }
            var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready < 0 && errno != EINTR { throw POSIXError(.EIO) }
            guard ready > 0 else { continue }
            let chunk = reader.availableData
            guard !chunk.isEmpty else {
                throw ProviderFailure("Provider disconnected. Check the last action before retrying.")
            }
            guard buffer.count + chunk.count <= 8 << 20 else { throw POSIXError(.EMSGSIZE) }
            buffer.append(chunk)
        }
        throw ProviderFailure("Provider timed out.")
    }

    public static func event(_ packet: ProviderMessage) -> ProviderEvent? {
        let p = packet["params"] as? ProviderMessage ?? [:]
        if let error = packet["error"] as? ProviderMessage {
            return .failure(error["message"] as? String ?? "Request failed.")
        }
        switch packet["method"] as? String {
        case "session/started": return .started(p["session"] as? String ?? "")
        case "session/text": return .text(p["text"] as? String ?? "")
        case "approval/request": return .approval(p["id"] as? String ?? "", packet)
        case "tool/event":
            return .tool(p["id"] as? String ?? "", p["name"] as? String ?? "", p["state"] as? String ?? "")
        default:
            if let result = packet["result"] as? ProviderMessage, let output = result["output"] as? String {
                return .completed(output)
            }
            return nil
        }
    }
    public func savedSessions() throws -> [ProviderSessionInfo] {
        guard installation?.sessionCleanup == true else { throw ProviderFailure("Update NHAgent to manage saved sessions.") }
        return try request("session/list")
    }
    public func clearSession(_ entry: ProviderSessionInfo) throws {
        guard !entry.busy else { throw ProviderFailure("Session is in use.") }
        let cleared: Bool = try request("session/clear", ["entry": try ProviderJSON.object(entry), "confirmed": true])
        guard cleared else { throw ProviderFailure("Session was not cleared.") }
    }
    public func list() throws -> [ProviderConfiguration] { try request("configuration/list") }
    public func save(_ draft: ProviderConfiguration) throws -> ProviderConfiguration {
        try request("configuration/save", ["configuration": try ProviderJSON.object(draft)])
    }
    public func remove(_ configuration: ProviderConfiguration) throws {
        let _: Bool = try request("configuration/remove", ["configuration": try ProviderJSON.object(configuration)])
    }
}
