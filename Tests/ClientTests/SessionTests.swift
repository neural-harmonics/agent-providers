import AgentProviders
import XCTest

final class SessionTests: XCTestCase {
    func testSavedSessionsRequireConfirmationAndOriginalPreview() throws {
        let transport = ProviderTransport { _ in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = ["-u", "-c", """
                import json, sys, uuid
                row = dict(id=str(uuid.uuid4()), configuration=str(uuid.uuid4()).upper(), revision=3,
                           model="org/model", updated=1000, bytes=512, cli=True, busy=False, version="original")
                for line in sys.stdin:
                    m = json.loads(line)
                    if m["method"] == "initialize":
                        result = dict(protocolVersion=1, version="1", capabilities=[], sessionCleanup=True,
                                      host=dict(identity="test", account="user"))
                    elif m["method"] == "session/list":
                        result = [row]
                    else:
                        result = m["method"] == "session/clear" and m["params"] == dict(entry=row, confirmed=True)
                    print(json.dumps(dict(jsonrpc="2.0", id=m["id"], result=result)))
                """]
            return (p, {})
        }
        let session = try ProviderSession(transport: transport)
        let entry = try XCTUnwrap(session.savedSessions().first)
        XCTAssertEqual(entry.selection, "\(entry.configuration.uuidString)/3/org/model")
        XCTAssertEqual(entry.modified, Date(timeIntervalSince1970: 1))
        try session.clearSession(entry)
    }

    func testRegisteredProviderCanConfigureEnumerateAndConverse() throws {
        let adapter = RPCProvider("Example")
        let registry = ProviderRegistry(all: [adapter])
        XCTAssertTrue(registry.find("example") === adapter)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            """
            read -r init
            echo '{"id":1,"result":{"protocolVersion":1}}'
            read -r models
            echo '{"id":2,"result":[{"id":"fixture","connection":"Example","name":"Toy"}]}'
            """,
        ]
        let models = try CatalogClient.load(adapter, process: process, timeout: 2)
        XCTAssertEqual(models.first?.connection, "Example")
        let transport = ProviderTransport { args in
            XCTAssertEqual(args, adapter.catalogArguments)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [
                "-u", "-c",
                """
                import json,sys
                for line in sys.stdin:
                    m=json.loads(line)
                    if m["method"]=="initialize":
                        result={"protocolVersion":1,"version":"1","capabilities":["conversation"],"host":{"identity":"example","account":"user"}}
                    elif m["method"]=="configuration/save":
                        result=m["params"]["configuration"]
                        result["revision"]=1
                    elif m["method"]=="session/run":
                        print(json.dumps({"jsonrpc":"2.0","method":"session/text","params":{"text":"hello"}}))
                        result={"output":"hello"}
                    print(json.dumps({"jsonrpc":"2.0","id":m["id"],"result":result}))
                """,
            ]
            return (p, {})
        }
        let session = try ProviderSession(transport: transport, arguments: adapter.catalogArguments)
        XCTAssertThrowsError(try session.savedSessions())
        let config = try session.save(.init(name: "Example", provider: adapter.id, engine: "test"))
        XCTAssertEqual(config.revision, 1)
        var streamed = ""
        let reply: [String: String] = try session.request("session/run", ["prompt": "hi"], timeout: 3) { event in
            if case .text(let value) = event { streamed += value }
        }
        XCTAssertEqual(reply["output"], "hello")
        XCTAssertEqual(streamed, "hello")
    }
}
