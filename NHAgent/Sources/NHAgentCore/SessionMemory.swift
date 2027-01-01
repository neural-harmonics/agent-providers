import AgentProviders
import Foundation
import NHConfiguration
import Swarm

/// One runtime serves one request at a time. An interactive client keeps its
/// session lease between turns so another process cannot clear an open chat.
actor SessionMemory {
    private let library: Library
    private var openChat: (id: String, lease: FileLease)?

    init(_ library: Library) { self.library = library }

    func lease(_ id: String, keepOpen: Bool = false) throws -> FileLease {
        guard UUID(uuidString: id)?.uuidString == id else { throw ProviderFailure("Invalid session ID.") }
        if let chat = openChat, chat.id == id { return chat.lease }
        let lease = try FileLease(library.file(id + ".lock"), wait: false)
        if keepOpen { openChat = (id, lease) }
        return lease
    }

    func open(_ id: String) throws {
        let lock = try lease(id)
        guard try info(id) != nil else { throw ProviderFailure("Session not found on this host.") }
        openChat = (id, lock)
    }

    func list() throws -> [ProviderSessionInfo] {
        let names = try FileManager.default.contentsOfDirectory(atPath: library.root.path)
        return names.compactMap { name -> ProviderSessionInfo? in
            guard name.hasSuffix(".selection") else { return nil }
            let id = String(name.dropLast(".selection".count))
            guard UUID(uuidString: id)?.uuidString == id else { return nil }
            let lock = try? lease(id)
            defer { withExtendedLifetime(lock) {} }
            return try? info(id, busy: lock == nil)
        }.sorted { $0.updated > $1.updated }
    }

    private func fileInfo(_ filename: String) throws -> (size: Int64, date: Date, inode: UInt64)? {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: library.file(filename).path)
        } catch CocoaError.fileReadNoSuchFile { return nil }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
            attributes[.referenceCount] as? Int == 1,
            let size = attributes[.size] as? Int64,
            let date = attributes[.modificationDate] as? Date,
            let inode = attributes[.systemFileNumber] as? UInt64
        else { throw ProviderFailure("Unsafe session file.") }
        return (size, date, inode)
    }

    private func info(_ id: String, busy: Bool = false) throws -> ProviderSessionInfo? {
        guard let pin = try fileInfo(id + ".selection"), pin.size <= 65536 else { return nil }
        let cli = try fileInfo(id + ".cli") != nil
        let snapshot = try fileInfo(id + ".json")
        // Terminal turns have only a model selection, no Swarm history.
        guard cli || snapshot != nil else { return nil }
        let choice = try String(contentsOf: library.file(id + ".selection"), encoding: .utf8)
        let parts = choice.split(separator: "/", maxSplits: 2)
        guard parts.count == 3, let configuration = UUID(uuidString: String(parts[0])),
            let revision = Int(parts[1]) else { return nil }
        let updated = max(pin.date, snapshot?.date ?? .distantPast).timeIntervalSince1970
        return ProviderSessionInfo(id: id, configuration: configuration, revision: revision, model: String(parts[2]),
            updated: Int64(updated * 1000), bytes: snapshot?.size ?? 0, cli: cli, busy: busy,
            version: "\(pin.inode)-\(snapshot?.inode ?? 0)-\(updated.bitPattern)")
    }

    func clear(_ expected: ProviderSessionInfo) throws {
        let id = expected.id
        let lock = try lease(id)
        defer { withExtendedLifetime(lock) {} }
        guard !expected.busy, try info(id) == expected else {
            throw ProviderFailure("Session changed. Preview it again before clearing.")
        }
        let snapshot = library.file(id + ".json")
        if try fileInfo(id + ".json") != nil {
            guard try SessionSnapshot(encoded: Data(contentsOf: snapshot)).sessionId == id else {
                throw ProviderFailure("Session identity mismatch.")
            }
            try FileManager.default.removeItem(at: snapshot)
        }
        if expected.cli { try FileManager.default.removeItem(at: library.file(id + ".cli")) }
        try FileManager.default.removeItem(at: library.file(id + ".selection"))
        if openChat?.id == id { openChat = nil }
        // Keep the empty lock inode stable for concurrent openers.
    }
}
