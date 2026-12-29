# Agent Providers

Begin owner-facing explanations with a brief summary and an ASCII diagram. Include a visual mockup for interface work.

## Package boundaries

Keep `AgentProviders` Foundation-only. Maintain the public registration and discovery APIs for local Claude, Codex and custom providers. The caller supplies the process environment and cleanup. The host owns conversations, approvals and execution budgets. Keep UI and terminal runtime dependencies out of this package.

## Verification

Run `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test` here. Use fixture processes for automated tests. Cover public API changes from an external client's perspective in `Tests/ClientTests`. For changes to provider discovery or terminal requests, check affected consumers in Terminal Kit and Virgy. Keep credentials and real provider transcripts out of fixtures and logs.

## Commits and pushes

Read `../nh-deployment/AGENTS.md` and `../nh-deployment/.agents/skills/nh-project-git/SKILL.md` for coordinated development. Check Git status before and after work.

## Required development workflow

1. Check status, branch, remotes and open PRs first. For every new task automatically create a short-lived branch from current `origin/main` before editing. Use `feature/`, `fix/`, `release/`, `refactor/`, `docs/`, `chore/` or `hotfix/` followed by a lowercase slug. Continue an existing branch only for the same task. Preserve unrelated changes and use a separate worktree when needed.
2. Never work, commit or push directly on `main`, including emergency fixes. Never bypass hooks, disable protection or force-push. Keep changes focused and use Conventional Commits. Run the repository checks and review changes for sensitive or unintended content.
3. Keep commits local until the owner requests a push. That request includes publishing the topic branch and opening or updating its PR into `main`. Describe the change, affected repositories, verification evidence, dependency changes and deployment impact. Watch the GitHub Actions checks and report failures or skipped tests.
4. Require the current PR build and tests to pass against up-to-date main, resolve conversations and clear conflicts. Missing, skipped, cancelled, stale or unavailable checks block merging. A push never approves a merge, deployment or release. Only squash merge through GitHub after the owner explicitly approves that PR and revision. Recheck after every change. Preserve branches with outstanding work.
5. Merge dependency PRs first, then update consumers with the actual merged commit IDs. Never pin an unmerged topic in an application PR. Use the hub's `./nh console` Development view or `./nh pr` commands when available. Read affected repositories' instructions before cross-repository work.

Required GitHub check: `NH agent-providers build and test`. Run Swift package tests and build public Caronte with this candidate. Verify private Virgy separately in its dependency-update PR.
