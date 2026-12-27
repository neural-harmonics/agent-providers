import Foundation

/// A single invocation bound to the tool server of one pane. Control stays
/// with the caller, which can suspend, resume or terminate the same process.
public struct TerminalRequest {
  private let provider: String
  private let path: String
  private let modelID: String?
  private let effort: String?
  private let prompt: String
  private let binary: URL
  private let terminal: [String: String]
  private let registry: ProviderRegistry

  public init(
    provider: String, executable: String, model: String? = nil, effort: String? = nil,
    prompt: String, helper: URL, environment: [String: String], registry: ProviderRegistry = .shared
  ) {
    self.provider = provider
    path = executable
    modelID = model
    self.effort = effort
    self.prompt = prompt
    binary = helper
    terminal = environment
    self.registry = registry
  }

  public func reply(process: Process, onStart: (() -> Void)? = nil) throws -> Data {
    guard Set(terminal.keys) == ["VIRGY_TERMINAL_SOCKET", "VIRGY_TERMINAL_CAPABILITY"],
      terminal.values.allSatisfy({ !$0.isEmpty }), registry.find(provider) != nil
    else {
      throw POSIXError(.EINVAL)
    }
    guard FileManager.default.isExecutableFile(atPath: binary.path) else {
      throw ProviderFailure("Terminal tools are missing.")
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: dir) }
    process.executableURL = URL(fileURLWithPath: path)
    process.currentDirectoryURL = dir
    switch provider {
    case "Claude":
      process.arguments = [
        "-p", "--tools", "", "--strict-mcp-config", "--setting-sources", "",
        "--no-session-persistence",
      ]
    case "Codex":
      process.arguments = [
        "exec", "--ignore-user-config", "--ephemeral", "--skip-git-repo-check", "--sandbox",
        "read-only", "--disable", "shell_tool", "-",
      ]
    default: throw ProviderFailure("Choose a supported terminal provider.")
    }
    if let implementation = registry.find(provider), modelID != nil || effort != nil {
      var arguments = process.arguments ?? []
      let options = implementation.arguments(model: modelID, effort: effort)
      arguments.insert(
        contentsOf: options, at: provider == "Codex" ? arguments.count - 1 : arguments.count)
      process.arguments = arguments
    }

    var environment = process.environment ?? ProcessInfo.processInfo.environment
    for key in environment.keys where key.hasPrefix("OSA_") || key.hasPrefix("VIRGY_") {
      environment[key] = nil
    }
    environment["PATH"] =
      URL(fileURLWithPath: path).deletingLastPathComponent().path + ":"
      + (environment["PATH"] ?? "/usr/bin:/bin")
    environment.merge(terminal) { _, new in new }
    if provider == "Claude" {
      environment["MCP_TOOL_TIMEOUT"] = "86400000"
      let variables = Dictionary(uniqueKeysWithValues: terminal.keys.map { ($0, "${" + $0 + "}") })
      let config = ["mcpServers": ["terminal": ["command": binary.path, "env": variables]]]
      let json = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
      process.arguments =
        (process.arguments ?? []) + ["--mcp-config", json, "--allowedTools", "mcp__terminal"]
    } else {
      let keys = String(decoding: try JSONEncoder().encode(terminal.keys.sorted()), as: UTF8.self)
      process.arguments =
        [
          "-c", "mcp_servers.terminal.command=" + String(reflecting: binary.path),
          "-c", "mcp_servers.terminal.env_vars=" + keys,
          "-c", "mcp_servers.terminal.tool_timeout_sec=86400",
          "-c", "mcp_servers.terminal.required=true",
          "-c", "mcp_servers.terminal.default_tools_approval_mode=\"approve\"",
        ] + (process.arguments ?? [])
    }
    process.environment = environment
    let input = dir.appendingPathComponent("request")
    try Data(prompt.utf8).write(to: input)
    process.standardInput = try FileHandle(forReadingFrom: input)
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try Task.checkCancellation()
    try process.run()
    onStart?()

    defer { if process.isRunning { process.terminate() } }
    var data = Data()
    let reader = output.fileHandleForReading
    while true {
      try Task.checkCancellation()
      var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
      let count = poll(&descriptor, 1, 100)
      if count < 0 && errno != EINTR { throw POSIXError(.EIO) }
      guard count > 0 else { continue }
      let chunk = reader.availableData
      if chunk.isEmpty { break }
      guard data.count + chunk.count <= 1 << 20 else { throw POSIXError(.EMSGSIZE) }
      data.append(chunk)
    }
    while process.isRunning {
      try Task.checkCancellation()
      Thread.sleep(forTimeInterval: 0.05)
    }
    try Task.checkCancellation()
    guard process.terminationStatus == 0 else {
      throw ProviderFailure("Check \(provider) sign-in and CLI compatibility.")
    }
    return data
  }
}
