import Foundation

public struct ProviderExecutionHost: Codable, Hashable, Sendable {
    public let identity: String
    public let account: String
    public init(identity: String = ProcessInfo.processInfo.hostName, account: String = NSUserName()) {
        self.identity = identity
        self.account = account
    }
}

public struct ProviderInstallation: Codable, Sendable {
    public let version: String
    public let protocolVersion: Int
    public let host: ProviderExecutionHost
    public let capabilities: [ProviderCapabilities]
    public let sessionCleanup: Bool?
    public init(version: String, protocolVersion: Int = 1, capabilities: [ProviderCapabilities], sessionCleanup: Bool? = nil) {
        self.version = version
        self.protocolVersion = protocolVersion
        self.host = .init()
        self.capabilities = capabilities
        self.sessionCleanup = sessionCleanup
    }
}

public enum ProviderCapabilities: String, Codable, Sendable {
    case models, configurations, discovery, lifecycle, conversation, approvals, resume, terminal, workspace
}

public struct ProviderSettingsDescriptor: Identifiable, Codable, Sendable {
    public let id: String
    public let name: String
    public let endpoint: String?
    public let managed: Bool
    public let unload: Bool
    public init(_ id: String, _ name: String, endpoint: String? = nil, managed: Bool = false, unload: Bool = false) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.managed = managed
        self.unload = unload
    }
}

public struct ProviderConfiguration: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var revision = 0
    public var name: String
    public var enabled = true
    public var provider: String
    public var engine: String
    public var endpoint: String
    public var local = true
    public var authentication = "none"
    public var credentialReference = ""
    public var model = ""
    public var discover = true
    public var timeout = 15
    public var startOnDemand = false
    public var idleSeconds = 0
    public init(id: UUID = UUID(), name: String, provider: String, engine: String, endpoint: String = "") {
        self.id = id
        self.name = name
        self.provider = provider
        self.engine = engine
        self.endpoint = endpoint
    }
    public func duplicate() -> Self {
        var copy = self
        copy.id = UUID()
        copy.revision = 0
        copy.name += " copy"
        return copy
    }
}

public protocol ProviderConfigurationStore {
    func list() throws -> [ProviderConfiguration]
    func save(_ draft: ProviderConfiguration) throws -> ProviderConfiguration
    func remove(_ configuration: ProviderConfiguration) throws
}

public struct ProviderModel: Identifiable, Codable, Sendable {
    public let id: String
    public let loaded: Bool?
    public let tools: Bool?
    public init(_ id: String, loaded: Bool? = nil, tools: Bool? = nil) {
        self.id = id
        self.loaded = loaded
        self.tools = tools
    }
}

public struct EngineInventory: Codable, Identifiable, Sendable {
    public var id: UUID { configuration.id }
    public var configuration: ProviderConfiguration
    public var status: String
    public var models: [ProviderModel]
    public var managed: Bool
    public init(_ configuration: ProviderConfiguration, status: String, models: [ProviderModel], managed: Bool = false)
    {
        self.configuration = configuration
        self.status = status
        self.models = models
        self.managed = managed
    }
}

public enum ProviderJSON {
    public static func object(_ value: some Encodable) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed)
    }
    public static func decode<T: Decodable>(_ value: Any, as: T.Type = T.self) throws -> T {
        try JSONDecoder().decode(
            T.self, from: JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed))
    }
}

/// Metadata for reviewing saved history. No message text or tool inputs are returned.
public struct ProviderSessionInfo: Codable, Equatable, Sendable {
    public let id: String
    public let configuration: UUID
    public let revision: Int
    public let model: String
    public let updated: Int64 // Unix milliseconds on the execution host
    public let bytes: Int64
    public let cli: Bool
    public let busy: Bool
    public let version: String

    public init(id: String, configuration: UUID, revision: Int, model: String, updated: Int64,
                bytes: Int64, cli: Bool, busy: Bool, version: String) {
        self.id = id
        self.configuration = configuration
        self.revision = revision
        self.model = model
        self.updated = updated
        self.bytes = bytes
        self.cli = cli
        self.busy = busy
        self.version = version
    }

    public var modified: Date { Date(timeIntervalSince1970: Double(updated) / 1000) }
    public var selection: String { "\(configuration.uuidString)/\(revision)/\(model)" }
}
