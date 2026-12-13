# Mode 5: Remote & Ship (Local-First -> Safe GitHub / Generic Push)

Load this playbook **only** when the user asks to connect a remote, push, publish a repository, open a PR, or resolve a push rejection. Plain `git` works everywhere; `gh` is an optional accelerator for GitHub.

> **Non-GitHub Host?** If `git-preflight.sh` reports `remote.host_provider` as `gitlab`, `codeberg`, `bitbucket`, or `custom` — OR the user asks for GitLab, Codeberg/Forgejo/Gitea, Bitbucket, custom SSH, or dual remotes — load [ALT-HOSTS.md](ALT-HOSTS.md) immediately.

---

## 1. Mandatory Pre-Ship Verification Gate

Before ANY remote creation or push, run all three checks locally:

```sh
sh scripts/git-preflight.sh
sh scripts/git-ignore.sh audit
sh scripts/git-guard.sh --mode all
```

**Hard-stop blockers before pushing:**
1. **`git-ignore.sh audit` exits `2`:** Fix tracked-ignored secrets (`git rm --cached`, rotate exposed credentials) or strip `.gitignore` UTF-8 BOM (`git-ignore.sh apply --strip-bom`).
2. **`git-guard.sh` exits `2`:** Remove secrets or fix >10 MiB non-LFS bloat before pushing.
3. **`remote.embedded_credential_detected: true`:** Strip tokens/passwords from the remote URL immediately (`git remote set-url <name> https://<host>/<org>/<repo>.git`) and warn the user to rotate the embedded token.

---

## 2. Mandatory Tier 2 Confirmation Preview

Creating a remote repo, adding a new remote, executing a first push, or pushing with `--force-with-lease` are **Tier 2** operations. **HARD STOP** and present:
- **Target Host & Remote URL** (credential-free)
- **Visibility** (ALWAYS default new repositories to **`--private`** unless user explicitly requests public!)
- **Branch & Commit Count** (`git --no-optional-locks rev-list --count HEAD` or unpushed commit list)
- **Pre-Ship Gate Status** (`git-ignore audit`: PASS, `git-guard`: PASS)

Proceed ONLY after explicit user confirmation.

---

## 3. Non-Interactive Authentication Rule (Attempt-1 Hard-Stop)

ALWAYS run agent-executed remote Git commands with `GIT_TERMINAL_PROMPT=0` so the terminal never hangs waiting for a password prompt:

```sh
GIT_TERMINAL_PROMPT=0 git push -u origin main
```

**On ANY authentication failure** (`Authentication failed`, `Permission denied (publickey)`, `could not read Username`, `403`, `401`, `gh auth` not logged in):
- **HARD-STOP ON ATTEMPT 1.** Do NOT retry blindly or guess credentials.
- Give the user the **exact single interactive command** to run in their own terminal:
  - **With `gh` installed (`remote.cli.gh: true`):**
    ```sh
    gh auth login --web
    ```
  - **Without `gh` (SSH key path):** Check `remote.ssh_pubkeys` from preflight. If empty:
    ```sh
    ssh-keygen -t ed25519 -C "<your-email>"
    ```
    Then add `~/.ssh/id_ed25519.pub` to GitHub Settings -> SSH and GPG keys, and switch remote to `git@github.com:<owner>/<repo>.git`.

---

## 4. Creating & Pushing a Repo (After Tier 2 Confirmation)

- **Option A — Plain `git` (Works Everywhere, Zero Extra CLIs):**
  1. User creates an empty **private** repository on GitHub (without README/LICENSE if possible).
  2. Attach remote and push non-interactively:
     ```sh
     git remote add origin https://github.com/<owner>/<repo>.git
     GIT_TERMINAL_PROMPT=0 git push -u origin main
     ```
- **Option B — Optional `gh` CLI Accelerator (`remote.cli.gh: true`, authenticated):**
  ```sh
  gh repo create <repo-name> --private --source=. --remote=origin --push
  ```
- **Opening a PR (Optional `gh`, after pushing feature branch):**
  ```sh
  GIT_TERMINAL_PROMPT=0 git push -u origin "<branch>"
  gh pr create --fill
  ```

---

## 5. Common GitHub Push Failures & Deterministic Fixes

### A. `GH007` — Push Declined Due to Email Privacy Restrictions
GitHub rejects pushes when a commit author email is private and GitHub's "Keep my email addresses private" setting is enabled.

1. Create a rescue fence first:
   ```sh
   sh scripts/git-rescue.sh create before-gh007-fix
   ```
2. Ask the user for their GitHub noreply email (`<id>+<username>@users.noreply.github.com` from GitHub Settings -> Emails) and set it **locally**:
   ```sh
   git config --local user.email "<id>+<username>@users.noreply.github.com"
   ```
3. Rewrite author email on unpushed commit(s) ONLY:
   - **Single local commit:**
     ```sh
     git commit --amend --reset-author --no-edit
     ```
   - **Multiple unpushed commits:** Confirm with the user (Tier 2 if any were pushed), then run `git rebase --root --exec "git commit --amend --reset-author --no-edit"` (or rebase from `<remote-base>`).
4. Push cleanly: `GIT_TERMINAL_PROMPT=0 git push -u origin main`.

### B. GitHub "Initialized with README / LICENSE" Collision (`fetch first` / `unrelated histories`)
Occurs when a user creates a GitHub repo with "Add a README" checked and tries to push an existing local repo. **NEVER blindly `--force` push** (that destroys the remote README/LICENSE commit).

1. **Snapshot FIRST (Immutable Rescue Fence):**
   ```sh
   sh scripts/git-rescue.sh create before-readme-reconcile
   ```
2. **Fetch remote non-interactively:**
   ```sh
   GIT_TERMINAL_PROMPT=0 git fetch origin
   ```
3. **Inspect what exists on remote** (`origin/main` or `origin/master`):
   ```sh
   git --no-optional-locks ls-tree -r --name-only origin/main
   ```
4. **Reconcile cleanly without force-pushing:**
   - **Safest general path (preserves both histories, handles README/LICENSE collisions explicitly):**
     ```sh
     git merge --allow-unrelated-histories origin/main -m "chore: reconcile remote initial files"
     ```
     If `README.md` or `.gitignore` conflicts, resolve keeping the user's real project files and desired remote license/README sections, verify `sh scripts/git-guard.sh --mode staged`, then `git commit`.
   - **Linear-history alternative (only when local commits are strictly unpushed):**
     ```sh
     git rebase origin/main
     ```
5. **Push normally (zero `--force`):**
   ```sh
   GIT_TERMINAL_PROMPT=0 git push -u origin main
   ```

### C. Force-Push Requests (`--force` / `--force-with-lease`)
- **HARD STOP (Tier 2).** Never use bare `--force`; if history rewrite is explicitly approved by the user on a non-protected personal branch, create a rescue snapshot first and use `--force-with-lease` ONLY after explicit confirmation.

Emit the **Post-Action Receipt** with exact pushed SHA, remote URL (credential-free), and rollback ref.
