import AgentProviders
import XCTest

final class CatalogTests: XCTestCase {
    private func child(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        return process
    }

    private let firstPage = """
    read -r init
    echo '{"id":1,"result":{}}'
    read -r ready
    read -r list
    echo '{"id":2,"result":{"data":[{"model":"a"},{"model":"hidden","hidden":true}],"nextCursor":"next"}}'
    read -r next
    """

    func testPaginationAndProbe() throws {
        let process = child(firstPage + "\n" + """
        echo '{"id":2,"result":{"data":[{"model":"a"},{"model":"b"}]}}'
        read -r thread
        echo '{"id":3,"result":{"thread":{"id":"example"}}}'
        read -r turn
        case "$turn" in *probe*) echo '{"method":"turn/completed","params":{"turn":{"status":"completed"}}}';; esac
        """)
        var cleaned = 0
        let models = try CatalogClient.load(CodexProvider(), process: process, timeout: 2,
                                            inferencePrompt: "probe", cleanup: { cleaned += 1 })
        XCTAssertEqual(models.map(\.id), ["a", "b"])
        XCTAssertEqual(models[0].efforts, [])
        XCTAssertEqual(cleaned, 1)
    }

    func testBrokenResponsesAndRepeatedCursor() {
        for reply in [#"{"id":2,"result":{"data":[],"nextCursor":"next"}}"#,
                      #"{"id":2,"result":{"data":123}}"#, #"{"id":2,"error":{}}"#, "invalid"] {
            let process = child(firstPage + "\necho '\(reply)'\nread -r request")
            XCTAssertThrowsError(try CatalogClient.load(CodexProvider(), process: process, timeout: 0.3))
        }
    }

    func testTimeoutAndMissingExecutable() {
        let missing = Process()
        missing.executableURL = URL(fileURLWithPath: "/missing-\(UUID())")
        XCTAssertThrowsError(try CatalogClient.load(ClaudeProvider(), process: missing))
        let process = child("exec sleep 10")
        XCTAssertThrowsError(try CatalogClient.load(ClaudeProvider(), process: process, timeout: 0.1)) {
            XCTAssertTrue($0.localizedDescription.contains("timed out"))
        }
    }

    func testCancellationDuringRead() async throws {
        let process = child("exec sleep 10")
        let worker = Task.detached { try CatalogClient.load(ClaudeProvider(), process: process, timeout: 2) }
        try await Task.sleep(nanoseconds: 100_000_000)
        worker.cancel()
        do {
            _ = try await worker.value
            XCTFail("Cancelled catalog succeeded")
        } catch is CancellationError {}
    }
}
