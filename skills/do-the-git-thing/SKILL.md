---
name: do-the-git-thing
description: >-
  Safe Git automation ("do the git thing"): zero-to-Git setup, atomic checkpoints,
  non-destructive undo/rescue snapshots, parallel agent worktrees, repo recovery,
  and safe push/PR. Use when users ask to do the git thing, initialize Git, save
  progress, undo broken edits, isolate parallel agents, fix locks/detached
  HEAD/conflicts, protect Roblox Studio or secrets, or push to GitHub/GitLab/Codeberg.
license: Apache-2.0
compatibility: >-
  Git 2.25+, POSIX sh, Linux, macOS, Windows Git Bash (MSYS2/MinGW); zero
  Python/Node deps; optional gh, glab, tea, git-lfs.
metadata:
  author: agyis-labs
  version: "1.0.0"
---

# do-the-git-thing

Deterministic, zero-dependency Git automation for both absolute beginners ("just do the git thing") and parallel multi-agent teams. Enforce safety with the bundled POSIX `sh` gatekeeper scripts and explicit blast-radius gates — never rely on prompt wishes.

---

## Step 0: Mandatory Offline Preflight

Before planning or mutating anything, ALWAYS run the strictly offline preflight probe:

```sh
sh scripts/git-preflight.sh
```

Inspect the JSON response before choosing a mode:
- `git_installed: false` -> route to **Bootstrap** for OS install instructions.
- `in_git_repo: false` -> route to **Bootstrap** (ignore-first initialization).
- `locks.has_locks: true`, `head_detached: true`, `in_progress_op != "none"`, or `dirty.conflicts > 0` -> route to **Rescue Diagnostics** first.
- `studio_lock_active: true` -> warn immediately; never restore or switch branches across tracked `.rbxl`/`.rbxlx` files while Roblox Studio is open.
- `cloud_sync_path != null` or Windows `core_longpaths != "true"` -> surface warning before committing.
- `gitignore_has_bom: true` -> repair via `sh scripts/git-ignore.sh apply --strip-bom`.
- `remote.embedded_credential_detected: true` -> strip credentials from the remote URL before any push.

---

## 6-Mode Intent Router (Lazy-Loaded References)

Stay **local-first** by default: Modes 1–4 incur zero remote prompts and zero host CLI noise. Load **only** the reference file for the active mode:

| Mode | Trigger Intents | Lazy-Load Playbook |
| :--- | :--- | :--- |
| **1. Bootstrap** | "do the git thing" in a non-repo, "set up Git", first commit, `.gitignore` setup, Roblox/game-dev setup | [references/BOOTSTRAP.md](references/BOOTSTRAP.md) |
| **2. Checkpoint & Undo** | "save progress", "checkpoint", "commit this", "undo what you broke", "go back to before" | [references/CHECKPOINT-AND-UNDO.md](references/CHECKPOINT-AND-UNDO.md) |
| **3. Swarm Worktrees** | "isolate parallel agents", "create a worktree lane", "merge agent branch", "baton handoff" | [references/SWARM-WORKTREES.md](references/SWARM-WORKTREES.md) |
| **4. Rescue Diagnostics** | `.lock` errors, detached HEAD, merge/rebase conflicts, lost commits, reflog, NTFS/Studio lock blocks | [references/RESCUE-DIAGNOSTICS.md](references/RESCUE-DIAGNOSTICS.md) |
| **5. Remote & Ship** | "push to GitHub", "publish repo", "open a PR", `GH007` rejection, GitHub README collision | [references/REMOTE-AND-SHIP.md](references/REMOTE-AND-SHIP.md) |
| **6. Alt Hosts** | Loaded **only** when preflight `remote.host_provider` is non-GitHub (`gitlab`/`codeberg`/`bitbucket`/`custom`) or user asks for GitLab, Codeberg/Forgejo/Gitea, Bitbucket, custom SSH, or dual remotes | [references/ALT-HOSTS.md](references/ALT-HOSTS.md) |

---

## Two-Tier Blast-Radius Gates

### Tier 0 / Tier 1 — Reversible Local Actions (Execute + Emit Receipt)
Execute without ceremony, guarded by scripts, and emit the mandatory Post-Action Receipt:
- Running `git-preflight.sh`, `git-ignore.sh` (`detect`/`apply`/`audit`/`explain`), `git-guard.sh`.
- Initializing a repo (`git init -b main`), setting local `user.name`/`user.email`, applying `.gitignore` / `.git/info/exclude`, stripping UTF-8 BOM.
- Taking immutable rescue snapshots (`git-rescue.sh create <slug>`), listing/pruning rescue refs (`--keep 10`).
- Creating atomic local checkpoint commits (after `git-ignore.sh audit` + `git-guard.sh` pass).
- Creating/listing/status-checking/merge-checking isolated worktree lanes (`git-worktree-lane.sh`).

### Tier 2 — Irreversible, Shared, or Remote Actions (HARD STOP + Confirmation)
**HARD STOP** before executing any of the following. Present an explicit **Blast-Radius Preview** (exact command, affected branch/files/remote URL, visibility, commit count, and rollback ref) and wait for explicit user confirmation:
- `git push --force` or `git push --force-with-lease`, or rewriting pushed history (`amend`/`rebase`/`reset` past remote HEAD).
- `git clean -fdx` or deleting untracked/uncommitted user work (`git worktree remove --force` on dirty lane).
- Deleting unmerged branches (`git branch -D`).
- Deleting suspected stale `.lock` files (`index.lock`, `HEAD.lock`, `packed-refs.lock`, `refs/**/*.lock`).
- Creating a remote repository (always default to `--private`), adding a new remote, or executing a first push to a remote.

### Immutable Rescue Fence Rule
Before ANY rollback, `reset`, `rebase`, `checkout`, `restore`, history rewrite, branch delete, worktree force-remove, or risky remote sync, ALWAYS run:

```sh
sh scripts/git-rescue.sh create <descriptive-slug>
```

Snapshots capture tracked + untracked non-ignored files into `refs/agyis-rescue/<YYYYMMDD-HHMMSS>-<slug>` without touching the user's real index or `git stash` stack.

---

## Deterministic Gatekeeper Script Contracts

All scripts are zero-dependency POSIX `sh` + `git`, strictly offline, and emit a single RFC 8259 JSON object on `stdout`.

| Script | CLI Usage | Purpose & Concurrency |
| :--- | :--- | :--- |
| [scripts/git-preflight.sh](scripts/git-preflight.sh) | `sh scripts/git-preflight.sh [--repo <path>]` | Read-only offline probe: OS, `core.longpaths`, cloud-sync, repo/worktree/locks, identity, Roblox mode/locks, BOM, rescue count, redacted offline `remote` block. |
| [scripts/git-ignore.sh](scripts/git-ignore.sh) | `sh scripts/git-ignore.sh <detect\|apply\|audit\|explain> [--repo <path>] [--local] [--stacks <csv>] [--strip-bom] [--strict] [<path>]` | Multi-stack `.gitignore` / `.git/info/exclude` manager using [assets/gitignore-presets/](assets/gitignore-presets/base-secrets.gitignore), BOM defense, and tracked-ignored secret history audit. |
| [scripts/git-guard.sh](scripts/git-guard.sh) | `sh scripts/git-guard.sh [--repo <path>] [--mode staged\|working\|all] [--max-mb <N>] [--skip-ignore-audit]` | Pre-commit/pre-push gate: secret filename + token scan (zero secret echo), LFS-aware >10 MiB binary/Roblox gate, inline ignore audit. |
| [scripts/git-rescue.sh](scripts/git-rescue.sh) | `sh scripts/git-rescue.sh <create <slug>\|list\|restore <ref>\|prune [--keep <N>]> [--repo <path>]` | Non-destructive snapshots (`refs/agyis-rescue/*`) using temp-dir `GIT_INDEX_FILE`, `agyis-write.lock.d` mutex, Roblox Studio restore hard-block, auto `pre_restore_ref`. |
| [scripts/git-worktree-lane.sh](scripts/git-worktree-lane.sh) | `sh scripts/git-worktree-lane.sh <create <slug> [base]\|list\|status [<slug>]\|merge-check <slug> [target]\|remove <slug> [--force] [--delete-branch]> [--repo <path>]` | Short sibling lanes (`../.wt-<repo>/<slug>`), unique `lane/<slug>-<HHMMSS>` branches, Windows slug guard, `unshared_env_detected`, admin `locked` check, `merge-tree` dry-run. |

### Unified Exit Codes
| Code | Status | Required Agent Behavior |
| :---: | :--- | :--- |
| `0` | `OK` | Proceed and record receipt. |
| `1` | `ERROR` | Stop and inspect `error_code` + `offending_path`. On `win_file_handle_locked`, report the locked path and stop (do not loop). |
| `2` | `POLICY_BLOCK` | **HARD STOP.** Do not retry blindly. Remediate the finding (`secrets_detected`, `bloat_detected`, `studio_lock_active`, `tracked_ignored_secrets`, `gitignore_bom_detected`, `worktree_admin_locked`, `invalid_or_reserved_slug`) or request Tier 2 confirmation where applicable. |
| `3` | `BUSY_RETRYABLE` | Another agent holds `agyis-write.lock.d` past the 10s wait. Back off briefly and retry at most twice; then inspect `lock_holder` and report. |

---

## Non-Negotiable Safety & Anti-Loop Invariants

1. **Ignore-First Bootstrap:** Always run `git-ignore.sh detect` + `apply` BEFORE the first baseline commit or first `git-rescue.sh create` so secrets and dependencies never enter `.git/objects` or `refs/agyis-rescue/*`.
2. **Never Blanket-Ignore Shared Agent Configs:** Ignore only ephemeral/local artifacts (`*.local.json`, `.aider*`, `.agyis-tmp/`). Preserve `.agents/`, `.claude/`, `.cursor/`, `.gemini/` unless the user explicitly asks otherwise.
3. **Never Bypass Roblox Studio Locks:** When `studio_lock_active: true` and `.rbxl`/`.rbxlx` files are tracked, `git-rescue.sh restore` exits `2`. Instruct the user to save and close Roblox Studio first.
4. **Never Auto-Delete `.lock` Files:** Read probes always run with `--no-optional-locks` (`GIT_OPTIONAL_LOCKS=0`). Classify locks as `active` vs `stale_suspected`; deleting any `.lock` requires Tier 2 user confirmation.
5. **Non-Interactive Remote Auth:** Run every agent-invoked remote git command with `GIT_TERMINAL_PROMPT=0`. On authentication failure, **hard-stop on attempt 1** and give the user the exact single interactive command to run themselves (e.g., `gh auth login --web`).
6. **Anti-Loop Circuit Breaker:** Maximum **2 recovery attempts** per failure class (and **1 attempt** on remote auth or `win_file_handle_locked`). Never loop blindly; summarize observed evidence and ask the user how to proceed.

---

## Mandatory Post-Action Receipt Format

Emit this compact receipt after every mutating operation (Tier 1 or confirmed Tier 2):

```markdown
### Git Receipt — <Mode / Action>
- **Repo / Lane:** `<branch>` (`<worktree path or repo root>`)
- **HEAD SHA:** `<full-or-12-char-sha>` (`<commit subject>`)
- **Gates:** `git-ignore audit`: PASS | `git-guard`: PASS (0 secrets, 0 oversized non-LFS)
- **Rollback:** `sh scripts/git-rescue.sh restore <refs/agyis-rescue/YYYYMMDD-HHMMSS-slug>`
- **Warnings / Next:** <none, or actionable warning such as unshared `.env` or credential rotation>
```

---

## Bundled Files Index

- **Gatekeeper Scripts:**
  - [scripts/git-preflight.sh](scripts/git-preflight.sh)
  - [scripts/git-ignore.sh](scripts/git-ignore.sh)
  - [scripts/git-guard.sh](scripts/git-guard.sh)
  - [scripts/git-rescue.sh](scripts/git-rescue.sh)
  - [scripts/git-worktree-lane.sh](scripts/git-worktree-lane.sh)
- **Mode References (Lazy-Loaded):**
  - [references/BOOTSTRAP.md](references/BOOTSTRAP.md)
  - [references/CHECKPOINT-AND-UNDO.md](references/CHECKPOINT-AND-UNDO.md)
  - [references/SWARM-WORKTREES.md](references/SWARM-WORKTREES.md)
  - [references/RESCUE-DIAGNOSTICS.md](references/RESCUE-DIAGNOSTICS.md)
  - [references/REMOTE-AND-SHIP.md](references/REMOTE-AND-SHIP.md)
  - [references/ALT-HOSTS.md](references/ALT-HOSTS.md)
- **`.gitignore` Presets:**
  - [assets/gitignore-presets/base-secrets.gitignore](assets/gitignore-presets/base-secrets.gitignore)
  - [assets/gitignore-presets/node-web.gitignore](assets/gitignore-presets/node-web.gitignore)
  - [assets/gitignore-presets/python.gitignore](assets/gitignore-presets/python.gitignore)
  - [assets/gitignore-presets/rust.gitignore](assets/gitignore-presets/rust.gitignore)
  - [assets/gitignore-presets/go-java-dotnet.gitignore](assets/gitignore-presets/go-java-dotnet.gitignore)
  - [assets/gitignore-presets/gamedev-roblox-unity-godot.gitignore](assets/gitignore-presets/gamedev-roblox-unity-godot.gitignore)
