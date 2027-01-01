import AgentProviders
import Foundation

func confirmClear(_ description: String) -> Bool {
    guard isatty(STDIN_FILENO) == 1, isatty(STDERR_FILENO) == 1 else { return false }
    FileHandle.standardError.write(Data("Permanently clear \(description)? Type yes to confirm: ".utf8))
    return readLine()?.lowercased() == "yes"
}

func sessionCommand(_ rpc: ProviderSession, clear: Bool) throws {
    let json = args.contains("--json")
    let rows = try rpc.savedSessions()
    func show(_ entries: [ProviderSessionInfo]) {
        let formatter = ISO8601DateFormatter()
        for item in entries {
            let source = item.cli ? "CLI" : "app or older"
            print("\(item.id)  \(formatter.string(from: item.modified))  \(item.bytes) B  \(source)  \(item.model)\(item.busy ? "  [in use]" : "")")
        }
    }
    guard clear else {
        if json { try report(rows) }
        else if rows.isEmpty { print("No saved sessions on this host.") }
        else { show(rows) }
        return
    }

    // Reject conflicting or misspelled scopes before any destructive operation.
    var rest = ArraySlice(args.dropFirst())
    var flags = Set<String>()
    while let key = rest.popFirst() {
        guard flags.insert(key).inserted else { throw ProviderFailure("Repeated option: " + key) }
        if ["--session", "--older-than-days", "--runtime", "--ssh", "--ssh-config", "--provider"].contains(key) {
            guard let value = rest.popFirst(), !value.hasPrefix("--") else { throw ProviderFailure("Missing value for " + key) }
        } else if !["--all", "--yes", "--dry-run", "--json"].contains(key) {
            throw ProviderFailure("Unknown cleanup option: " + key)
        }
    }
    guard flags.intersection(["--session", "--older-than-days", "--all"]).count == 1 else {
        throw ProviderFailure("Choose --session UUID, --older-than-days N or --all.")
    }
    let candidates: [ProviderSessionInfo]
    if let text = option("session") {
        guard let id = UUID(uuidString: text), let row = rows.first(where: { $0.id == id.uuidString }) else {
            throw ProviderFailure("Session not found on this host.")
        }
        guard !row.busy else { throw ProviderFailure("Session is in use. Use /clear inside that chat.") }
        candidates = [row]
    } else {
        var cutoff = Date.distantFuture
        if let days = option("older-than-days") {
            guard let n = Int(days), n > 0 else { throw ProviderFailure("Enter a positive number of days.") }
            cutoff = Date().addingTimeInterval(-Double(n) * 86400)
        }
        candidates = rows.filter { $0.cli && !$0.busy && $0.modified < cutoff }
    }
    let target = option("ssh") ?? "this host"
    if !json {
        if option("session") == nil { print("Only idle CLI sessions are eligible. App and older unmarked sessions are excluded.") }
        show(candidates)
        fflush(stdout)
    }
    let preview = flags.contains("--dry-run") || (!flags.contains("--yes") && (json || isatty(STDIN_FILENO) != 1))
    if preview {
        if json { try report(candidates) } else { print("Preview only. No sessions cleared.") }
        return
    }
    if !candidates.isEmpty && !flags.contains("--yes")
        && !confirmClear("\(candidates.count) saved session(s) on \(target)") {
        print("Cancelled.")
        return
    }
    var cleared = [String]()
    for item in candidates {
        do { try rpc.clearSession(item) }
        catch { throw ProviderFailure("Cleared \(cleared.count) sessions. Stopped at \(item.id). \(error.localizedDescription)") }
        cleared.append(item.id)
    }
    if json { try report(["cleared": cleared]) }
    else { print("Cleared \(cleared.count) saved session(s).") }
}
