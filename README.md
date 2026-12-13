# agyis-labs/skills

Open-source, agent-agnostic [Agent Skills (`agentskills.io` v1.0)](https://agentskills.io) built around deterministic POSIX gatekeeper scripts, immutable rescue fences, and strict progressive disclosure.

## Quick Install

Install the flagship skill across 75+ compatible clients (Claude Code, Antigravity, Gemini CLI, OpenAI Codex, Cursor, Windsurf, GitHub Copilot, OpenCode, Kiro):

```bash
npx skills add agyis-labs/skills --skill do-the-git-thing
```

## Available Skills

### [`do-the-git-thing`](skills/do-the-git-thing/SKILL.md)

**"Just do the git thing"** — battle-tested, zero-dependency Git engineering for absolute beginners (vibe-coders, web/game/Roblox builders starting from zero) and multi-agent power users alike.

- **Zero external dependencies:** Pure POSIX `sh` + `git` (2.25+). Zero Python, zero Node, zero network calls inside helper scripts, zero telemetry. Runs on Linux, macOS, and Windows Git Bash (MSYS2/MinGW).
- **6 progressive-disclosure modes:**
  1. **Bootstrap** — OS install hints, local Git identity, multi-stack `.gitignore` composition (with Windows UTF-8 BOM defense), ignore-first baseline commit.
  2. **Checkpoint & Undo** — Secret/bloat-guarded atomic save-points and non-destructive rescue snapshots (`refs/agyis-rescue/*`) that never touch `git stash`.
  3. **Swarm Worktrees** — Isolated sibling worktree lanes (`../.wt-<repo>/<slug>`), cross-platform write mutexes, conflict dry-runs, and baton handoffs.
  4. **Rescue Diagnostics** — Worktree-aware lockfile triage, detached HEAD recovery, conflict resolution, Roblox Studio `.rbxl.lock` hard-blocks, and reflog forensics.
  5. **Remote & Ship** — Local-first workflows graduating cleanly to GitHub/generic remotes, `--private` default, `GH007` fixes, and non-destructive README-collision recovery.
  6. **Alt Hosts & Dual Remotes** — Lazy-loaded playbooks for GitLab (`glab`), Codeberg/Forgejo/Gitea (`tea`), Bitbucket, custom SSH, and `origin`/`upstream` flows.
- **Deterministic Two-Tier Blast-Radius Gates:**
  - *Tier 0/1 (Reversible local):* Executes cleanly and prints a verified receipt with exact commit SHA + 1-line rollback ref.
  - *Tier 2 (Irreversible / shared / remote):* Hard-stops with a blast-radius preview and requires explicit confirmation.

## Local Validation & Tests

Tests live outside `skills/` so `npx skills add` installations stay lean.

```sh
# Run spec validation, static POSIX checks, and behavioral test matrix
sh scripts/validate-all.sh

# Run real-repo behavioral test suite directly
sh tests/do-the-git-thing/run-tests.sh
```

## Repository Layout

```text
agyis-labs/skills/
├── README.md
├── LICENSE
├── CONTRIBUTING.md
├── .gitattributes
├── .github/workflows/ci.yml
├── scripts/validate-all.sh
├── tests/do-the-git-thing/run-tests.sh
└── skills/
    └── do-the-git-thing/
        ├── SKILL.md
        ├── scripts/
        ├── references/
        └── assets/gitignore-presets/
```

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
