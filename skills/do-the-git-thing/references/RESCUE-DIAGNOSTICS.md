# Mode 4: Rescue Diagnostics (Lockfiles, Detached HEAD, Conflicts & Reflog)

Use this playbook when `git-preflight.sh` detects broken or mid-flight repo state (`locks.has_locks`, `head_detached`, `in_progress_op != "none"`, `dirty.conflicts > 0`, `studio_lock_active`), or when a user asks to recover lost commits or fix a broken Git repository.

**Anti-Loop Invariant:** Maximum **2 recovery attempts** per failure class (and **1 attempt** on `win_file_handle_locked` or remote auth). If a fix does not clear the fault, stop and report observed evidence + options.

---

## 1. Lockfile Triage (`index.lock`, `HEAD.lock`, `packed-refs.lock`, `refs/**/*.lock`)

**NEVER** hardcode `.git/index.lock` (inside linked worktrees `.git` is a file) and **NEVER** auto-delete any `.lock` file.

1. Read `locks.items[]` from `sh scripts/git-preflight.sh` (which resolves paths via `git rev-parse --git-path` and `--git-common-dir`):
   - **`classification: "active"`** (`age_bucket == "under_60s"` or `git_process_alive == true`): Another Git command, IDE extension, or sibling agent is currently writing. Wait a few seconds and re-run `git-preflight.sh` (max 2 checks). Do NOT delete.
   - **`classification: "stale_suspected"`** (`age_bucket == "over_5m"` and `git_process_alive == false`): Likely left behind by a crashed process.
2. **Tier 2 Confirmation Gate (Mandatory before deleting any `.lock`):**
   Present exact lock path(s), `age_bucket`, and `git_process_alive: false`, and ask the user for explicit confirmation before running:
   ```sh
   rm -f "<exact-lock-path-from-preflight>"
   ```
   For `agyis-write.lock.d`, inspect `pid`/`epoch`/`cmd` inside it and confirm the holder PID is dead before requesting Tier 2 confirmation for `rm -rf "<common-dir>/agyis-write.lock.d"`.

---

## 2. Detached HEAD Recovery (`head_detached: true`)

A detached `HEAD` means commits made right now are not attached to a branch name and can become unreachable if you switch away.

1. Immediately preserve current work:
   ```sh
   sh scripts/git-rescue.sh create detached-head-save
   ```
2. Check whether the user wants to keep commits made while detached:
   - **Keep commits on a new branch (Tier 1, safest):**
     ```sh
     git switch -c rescue/<descriptive-slug>
     ```
   - **Reattach to an existing branch without losing detached commits:** Create `git branch rescue/<slug> HEAD` first, then `git switch <target-branch>`, then merge/cherry-pick `rescue/<slug>` if desired.

---

## 3. Interrupted Merge, Rebase, Cherry-Pick, or Revert (`in_progress_op != "none"`)

1. **Snapshot FIRST** before touching conflict files or aborting:
   ```sh
   sh scripts/git-rescue.sh create before-op-recovery
   ```
2. Inspect conflicting files:
   ```sh
   git --no-optional-locks diff --name-only --diff-filter=U
   ```
3. Choose path with the user:
   - **Option A — Resolve & Finish:** Inspect conflict markers (`<<<<<<<`, `=======`, `>>>>>>>`), resolve cleanly preserving both sides' intent, verify tests pass, stage resolved files (`git add <files>`), run `sh scripts/git-guard.sh --mode staged`, then complete (`git merge --continue` / `git rebase --continue` / `git cherry-pick --continue` / `git revert --continue`).
   - **Option B — Safe Abort (return to pre-operation commit, with `before-op-recovery` fence intact):**
     - `merge`: `git merge --abort`
     - `rebase-merge` / `rebase-apply`: `git rebase --abort`
     - `cherry-pick`: `git cherry-pick --abort`
     - `revert`: `git revert --abort`
     - `bisect`: `git bisect reset`

---

## 4. Reflog & Rescue Snapshot Forensics (Recovering "Lost" Commits)

Git keeps local commit movements for ~30–90 days in the reflog, and `do-the-git-thing` keeps snapshots in `refs/agyis-rescue/*`.

1. List immutable rescue snapshots first:
   ```sh
   sh scripts/git-rescue.sh list
   ```
2. Inspect recent `HEAD` history (bounded output):
   ```sh
   git --no-optional-locks reflog -n 25 --date=iso
   ```
3. Inspect a candidate commit safely without mutating the working tree:
   ```sh
   git --no-optional-locks show --stat <sha>
   ```
4. Recover safely by creating a new branch at the recovered SHA (non-destructive Tier 1):
   ```sh
   git branch recovered/<slug> <sha>
   ```
   Or restore a rescue ref via `sh scripts/git-rescue.sh restore <ref>` (which auto-saves `pre_restore_ref` first).

---

## 5. Windows NTFS Open-Handle & Roblox Studio Locks

- **`error_code: "win_file_handle_locked"` (`exit 1`):** Do **NOT** retry in a loop. Report the exact `offending_path` from JSON and ask the user to close editors, terminals, dev servers, antivirus scanners, or Explorer windows holding that path open, then re-run once confirmed.
- **`error_code: "studio_lock_active"` (`exit 2`):** Roblox Studio holds an in-RAM copy of `.rbxl`/`.rbxlx` while `*.rbxl*.lock` exists. Never delete `.rbxl.lock`; instruct the user to save and close Roblox Studio first.
- **Cloud-Sync Corruption (`OneDrive`/`Dropbox`/`iCloud`):** Copy the entire project directory to a non-synced local folder first, verify with `git --no-optional-locks fsck --full`, and continue recovery from the local copy.

Emit the **Post-Action Receipt** after every recovery mutation.
