# Agent Providers

A Foundation-only Swift client for Claude, Codex and NHAgent. The library supports macOS 14 and newer. The standalone NHAgent runtime requires macOS 26 or a qualified Linux build. Import `AgentProviders` and use `ProviderRegistry.shared` for the built-ins. To add a provider, subclass `BaseProvider`, conform to `ProviderImplementation` and pass the ordered registry to discovery. See [the external client test](Tests/ClientTests/RegistrationTests.swift).

Use `CatalogClient.load` with a prepared process. The caller supplies its own launch environment, optional inference prompt and remote cleanup callback. `TerminalRequest` runs one bounded reply with the caller's process and the selected pane's socket and capability. The host owns conversations, tool approval and execution budgets.

Run the tests with full Xcode selected.

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

## Run NHAgent

The nested [Swift package](NHAgent/Package.swift) pins Swarm 0.6.6. Build it separately with Swift 6.2 or newer. Run these commands from this repository.

```sh
swift build --package-path NHAgent --disable-automatic-resolution
swift run agent-provider-test providers
swift run agent-provider-test engines
swift run agent-provider-test add --engine ollama --connection Studio
swift run agent-provider-test models --connection Studio
swift run agent-provider-test edit --connection Studio --model MODEL_ID
swift run agent-provider-test qualify --connection Studio --json
swift run agent-provider-test qualify --task tools --connection Studio --json
swift run agent-provider-test chat --connection Studio
```

Chat shows `You>` when ready for a message. Press Enter to send, then type `/exit` or press Ctrl-D to quit. The connection name must exist in the current library. If you set `NH_AGENT_HOME` when adding a connection, use that same directory in the shell running chat.

For Apple Foundation Models on an eligible Mac, add the connection once and then start chat.

```sh
swift run agent-provider-test add --engine apple --connection Apple
swift run agent-provider-test chat --connection Apple
```

For the Ollama example, replace `MODEL_ID` with a downloaded model. Use `--runtime PATH` to test a specific executable. Discovery checks the local Apple service, Ollama, LM Studio and saved endpoints. Use `--engine lmstudio` for LM Studio or `--engine openai --endpoint https://example.org/v1` for an OpenAI-compatible API. Use `--remote` for an inference server on another machine.

```sh
swift run agent-provider-test connections
swift run agent-provider-test exec --connection Studio --workspace "$PWD" --prompt "Inspect the Git status"
swift run agent-provider-test models --ssh test-host --runtime /opt/bin/nh-agent --connection Studio
```

The SSH harness expects a trusted alias, verified host key, noninteractive login and an installed runtime. The selected host owns the workspace, credentials and loopback addresses. The client disables forwarding. Use an absolute remote path with `--workspace`.

* The host stores connections, previous revisions, cached inventories and session files under `~/.nh-agent` with private permissions. Set `NH_AGENT_HOME` to an isolated directory for tests. Use `--credential-env NAME` for a host environment reference or `--keychain NAME` for an existing macOS Keychain item. Keep credential values out of arguments.
* Use `duplicate`, `disable`, `enable`, `edit` or `remove` with `--connection`. A successful edit increments the revision. Resume with `--session UUID` to keep the original selection.
* For local managed services, use `--on-demand --idle 300`. Use `start`, `stop`, `restart` and `unload` to test lifecycle operations. Stopping requires ownership and no active client. LM Studio management also needs the local server CLI and a verifiable listening socket.
* Workspace tools require `--workspace`. Shell commands run with the execution account’s full permissions. Review each approval. Type `/revoke` in chat to clear session grants. Reserve `--approval allow` for controlled fixtures. Pass `--mcp PATH` only for an executable you trust.
* Basic qualification checks inference. The two-step challenge creates a private temporary directory and permits only a directory listing and a read of its generated file. It checks the exact answer independently of tool availability. Claude and Codex support the catalog and inference checks.

## Manage conversation memory

Type `/session` in NHAgent chat to see its ID. Type `/clear` and confirm with `yes` to erase this chat’s saved history and revoke its tool grants. The next message starts a new session on the same model. If the connection changed, select its current revision. Use `/exit` to leave the chat available for later.

```sh
.build/debug/agent-provider-test sessions
.build/debug/agent-provider-test clear --session UUID
.build/debug/agent-provider-test clear --older-than-days 30 --dry-run
.build/debug/agent-provider-test clear --all --dry-run
```

Select the same execution host and library used for chat. The list shows IDs, dates, sizes, models and availability without message bodies. Bulk operations skip app sessions, unmarked sessions created before this feature, and sessions in use. Review older sessions individually by ID. Remove `--dry-run` to confirm interactively. Scripts and `--json` only preview unless you supply `--yes`. A changed session requires a new preview.

NHAgent saves context automatically so it can resume a conversation. Archiving in Virgy keeps the transcript and leaves that context on the execution host. To forget a conversation or free up space, open **NHAgent → Manage memory…** in Caronte or Virgy and choose **Forget… → Forget conversation**. This uses the same host library as the CLI. Like `clear`, it permanently removes the selected Swarm snapshot and its model selection. The runtime keeps empty lock files for coordination. Connections, credentials, app transcripts, shell scrollback and files created by tools remain.

## Integrate and verify

For the version 1 newline-delimited JSON-RPC protocol, subclass `RPCProvider` and register the adapter in `ProviderRegistry`. The host supplies a `ProviderTransport`. `ProviderSession` negotiates capabilities, loads settings, and maps streaming, tool and approval events. Send `session/pause`, `session/resume`, `session/interrupt` or `session/cancel` to control a turn. A disconnected client must check the original session before retrying an action. See the [external provider fixture](Tests/ClientTests/SessionTests.swift).

```sh
swift test
swift test --package-path NHAgent --disable-automatic-resolution
python3 -B Tests/Qualification/fixture.py
sh Tests/Qualification/package.sh
```

The last command builds and tests a release candidate under `.build/runtimes/VERSION/PLATFORM` with dependency notices and a SHA-256 manifest. macOS candidates use ad hoc signatures. Linux candidates bundle the Swift standard library and check remaining dynamic dependencies. The script publishes nothing. Run the fixture with `NH_TERMINAL_TOOLS` set to an absolute TerminalTools path for the optional eight-tool pane check. Treat physical SSH hosts, real inference, release signing and foreground app checks as separate qualification steps.

## License

Agent Providers is licensed under the [Apache License, Version 2.0](LICENSE) (`Apache-2.0`). The Claude Code and Codex command-line tools are installed separately and retain their own licenses.
