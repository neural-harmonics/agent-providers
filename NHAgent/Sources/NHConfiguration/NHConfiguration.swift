import AgentProviders
import Foundation

#if canImport(Security)
    import Security
#endif

public final class FileLease {
    private let fd: Int32
    public init(_ url: URL, shared: Bool = false, wait: Bool = true) throws {
        fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ProviderFailure("Cannot open runtime lock.") }
        guard flock(fd, (shared ? LOCK_SH : LOCK_EX) | (wait ? 0 : LOCK_NB)) == 0 else {
            close(fd)
            throw ProviderFailure("Resource is in use.")
        }
    }
    deinit { close(fd) }
}

public struct Library: ProviderConfigurationStore, Sendable {
    public let root: URL
    public init(directory: URL? = nil) throws {
        let override = ProcessInfo.processInfo.environment["NH_AGENT_HOME"].map { URL(fileURLWithPath: $0) }
        root =
            directory ?? override ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".nh-agent")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let info = try FileManager.default.attributesOfItem(atPath: root.path)
        guard info[.type] as? FileAttributeType == .typeDirectory, info[.ownerAccountID] as? UInt32 == getuid(),
            let mode = info[.posixPermissions] as? Int, mode & 0o077 == 0
        else {
            throw ProviderFailure("NHAgent storage requires a private user-owned directory (0700).")
        }
    }
    public func file(_ name: String) -> URL { root.appendingPathComponent(name) }
    private struct Document: Codable {
        var current = [ProviderConfiguration]()
        var archived = [ProviderConfiguration]()
    }
    private func transaction<T>(_ write: Bool = false, _ body: (inout Document) throws -> T) throws -> T {
        let lock = try FileLease(file("library.lock"), shared: !write)
        defer { withExtendedLifetime(lock) {} }
        let url = file("library.json")
        var doc =
            FileManager.default.fileExists(atPath: url.path)
            ? try JSONDecoder().decode(Document.self, from: Data(contentsOf: url)) : Document()
        let result = try body(&doc)
        if write { try JSONEncoder().encode(doc).write(to: url, options: .atomic) }
        return result
    }
    public func list() throws -> [ProviderConfiguration] { try transaction { $0.current } }
    public func pinned(id: UUID, revision: Int) throws -> ProviderConfiguration {
        try transaction { doc in
            guard let value = (doc.current + doc.archived).first(where: { $0.id == id && $0.revision == revision })
            else {
                throw ProviderFailure("Unknown configuration revision.")
            }
            return value
        }
    }
    public func save(_ draft: ProviderConfiguration) throws -> ProviderConfiguration {
        try Self.validate(draft)
        return try transaction(true) { doc in
            if let prior = doc.current.first(where: { $0.id == draft.id }) {
                var retry = draft
                retry.revision = prior.revision
                if prior == retry, draft.revision == prior.revision || draft.revision == prior.revision - 1 {
                    return prior
                }
                guard prior.revision == draft.revision else { throw Self.stale }
                doc.archived.append(prior)
            } else if draft.revision != 0 || doc.archived.contains(where: { $0.id == draft.id }) {
                throw Self.stale
            }
            guard
                !doc.current.contains(where: {
                    $0.id != draft.id && $0.name.caseInsensitiveCompare(draft.name) == .orderedSame
                })
            else { throw ProviderFailure("Choose a unique connection name.") }
            var saved = draft
            saved.revision += 1
            doc.current.removeAll { $0.id == saved.id }
            doc.current.append(saved)
            return saved
        }
    }
    public func remove(_ configuration: ProviderConfiguration) throws {
        try transaction(true) { doc in
            guard
                let index = doc.current.firstIndex(where: {
                    $0.id == configuration.id && $0.revision == configuration.revision
                })
            else { throw Self.stale }
            doc.archived.append(doc.current.remove(at: index))
        }
    }
    private static let stale = ProviderFailure("This connection changed. Reopen the saved revision or save a copy.")
    public static func validate(_ value: ProviderConfiguration) throws {
        guard value.provider == "NHAgent", !value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            value.name.count <= 128, (1...300).contains(value.timeout), (0...86400).contains(value.idleSeconds),
            let descriptor = NHAgentProvider().settings.first(where: { $0.id == value.engine })
        else { throw ProviderFailure("Invalid name, engine, timeout or idle period.") }
        if !value.local || !descriptor.managed {
            guard !value.startOnDemand && value.idleSeconds == 0 else {
                throw ProviderFailure("Only local services support management.")
            }
        }
        if descriptor.endpoint == nil {
            guard value.local, value.endpoint.isEmpty, value.authentication == "none", value.credentialReference.isEmpty
            else { throw ProviderFailure("This engine is system managed.") }
            return
        }
        guard let url = URLComponents(string: value.endpoint), ["http", "https"].contains(url.scheme),
            let host = url.host, !host.isEmpty, url.user == nil, url.password == nil, url.query == nil,
            url.fragment == nil, url.url != nil, (1...65535).contains(url.port ?? 80),
            !value.local || ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased())
        else {
            throw ProviderFailure(
                "Use an HTTP(S) endpoint without credentials, query or fragment. Local connections require loopback.")
        }
        switch value.authentication {
        case "none" where value.credentialReference.isEmpty: break
        case "environment", "keychain":
            guard
                value.credentialReference.range(of: "^[A-Za-z_][A-Za-z0-9_]{0,127}$", options: .regularExpression)
                    != nil,
                !["VIRGY_", "OSA_", "NH_AGENT_"].contains(where: value.credentialReference.hasPrefix)
            else { throw ProviderFailure("Enter a valid credential reference.") }
        default: throw ProviderFailure("Invalid authentication settings.")
        }
    }
}

public enum Credential {
    #if canImport(Security)
        private static func query(_ reference: String) -> [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.neuralharmonics.NHAgent",
                kSecAttrAccount as String: reference,
            ]
        }
        public static func store(_ value: String, reference: String) throws {
            guard !value.isEmpty, !reference.isEmpty else { throw ProviderFailure("Missing credential.") }
            var q = query(reference)
            q[kSecValueData as String] = Data(value.utf8)
            let result = SecItemAdd(q as CFDictionary, nil)
            if result == errSecDuplicateItem {
                var existing = query(reference)
                existing[kSecReturnData as String] = true
                var data: CFTypeRef?
                if SecItemCopyMatching(existing as CFDictionary, &data) == errSecSuccess,
                    data as? Data == Data(value.utf8)
                {
                    return
                }
            }
            guard result == errSecSuccess else {
                throw ProviderFailure("Cannot add Keychain item. Use a new reference.")
            }
        }
    #endif
    public static func resolve(_ c: ProviderConfiguration) throws -> String? {
        if c.authentication == "none" { return nil }
        if c.authentication == "environment", let value = ProcessInfo.processInfo.environment[c.credentialReference],
            !value.isEmpty
        {
            return value
        }
        #if canImport(Security)
            if c.authentication == "keychain" {
                var q = query(c.credentialReference)
                q[kSecReturnData as String] = true
                var result: CFTypeRef?
                if SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
                    let value = String(data: data, encoding: .utf8), !value.isEmpty
                {
                    return value
                }
            }
        #endif
        throw ProviderFailure("Credential unavailable on the execution host.")
    }
}
