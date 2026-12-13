# Mode 1: Bootstrap (Zero-to-Git Setup)

Use this playbook when `git-preflight.sh` reports `git_installed: false`, `in_git_repo: false`, `has_commits: false`, or the user asks to set up Git from scratch.

---

## 1. If Git Is Missing (`git_installed: false`)

Stop and give the user the exact install command for their OS, then wait for them to confirm installation:

- **Windows:** `winget install --id Git.Git -e --source winget` (or install Git for Windows from `https://git-scm.com/download/win`, which includes Git Bash).
- **macOS:** `xcode-select --install` (or `brew install git`).
- **Linux (Debian/Ubuntu):** `sudo apt update && sudo apt install -y git`
- **Linux (Fedora):** `sudo dnf install -y git`
- **Linux (Arch):** `sudo pacman -S --needed git`

If `git_version_supported: false` (Git < 2.25), recommend upgrading before using parallel worktrees.

---

## 2. Pre-Init Environment Checks

Inspect `git-preflight.sh` warnings before initializing:
1. **Cloud-Sync Folders (`cloud_sync_path != null`):** If the folder sits inside OneDrive, Dropbox, or iCloud, warn the user that cloud sync daemons lock and corrupt `.git/index`. Recommend moving the project to a local path (e.g., `C:/dev/<project>` or `~/dev/<project>`) before continuing.
2. **Windows Long Paths:** If `is_windows: true` and `core_longpaths != "true"`, after `git init` run:
   ```sh
   git config --local core.longpaths true
   ```

---

## 3. Initialize Repository & Local Identity (Tier 1)

1. Initialize on `main` (without creating any commit yet):
   ```sh
   git init -b main
   ```
2. Check `identity.configured` from preflight. If `false`, ask the user for their preferred commit name and email (or suggest using their GitHub noreply email `<id>+<username>@users.noreply.github.com` if they plan to push to GitHub later) and write **locally** so global settings are not altered unexpectedly:
   ```sh
   git config --local user.name "<Name>"
   git config --local user.email "<email>"
   ```

---

## 4. Mandatory Ignore-First Ordering (Before Any Commit or Rescue Snapshot)

**CRITICAL:** Compose `.gitignore` BEFORE staging, committing, or taking any `git-rescue.sh` snapshot so secrets (`.env`, keys) and heavy dependencies (`node_modules/`, `.venv/`, `target/`, Unity `Library/`) never enter `.git/objects`.

1. Fingerprint all stacks simultaneously:
   ```sh
   sh scripts/git-ignore.sh detect
   ```
2. Apply detected presets non-destructively (strips UTF-8 BOM if present, deduplicates against existing rules, wraps managed lines in sentinel markers, preserves custom entries):
   ```sh
   sh scripts/git-ignore.sh apply --strip-bom
   ```
   Bundled presets composed automatically by `git-ignore.sh`:
   - [assets/gitignore-presets/base-secrets.gitignore](../assets/gitignore-presets/base-secrets.gitignore) (always included: `.env*` with `!.env.example`/`!.env.template`/`!.env.sample`, keys, OS junk, ephemeral local AI artifacts only)
   - [assets/gitignore-presets/node-web.gitignore](../assets/gitignore-presets/node-web.gitignore)
   - [assets/gitignore-presets/python.gitignore](../assets/gitignore-presets/python.gitignore)
   - [assets/gitignore-presets/rust.gitignore](../assets/gitignore-presets/rust.gitignore)
   - [assets/gitignore-presets/go-java-dotnet.gitignore](../assets/gitignore-presets/go-java-dotnet.gitignore)
   - [assets/gitignore-presets/gamedev-roblox-unity-godot.gitignore](../assets/gitignore-presets/gamedev-roblox-unity-godot.gitignore)
3. Optional machine-local / ephemeral agent clutter (writes `.git/info/exclude` without dirtying team PR diffs):
   ```sh
   sh scripts/git-ignore.sh apply --local
   ```
4. If `.env` exists and no template exists yet, offer to create a placeholder-only `.env.example` (variable names only, zero secret values).

---

## 5. Roblox Studio & Game-Dev Setup Notes

Check `roblox_mode` from `git-preflight.sh`:
- **`"rojo"` (`default.project.json` present):** Ideal text-based workflow; `gamedev-roblox-unity-godot.gitignore` automatically ignores `sourcemap.json`, `AutoSaves/`, and `*.rbxl*.lock`.
- **`"studio_place_file"` (`.rbxl`/`.rbxlx` without Rojo):**
  - If place binaries exceed 10 MiB, `git-guard.sh` will block them unless Git LFS is enabled (`git lfs install && git lfs track "*.rbxl" "*.rbxlx"`) OR the project migrates scripts to Rojo (`default.project.json`).
  - Always warn the user to close Roblox Studio before running undo/restore operations (`*.rbxl*.lock` triggers a hard block).

---

## 6. Gatekeeper Verification & First Baseline Commit

1. Audit ignore integrity and scan working files for secrets/bloat:
   ```sh
   sh scripts/git-ignore.sh audit
   sh scripts/git-guard.sh --mode working
   ```
   - If either returns `exit 2`, remediate EVERY finding before committing (never bypass secrets!).
2. Stage and create the clean baseline commit:
   ```sh
   git add -A
   sh scripts/git-guard.sh --mode staged
   git commit -m "chore: initial baseline checkpoint"
   ```
3. Capture an initial rescue fence (optional after clean commit, or immediately before next risky edit):
   ```sh
   sh scripts/git-rescue.sh create initial-baseline
   ```
4. Output the **Mandatory Post-Action Receipt** from `SKILL.md` with exact `HEAD` SHA and rollback command. Stay local-first — do NOT push or prompt for GitHub unless the user explicitly asks to ship/push.
