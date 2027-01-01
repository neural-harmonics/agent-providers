import Foundation

public enum ProviderDiscovery {
  public static func locate(
    _ provider: String, home: String = NSHomeDirectory(),
    environment: [String: String] = ProcessInfo.processInfo.environment,
    previousPath: String? = nil, registry: ProviderRegistry = .shared
  ) -> String? {
    candidates(
      provider, home: home, environment: environment, previousPath: previousPath,
      includeVariants: false, registry: registry
    )
    .first {
      $0 == previousPath || URL(fileURLWithPath: $0).lastPathComponent == registry.find(provider)?.executableName
    }
  }

  public static func candidates(
    _ provider: String, home: String = NSHomeDirectory(),
    environment: [String: String] = ProcessInfo.processInfo.environment,
    previousPath: String? = nil, includeVariants: Bool = true, registry: ProviderRegistry = .shared
  ) -> [String] {
    guard let adapter = registry.find(provider) else { return [] }
    let name = adapter.executableName
    let files = FileManager.default
    func executable(_ path: String) -> Bool {
      guard path.hasPrefix("/"), files.isExecutableFile(atPath: path) else { return false }
      return
        (try? URL(fileURLWithPath: path).resolvingSymlinksInPath().resourceValues(forKeys: [
          .isRegularFileKey
        ]).isRegularFile) == true
    }
    var result = [String]()
    func add(_ path: String) {
      if executable(path), !result.contains(path) { result.append(path) }
    }
    if let previousPath { add(previousPath) }
    if adapter.embedded, let directory = Bundle.main.executableURL?.deletingLastPathComponent() {
      add(directory.appendingPathComponent(name).path)
      add(directory.deletingLastPathComponent().appendingPathComponent("MacOS/" + name).path)
    }
    var dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter {
      $0.hasPrefix("/")
    }
    dirs += [
      home + "/bin", home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
      home + "/.npm-global/bin", home + "/.volta/bin", home + "/.bun/bin",
      home + "/Library/pnpm", home + "/.local/share/pnpm", home + "/.claude/local",
    ]
    if let npm = environment["NPM_CONFIG_PREFIX"], npm.hasPrefix("/") { dirs.append(npm + "/bin") }

    // Finder-launched applications often lack version-manager directories in PATH.
    let roots = [
      (environment["NVM_DIR"] ?? home + "/.nvm") + "/versions/node",
      home + "/Library/Application Support/fnm/node-versions",
      home + "/.local/share/fnm/node-versions",
      home + "/.asdf/installs/nodejs", home + "/.local/share/mise/installs/node",
    ]
    for root in roots {
      let versions = (try? files.contentsOfDirectory(atPath: root)) ?? []
      let suffix = root.hasSuffix("/node-versions") ? "/installation/bin/" : "/bin/"
      for version in versions.sorted(by: { $0.localizedStandardCompare($1) == .orderedDescending })
      {
        dirs.append(root + "/" + version + String(suffix.dropLast()))
      }
    }
    for dir in dirs { add(dir + "/" + name) }
    for relative in adapter.bundledExecutables {
      for dir in [home + "/Applications", "/Applications"] { add(dir + "/" + relative) }
    }
    guard includeVariants else { return result }
    for dir in Set(dirs).sorted() {
      for entry in ((try? files.contentsOfDirectory(atPath: dir)) ?? []).sorted() {
        let lower = entry.lowercased()
        let parts = lower.split(whereSeparator: { "-_. ".contains($0) })
        if parts.contains(Substring(name)) || (name == "claude" && lower == "claudecode") {
          add(dir + "/" + entry)
        }
      }
    }
    return result
  }
}
