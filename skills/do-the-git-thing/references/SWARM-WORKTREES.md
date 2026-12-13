# Mode 3: Swarm Worktrees (Parallel Agent Isolation & Safe Merge-Back)

Use this playbook when multiple agents or tasks edit the same repository concurrently, or when isolating a risky experiment without disturbing the main working tree.

---

## 1. Why Sibling Worktree Lanes?

- Two agents sharing one working tree fight over `.git/index`, `index.lock`, and half-edited files.
- `scripts/git-worktree-lane.sh` creates each agent's isolated checkout in a short sibling directory (`../.wt-<repo>/<slug>`) on a unique validated branch (`lane/<slug>-<HHMMSS>`), keeping Windows paths short and preventing branch checkout collisions (`fatal: '<branch>' is already checked out`).

---

## 2. Creating an Isolated Lane (Tier 1)

Requires at least one commit in the repository (`has_commits: true`).

```sh
sh scripts/git-worktree-lane.sh create <slug> [base-ref]
```

**Built-in safeguards enforced automatically:**
- Rejects Windows reserved device names (`CON`, `PRN`, `AUX`, `NUL`, `COM1`–`COM9`, `LPT1`–`LPT9`) and trailing dots/spaces (`exit 2`, `invalid_or_reserved_slug`).
- Serializes writes via `$(git rev-parse --git-common-dir)/agyis-write.lock.d` with bounded 10s jittered retry (`exit 3`, `busy_retryable`) and `-c gc.auto=0`.
- Reports `unshared_env_detected: true` + `unshared_env_files` if the main worktree has ignored `.env*` files that will not carry into the new worktree. Inform the worker agent or user so local test configuration is handled cleanly (never commit `.env` to share it!).

---

## 3. Parallel Execution Hygiene

1. **Read Probes:** Always pass `git --no-optional-locks` (or `GIT_OPTIONAL_LOCKS=0`) when polling status across sibling lanes.
2. **Inspect All Lanes:**
   ```sh
   sh scripts/git-worktree-lane.sh list
   sh scripts/git-worktree-lane.sh status [<slug>]
   ```
   `status` checks per-worktree `index.lock`/`HEAD.lock` via `--git-path` and shared locks via `--git-common-dir`.
3. **Contention Handling (`exit 3`):** On `busy_retryable`, inspect `lock_holder` (`pid`, `epoch`, `cmd`), wait briefly, and retry at most twice. NEVER delete `agyis-write.lock.d` without confirming the holder process is dead (Tier 2).
4. **Administrative Lock Protection:** Long-running workers can protect their lane from accidental cleanup with `git worktree lock --reason "<worker-id>" "<path>"`. `git-worktree-lane.sh remove` parses `locked` from `git worktree list --porcelain` and refuses removal (`exit 2`, `worktree_admin_locked`) until explicitly unlocked (`git worktree unlock "<path>"`).

---

## 4. Baton Handoff Protocol

When a worker finishes in its lane, it MUST:
1. Run `sh scripts/git-ignore.sh audit --repo "<lane-path>"` and `sh scripts/git-guard.sh --repo "<lane-path>" --mode staged`.
2. Commit cleanly inside `<lane-path>` (no leftover uncommitted edits).
3. Hand back a compact baton to the coordinator/user containing:
   - `slug`, `worktree_path`, `branch` (`lane/<slug>-<HHMMSS>`), `base_ref`, `head_sha`,
   - Verification command executed & exit code,
   - Output of `sh scripts/git-worktree-lane.sh merge-check <slug> <target-branch>`.

---

## 5. Non-Mutating Conflict Check & Merge-Back

1. Dry-run the merge without touching any working tree or index:
   ```sh
   sh scripts/git-worktree-lane.sh merge-check <slug> [target-branch]
   ```
   Inspect `lane_dirty`, `ahead`, `behind`, `can_fast_forward`, `mergeable`, and `conflicting_files`.
   - If `lane_dirty: true`, finish committing in the lane before merging.
   - If `mergeable: false`, show `conflicting_files` and resolve intentionally (either rebase/merge target into the lane first, or resolve on target after creating a rescue snapshot).
2. On the target worktree (e.g., `main`), create an immutable rescue fence BEFORE merging:
   ```sh
   sh scripts/git-rescue.sh create pre-merge-<slug>
   ```
3. Merge the lane branch cleanly:
   ```sh
   git merge --no-ff "<lane-branch>" -m "merge: integrate lane <slug>"
   ```
   (Or `git merge --ff-only "<lane-branch>"` when `can_fast_forward: true` and linear history is desired.)
4. Run repository verification tests on the merged target.

---

## 6. Clean Lane Teardown

Remove the worktree and safely delete its merged branch (`git branch -d`):

```sh
sh scripts/git-worktree-lane.sh remove <slug> --delete-branch
```

- **Dirty worktree (`exit 2`, `worktree_dirty`):** Commit or rescue-snapshot first; passing `--force` discards uncommitted files and requires **Tier 2 user confirmation**.
- **Unmerged branch (`exit 2`, `branch_unmerged`):** Worktree is removed, branch is preserved. Deleting an unmerged branch (`git branch -D`) requires **Tier 2 user confirmation**.
- **Administratively locked (`exit 2`, `worktree_admin_locked`):** Confirm worker is finished, run `git worktree unlock "<path>"`, then re-run `remove`.
- **Never `rm -rf` a worktree directory directly:** Always use `git-worktree-lane.sh remove` (or follow manual recovery with `git worktree prune`).

Emit the **Post-Action Receipt** after lane creation, merge-back, or teardown.
