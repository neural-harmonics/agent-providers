# Agent Providers

Begin owner-facing explanations with a brief summary and an ASCII diagram. Include a visual mockup for interface work.

## Package boundaries

Keep `AgentProviders` Foundation-only. Maintain the public registration and discovery APIs for local Claude, Codex and custom providers. The caller supplies the process environment and cleanup. The host owns conversations, approvals and execution budgets. Keep UI and terminal runtime dependencies out of this package.

## Verification

Run `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test` here. Use fixture processes for automated tests. Cover public API changes from an external client's perspective in `Tests/ClientTests`. For changes to provider discovery or terminal requests, check affected consumers in Terminal Kit and Virgy. Keep credentials and real provider transcripts out of fixtures and logs.

## Commits and pushes

Check Git status before and after work. Preserve the current branch and unrelated edits. Use Conventional Commits and keep commits local unless a push is explicitly authorized. Read each affected sibling's `AGENTS.md` before editing it. For coordinated commits and pushes, read `../nh-deployment/AGENTS.md` and `../nh-deployment/.agents/skills/nh-project-git/SKILL.md`. Push required Agent Providers changes first and verify the full remote SHA before advancing dependent repositories.
