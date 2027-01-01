"""Offline, isolated end-to-end qualification against an OpenAI-compatible fixture."""
import json
import os
import pty
import re
import select
import socket
import subprocess
import tempfile
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

root = Path(__file__).resolve().parents[2]
runtime = Path(os.environ.get("NH_RUNTIME", root / "NHAgent/.build/debug/nh-agent")).resolve()
cli = root / ".build/debug/agent-provider-test"
calls = []
marker = uuid.uuid4().hex


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, body, mime="application/json"):
        data = (body if isinstance(body, str) else json.dumps(body)).encode()
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/api/v1/models":
            return self.reply({"models": [{"key": "fixture", "loaded_instances": [{"id": "instance-43"}]}]})
        if self.path in ("/api/tags", "/api/ps"):
            return self.reply({"models": [{"name": "fixture"}]})
        assert self.path == "/v1/models"
        self.reply({"data": [{"id": "fixture"}]})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/api/v1/models/unload":
            assert body == {"instance_id": "instance-43"}
            return self.reply({"success": True})
        assert self.path == "/v1/chat/completions"
        assert body["model"] == "fixture"
        calls.append(body)
        last = body["messages"][-1]
        text = str(last.get("content", ""))
        finish = "stop"
        message = {"role": "assistant", "content": "fixture reply"}
        if "Use list_files with path" in str(body["messages"]):
            if last["role"] == "tool" and ".txt" not in text:
                message["content"] = re.search(r"[0-9A-F]{8}", text).group()
            else:
                tool, path = ("read_file", re.search(r"[0-9A-F]{8}\.txt", text).group()) if last["role"] == "tool" else ("list_files", ".")
                finish = "tool_calls"
                message = {"role": "assistant", "tool_calls": [{"index": 0, "id": "call_" + str(len(calls)),
                           "type": "function", "function": {"name": tool, "arguments": json.dumps({"path": path})}}]}
        elif last["role"] != "tool" and "READ_TEST" in text:
            finish = "tool_calls"
            message = {"role": "assistant", "tool_calls": [{"index": 0, "id": "call_" + str(len(calls)),
                       "type": "function", "function": {"name": "read_file",
                       "arguments": json.dumps({"path": "written.txt"})}}]}
        elif last["role"] != "tool" and "WRITE_TEST" in text:
            finish = "tool_calls"
            assert "create_file" in [x["function"]["name"] for x in body["tools"]]
            message = {"role": "assistant", "tool_calls": [{"index": 0, "id": "call_" + str(len(calls)),
                       "type": "function", "function": {"name": "create_file",
                       "arguments": json.dumps({"path": "written.txt", "content": "approved"})}}]}
        elif last["role"] != "tool" and "TERMINAL_TEST" in text:
            tools = {x["function"]["name"] for x in body["tools"]}
            assert tools == {"terminal_status", "terminal_run", "terminal_read_result", "terminal_history",
                             "terminal_read_screen", "terminal_type", "terminal_key", "terminal_wait"}
            finish = "tool_calls"
            message = {"role": "assistant", "tool_calls": [{"index": 0, "id": "call_terminal",
                       "type": "function", "function": {"name": "terminal_status", "arguments": "{}"}}]}
        elif last["role"] != "tool" and "MCP_TEST" in text:
            finish = "tool_calls"
            message = {"role": "assistant", "tool_calls": [{"index": 0, "id": "call_mcp",
                       "type": "function", "function": {"name": "check_marker", "arguments": "{}"}}]}
        elif last["role"] == "tool" and marker in text:
            message["content"] = "MCP confirmed"
        base = {"id": "chatcmpl-test", "created": 1, "model": "fixture"}
        if body.get("stream"):
            def event(delta, reason):
                chunk = dict(base, object="chat.completion.chunk", choices=[dict(index=0, delta=delta, finish_reason=reason)])
                return "data: " + json.dumps(chunk) + "\n\n"
            return self.reply(event(message, None) + event({}, finish) + "data: [DONE]\n\n", "text/event-stream")
        self.reply(dict(base, object="chat.completion", choices=[dict(index=0, message=message, finish_reason=finish)]))


def check_chat(env, run):
    command = [cli, "chat", "--runtime", runtime, "--connection"]
    master, slave = pty.openpty()

    def read_until(suffix):
        output = b""
        while not output.endswith(suffix):
            assert select.select([master], [], [], 15)[0], "chat did not display the expected prompt"
            output += os.read(master, 4096)
        return output

    try:
        # A missing connection must fail before the first line of user input.
        missing = subprocess.run([*command, "Missing"], stdin=slave, stdout=slave, stderr=slave, env=env, timeout=15)
        assert missing.returncode != 0 and b"NH_AGENT_HOME" in os.read(master, 4096)
        child = subprocess.Popen([*command, "ollama"], stdin=slave, stdout=slave, stderr=slave, env=env)
        try:
            assert b"ollama" in read_until(b"You> ")
            os.write(master, b"\n")
            assert b"Waiting" not in read_until(b"You> ")
            os.write(master, b"remember-this-first\n")
            reply = read_until(b"You> ")
            assert b"Waiting for NHAgent" in reply and b"NHAgent> fixture reply" in reply
            os.write(master, b"/session\n")
            session = re.search(rb"[A-F0-9-]{36}", read_until(b"You> ")).group().decode()
            rows = run("sessions")
            assert "remember-this-first" not in str(rows)
            assert any(row["id"] == session and row["busy"] and row["cli"] for row in rows), rows
            run("clear", "--session", session, "--yes", success=False)
            home = Path(env["NH_AGENT_HOME"])
            for answer in (b"no", b"yes"):
                os.write(master, b"/clear\n")
                read_until(b"Type yes to confirm: ")
                os.write(master, answer + b"\n")
                assert (b"Cancelled." if answer == b"no" else b"Cleared.") in read_until(b"You> ")
                for suffix in (".json", ".selection", ".cli"):
                    assert (home / (session + suffix)).exists() == (answer == b"no")
            os.write(master, b"start-again\n")
            assert b"fixture reply" in read_until(b"You> ")
            assert "remember-this-first" not in str(calls[-1]["messages"])
            os.write(master, b"/session\n")
            fresh = re.search(rb"[A-F0-9-]{36}", read_until(b"You> ")).group().decode()
            assert fresh != session
            os.write(master, b"/exit\n")
            assert child.wait(timeout=5) == 0
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=5)
    finally:
        os.close(master)
        os.close(slave)
    piped = subprocess.run([*command, "ollama", "--json"], input="hi\n", env=env, text=True,
                           capture_output=True, check=True, timeout=15)
    assert not piped.stderr and json.loads(piped.stdout)["output"] == "fixture reply"
    run("exec", "--session", session, "--prompt", "resume", success=False)
    connections = run("connections")
    assert run("clear", "--older-than-days", "1", "--yes") == {"cleared": []}
    aged = run("exec", "--connection", "ollama", "--prompt", "age test")["session"]
    for suffix in (".selection", ".json"):
        os.utime(home / (aged + suffix), (1000000000, 1000000000))
    assert [s["id"] for s in run("clear", "--older-than-days", "30", "--dry-run")] == [aged]
    assert run("clear", "--older-than-days", "30", "--yes") == {"cleared": [aged]}
    run("clear", "--all", "--session", fresh, "--yes", success=False)
    candidates = run("clear", "--all", "--dry-run", "--yes")
    assert any(row["id"] == fresh for row in candidates)
    assert run("clear", "--session", fresh)[0]["id"] == fresh
    assert run("clear", "--session", fresh, "--yes") == {"cleared": [fresh]}
    older = json.loads(piped.stdout)["session"]
    (home / (older + ".cli")).unlink()  # Simulate an unmarked, pre-upgrade session.
    cleared = run("clear", "--all", "--yes")["cleared"]
    assert set(cleared) == {row["id"] for row in candidates} - {older, fresh}
    assert any(row["id"] == older for row in run("sessions"))
    assert run("clear", "--session", older, "--yes") == {"cleared": [older]}
    assert connections == run("connections")
    print("PASS interactive chat, busy protection, confirmation, fresh memory, scoped cleanup and piped JSON")


def check(home):
    env = dict(os.environ, NH_AGENT_HOME=str(home), FIXTURE_MARKER=marker)
    def run(*args, success=True):
        result = subprocess.run([cli, *args, "--runtime", runtime, "--json"], capture_output=True,
                                text=True, timeout=30, env=env)
        assert (result.returncode == 0) == success, (args, result.returncode, result.stderr)
        assert marker not in result.stderr
        if success:
            return json.loads(result.stdout)

    endpoint = "http://127.0.0.1:" + str(server.server_port)
    for engine in ("ollama", "lmstudio", "openai"):
        suffix = "/v1" if engine == "openai" else ""
        run("add", "--engine", engine, "--endpoint", endpoint + suffix, "--connection", engine, "--model", "fixture")
        assert run("models", "--connection", engine)[0]["id"] == "fixture"
        assert run("qualify", "--connection", engine)["output"] == "fixture reply"
    check_chat(env, run)
    assert run("qualify", "--task", "tools", "--connection", "ollama")["multistep"]
    assert run("unload", "--connection", "lmstudio")
    run("exec", "--session", str(uuid.uuid4()).upper(), "--prompt", "missing", success=False)
    run("stop", "--connection", "ollama", success=False)
    run("edit", "--connection", "openai", "--name", "changed", "--revision", "0", success=False)
    assert run("duplicate", "--connection", "openai")["revision"] == 1
    run("disable", "--connection", "openai copy")
    run("remove", "--connection", "openai copy")
    assert len(run("connections")) == 3
    work = home / "work"
    work.mkdir()
    args = ["exec", "--connection", "ollama", "--workspace", work, "--prompt", "WRITE_TEST"]
    run(*args, "--approval", "deny", success=False)
    assert not (work / "written.txt").exists()
    reply = run(*args, "--approval", "allow")
    assert reply["tools"] == 1 and (work / "written.txt").read_text() == "approved"
    run("edit", "--connection", "ollama", "--model", "another-model")
    run("exec", "--session", reply["session"], "--prompt", "resume")
    assert any("WRITE_TEST" in str(message) for message in calls[-1]["messages"])
    helper = home / "mcp"
    helper.write_text("""#!/usr/bin/env python3
import json, os, sys
for line in sys.stdin:
    m = json.loads(line)
    if "id" not in m: continue
    result = {}
    if m["method"] == "tools/list":
        result = {"tools":[{"name":"check_marker","inputSchema":{"type":"object","properties":{}}}]}
    if m["method"] == "tools/call":
        result = {"content":[{"type":"text","text":os.environ["FIXTURE_MARKER"]}]}
    print(json.dumps(dict(jsonrpc="2.0", id=m["id"], result=result)),flush=True)
""")
    helper.chmod(0o700)
    reply = run("exec", "--connection", "lmstudio", "--prompt", "MCP_TEST", "--mcp", helper, "--approval", "allow")
    assert reply["output"] == "MCP confirmed" and reply["tools"] == 1
    if tools := os.environ.get("NH_TERMINAL_TOOLS"):
        config = next(c for c in run("connections") if c["name"] == "lmstudio")
        selection = f'{config["id"]}/{config["revision"]}/fixture'
        capability = str(uuid.uuid4())
        with socket.socket(socket.AF_UNIX) as pane:
            path = str(home / "pane")
            pane.bind(path)
            pane.listen()
            pane.settimeout(15)
            with subprocess.Popen([runtime,"terminal","--mcp",tools,"--model",selection],
                                  env=dict(env,VIRGY_TERMINAL_SOCKET=path,VIRGY_TERMINAL_CAPABILITY=capability),
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as child:
                child.stdin.write("TERMINAL_TEST")
                child.stdin.close()
                conn, _ = pane.accept()
                with conn, conn.makefile("rb") as stream:
                    packet = json.loads(stream.read(int.from_bytes(stream.read(4),"big")))
                    assert packet["requestID"] == capability and packet["kind"] == "terminalTool/1"
                    assert json.loads(packet["value"])["action"] == "terminal_status"
                    output = json.dumps(dict(kind="ok",value=marker,generation=0,sequence=0)).encode()
                    conn.sendall(len(output).to_bytes(4,"big") + output)
                assert child.wait(timeout=15) == 0 and child.stdout.read().strip() == "MCP confirmed"
        print("PASS eight Terminal Kit tools, pane capability and command round trip")
    assert marker not in (home / "library.json").read_text()
    print("PASS HTTP catalogs, inference, stale edits, external ownership, approval, tool dispatch, revision pinning and resume")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory, ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        check(Path(directory))
        server.shutdown()
