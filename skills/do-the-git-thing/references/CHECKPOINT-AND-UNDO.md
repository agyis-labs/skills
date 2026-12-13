# Mode 2: Checkpoint & Undo (Atomic Save-Points & Non-Destructive Time-Travel)

Use this playbook when the user wants to save working progress ("checkpoint this", "commit my work") or roll back broken changes ("undo what just broke", "go back to my last good state").

---

## Part A — Atomic Checkpoint Commit (Tier 1)

1. Inspect current state (already done in Step 0 via `sh scripts/git-preflight.sh`):
   - If `identity.configured: false`, configure local `user.name`/`user.email` first (see [BOOTSTRAP.md](BOOTSTRAP.md)).
   - If `gitignore_present: false`, run `sh scripts/git-ignore.sh detect` + `apply` BEFORE staging!
2. Run mandatory ignore audit and working-tree guard:
   ```sh
   sh scripts/git-ignore.sh audit
   sh scripts/git-guard.sh --mode all
   ```
   - **`exit 2` (`tracked_ignored_secrets`):** Untrack without deleting from disk: `git rm --cached -- "<file>"`. If `rotation_required: true`, warn the user to rotate the leaked credential immediately.
   - **`exit 2` (`gitignore_bom_detected`):** Run `sh scripts/git-ignore.sh apply --strip-bom`.
   - **`exit 2` (`secrets_detected`):** Remove hardcoded secrets or add sensitive files to `.gitignore` (keeping `.env.example`). Never commit secrets.
   - **`exit 2` (`bloat_detected`):** Add generated artifacts to `.gitignore`, configure Git LFS (`git lfs track`), or adopt Rojo for `.rbxl`/`.rbxlx` files.
3. Review the change scope (`git --no-optional-locks status --short` and `git --no-optional-locks diff --stat`). Stage logically related files (`git add <paths>` or `git add -A` when all changes belong to the checkpoint).
4. Re-verify the exact staged index:
   ```sh
   sh scripts/git-guard.sh --mode staged
   ```
5. Create a rescue fence if the user is about to iterate further, then commit with a clear message:
   ```sh
   sh scripts/git-rescue.sh create pre-checkpoint
   git commit -m "<type>: <concise summary of working state>"
   ```
6. Emit the **Post-Action Receipt** showing exact `HEAD` SHA, gate results, and the 1-line `git-rescue.sh restore` rollback ref.

---

## Part B — Non-Destructive Time-Travel & Undo

**GOLDEN RULE:** NEVER run `git reset --hard`, `git checkout -- .`, or `git clean -fd` without FIRST creating an immutable rescue snapshot!

### Step 1: Always Create a Rescue Fence First
```sh
sh scripts/git-rescue.sh create before-undo
```
This captures both tracked modifications AND untracked non-ignored files into `refs/agyis-rescue/<YYYYMMDD-HHMMSS>-before-undo` without modifying the real index or `git stash`.

### Step 2: Pick the Smallest Safe Undo Mechanism

| Scenario | Safe Command (After Rescue Snapshot) | Tier |
| :--- | :--- | :---: |
| **Discard edits to 1 specific file** | `git restore -- "<path>"` | Tier 1 |
| **Return working tree to a prior rescue snapshot** | `sh scripts/git-rescue.sh list` -> `sh scripts/git-rescue.sh restore <ref>` | Tier 1 |
| **Undo last LOCAL unpushed commit, keep edits staged** | `git reset --soft HEAD~1` | Tier 1 |
| **Undo last LOCAL unpushed commit, keep edits unstaged** | `git reset --mixed HEAD~1` | Tier 1 |
| **Undo a commit already PUSHED to a remote** | `git revert --no-edit <sha>` (creates a safe forward revert commit; never rewrites shared history) | Tier 1 |
| **Hard-discard uncommitted changes back to `HEAD`** | Prefer `sh scripts/git-rescue.sh create before-reset` + `git reset --hard HEAD` ONLY if explicitly requested; otherwise restore targeted files or rescue ref. | Tier 1 (with fence) / Tier 2 if untracked deletion (`git clean -fdx`) |
| **Rewrite or drop PUSHED commits** | **HARD STOP (Tier 2)** — present commit list + remote impact and require explicit confirmation; prefer `git revert`. | **Tier 2** |

### Roblox Studio Lock Protection
If `git-rescue.sh restore` returns `exit 2` (`error_code: "studio_lock_active"`):
- Do **NOT** try to bypass or delete `*.rbxl*.lock`.
- Instruct the user: *"Save your place if needed, close Roblox Studio completely so the `.lock` file clears, and tell me when ready to restore."*

### Rescue Snapshot Hygiene
`git-rescue.sh` warns when `rescue_ref_count > 20`. Prune older snapshots cleanly while keeping the newest 10:
```sh
sh scripts/git-rescue.sh prune --keep 10
```

### Step 3: Emit Verified Receipt
Always print the restored/new `HEAD` SHA AND the `pre_restore_ref` (returned by `git-rescue.sh restore`) so even the undo itself is reversible in 1 line.
