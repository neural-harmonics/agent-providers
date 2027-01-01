import Foundation

public struct ModelOption: Identifiable {
  public let id: String
  public let name: String
  public let efforts: [String]
  public let isDefault: Bool
  public let connection: String?
  public let status: String?

  public init(id: String, name: String, efforts: [String] = [], isDefault: Bool = false, connection: String? = nil, status: String? = nil) {
    self.id = id
    self.name = name
    self.efforts = efforts
    self.isDefault = isDefault
    self.connection = connection
    self.status = status
  }
}

public struct CatalogPage {
  public let rows: [[String: Any]]
  public var cursor: String?

  public init(rows: [[String: Any]], cursor: String? = nil) {
    self.rows = rows
    self.cursor = cursor
  }
}

public typealias CatalogSender = ([String: Any]) throws -> Void

open class BaseProvider {
  public let id: String
  public init(_ id: String) { self.id = id }
  open var executableName: String { id.lowercased() }
  open var embedded: Bool { false }
  open var settings: [ProviderSettingsDescriptor] { [] }
  open var bundledExecutables: [String] { [] }
  open func arguments(model: String?, effort: String?) -> [String] {
    model.map { ["--model", $0] } ?? []
  }
}

public protocol ProviderImplementation: AnyObject {
  func beginInference(_ prompt: String, send: CatalogSender) throws
  func inferenceCompleted(_ packet: ProviderMessage, prompt: String, send: CatalogSender) throws -> Bool
  func terminalArguments(model: String?, effort: String?, helper: String, environment: inout [String:String]) throws -> [String]
  var catalogArguments: [String] { get }
  func initializeCatalog(_ send: CatalogSender) throws
  func catalogPage(_ obj: [String: Any], send: CatalogSender) throws -> CatalogPage?
  func option(_ row: [String: Any]) -> ModelOption?
  func structuredArguments(model: String?, effort: String?, thread: String) -> [String]
}

public typealias AgentProvider = BaseProvider & ProviderImplementation

public final class CodexProvider: BaseProvider, ProviderImplementation {
  public init() { super.init("Codex") }
  public override var bundledExecutables: [String] { ["Codex.app/Contents/Resources/codex"] }
  public let catalogArguments = ["app-server"]
  public func initializeCatalog(_ send: CatalogSender) throws {
    try send([
      "id": 1, "method": "initialize",
      "params": ["clientInfo": ["name": "osx_assistant", "version": "1"]],
    ])
  }
  public func catalogPage(_ obj: [String: Any], send: CatalogSender) throws -> CatalogPage? {
    guard let id = obj["id"] as? Int else { return nil }
    guard id == 1 || id == 2 else { return nil }
    guard let response = obj["result"] as? [String: Any] else { throw POSIXError(.EPROTO) }
    if id == 1 {
      try send(["method": "initialized"])
      try send(["id": 2, "method": "model/list", "params": [:]])
      return nil
    }
    guard let rows = response["data"] as? [[String: Any]] else { throw POSIXError(.EPROTO) }
    let cursor = response["nextCursor"] as? String
    if let cursor, !cursor.isEmpty {
      try send(["id": 2, "method": "model/list", "params": ["cursor": cursor]])
    }
    return CatalogPage(rows: rows, cursor: cursor)
  }
  public func option(_ row: [String: Any]) -> ModelOption? {
    guard let id = row["model"] as? String, !id.isEmpty, row["hidden"] as? Bool != true else {
      return nil
    }
    let levels = row["supportedReasoningEfforts"] as? [[String: Any]] ?? []
    return ModelOption(
      id: id, name: row["displayName"] as? String ?? id,
      efforts: levels.compactMap { $0["reasoningEffort"] as? String },
      isDefault: row["isDefault"] as? Bool == true)
  }
  public override func arguments(model: String?, effort: String?) -> [String] {
    super.arguments(model: model, effort: effort)
      + (effort.map { ["-c", "model_reasoning_effort=" + String(reflecting: $0)] } ?? [])
  }
  public func structuredArguments(model: String?, effort: String?, thread: String) -> [String] {
    catalogArguments
  }
}

public final class ClaudeProvider: BaseProvider, ProviderImplementation {
  public init() { super.init("Claude") }
  public let catalogArguments = [
    "-p", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
    "--no-session-persistence",
  ]
  public func initializeCatalog(_ send: CatalogSender) throws {
    try send([
      "type": "control_request", "request_id": "catalog", "request": ["subtype": "initialize"],
    ])
  }
  public func catalogPage(_ obj: [String: Any], send: CatalogSender) throws -> CatalogPage? {
    guard obj["type"] as? String == "control_response",
      let envelope = obj["response"] as? [String: Any],
      envelope["request_id"] as? String == "catalog"
    else { return nil }
    guard let response = envelope["response"] as? [String: Any],
      let rows = response["models"] as? [[String: Any]]
    else { throw POSIXError(.EPROTO) }
    return CatalogPage(rows: rows)
  }
  public func option(_ row: [String: Any]) -> ModelOption? {
    guard let id = row["value"] as? String, !id.isEmpty else { return nil }
    let levels =
      row["supportsEffort"] as? Bool == false ? [] : row["supportedEffortLevels"] as? [String] ?? []
    return ModelOption(
      id: id == "default" ? "" : id, name: row["displayName"] as? String ?? id, efforts: levels,
      isDefault: id == "default")
  }
  public override func arguments(model: String?, effort: String?) -> [String] {
    super.arguments(model: model, effort: effort) + (effort.map { ["--effort", $0] } ?? [])
  }
  public func structuredArguments(model: String?, effort: String?, thread: String) -> [String] {
    Array(catalogArguments.dropLast()) + [
      "--include-partial-messages", "--permission-prompt-tool", "stdio",
    ] + (thread.isEmpty ? [] : ["--resume", thread]) + arguments(model: model, effort: effort)
  }
}

public struct ProviderRegistry {
  public static let shared = ProviderRegistry(all: [CodexProvider(), ClaudeProvider(), NHAgentProvider()])
  public let all: [AgentProvider]
  public init(all: [AgentProvider]) { self.all = all }
  public var names: [String] { all.map(\.id) }
  public func find(_ id: String) -> AgentProvider? {
    all.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
  }
}
