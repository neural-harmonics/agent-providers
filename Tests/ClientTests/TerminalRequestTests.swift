import AgentProviders
import XCTest

final class TerminalRequestTests: XCTestCase {
    let pane = ["VIRGY_TERMINAL_SOCKET": "/tmp/active", "VIRGY_TERMINAL_CAPABILITY": "private-marker"]

    func testOnlySelectedCapabilityReachesProcess() throws {
        for name in ["Claude", "Codex"] {
            let request = TerminalRequest(provider: name, executable: "/usr/bin/env", model: "test", effort: "high",
                                          prompt: "hi", helper: URL(fileURLWithPath: "/bin/sh"), environment: pane)
            let process = Process()
            process.environment = ["OSA_MAIL_GRANT": "bad", "VIRGY_DESIGN_SESSION": "bad",
                                   "VIRGY_TERMINAL_CAPABILITY": "bad", "OSA_CHAT_SOCKET": "bad"]
            var launched = false
            // env will reject CLI arguments. Inspect the exact launched configuration.
            XCTAssertThrowsError(try request.reply(process: process) { launched = true })
            XCTAssertTrue(launched)
            XCTAssertFalse(process.environment!.values.contains("bad"))
            XCTAssertEqual(process.environment!["VIRGY_TERMINAL_CAPABILITY"], "private-marker")
            XCTAssertFalse(process.arguments!.joined().contains("private-marker"))
            XCTAssertTrue(process.arguments!.contains("test"))
        }
    }

    func testExtraGrantsAreRejectedBeforeLaunch() {
        var env = pane
        env["OSA_MAIL_GRANT"] = "bad"
        let request = TerminalRequest(provider: "Claude", executable: "/bin/true", prompt: "",
                                      helper: URL(fileURLWithPath: "/bin/sh"), environment: env)
        XCTAssertThrowsError(try request.reply(process: Process()))
    }
}
