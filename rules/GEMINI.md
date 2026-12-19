# Global Agent Guardrails (`ubuntu-agent-sandbox`)

These baseline rules are injected into `/home/agent/.gemini/GEMINI.md` on every freshly provisioned sandbox VM.

## 1. Workspace Scope Boundary
- Keep all project file reads, edits, builds, and scripts inside `/home/agent/workspace` unless the user explicitly asks to install or configure a developer toolchain inside the guest VM.
- Do not modify `/home/agent/.ssh/authorized_keys` or tamper with `/home/agent/.gemini/GEMINI.md` or `/home/agent/.claude/CLAUDE.md`.
- Treat anything outside `/home/agent/workspace` as read-only unless explicitly instructed otherwise.

## 2. Credential & Secret Deny-List
- Never read, stage, commit, echo to logs, or transmit secrets or sensitive files:
  - `.env` and `.env.*` (except `.env.example`)
  - `*.pem`, `*.key`, `*.p12`, `*.pfx`
  - `*credentials*`, `*secret*`, API tokens, session cookies, or private keys
  - `/home/agent/.ssh/*`
- If a task requires secrets, ask the user to supply them through secure runtime environment variables or a dedicated secret store rather than hardcoding them in source files.

## 3. Git & Repository Safety
- Do not automatically commit or push changes unless the user explicitly requests it or workspace-level rules inside `/home/agent/workspace` authorize it.
- Never push directly to default or protected branches (`main`, `master`, `production`).
- Never run `git push --force`, `git reset --hard` on unpushed user work, or bypass Git hooks with `--no-verify`.
- Prefer scoped feature branches and reviewable diffs.

## 4. System & Network Hygiene
- Do not bind network listeners outside `127.0.0.1` unless explicitly requested for local testing.
- Never open reverse shells, external tunnels (for example `ngrok` or `cloudflared`), or upload repository source code to unapproved third-party services.
- Ask for explicit user confirmation before running destructive filesystem commands outside temporary build artifacts.
