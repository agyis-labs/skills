# Contributing to `agyis-labs/skills`

Thank you for contributing to `agyis-labs/skills`! All skills in this repository adhere to the [Agent Skills Open Standard (`agentskills.io` v1.0)](https://agentskills.io) and deterministic engineering invariants.

## Skill Design Standards

1. **Frontmatter Compliance (`agentskills.io` v1.0):**
   - Use only canonical fields: `name`, `description`, `license`, `compatibility`, `metadata`. Do not depend on experimental `allowed-tools` or non-standard keys.
   - `name` must match the skill directory name exactly.
   - Pack core capabilities and trigger phrases into the first **200 characters** of `description` (and keep the total well under 1,024 characters).
2. **3-Tier Progressive Disclosure:**
   - Keep `SKILL.md` strictly under **400 lines** (intent router, safety gates, script contracts, receipt format).
   - Move deep playbooks into `references/` and load them lazily per active mode.
   - Zero orphaned files: every file under `scripts/`, `references/`, and `assets/` must be referenced by relative path from `SKILL.md` or a linked reference.
3. **Deterministic POSIX `sh` Scripts:**
   - Scripts under `skills/*/scripts/` must use `#!/bin/sh`, `set -eu`, LF line endings (`.gitattributes`), and zero external runtime dependencies (no Python, Node, `jq`, `flock`, or GNU/BSD-divergent `stat` flags).
   - Emit structured RFC 8259 JSON on `stdout` with unified exit codes: `0` (OK), `1` (Error/Usage), `2` (Policy Block), `3` (Busy/Retryable).
   - Zero network calls and zero telemetry inside helper scripts.
   - Pass `GIT_OPTIONAL_LOCKS=0` / `git --no-optional-locks` on read-only Git commands and `-c gc.auto=0` on mutating helper writes.
4. **Cross-Platform Portability (Linux, macOS, Windows Git Bash):**
   - Strip trailing `\r` from native `git.exe` output.
   - Normalize Windows paths via `cygpath -m` before JSON serialization.
   - Never export `MSYS_NO_PATHCONV=1` globally or set `MSYS_NO_PATHCONV=0`.
   - Never point `GIT_INDEX_FILE` at a 0-byte `mktemp` file; use a non-existent path inside a `mktemp -d` directory cleaned up via `trap`.

## Running Checks Before Opening a PR

```sh
sh scripts/validate-all.sh
sh tests/do-the-git-thing/run-tests.sh
```

Pull requests are verified in CI across **Ubuntu**, **macOS**, and **Windows Git Bash** (`windows-latest`), including `skills-ref validate`, `sh -n`, `shellcheck -s sh`, and the full behavioral matrix.

## License

By contributing, you agree that your contributions will be licensed under the [Apache License, Version 2.0](LICENSE).
