# Agent Providers

A Foundation-only macOS 14 Swift package for local Claude and Codex clients. Import `AgentProviders` and use `ProviderRegistry.shared` for the built-ins. To add a provider, subclass `BaseProvider`, conform to `ProviderImplementation` and pass the ordered registry to discovery. See [the external client test](Tests/ClientTests/RegistrationTests.swift).

Use `CatalogClient.load` with a prepared process. The caller supplies its own launch environment, optional inference prompt and remote cleanup callback. `TerminalRequest` runs one bounded reply with the caller's process and the selected pane's socket and capability. The host owns conversations, tool approval and execution budgets.

Run the tests with full Xcode selected.

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

## License

Agent Providers is licensed under the [Apache License, Version 2.0](LICENSE) (`Apache-2.0`). The Claude Code and Codex command-line tools are installed separately and retain their own licenses.
