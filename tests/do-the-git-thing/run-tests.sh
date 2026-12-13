#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# tests/do-the-git-thing/run-tests.sh — Real-repo behavioral matrix for Ubuntu, macOS, and Windows Git Bash.
# Kept outside skills/ so `npx skills add` stays lean.
set -eu

REPO_ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd | tr -d '\r')"
SCRIPTS_DIR="$REPO_ROOT/skills/do-the-git-thing/scripts"

PREFLIGHT="$SCRIPTS_DIR/git-preflight.sh"
IGNORE="$SCRIPTS_DIR/git-ignore.sh"
GUARD="$SCRIPTS_DIR/git-guard.sh"
RESCUE="$SCRIPTS_DIR/git-rescue.sh"
LANE="$SCRIPTS_DIR/git-worktree-lane.sh"

SANDBOX_ROOT="$(mktemp -d)"
# shellcheck disable=SC2329
cleanup() {
  rm -rf "$SANDBOX_ROOT" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

PASS_CNT=0
FAIL_CNT=0

is_windows_env() {
  case "$(uname -s 2>/dev/null || printf 'unknown')" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
    *) return 1 ;;
  esac
}

# Optional strict RFC 8259 JSON parser (python3 or node when installed — always active on CI runners)
JSON_CHECKER="none"
if command -v python3 >/dev/null 2>&1; then
  JSON_CHECKER="python3"
elif command -v node >/dev/null 2>&1; then
  JSON_CHECKER="node"
fi

pass() {
  PASS_CNT="$((PASS_CNT + 1))"
  printf '[PASS] %s\n' "$1"
}

fail() {
  FAIL_CNT="$((FAIL_CNT + 1))"
  printf '[FAIL] %s\n' "$1" >&2
}

validate_json() {
  _vj_label="$1"
  _vj_payload="$2"
  case "$_vj_payload" in
    '{'*'}') ;;
    *)
      fail "$_vj_label: output is not a JSON object: $_vj_payload"
      return 1
      ;;
  esac
  if [ "$JSON_CHECKER" = "python3" ]; then
    if ! printf '%s' "$_vj_payload" | python3 -c 'import json, sys; json.load(sys.stdin)' 2>/dev/null; then
      fail "$_vj_label: invalid RFC 8259 JSON (python3): $_vj_payload"
      return 1
    fi
  elif [ "$JSON_CHECKER" = "node" ]; then
    if ! printf '%s' "$_vj_payload" | node -e 'const fs=require("fs"); JSON.parse(fs.readFileSync(0,"utf8"));' 2>/dev/null; then
      fail "$_vj_label: invalid RFC 8259 JSON (node): $_vj_payload"
      return 1
    fi
  fi
  return 0
}

assert_contains() {
  _ac_label="$1"
  _ac_hay="$2"
  _ac_needle="$3"
  if printf '%s' "$_ac_hay" | grep -Fq -- "$_ac_needle"; then
    pass "$_ac_label"
  else
    fail "$_ac_label (missing '$_ac_needle' in: $_ac_hay)"
  fi
}

assert_not_contains() {
  _anc_label="$1"
  _anc_hay="$2"
  _anc_needle="$3"
  if printf '%s' "$_anc_hay" | grep -Fq -- "$_anc_needle"; then
    fail "$_anc_label (unexpectedly found '$_anc_needle')"
  else
    pass "$_anc_label"
  fi
}

assert_rc() {
  _ar_label="$1"
  _ar_got="$2"
  _ar_want="$3"
  if [ "$_ar_got" -eq "$_ar_want" ]; then
    pass "$_ar_label (exit $_ar_got)"
  else
    fail "$_ar_label (expected exit $_ar_want, got $_ar_got)"
  fi
}

init_clean_repo() {
  _icr_dir="$1"
  mkdir -p "$_icr_dir"
  git -C "$_icr_dir" init -b main >/dev/null 2>&1 || {
    git -C "$_icr_dir" init >/dev/null 2>&1
    git -C "$_icr_dir" checkout -b main >/dev/null 2>&1 || true
  }
  git -C "$_icr_dir" config --local user.name "Test Runner"
  git -C "$_icr_dir" config --local user.email "runner@example.com"
}

run_capture() {
  # Sets LAST_OUT and LAST_RC
  LAST_RC=0
  LAST_OUT="$("$@" 2>&1)" || LAST_RC=$?
}

printf '=== do-the-git-thing Behavioral Test Matrix (JSON checker: %s) ===\n' "$JSON_CHECKER"

# ------------------------------------------------------------------
# T1: Zero-to-Git Bootstrap Ordering & Multi-Stack .gitignore
# ------------------------------------------------------------------
printf '\n--- T1: Bootstrap & Multi-Stack .gitignore ---\n'
T1="$SANDBOX_ROOT/t1-bootstrap"
mkdir -p "$T1"

run_capture sh "$PREFLIGHT" --repo "$T1"
assert_rc "T1.1 preflight on non-repo" "$LAST_RC" 0
validate_json "T1.1 preflight JSON" "$LAST_OUT"
assert_contains "T1.1 reports in_git_repo:false" "$LAST_OUT" '"in_git_repo":false'

init_clean_repo "$T1"
printf '{"name":"demo"}\n' > "$T1/package.json"
printf '[project]\nname = "demo"\n' > "$T1/pyproject.toml"
printf '{"name":"DemoGame"}\n' > "$T1/default.project.json"
printf '# Custom user rule\nmy-custom-artifacts/\n' > "$T1/.gitignore"

run_capture sh "$IGNORE" detect --repo "$T1"
assert_rc "T1.2 git-ignore detect" "$LAST_RC" 0
validate_json "T1.2 detect JSON" "$LAST_OUT"
assert_contains "T1.2 detects node-web" "$LAST_OUT" '"node-web"'
assert_contains "T1.2 detects python" "$LAST_OUT" '"python"'
assert_contains "T1.2 detects gamedev-roblox-unity-godot" "$LAST_OUT" '"gamedev-roblox-unity-godot"'

run_capture sh "$IGNORE" apply --repo "$T1"
assert_rc "T1.3 git-ignore apply" "$LAST_RC" 0
validate_json "T1.3 apply JSON" "$LAST_OUT"
assert_contains "T1.3 preserves custom user rule" "$(cat "$T1/.gitignore")" 'my-custom-artifacts/'
assert_contains "T1.3 adds sentinel markers" "$(cat "$T1/.gitignore")" 'managed-ignore-start'
assert_contains "T1.3 adds !.env.example negation" "$(cat "$T1/.gitignore")" '!.env.example'

# Idempotent re-apply must not duplicate sentinel blocks
run_capture sh "$IGNORE" apply --repo "$T1"
assert_rc "T1.4 idempotent re-apply" "$LAST_RC" 0
_scnt="$(grep -c 'managed-ignore-start' "$T1/.gitignore")"
if [ "$_scnt" -eq 1 ]; then
  pass "T1.4 single sentinel block after re-apply (count=1)"
else
  fail "T1.4 expected 1 sentinel block, got $_scnt"
fi

# Explain checks (.env ignored, .env.example un-ignored)
printf 'SECRET=1\n' > "$T1/.env"
printf 'SECRET=changeme\n' > "$T1/.env.example"
run_capture sh "$IGNORE" explain --repo "$T1" .env
assert_rc "T1.5 explain .env" "$LAST_RC" 0
validate_json "T1.5 explain .env JSON" "$LAST_OUT"
assert_contains "T1.5 .env is ignored" "$LAST_OUT" '"ignored":true'

run_capture sh "$IGNORE" explain --repo "$T1" .env.example
assert_rc "T1.6 explain .env.example" "$LAST_RC" 0
validate_json "T1.6 explain .env.example JSON" "$LAST_OUT"
assert_contains "T1.6 .env.example is un-ignored via negation" "$LAST_OUT" '"ignored":false'
assert_contains "T1.6 .env.example is_negated:true" "$LAST_OUT" '"is_negated":true'

# --local writes to .git/info/exclude
run_capture sh "$IGNORE" apply --repo "$T1" --local
assert_rc "T1.7 git-ignore apply --local" "$LAST_RC" 0
validate_json "T1.7 local apply JSON" "$LAST_OUT"
assert_contains "T1.7 mode is local" "$LAST_OUT" '"mode":"local"'
if [ -f "$T1/.git/info/exclude" ] && grep -Fq 'managed-ignore-start' "$T1/.git/info/exclude"; then
  pass "T1.7 wrote managed block to .git/info/exclude"
else
  fail "T1.7 .git/info/exclude missing managed block"
fi

# ------------------------------------------------------------------
# T2: Windows UTF-8 BOM Detection & Already-Tracked .env Audit
# ------------------------------------------------------------------
printf '\n--- T2: UTF-8 BOM Defense & Already-Tracked .env Audit ---\n'
T2="$SANDBOX_ROOT/t2-bom-audit"
init_clean_repo "$T2"
# Write literal UTF-8 BOM (EF BB BF) at byte 0 of .gitignore
printf '\357\273\277.env\n*.log\n' > "$T2/.gitignore"

run_capture sh "$PREFLIGHT" --repo "$T2"
assert_rc "T2.1 preflight detects BOM" "$LAST_RC" 0
validate_json "T2.1 preflight JSON" "$LAST_OUT"
assert_contains "T2.1 preflight gitignore_has_bom:true" "$LAST_OUT" '"gitignore_has_bom":true'

run_capture sh "$IGNORE" detect --repo "$T2"
assert_rc "T2.2 detect flags BOM" "$LAST_RC" 0
assert_contains "T2.2 detect bom_detected:true" "$LAST_OUT" '"bom_detected":true'

run_capture sh "$IGNORE" audit --repo "$T2"
assert_rc "T2.3 audit blocks on BOM" "$LAST_RC" 2
validate_json "T2.3 audit BOM JSON" "$LAST_OUT"
assert_contains "T2.3 error_code gitignore_bom_detected" "$LAST_OUT" '"error_code":"gitignore_bom_detected"'

run_capture sh "$IGNORE" apply --repo "$T2" --strip-bom
assert_rc "T2.4 apply --strip-bom repairs file" "$LAST_RC" 0
validate_json "T2.4 strip-bom JSON" "$LAST_OUT"
assert_contains "T2.4 bom_stripped:true" "$LAST_OUT" '"bom_stripped":true'
_bom_after="$(od -An -tx1 -N3 "$T2/.gitignore" | tr -d ' \t\r\n' | tr 'ABCDEF' 'abcdef')"
if [ "$_bom_after" != "efbbbf" ]; then
  pass "T2.4 .gitignore is now BOM-free"
else
  fail "T2.4 BOM still present on .gitignore"
fi

# Commit .env BEFORE ignore takes effect -> audit must catch tracked ignored secret + commit history + rotation
printf 'API_KEY=old_exposed_value\n' > "$T2/.env"
git -C "$T2" add -f .env .gitignore
git -C "$T2" commit -m "chore: accidental env commit" >/dev/null

run_capture sh "$IGNORE" audit --repo "$T2"
assert_rc "T2.5 audit blocks on tracked .env" "$LAST_RC" 2
validate_json "T2.5 audit tracked .env JSON" "$LAST_OUT"
assert_contains "T2.5 error_code tracked_ignored_secrets" "$LAST_OUT" '"error_code":"tracked_ignored_secrets"'
assert_contains "T2.5 in_commit_history:true" "$LAST_OUT" '"in_commit_history":true'
assert_contains "T2.5 rotation_required:true" "$LAST_OUT" '"rotation_required":true'
assert_contains "T2.5 remediation uses git rm --cached" "$LAST_OUT" 'git rm --cached'

git -C "$T2" rm --cached .env >/dev/null
if [ -f "$T2/.env" ]; then
  pass "T2.6 git rm --cached preserved .env on disk"
else
  fail "T2.6 .env disappeared from disk"
fi
run_capture sh "$IGNORE" audit --repo "$T2"
assert_rc "T2.6 audit passes after untracking .env" "$LAST_RC" 0

# ------------------------------------------------------------------
# T3: Secret Blocking, >10 MiB Bloat Gate & LFS Exemption
# ------------------------------------------------------------------
printf '\n--- T3: Secret Scan, Bloat Gate & LFS Exemption ---\n'
T3="$SANDBOX_ROOT/t3-guard"
init_clean_repo "$T3"
printf 'readme\n' > "$T3/README.md"
git -C "$T3" add README.md
git -C "$T3" commit -m "init" >/dev/null

FAKE_SK="$(printf '%s%s' 'sk-' 'test1234567890abcdefghijklmnop')"
printf 'export const KEY = "%s";\n' "$FAKE_SK" > "$T3/config.js"
printf 'DB_PASS=secret\n' > "$T3/.env"

run_capture sh "$GUARD" --repo "$T3" --mode all
assert_rc "T3.1 guard blocks .env and fake sk-... key" "$LAST_RC" 2
validate_json "T3.1 guard secret JSON" "$LAST_OUT"
assert_contains "T3.1 reports sensitive_filename" "$LAST_OUT" '"rule":"sensitive_filename"'
assert_contains "T3.1 reports openai_or_sk_key" "$LAST_OUT" '"rule":"openai_or_sk_key"'
assert_not_contains "T3.1 never leaks raw secret value" "$LAST_OUT" "$FAKE_SK"

rm -f "$T3/config.js" "$T3/.env"

# 11 MiB non-LFS Roblox place file -> blocked with Roblox Rojo/LFS remediation
dd if=/dev/zero of="$T3/place.rbxl" bs=1048576 count=11 2>/dev/null
run_capture sh "$GUARD" --repo "$T3" --mode all --max-mb 10
assert_rc "T3.2 guard blocks 11 MiB non-LFS .rbxl" "$LAST_RC" 2
validate_json "T3.2 guard bloat JSON" "$LAST_OUT"
assert_contains "T3.2 error_code bloat_detected" "$LAST_OUT" '"error_code":"bloat_detected"'
assert_contains "T3.2 emits Rojo/LFS remediation" "$LAST_OUT" 'Rojo'
rm -f "$T3/place.rbxl"

# 11 MiB LFS-tracked binary with mock git-lfs shim -> exempted (exit 0)
dd if=/dev/zero of="$T3/asset.bin" bs=1048576 count=11 2>/dev/null
printf '*.bin filter=lfs diff=lfs merge=lfs -text\n' > "$T3/.gitattributes"
MOCK_BIN="$SANDBOX_ROOT/mock-bin"
mkdir -p "$MOCK_BIN"
printf '#!/bin/sh\necho "git-lfs/3.5.0"\n' > "$MOCK_BIN/git-lfs"
chmod +x "$MOCK_BIN/git-lfs"

run_capture env PATH="$MOCK_BIN:$PATH" sh "$GUARD" --repo "$T3" --mode all --max-mb 10
assert_rc "T3.3 guard exempts filter=lfs binary when git-lfs installed" "$LAST_RC" 0
validate_json "T3.3 LFS exempt JSON" "$LAST_OUT"
assert_contains "T3.3 lfs_exempted_count:1" "$LAST_OUT" '"lfs_exempted_count":1'

# Without git-lfs installed, filter=lfs must still warn/block cleanly (test only when real git-lfs absent)
if ! command -v git-lfs >/dev/null 2>&1; then
  run_capture sh "$GUARD" --repo "$T3" --mode all --max-mb 10
  assert_rc "T3.4 guard blocks filter=lfs when git-lfs missing" "$LAST_RC" 2
  assert_contains "T3.4 reason lfs_configured_but_git_lfs_missing" "$LAST_OUT" '"reason":"lfs_configured_but_git_lfs_missing"'
else
  printf '[SKIP] T3.4 skipped because system git-lfs is installed\n'
fi

# ------------------------------------------------------------------
# T4: Non-Destructive git-rescue.sh Lifecycle
# ------------------------------------------------------------------
printf '\n--- T4: Non-Destructive Rescue Snapshots & Restore ---\n'
T4="$SANDBOX_ROOT/t4-rescue"
init_clean_repo "$T4"
printf '.env\n*.log\n' > "$T4/.gitignore"
printf 'version 1\n' > "$T4/tracked.txt"
printf 'stash base\n' > "$T4/stashme.txt"
git -C "$T4" add .gitignore tracked.txt stashme.txt
git -C "$T4" commit -m "base" >/dev/null

# Create a user stash entry that MUST remain untouched
printf 'stash change\n' >> "$T4/stashme.txt"
git -C "$T4" stash push -m "user-precious-stash" >/dev/null
STASH_BEFORE="$(git -C "$T4" stash list | tr -d '\r')"

# Modify tracked, add untracked non-ignored, and create ignored .env
printf 'version 2 good\n' > "$T4/tracked.txt"
printf 'untracked draft\n' > "$T4/draft.txt"
printf 'SECRET=v1\n' > "$T4/.env"

run_capture sh "$RESCUE" create --repo "$T4" before-break
assert_rc "T4.1 git-rescue create" "$LAST_RC" 0
validate_json "T4.1 rescue create JSON" "$LAST_OUT"
SNAP_REF="$(printf '%s' "$LAST_OUT" | sed -n 's/.*"ref":"\([^"]*\)".*/\1/p')"
assert_contains "T4.1 ref starts with refs/agyis-rescue/" "$SNAP_REF" 'refs/agyis-rescue/'

# Verify real index clean, stash untouched, and .env NOT inside rescue ref tree
_idx_diff="$(git -C "$T4" diff --cached --name-only | tr -d '\r')"
if [ -z "$_idx_diff" ]; then pass "T4.2 real index untouched by rescue create"; else fail "T4.2 real index mutated: $_idx_diff"; fi
STASH_AFTER_CREATE="$(git -C "$T4" stash list | tr -d '\r')"
if [ "$STASH_BEFORE" = "$STASH_AFTER_CREATE" ]; then pass "T4.2 git stash list untouched by create"; else fail "T4.2 stash list changed"; fi
_snap_tree_files="$(git -C "$T4" ls-tree -r --name-only "$SNAP_REF" | tr -d '\r')"
assert_not_contains "T4.2 .env excluded from rescue snapshot" "$_snap_tree_files" '.env'
assert_contains "T4.2 draft.txt captured in rescue snapshot" "$_snap_tree_files" 'draft.txt'

# Break working tree & mutate ignored .env
printf 'BROKEN\n' > "$T4/tracked.txt"
rm -f "$T4/draft.txt"
printf 'unwanted post-snap file\n' > "$T4/junk.txt"
printf 'SECRET=v2-keep-me\n' > "$T4/.env"

run_capture sh "$RESCUE" restore --repo "$T4" "$SNAP_REF"
assert_rc "T4.3 git-rescue restore" "$LAST_RC" 0
validate_json "T4.3 rescue restore JSON" "$LAST_OUT"
assert_contains "T4.3 creates pre_restore_ref" "$LAST_OUT" '"pre_restore_ref":"refs/agyis-rescue/'
assert_contains "T4.3 tracked.txt restored" "$(cat "$T4/tracked.txt")" 'version 2 good'
assert_contains "T4.3 untracked draft.txt restored" "$(cat "$T4/draft.txt")" 'untracked draft'
if [ ! -e "$T4/junk.txt" ]; then pass "T4.3 post-snapshot non-ignored junk.txt removed"; else fail "T4.3 junk.txt still exists"; fi
assert_contains "T4.3 ignored .env preserved intact" "$(cat "$T4/.env")" 'SECRET=v2-keep-me'
STASH_AFTER_RESTORE="$(git -C "$T4" stash list | tr -d '\r')"
if [ "$STASH_BEFORE" = "$STASH_AFTER_RESTORE" ]; then pass "T4.3 git stash list untouched by restore"; else fail "T4.3 stash list changed on restore"; fi

# Test >20 bloat warning and prune --keep 2
_i=1
while [ "$_i" -le 20 ]; do
  sh "$RESCUE" create --repo "$T4" "bulk-$_i" >/dev/null
  _i="$((_i + 1))"
done
run_capture sh "$RESCUE" list --repo "$T4"
assert_rc "T4.4 git-rescue list" "$LAST_RC" 0
validate_json "T4.4 rescue list JSON" "$LAST_OUT"
assert_contains "T4.4 bloat_warning:true when >20 refs" "$LAST_OUT" '"bloat_warning":true'

run_capture sh "$RESCUE" prune --repo "$T4" --keep 2
assert_rc "T4.5 git-rescue prune --keep 2" "$LAST_RC" 0
validate_json "T4.5 rescue prune JSON" "$LAST_OUT"
assert_contains "T4.5 remaining_count:2" "$LAST_OUT" '"remaining_count":2'

# ------------------------------------------------------------------
# T5: Roblox Studio Detection & Lock Hard-Block
# ------------------------------------------------------------------
printf '\n--- T5: Roblox Studio Lock Detection & Restore Hard-Block ---\n'
T5_ROJO="$SANDBOX_ROOT/t5-rojo"
init_clean_repo "$T5_ROJO"
printf '{"name":"RojoGame"}\n' > "$T5_ROJO/default.project.json"
run_capture sh "$PREFLIGHT" --repo "$T5_ROJO"
assert_rc "T5.1 preflight rojo detection" "$LAST_RC" 0
assert_contains "T5.1 roblox_mode:rojo" "$LAST_OUT" '"roblox_mode":"rojo"'

T5_PLACE="$SANDBOX_ROOT/t5-place"
init_clean_repo "$T5_PLACE"
printf 'place-v1\n' > "$T5_PLACE/game.rbxl"
git -C "$T5_PLACE" add game.rbxl
git -C "$T5_PLACE" commit -m "add place" >/dev/null
run_capture sh "$RESCUE" create --repo "$T5_PLACE" rbxl-good
RBXL_REF="$(printf '%s' "$LAST_OUT" | sed -n 's/.*"ref":"\([^"]*\)".*/\1/p')"

printf 'lock\n' > "$T5_PLACE/game.rbxl.lock"
run_capture sh "$PREFLIGHT" --repo "$T5_PLACE"
assert_rc "T5.2 preflight studio place detection" "$LAST_RC" 0
validate_json "T5.2 preflight JSON" "$LAST_OUT"
assert_contains "T5.2 roblox_mode:studio_place_file" "$LAST_OUT" '"roblox_mode":"studio_place_file"'
assert_contains "T5.2 studio_lock_active:true" "$LAST_OUT" '"studio_lock_active":true'

run_capture sh "$RESCUE" restore --repo "$T5_PLACE" "$RBXL_REF"
assert_rc "T5.3 rescue restore hard-blocks on Studio lock" "$LAST_RC" 2
validate_json "T5.3 studio hard-block JSON" "$LAST_OUT"
assert_contains "T5.3 error_code studio_lock_active" "$LAST_OUT" '"error_code":"studio_lock_active"'

rm -f "$T5_PLACE/game.rbxl.lock"
run_capture sh "$RESCUE" restore --repo "$T5_PLACE" "$RBXL_REF"
assert_rc "T5.4 rescue restore succeeds after Studio closed" "$LAST_RC" 0

# ------------------------------------------------------------------
# T6: Multi-Agent Worktree Lanes, Locks, Windows Slugs & Mutex
# ------------------------------------------------------------------
printf '\n--- T6: Worktree Lanes, Locks, Windows Slugs & Mutex ---\n'
T6="$SANDBOX_ROOT/t6-worktrees"
init_clean_repo "$T6"
printf '.env\n' > "$T6/.gitignore"
printf 'line 1\n' > "$T6/app.txt"
printf 'LOCAL_SECRET=1\n' > "$T6/.env"
git -C "$T6" add .gitignore app.txt
git -C "$T6" commit -m "initial" >/dev/null

# Reserved Windows device names & trailing dot/space rejected (exit 2)
for _bad in CON NUL COM1 LPT9 con.txt "bad." "bad "; do
  run_capture sh "$LANE" create --repo "$T6" "$_bad"
  assert_rc "T6.1 rejects reserved/invalid slug '$_bad'" "$LAST_RC" 2
  assert_contains "T6.1 error_code invalid_or_reserved_slug for '$_bad'" "$LAST_OUT" '"error_code":"invalid_or_reserved_slug"'
done

# Create isolated sibling lane
run_capture sh "$LANE" create --repo "$T6" agent-ui
assert_rc "T6.2 create worktree lane agent-ui" "$LAST_RC" 0
validate_json "T6.2 lane create JSON" "$LAST_OUT"
assert_contains "T6.2 unshared_env_detected:true" "$LAST_OUT" '"unshared_env_detected":true'
assert_contains "T6.2 branch uses lane/agent-ui-" "$LAST_OUT" '"branch":"lane/agent-ui-'
LANE_PATH="$(printf '%s' "$LAST_OUT" | sed -n 's/.*"worktree_path":"\([^"]*\)".*/\1/p')"
assert_contains "T6.2 sibling path contains .wt-" "$LANE_PATH" '/.wt-'

# Worktree-aware lock discovery (inside linked worktree .git is a file!)
_wt_idx_lock="$(git -C "$LANE_PATH" rev-parse --git-path index.lock | tr -d '\r')"
case "$_wt_idx_lock" in /*|[A-Za-z]:/*|[A-Za-z]:\\*) ;; *) _wt_idx_lock="$LANE_PATH/$_wt_idx_lock" ;; esac
_wt_common="$(git -C "$LANE_PATH" rev-parse --git-common-dir | tr -d '\r')"
case "$_wt_common" in /*|[A-Za-z]:/*|[A-Za-z]:\\*) ;; *) _wt_common="$LANE_PATH/$_wt_common" ;; esac
: > "$_wt_idx_lock"
: > "$_wt_common/packed-refs.lock"

run_capture sh "$PREFLIGHT" --repo "$LANE_PATH"
assert_rc "T6.3 preflight inside linked worktree" "$LAST_RC" 0
validate_json "T6.3 linked worktree preflight JSON" "$LAST_OUT"
assert_contains "T6.3 is_linked_worktree:true" "$LAST_OUT" '"is_linked_worktree":true'
assert_contains "T6.3 detects index.lock via --git-path" "$LAST_OUT" '"kind":"index"'
assert_contains "T6.3 detects packed-refs.lock via --git-common-dir" "$LAST_OUT" '"kind":"packed_refs"'
rm -f "$_wt_idx_lock" "$_wt_common/packed-refs.lock"

# Administrative worktree lock blocks remove cleanly (exit 2)
git -C "$T6" worktree lock --reason "worker-busy" "$LANE_PATH"
run_capture sh "$LANE" list --repo "$T6"
assert_rc "T6.4 lane list parses locked state" "$LAST_RC" 0
validate_json "T6.4 lane list JSON" "$LAST_OUT"
assert_contains "T6.4 locked:true" "$LAST_OUT" '"locked":true'
assert_contains "T6.4 lock_reason worker-busy" "$LAST_OUT" '"lock_reason":"worker-busy"'

run_capture sh "$LANE" status --repo "$T6" agent-ui
assert_rc "T6.4b lane status inspects single lane" "$LAST_RC" 0
validate_json "T6.4b lane status JSON" "$LAST_OUT"
assert_contains "T6.4b status reports slug agent-ui" "$LAST_OUT" '"slug":"agent-ui"'
assert_contains "T6.4b status reports locked:true" "$LAST_OUT" '"locked":true'

run_capture sh "$LANE" remove --repo "$T6" agent-ui
assert_rc "T6.5 remove hard-blocks on locked worktree" "$LAST_RC" 2
validate_json "T6.5 remove locked JSON" "$LAST_OUT"
assert_contains "T6.5 error_code worktree_admin_locked" "$LAST_OUT" '"error_code":"worktree_admin_locked"'
git -C "$T6" worktree unlock "$LANE_PATH"

# Merge-check: clean fast-forward, then conflict detection
printf 'ui change\n' > "$LANE_PATH/ui.txt"
git -C "$LANE_PATH" add ui.txt
git -C "$LANE_PATH" commit -m "feat: ui" >/dev/null
run_capture sh "$LANE" merge-check --repo "$T6" agent-ui main
assert_rc "T6.6 merge-check clean FF" "$LAST_RC" 0
validate_json "T6.6 merge-check FF JSON" "$LAST_OUT"
assert_contains "T6.6 can_fast_forward:true" "$LAST_OUT" '"can_fast_forward":true'
assert_contains "T6.6 mergeable:true" "$LAST_OUT" '"mergeable":true'

printf 'main edit\n' > "$T6/app.txt"
git -C "$T6" add app.txt
git -C "$T6" commit -m "main edit" >/dev/null
printf 'lane edit\n' > "$LANE_PATH/app.txt"
git -C "$LANE_PATH" add app.txt
git -C "$LANE_PATH" commit -m "lane edit" >/dev/null
run_capture sh "$LANE" merge-check --repo "$T6" agent-ui main
assert_rc "T6.7 merge-check conflict detection" "$LAST_RC" 0
validate_json "T6.7 merge-check conflict JSON" "$LAST_OUT"
assert_contains "T6.7 mergeable:false on conflict" "$LAST_OUT" '"mergeable":false'
assert_contains "T6.7 lists conflicting file app.txt" "$LAST_OUT" '"app.txt"'

# Cross-platform write mutex contention -> exit 3 (busy_retryable)
mkdir -p "$_wt_common/agyis-write.lock.d"
printf '99999\n' > "$_wt_common/agyis-write.lock.d/pid"
printf '%s\n' "$(date +%s)" > "$_wt_common/agyis-write.lock.d/epoch"
printf 'sibling-agent\n' > "$_wt_common/agyis-write.lock.d/cmd"
run_capture env AGYIS_LOCK_TIMEOUT_SEC=1 sh "$RESCUE" create --repo "$T6" contention-test
assert_rc "T6.8 mutex contention returns exit 3" "$LAST_RC" 3
validate_json "T6.8 busy_retryable JSON" "$LAST_OUT"
assert_contains "T6.8 error_code busy_retryable" "$LAST_OUT" '"error_code":"busy_retryable"'
rm -rf "$_wt_common/agyis-write.lock.d"

# Clean remove (preserving unmerged branch returns exit 2 when --delete-branch requested, exit 0 without)
run_capture sh "$LANE" remove --repo "$T6" agent-ui
assert_rc "T6.9 clean lane removal" "$LAST_RC" 0
validate_json "T6.9 remove JSON" "$LAST_OUT"

# ------------------------------------------------------------------
# T7: Offline Remote Detection & Embedded Credential Redaction
# ------------------------------------------------------------------
printf '\n--- T7: Offline Remote Detection & Credential Redaction ---\n'
T7="$SANDBOX_ROOT/t7-remotes"
init_clean_repo "$T7"
FAKE_GLPAT="$(printf '%s%s' 'glpat-' 'TokenValue99')"
git -C "$T7" remote add origin "https://alice:SuperSecretPass99@github.com/agyis-labs/demo.git"
git -C "$T7" remote add mirror "https://${FAKE_GLPAT}@gitlab.com/agyis-labs/demo.git"
git -C "$T7" remote add forge "git@codeberg.org:agyis-labs/demo.git"

run_capture sh "$PREFLIGHT" --repo "$T7"
assert_rc "T7.1 offline preflight with remotes" "$LAST_RC" 0
validate_json "T7.1 remote JSON" "$LAST_OUT"
assert_contains "T7.1 primary host_provider github" "$LAST_OUT" '"host_provider":"github"'
assert_contains "T7.1 embedded_credential_detected:true" "$LAST_OUT" '"embedded_credential_detected":true'
assert_contains "T7.1 redacts github credentials" "$LAST_OUT" 'https://REDACTED@github.com/agyis-labs/demo.git'
assert_contains "T7.1 redacts gitlab credentials" "$LAST_OUT" 'https://REDACTED@gitlab.com/agyis-labs/demo.git'
assert_contains "T7.1 detects codeberg provider" "$LAST_OUT" '"host_provider":"codeberg"'
assert_not_contains "T7.1 never leaks github password" "$LAST_OUT" 'SuperSecretPass99'
assert_not_contains "T7.1 never leaks gitlab token" "$LAST_OUT" "$FAKE_GLPAT"

# SSH-only repo must NOT set embedded_credential_detected
T7_SSH="$SANDBOX_ROOT/t7-ssh-only"
init_clean_repo "$T7_SSH"
git -C "$T7_SSH" remote add origin "git@codeberg.org:agyis-labs/demo.git"
run_capture sh "$PREFLIGHT" --repo "$T7_SSH"
assert_rc "T7.2 preflight SSH-only remote" "$LAST_RC" 0
assert_contains "T7.2 SSH remote has embedded_credential_detected:false" "$LAST_OUT" '"embedded_credential_detected":false'

# ------------------------------------------------------------------
# T8: Cloud-Sync Warning & Windows Git Bash / NTFS Handle Handling
# ------------------------------------------------------------------
printf '\n--- T8: Cloud-Sync Path & Windows NTFS Handle Hazards ---\n'
T8_CLOUD="$SANDBOX_ROOT/OneDrive/my-game"
init_clean_repo "$T8_CLOUD"
run_capture sh "$PREFLIGHT" --repo "$T8_CLOUD"
assert_rc "T8.1 preflight inside OneDrive path" "$LAST_RC" 0
validate_json "T8.1 OneDrive JSON" "$LAST_OUT"
assert_contains "T8.1 detects cloud_sync_path:onedrive" "$LAST_OUT" '"cloud_sync_path":"onedrive"'

# Cross-platform test of NTFS open-handle stderr parsing via mock git shim on checkout-index
T8_LOCK="$SANDBOX_ROOT/t8-ntfs-handle"
init_clean_repo "$T8_LOCK"
printf 'v1\n' > "$T8_LOCK/locked.txt"
git -C "$T8_LOCK" add locked.txt
git -C "$T8_LOCK" commit -m "base" >/dev/null
run_capture sh "$RESCUE" create --repo "$T8_LOCK" snap-lock
LOCK_SNAP_REF="$(printf '%s' "$LAST_OUT" | sed -n 's/.*"ref":"\([^"]*\)".*/\1/p')"

REAL_GIT="$(command -v git)"
LOCK_SHIM_DIR="$SANDBOX_ROOT/ntfs-git-shim"
mkdir -p "$LOCK_SHIM_DIR"
cat <<EOF > "$LOCK_SHIM_DIR/git"
#!/bin/sh
for _arg in "\$@"; do
  if [ "\$_arg" = "checkout-index" ]; then
    printf "error: unlink of file 'locked.txt' failed: Permission denied\n" >&2
    exit 128
  fi
done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$LOCK_SHIM_DIR/git"

run_capture env PATH="$LOCK_SHIM_DIR:$PATH" sh "$RESCUE" restore --repo "$T8_LOCK" "$LOCK_SNAP_REF"
assert_rc "T8.2 NTFS open-handle failure returns exit 1" "$LAST_RC" 1
validate_json "T8.2 win_file_handle_locked JSON" "$LAST_OUT"
assert_contains "T8.2 error_code win_file_handle_locked" "$LAST_OUT" '"error_code":"win_file_handle_locked"'
assert_contains "T8.2 offending_path locked.txt" "$LAST_OUT" '"offending_path":"locked.txt"'

# Native Windows Git Bash assertions when running on windows-latest
if is_windows_env; then
  T8_WIN="$SANDBOX_ROOT/t8-win-native"
  init_clean_repo "$T8_WIN"
  git -C "$T8_WIN" config --local core.longpaths false
  run_capture sh "$PREFLIGHT" --repo "$T8_WIN"
  assert_rc "T8.3 Windows native preflight" "$LAST_RC" 0
  validate_json "T8.3 Windows native JSON" "$LAST_OUT"
  assert_contains "T8.3 detects os:windows_git_bash" "$LAST_OUT" '"os":"windows_git_bash"'
  assert_contains "T8.3 warns on core.longpaths != true" "$LAST_OUT" 'core.longpaths'
fi

# ------------------------------------------------------------------
# T9: Hammer Reviewer Defect-Ledger Regressions (P0 #1-#4, P1 #5-#12, P2 #14-#17)
# ------------------------------------------------------------------
printf '\n--- T9: Regression Suite (All Remediated Defects) ---\n'

# T9.1 (P0 #1): Pre-.gitignore restore preserves newly ignored .env.local + fail-closed ls-tree
T9_1="$SANDBOX_ROOT/t9-1-rescue-ignore"
init_clean_repo "$T9_1"
printf '*.log\n' > "$T9_1/.gitignore"
printf 'app-v1\n' > "$T9_1/app.txt"
git -C "$T9_1" add .gitignore app.txt
git -C "$T9_1" commit -m "v1 before env.local ignore" >/dev/null

run_capture sh "$RESCUE" create --repo "$T9_1" old-ignore-snap
assert_rc "T9.1 create pre-.gitignore snapshot" "$LAST_RC" 0
SNAP_OLD="$(printf '%s' "$LAST_OUT" | sed -n 's/.*"ref":"\([^"]*\)".*/\1/p')"

printf '*.log\n.env.local\n' > "$T9_1/.gitignore"
printf 'app-v2\n' > "$T9_1/app.txt"
printf 'LOCAL_ONLY=keep_me\n' > "$T9_1/.env.local"
printf 'post-snap-junk\n' > "$T9_1/post.txt"

run_capture sh "$RESCUE" restore --repo "$T9_1" "$SNAP_OLD"
assert_rc "T9.1 restore across older .gitignore succeeds" "$LAST_RC" 0
validate_json "T9.1 restore JSON" "$LAST_OUT"
assert_contains "T9.1 app.txt restored to v1" "$(cat "$T9_1/app.txt")" 'app-v1'
if [ ! -e "$T9_1/post.txt" ]; then pass "T9.1 post-snap non-ignored file removed"; else fail "T9.1 post.txt still exists"; fi
if [ -f "$T9_1/.env.local" ] && grep -Fq 'LOCAL_ONLY=keep_me' "$T9_1/.env.local"; then
  pass "T9.1 newly ignored .env.local preserved across older-.gitignore restore"
else
  fail "T9.1 .env.local was lost during older-.gitignore restore!"
fi

# T9.1b: Fail-closed when git ls-tree fails during restore (never deletes working files!)
FAIL_LSTREE_SHIM="$SANDBOX_ROOT/fail-lstree-shim"
mkdir -p "$FAIL_LSTREE_SHIM"
cat <<EOF > "$FAIL_LSTREE_SHIM/git"
#!/bin/sh
for _arg in "\$@"; do
  if [ "\$_arg" = "ls-tree" ]; then
    printf "fatal: simulated ls-tree error\n" >&2
    exit 128
  fi
done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$FAIL_LSTREE_SHIM/git"
run_capture env PATH="$FAIL_LSTREE_SHIM:$PATH" sh "$RESCUE" restore --repo "$T9_1" "$SNAP_OLD"
assert_rc "T9.1b restore fails closed on ls-tree error" "$LAST_RC" 1
validate_json "T9.1b ls-tree fail JSON" "$LAST_OUT"
assert_contains "T9.1b error_code runtime_error" "$LAST_OUT" '"error_code":"runtime_error"'
if [ -f "$T9_1/app.txt" ]; then pass "T9.1b app.txt intact after ls-tree failure"; else fail "T9.1b app.txt deleted on ls-tree error"; fi

# T9.2 (P0 #2): .git/ directory and bare repo fail-closed in 4 scripts & accurate preflight
T9_BARE="$SANDBOX_ROOT/t9-2-bare.git"
git init --bare "$T9_BARE" >/dev/null 2>&1

for _nonwt in "$T9_1/.git" "$T9_BARE"; do
  run_capture sh "$GUARD" --repo "$_nonwt"
  assert_rc "T9.2 git-guard rejects non-work-tree ($_nonwt)" "$LAST_RC" 1
  assert_contains "T9.2 git-guard error_code not_a_git_repo" "$LAST_OUT" '"error_code":"not_a_git_repo"'

  run_capture sh "$RESCUE" list --repo "$_nonwt"
  assert_rc "T9.2 git-rescue rejects non-work-tree ($_nonwt)" "$LAST_RC" 1
  assert_contains "T9.2 git-rescue error_code not_a_git_repo" "$LAST_OUT" '"error_code":"not_a_git_repo"'

  run_capture sh "$LANE" list --repo "$_nonwt"
  assert_rc "T9.2 git-worktree-lane rejects non-work-tree ($_nonwt)" "$LAST_RC" 1
  assert_contains "T9.2 git-worktree-lane error_code not_a_git_repo" "$LAST_OUT" '"error_code":"not_a_git_repo"'

  run_capture sh "$IGNORE" audit --repo "$_nonwt"
  assert_rc "T9.2 git-ignore rejects non-work-tree ($_nonwt)" "$LAST_RC" 1
  assert_contains "T9.2 git-ignore error_code not_a_git_repo" "$LAST_OUT" '"error_code":"not_a_git_repo"'
done

run_capture sh "$PREFLIGHT" --repo "$T9_BARE"
assert_rc "T9.2 preflight on bare repo" "$LAST_RC" 0
validate_json "T9.2 bare preflight JSON" "$LAST_OUT"
assert_contains "T9.2 bare repo reports is_bare_repo:true" "$LAST_OUT" '"is_bare_repo":true'
assert_contains "T9.2 bare repo reports repo_root:null" "$LAST_OUT" '"repo_root":null'

run_capture sh "$PREFLIGHT" --repo "$T9_1/.git"
assert_rc "T9.2 preflight inside .git dir" "$LAST_RC" 0
validate_json "T9.2 .git preflight JSON" "$LAST_OUT"
assert_contains "T9.2 .git dir reports is_bare_repo:false" "$LAST_OUT" '"is_bare_repo":false'
assert_contains "T9.2 .git dir reports repo_root:null" "$LAST_OUT" '"repo_root":null'

# T9.3 (P0 #3): has_commits:false on unborn repo & fail-closed write-tree
T9_UNBORN="$SANDBOX_ROOT/t9-3-unborn"
init_clean_repo "$T9_UNBORN"
run_capture sh "$PREFLIGHT" --repo "$T9_UNBORN"
assert_rc "T9.3 preflight on unborn repo" "$LAST_RC" 0
validate_json "T9.3 unborn preflight JSON" "$LAST_OUT"
assert_contains "T9.3 unborn repo reports in_git_repo:true" "$LAST_OUT" '"in_git_repo":true'
assert_contains "T9.3 unborn repo reports has_commits:false" "$LAST_OUT" '"has_commits":false'
assert_contains "T9.3 unborn repo reports head_sha:null" "$LAST_OUT" '"head_sha":null'

FAIL_WT_SHIM="$SANDBOX_ROOT/fail-wt-shim"
mkdir -p "$FAIL_WT_SHIM"
cat <<EOF > "$FAIL_WT_SHIM/git"
#!/bin/sh
for _arg in "\$@"; do
  if [ "\$_arg" = "write-tree" ]; then
    printf "fatal: simulated write-tree error\n" >&2
    exit 128
  fi
done
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$FAIL_WT_SHIM/git"
run_capture env PATH="$FAIL_WT_SHIM:$PATH" sh "$RESCUE" create --repo "$T9_1" wt-fail-test
assert_rc "T9.3b rescue create fails closed on write-tree error" "$LAST_RC" 1
validate_json "T9.3b write-tree fail JSON" "$LAST_OUT"
assert_contains "T9.3b error_code runtime_error" "$LAST_OUT" '"error_code":"runtime_error"'

# T9.4 (P0 #4): user_lines negation precedence + !.env.example preservation + orphan sentinel safety
T9_4="$SANDBOX_ROOT/t9-4-ignore-precedence"
init_clean_repo "$T9_4"
printf '!important.log\n!.env.example\n' > "$T9_4/.gitignore"
run_capture sh "$IGNORE" apply --repo "$T9_4" --stacks base-secrets
assert_rc "T9.4 git-ignore apply with user negations" "$LAST_RC" 0
validate_json "T9.4 apply JSON" "$LAST_OUT"

_end_ln="$(awk '/managed-ignore-end/ { print NR; exit }' "$T9_4/.gitignore")"
_usr_ln="$(awk '$0 == "!important.log" { print NR; exit }' "$T9_4/.gitignore")"
if [ -n "$_end_ln" ] && [ -n "$_usr_ln" ] && [ "$_end_ln" -lt "$_usr_ln" ]; then
  pass "T9.4 managed block placed BEFORE user_lines (line $_end_ln < line $_usr_ln)"
else
  fail "T9.4 expected managed block before user_lines (end=$_end_ln, user=$_usr_ln)"
fi

_managed_has_neg="$(awk '
  /managed-ignore-start/ { in_b = 1; next }
  /managed-ignore-end/ { in_b = 0; next }
  in_b && $0 == "!.env.example" { found = 1 }
  END { print found + 0 }
' "$T9_4/.gitignore")"
if [ "$_managed_has_neg" -eq 1 ]; then
  pass "T9.4 managed block retains !.env.example even when user also has it"
else
  fail "T9.4 !.env.example was omitted from managed block"
fi

printf 'keep log\n' > "$T9_4/important.log"
run_capture sh "$IGNORE" explain --repo "$T9_4" important.log
assert_rc "T9.4 explain user-negated important.log" "$LAST_RC" 0
assert_contains "T9.4 user !important.log outranks managed *.log (ignored:false)" "$LAST_OUT" '"ignored":false'
assert_contains "T9.4 user !important.log reports is_negated:true" "$LAST_OUT" '"is_negated":true'

T9_4B="$SANDBOX_ROOT/t9-4b-orphan-sentinel"
init_clean_repo "$T9_4B"
printf '# >>> agyis-do-the-git-thing (managed-ignore-start) >>>\nkeep-my-orphan-rule/\n' > "$T9_4B/.gitignore"
run_capture sh "$IGNORE" apply --repo "$T9_4B" --stacks base-secrets
assert_rc "T9.4b apply with orphan start sentinel" "$LAST_RC" 0
validate_json "T9.4b orphan sentinel JSON" "$LAST_OUT"
assert_contains "T9.4b preserves lines after orphan sentinel" "$(cat "$T9_4B/.gitignore")" 'keep-my-orphan-rule/'
assert_contains "T9.4b emits orphan sentinel warning" "$LAST_OUT" 'Orphan managed-ignore start sentinel'

# T9.5 (P1 #5): Secret regex boundaries (no false positive on normal kebab words, real tokens caught)
T9_5="$SANDBOX_ROOT/t9-5-regex-boundaries"
init_clean_repo "$T9_5"
printf 'readme\n' > "$T9_5/README.md"
git -C "$T9_5" add README.md
git -C "$T9_5" commit -m "init" >/dev/null
cat <<'EOF' > "$T9_5/names.ts"
export const a = "task-configuration-manager";
export const b = "flask-sqlalchemy-extension";
export const c = "disk-partition-allocator";
export const d = "sk-kebab-case-config-value";
EOF
run_capture sh "$GUARD" --repo "$T9_5" --mode all
assert_rc "T9.5 guard does not false-positive on task-/flask-/disk-/kebab identifiers" "$LAST_RC" 0
validate_json "T9.5 non-FP JSON" "$LAST_OUT"
assert_contains "T9.5 secret_findings_count:0" "$LAST_OUT" '"secret_findings_count":0'

FAKE_PROJ_SK="$(printf '%s%s' 'sk-' 'proj-abc_def-1234567890')"
printf 'export const REAL = "%s";\n' "$FAKE_PROJ_SK" > "$T9_5/real.ts"
run_capture sh "$GUARD" --repo "$T9_5" --mode all
assert_rc "T9.5b guard still catches sk-proj-... token" "$LAST_RC" 2
assert_contains "T9.5b reports openai_or_sk_key" "$LAST_OUT" '"rule":"openai_or_sk_key"'
assert_not_contains "T9.5b never echoes secret" "$LAST_OUT" "$FAKE_PROJ_SK"
rm -f "$T9_5/real.ts"

# T9.6 (P1 #6): Binary blob (< 2 MiB) with NUL + non-UTF-8 bytes skipped cleanly
printf '\000\377\200\201\000%s%s\000\n' 'sk-' '1234567890abcdefghij' > "$T9_5/binary.dat"
run_capture sh "$GUARD" --repo "$T9_5" --mode all
assert_rc "T9.6 guard skips NUL-containing binary blob cleanly" "$LAST_RC" 0
validate_json "T9.6 binary skip JSON" "$LAST_OUT"
rm -f "$T9_5/binary.dat"

# T9.7 (P1 #7): git-ignore explain on tracked .env via --no-index + backslash-escaped pattern safety
T9_7="$SANDBOX_ROOT/t9-7-explain-tracked"
init_clean_repo "$T9_7"
printf '.env\n\\#literal-hash\n' > "$T9_7/.gitignore"
printf 'SECRET=1\n' > "$T9_7/.env"
printf 'hashfile\n' > "$T9_7/#literal-hash"
git -C "$T9_7" add -f .gitignore .env
git -C "$T9_7" commit -m "track env" >/dev/null
run_capture sh "$IGNORE" explain --repo "$T9_7" .env
assert_rc "T9.7 explain on tracked .env" "$LAST_RC" 0
validate_json "T9.7 explain tracked JSON" "$LAST_OUT"
assert_contains "T9.7 reports tracked:true" "$LAST_OUT" '"tracked":true'
assert_contains "T9.7 reports ignored:true via --no-index" "$LAST_OUT" '"ignored":true'
assert_contains "T9.7 reports matching pattern .env" "$LAST_OUT" '"pattern":".env"'
assert_contains "T9.7 message notes tracked shadows ignore rule" "$LAST_OUT" 'shadows'

run_capture sh "$IGNORE" explain --repo "$T9_7" '#literal-hash'
assert_rc "T9.7b explain on backslash-escaped pattern \\#literal-hash" "$LAST_RC" 0
validate_json "T9.7b explain backslash pattern JSON (zero stderr warnings)" "$LAST_OUT"
assert_contains "T9.7b reports ignored:true" "$LAST_OUT" '"ignored":true'
assert_contains "T9.7b preserves escaped pattern \\#literal-hash" "$LAST_OUT" '"pattern":"\\#literal-hash"'

# T9.8 (P1 #8 & P2 #15a): p@ssword + uppercase HTTPS:// / SSH:// redaction + host-only classify_provider
T9_8="$SANDBOX_ROOT/t9-8-redact-provider"
init_clean_repo "$T9_8"
git -C "$T9_8" remote add origin "HTTPS://alice:p@sSw0rdUnique99@github.com/org/repo.git"
git -C "$T9_8" remote add mirror "https://codeberg.org/u/github.mirror.git"
git -C "$T9_8" remote add sshcred "SSH://bob:sec@ret99@gitlab.com/org/repo.git"
run_capture sh "$PREFLIGHT" --repo "$T9_8"
assert_rc "T9.8 preflight with complex credentials and mirror URL" "$LAST_RC" 0
validate_json "T9.8 preflight JSON" "$LAST_OUT"
assert_contains "T9.8 redacts HTTPS://alice:p@sSw0rdUnique99@" "$LAST_OUT" 'HTTPS://REDACTED@github.com/org/repo.git'
assert_contains "T9.8 redacts SSH://bob:sec@ret99@" "$LAST_OUT" 'SSH://REDACTED@gitlab.com/org/repo.git'
assert_not_contains "T9.8 never leaks sSw0rdUnique99 tail" "$LAST_OUT" 'sSw0rdUnique99'
assert_not_contains "T9.8 never leaks ret99 tail" "$LAST_OUT" 'ret99'
assert_contains "T9.8 classifies codeberg.org/u/github.mirror.git as codeberg" "$LAST_OUT" '"name":"mirror","fetch_url":"https://codeberg.org/u/github.mirror.git","push_url":"https://codeberg.org/u/github.mirror.git","host_provider":"codeberg"'

# T9.9 (P1 #9 & P2 #16c): agent vs agent-ui non-collision + leading-dot .git slug rejection
T9_9="$SANDBOX_ROOT/t9-9-lane-match"
init_clean_repo "$T9_9"
printf 'base\n' > "$T9_9/a.txt"
git -C "$T9_9" add a.txt
git -C "$T9_9" commit -m "init" >/dev/null

run_capture sh "$LANE" create --repo "$T9_9" .git
assert_rc "T9.9 rejects leading-dot slug .git" "$LAST_RC" 2
assert_contains "T9.9 .git error_code invalid_or_reserved_slug" "$LAST_OUT" '"error_code":"invalid_or_reserved_slug"'

run_capture sh "$LANE" create --repo "$T9_9" agent-ui
assert_rc "T9.9 creates agent-ui lane" "$LAST_RC" 0

run_capture sh "$LANE" status --repo "$T9_9" agent
assert_rc "T9.9 status agent does NOT match agent-ui" "$LAST_RC" 1
assert_contains "T9.9 status agent returns lane_not_found" "$LAST_OUT" '"error_code":"lane_not_found"'

run_capture sh "$LANE" merge-check --repo "$T9_9" agent
assert_rc "T9.9 merge-check agent does NOT match agent-ui" "$LAST_RC" 1
assert_contains "T9.9 merge-check agent returns lane_not_found" "$LAST_OUT" '"error_code":"lane_not_found"'

run_capture sh "$LANE" remove --repo "$T9_9" agent
assert_rc "T9.9 remove agent does NOT match agent-ui" "$LAST_RC" 1
assert_contains "T9.9 remove agent returns lane_not_found" "$LAST_OUT" '"error_code":"lane_not_found"'

run_capture sh "$LANE" remove --repo "$T9_9" agent-ui
assert_rc "T9.9 removes agent-ui cleanly" "$LAST_RC" 0

# T9.10 (P1 #10): acquire_write_mutex EACCES fails fast instead of spinning 10s
if ! is_windows_env && [ "$(id -u)" -ne 0 ]; then
  chmod 555 "$T9_9/.git"
  _t0="$(date +%s)"
  run_capture env AGYIS_LOCK_TIMEOUT_SEC=10 sh "$RESCUE" create --repo "$T9_9" eacces-fast-fail
  _t1="$(date +%s)"
  chmod 755 "$T9_9/.git"
  assert_rc "T9.10 mutex EACCES returns exit 1 runtime_error" "$LAST_RC" 1
  validate_json "T9.10 EACCES JSON" "$LAST_OUT"
  assert_contains "T9.10 error_code runtime_error" "$LAST_OUT" '"error_code":"runtime_error"'
  if [ "$((_t1 - _t0))" -lt 5 ]; then
    pass "T9.10 mutex EACCES failed fast ($((_t1 - _t0))s < 5s)"
  else
    fail "T9.10 mutex EACCES spun for $((_t1 - _t0))s instead of failing fast"
  fi
else
  printf '[SKIP] T9.10 skipped on Windows or root user\n'
fi

# T9.11 (P1 #11): .npmrc secret, staged-then-bloated working file, symlink skip, unborn git rm --cached hint
T9_11U="$SANDBOX_ROOT/t9-11-unborn-guard"
init_clean_repo "$T9_11U"
printf 'SECRET=1\n' > "$T9_11U/.env"
git -C "$T9_11U" add .env
run_capture sh "$GUARD" --repo "$T9_11U" --mode staged
assert_rc "T9.11 unborn staged .env blocked" "$LAST_RC" 2
assert_contains "T9.11 remediation uses git rm --cached" "$LAST_OUT" 'git rm --cached'
assert_not_contains "T9.11 remediation avoids git reset HEAD" "$LAST_OUT" 'git reset HEAD'

T9_11="$SANDBOX_ROOT/t9-11-guard-parity"
init_clean_repo "$T9_11"
printf 'ok\n' > "$T9_11/README.md"
git -C "$T9_11" add README.md
git -C "$T9_11" commit -m "init" >/dev/null

printf '//registry.npmjs.org/:_authToken=placeholder\n' > "$T9_11/.npmrc"
run_capture sh "$GUARD" --repo "$T9_11" --mode working
assert_rc "T9.11b guard blocks .npmrc as sensitive_filename" "$LAST_RC" 2
assert_contains "T9.11b reports sensitive_filename for .npmrc" "$LAST_OUT" '"rule":"sensitive_filename"'
rm -f "$T9_11/.npmrc"

# Stage small file (< 10 MiB), then bloat working copy to 11 MiB -> must still block in --mode all!
printf 'small staged payload\n' > "$T9_11/grow.dat"
git -C "$T9_11" add grow.dat
dd if=/dev/zero of="$T9_11/grow.dat" bs=1048576 count=11 2>/dev/null
run_capture sh "$GUARD" --repo "$T9_11" --mode all --max-mb 10
assert_rc "T9.11c guard catches staged-small-then-bloated working file" "$LAST_RC" 2
assert_contains "T9.11c error_code bloat_detected" "$LAST_OUT" '"error_code":"bloat_detected"'
git -C "$T9_11" rm -f grow.dat >/dev/null 2>&1 || rm -f "$T9_11/grow.dat"

# Symlink to large external file must NOT be followed
if ! is_windows_env; then
  dd if=/dev/zero of="$SANDBOX_ROOT/external-huge.bin" bs=1048576 count=11 2>/dev/null
  ln -s "$SANDBOX_ROOT/external-huge.bin" "$T9_11/ext-link.bin"
  run_capture sh "$GUARD" --repo "$T9_11" --mode working --max-mb 10
  assert_rc "T9.11d guard ignores symlinks in working tree" "$LAST_RC" 0
  rm -f "$T9_11/ext-link.bin" "$SANDBOX_ROOT/external-huge.bin"
else
  printf '[SKIP] T9.11d skipped on Windows\n'
fi

# T9.12 (P1 #12): git-preflight.sh git_not_installed structured payload
_t9_12_ran="false"
if is_windows_env; then
  if [ -x /usr/bin/sh ] && [ ! -e /usr/bin/git ] && [ ! -e /usr/bin/git.exe ]; then
    run_capture env PATH="/usr/bin" /usr/bin/sh "$PREFLIGHT" --repo "$T9_11"
    _t9_12_ran="true"
  else
    printf '[SKIP] T9.12 skipped on Windows because /usr/bin contains git\n'
  fi
else
  NO_GIT_BIN="$SANDBOX_ROOT/no-git-bin"
  mkdir -p "$NO_GIT_BIN"
  for _tool in sh uname tr awk sed cut wc head tail find mktemp rm cp mkdir cat grep od date dd dirname basename touch sleep; do
    _tpath="$(command -v "$_tool" 2>/dev/null || printf '')"
    if [ -n "$_tpath" ] && [ -x "$_tpath" ]; then
      ln -sf "$_tpath" "$NO_GIT_BIN/$_tool"
    fi
  done
  run_capture env PATH="$NO_GIT_BIN" "$NO_GIT_BIN/sh" "$PREFLIGHT" --repo "$T9_11"
  _t9_12_ran="true"
fi
if [ "$_t9_12_ran" = "true" ]; then
  assert_rc "T9.12 preflight without git exits 1" "$LAST_RC" 1
  validate_json "T9.12 git_not_installed JSON" "$LAST_OUT"
  assert_contains "T9.12 error_code git_not_installed" "$LAST_OUT" '"error_code":"git_not_installed"'
  assert_contains "T9.12 git_installed:false" "$LAST_OUT" '"git_installed":false'
  assert_contains "T9.12 includes os field" "$LAST_OUT" '"os":"'
  assert_contains "T9.12 includes is_windows field" "$LAST_OUT" '"is_windows":'
  assert_contains "T9.12 includes cwd field" "$LAST_OUT" '"cwd":"'
  assert_contains "T9.12 includes cloud_sync_path field" "$LAST_OUT" '"cloud_sync_path":'
fi

# T9.13 (P2 #14 & #16e): color.ui=always immunity, RFC 8259 control-char escaping & restore rejects ~1 suffix
git -C "$T9_11" config --local color.ui always
run_capture sh "$PREFLIGHT" --repo "$T9_11"
assert_rc "T9.13 preflight immune to color.ui=always" "$LAST_RC" 0
validate_json "T9.13 color.ui=always preflight JSON" "$LAST_OUT"
run_capture sh "$GUARD" --repo "$T9_11"
assert_rc "T9.13 guard immune to color.ui=always" "$LAST_RC" 0
validate_json "T9.13 color.ui=always guard JSON" "$LAST_OUT"

_esc_arg="$(printf 'nonexistent-\033-ctrl-path')"
run_capture sh "$PREFLIGHT" --repo "$_esc_arg"
assert_rc "T9.13a preflight escapes ASCII control chars in JSON" "$LAST_RC" 1
validate_json "T9.13a control-char JSON" "$LAST_OUT"
assert_contains "T9.13a encodes ESC as \\u001b" "$LAST_OUT" '\u001b'

run_capture sh "$RESCUE" restore --repo "$T9_1" "${SNAP_OLD}~1"
assert_rc "T9.13b rescue restore rejects ~1 suffix" "$LAST_RC" 1
validate_json "T9.13b ~1 rejection JSON" "$LAST_OUT"
assert_contains "T9.13b error_code ref_not_found" "$LAST_OUT" '"error_code":"ref_not_found"'

printf '\n=== Behavioral Test Summary: %d passed, %d failed ===\n' "$PASS_CNT" "$FAIL_CNT"
[ "$FAIL_CNT" -eq 0 ]
