# Mode 6: Alt Hosts & Dual Remotes (GitLab, Codeberg/Forgejo/Gitea, Bitbucket, Custom SSH)

Load this playbook **only** when `git-preflight.sh` detects a non-GitHub `remote.host_provider` (`gitlab`, `codeberg`, `bitbucket`, `custom`) or when the user explicitly requests GitLab, Codeberg/Forgejo/Gitea, Bitbucket, custom SSH/bare servers, or dual-remote (`origin`/`upstream`) workflows.

All pre-ship rules from [REMOTE-AND-SHIP.md](REMOTE-AND-SHIP.md) still apply:
- Run `sh scripts/git-ignore.sh audit` + `sh scripts/git-guard.sh --mode all` first (`exit 0` required).
- Default new repositories to **private** and require **Tier 2 user confirmation** before repo creation, adding remotes, or first push.
- Always run agent-invoked remote git commands with `GIT_TERMINAL_PROMPT=0` and **hard-stop on attempt 1** on auth failures.
- NEVER embed passwords or personal access tokens in remote URLs.

---

## 1. GitLab (Plain `git` + Optional `glab`)

Preflight check: `remote.cli.glab`.

- **Plain `git` (works everywhere):**
  ```sh
  git remote add origin git@gitlab.com:<group-or-user>/<repo>.git
  GIT_TERMINAL_PROMPT=0 git push -u origin main
  ```
- **Optional `glab` CLI accelerator:**
  - Auth (user runs interactively on attempt-1 auth stop):
    ```sh
    glab auth login
    ```
  - Create private repo & push (after Tier 2 confirmation):
    ```sh
    glab repo create <repo-name> --private
    GIT_TERMINAL_PROMPT=0 git push -u origin main
    ```
  - Open Merge Request:
    ```sh
    glab mr create --fill
    ```

---

## 2. Codeberg / Forgejo / Gitea (Plain `git` + Optional `tea`)

Preflight check: `remote.cli.tea`.

- **Plain `git` (works everywhere):**
  ```sh
  git remote add origin git@codeberg.org:<owner>/<repo>.git
  GIT_TERMINAL_PROMPT=0 git push -u origin main
  ```
- **Optional `tea` CLI accelerator:**
  - Auth (user runs interactively on attempt-1 auth stop):
    ```sh
    tea login add --name codeberg --url https://codeberg.org
    ```
  - Create private repo (after Tier 2 confirmation):
    ```sh
    tea repos create --name <repo-name> --private
    git remote add origin git@codeberg.org:<owner>/<repo>.git
    GIT_TERMINAL_PROMPT=0 git push -u origin main
    ```
  - Open Pull Request:
    ```sh
    tea pulls create --title "<title>" --head "<branch>" --base main
    ```

---

## 3. Bitbucket (Plain `git` over SSH or Credential Helper)

- **Recommended — SSH:**
  ```sh
  git remote add origin git@bitbucket.org:<workspace>/<repo>.git
  GIT_TERMINAL_PROMPT=0 git push -u origin main
  ```
- **HTTPS (via credential helper ONLY — never put App Password/Token in the URL):**
  ```sh
  git remote add origin https://bitbucket.org/<workspace>/<repo>.git
  ```
  If auth fails (`GIT_TERMINAL_PROMPT=0`), hard-stop on attempt 1 and instruct the user to authenticate interactively or switch to SSH (`~/.ssh/id_ed25519.pub`).

---

## 4. Custom SSH / Self-Hosted / Bare Server Remotes

1. Prefer SSH config host aliases in `~/.ssh/config` (e.g., `Host mygit`) so ports and identity files stay out of `.git/config`.
2. Non-interactive SSH guard for agent commands (prevents password/host-key hangs):
   ```sh
   GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=10" GIT_TERMINAL_PROMPT=0 git push -u origin main
   ```
3. Bare server remote URL formats:
   - Standard port: `git@git.example.com:team/project.git`
   - Custom port: `ssh://git@git.example.com:2222/srv/git/project.git`
4. If SSH fails on host key verification (`Host key verification failed`), hard-stop on attempt 1 and have the user verify the server fingerprint interactively (`ssh -T git@git.example.com`).

---

## 5. Dual-Remote Workflows (`origin` Fork + `upstream` Canonical)

1. Configure `origin` (your fork/write remote) and `upstream` (canonical read-only remote):
   ```sh
   git remote add upstream <canonical-url>
   # Safety fence: disable accidental pushes directly to upstream
   git remote set-url --push upstream DISABLE
   ```
2. Verify offline with `sh scripts/git-preflight.sh` (confirm `remotes[]` URLs and zero embedded credentials).
3. **Syncing from `upstream` safely (Immutable Rescue Fence first):**
   ```sh
   sh scripts/git-rescue.sh create before-upstream-sync
   GIT_TERMINAL_PROMPT=0 git fetch upstream
   git switch main
   git merge --ff-only upstream/main
   ```
   - If `--ff-only` fails because local `main` diverged, stop and ask the user whether to merge (`git merge upstream/main`) or rebase local unpushed work (`git rebase upstream/main`), keeping the `before-upstream-sync` rescue snapshot intact.
4. Push synced branch to your fork (`origin`) after confirmation if needed:
   ```sh
   GIT_TERMINAL_PROMPT=0 git push origin main
   ```

Emit the **Post-Action Receipt** with exact `HEAD` SHA, credential-free remote URL, and 1-line rollback ref.
