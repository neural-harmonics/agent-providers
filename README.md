# Agent Providers

Agent Providers will be a Swift package for macOS apps that use locally installed Claude and Codex tools. Virgy and Terminal Kit will share executable discovery, model and reasoning options, provider requests, cancellation and MCP configuration.

The calling app owns its conversations and decides which tools a provider can access. Terminal Kit will handle permissions for each terminal pane, while Virgy will manage project workflows.

This repository currently documents the planned package. The working provider code is still in Virgy.
