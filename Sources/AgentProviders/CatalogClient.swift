import Foundation

public struct ProviderFailure: LocalizedError {
  public let message: String
  public var errorDescription: String? { message }
  public init(_ message: String) { self.message = message }
}

public enum CatalogClient {
  /// The host prepares the executable, launch profile and environment.
  /// Cleanup runs once for every successful launch, including on cancellation.
  public static func load(
    _ adapter: AgentProvider, process: Process, timeout: TimeInterval = 60,
    inferencePrompt: String? = nil,
    diagnostic: (Data) -> String = { _ in "Provider stopped before completing the protocol." },
    cleanup: () -> Void = {}
  ) throws -> [ModelOption] {
    let input = Pipe()
    let output = Pipe()
    let diagnostics = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = diagnostics
    try Task.checkCancellation()
    try process.run()
    // A failed child may close stdin before initialization.
    #if os(macOS)
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    #endif
    defer {
      cleanup()
      try? input.fileHandleForWriting.close()
      if process.isRunning { process.terminate() }
    }
    func send(_ object: [String: Any]) throws {
      try input.fileHandleForWriting.write(
        contentsOf: JSONSerialization.data(withJSONObject: object) + Data([10]))
    }
    try adapter.initializeCatalog(send)
    var buffer = Data()
    var result = [ModelOption]()
    var seen = Set<String>()
    var cursors = Set<String>()
    var testing = false
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    var detail = Data()
    var errorsOpen = true
    while ProcessInfo.processInfo.systemUptime < deadline {
      try Task.checkCancellation()
      var descriptors = [
        pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0),
        pollfd(
          fd: errorsOpen ? diagnostics.fileHandleForReading.fileDescriptor : -1,
          events: Int16(POLLIN), revents: 0),
      ]
      let ready = poll(&descriptors, 2, 50)
      if ready < 0 && errno != EINTR { throw POSIXError(.EIO) }
      guard ready > 0 else { continue }
      if descriptors[1].revents != 0 {
        let bytes = diagnostics.fileHandleForReading.availableData
        errorsOpen = !bytes.isEmpty
        detail.append(bytes.prefix(65536 - detail.count))
      }
      guard descriptors[0].revents != 0 else { continue }
      let chunk = output.fileHandleForReading.availableData
      if chunk.isEmpty { throw ProviderFailure(diagnostic(detail)) }
      guard buffer.count + chunk.count < 4_194_304 else { throw POSIXError(.EPROTO) }
      buffer.append(chunk)
      while let end = buffer.firstIndex(of: 10) {
        try Task.checkCancellation()
        let line = Data(buffer[..<end])
        buffer.removeSubrange(...end)
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
          continue
        }
        if obj["error"] != nil { throw ProviderFailure("Protocol request failed.") }
        if testing, let prompt = inferencePrompt {
          if try adapter.inferenceCompleted(obj, prompt: prompt, send: send) { return result }
          continue
        }
        guard let page = try adapter.catalogPage(obj, send: send) else { continue }
        for option in page.rows.compactMap(adapter.option) where seen.insert(option.id).inserted {
          result.append(option)
        }
        guard let cursor = page.cursor, !cursor.isEmpty else {
          guard !result.isEmpty else { throw ProviderFailure("Protocol returned no models.") }
          guard let prompt = inferencePrompt else { return result }
          testing = true
          try adapter.beginInference(prompt, send: send)
          continue
        }
        guard cursors.insert(cursor).inserted else { throw POSIXError(.EPROTO) }
      }
    }
    throw ProviderFailure("Protocol startup timed out.")
  }
}
