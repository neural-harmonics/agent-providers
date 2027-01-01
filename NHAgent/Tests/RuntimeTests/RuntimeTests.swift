import AgentProviders
import Foundation
import XCTest

@testable import NHAgentCore
@testable import NHConfiguration
@testable import NHInference
@testable import NHTools

final class RuntimeTests: XCTestCase {
    private func temporary() throws -> Library {
        let library = try Library(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        addTeardownBlock { try? FileManager.default.removeItem(at: library.root) }
        return library
    }
    private var sample: ProviderConfiguration {
        .init(name: "Studio", provider: "NHAgent", engine: "ollama", endpoint: "http://127.0.0.1:11434")
    }

    func testSessionCleanupRequiresSameUnlockedSnapshot() async throws {
        let library = try temporary()
        let memory = SessionMemory(library)
        let other = SessionMemory(library)
        let saved = try library.save(sample)
        let id = UUID().uuidString
        let terminal = UUID().uuidString
        let unsafe = UUID().uuidString
        for key in [id, terminal, unsafe] {
            try "\(saved.id.uuidString)/1/org/model".write(
                to: library.file(key + ".selection"), atomically: true, encoding: .utf8)
        }
        let snapshot = library.file(id + ".json")
        let bytes = Data("""
            {"sessionId":"\(id)","items":[],"exportedAt":"2026-12-31T00:00:00Z","schemaVersion":1}
            """.utf8)
        try bytes.write(to: snapshot)
        try FileManager.default.createSymbolicLink(at: library.file(unsafe + ".json"), withDestinationURL: snapshot)
        let entries = try await memory.list()
        XCTAssertEqual(entries.map(\.id), [id])
        let preview = try XCTUnwrap(entries.first)
        XCTAssertEqual(preview.model, "org/model")
        XCTAssertFalse(preview.cli)
        try await other.open(id)
        let busy = try await memory.list()
        XCTAssertTrue(try XCTUnwrap(busy.first).busy)
        do {
            try await memory.clear(preview)
            XCTFail("Another client owns this chat")
        } catch is ProviderFailure {}
        try bytes.write(to: snapshot, options: .atomic)
        do {
            try await other.clear(preview)
            XCTFail("An older preview must not clear a replacement snapshot")
        } catch is ProviderFailure {}
        let updated = try await other.list()
        try await other.clear(XCTUnwrap(updated.first))
        let remaining = try await memory.list()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.file(terminal + ".selection").path))
        XCTAssertEqual(try library.list(), [saved])
    }

    func testOptimisticRevisionAndHostIsolation() throws {
        let a = try temporary()
        let b = try temporary()
        let original = try a.save(sample)
        let remote = try b.save(sample)
        XCTAssertNotEqual(original.id, remote.id)
        var draft = original
        draft.model = "one"
        let saved = try a.save(draft)
        XCTAssertEqual(try a.save(draft), saved)
        draft.model = "two"
        XCTAssertThrowsError(try a.save(draft))
        XCTAssertThrowsError(try a.remove(original))
        XCTAssertEqual(try Library(directory: a.root).list(), [saved])
        XCTAssertEqual(try b.list(), [remote])
        try a.remove(saved)
        XCTAssertEqual(try a.pinned(id: original.id, revision: 1), original)
        XCTAssertThrowsError(try a.save(original))
    }

    func testInvalidDraftNeverReplacesSavedCopy() throws {
        let library = try temporary()
        let saved = try library.save(sample)
        for invalid in ["https://name:token@localhost", "http://localhost?key=test", "http://server", "file:///tmp"] {
            var draft = saved
            draft.endpoint = invalid
            XCTAssertThrowsError(try library.save(draft))
            XCTAssertEqual(try library.list(), [saved])
        }
    }

    func testConcurrentReadersPreventTermination() throws {
        let library = try temporary()
        let lifecycle = Lifecycle(sample, library)
        var one = try lifecycle.lease()
        let two = try lifecycle.lease()
        XCTAssertNotNil(one)
        XCTAssertThrowsError(try FileLease(lifecycle.file("clients"), wait: false))
        one = nil
        XCTAssertThrowsError(try FileLease(lifecycle.file("clients"), wait: false))
        withExtendedLifetime(two) {}
        XCTAssertFalse(lifecycle.managed)
    }

    func testWorkspaceRejectsSymlinksAndTraversal() throws {
        let library = try temporary()
        let root = library.file("workspace")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let workspace = Workspace(root: root)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape"), withDestinationURL: library.root)
        for path in ["../outside", "/outside", "escape/outside"] {
            XCTAssertThrowsError(try workspace.call("create_file", ["path": path, "content": "invalid"]))
        }
        _ = try workspace.call("create_file", ["path": "test", "content": "first"])
        XCTAssertThrowsError(try workspace.call("create_file", ["path": "test", "content": "second"]))
        let patch = ["path": "test", "before": "first", "after": "changed"]
        _ = try workspace.call("review_patch", patch)
        XCTAssertEqual(try workspace.call("read_file", ["path": "test"]), "first")
        _ = try workspace.call("apply_patch", patch)
        XCTAssertThrowsError(try workspace.call("apply_patch", patch))
    }

    func testRevocationAndInterruption() async throws {
        let permissions = Permissions()
        await permissions.begin("session")
        let first = try await permissions.ask("read", ["path": "a"]) { packet in
            let params = packet["params"] as! ProviderMessage
            Task { await permissions.control("approval/respond", ["id": params["id"]!, "decision": "session"]) }
        }
        XCTAssertTrue(first)
        let granted = try await permissions.ask("read", ["path": "a"]) { _ in XCTFail("Grant lost") }
        XCTAssertTrue(granted)
        await permissions.control("approval/revoke", [:])
        let pending = expectation(description: "approval requested again")
        let task = Task { try await permissions.ask("read", ["path": "a"]) { _ in pending.fulfill() } }
        await fulfillment(of: [pending], timeout: 2)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled approval succeeded")
        } catch is CancellationError {}
    }
}
