#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# scripts/validate-all.sh — Local mirror of CI spec validation, POSIX lint, and behavioral tests.
set -eu

REPO_ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd | tr -d '\r')"
SKILL_DIR="$REPO_ROOT/skills/do-the-git-thing"
SKILL_MD="$SKILL_DIR/SKILL.md"
SKIP_TESTS="false"
REQUIRE_SKILLS_REF="${REQUIRE_SKILLS_REF:-0}"
REQUIRE_SHELLCHECK="${REQUIRE_SHELLCHECK:-0}"

while [ $# -gt 0 ]; do
  case "$1" in
    --skip-tests) SKIP_TESTS="true" ;;
    -h|--help)
      printf 'Usage: sh scripts/validate-all.sh [--skip-tests]\n' >&2
      exit 0
      ;;
    *)
      printf 'Unknown argument: %s\n' "$1" >&2
      exit 1
      ;;
  esac
  shift
done

PASS_CNT=0
FAIL_CNT=0

pass() {
  PASS_CNT="$((PASS_CNT + 1))"
  printf '[PASS] %s\n' "$1"
}

fail() {
  FAIL_CNT="$((FAIL_CNT + 1))"
  printf '[FAIL] %s\n' "$1" >&2
}

printf '=== agyis-labs/skills validation ===\n'

# 1. Verify .gitattributes enforces LF on *.sh
if [ -f "$REPO_ROOT/.gitattributes" ] && grep -Eq '^\*\.sh[[:space:]]+text[[:space:]]+eol=lf' "$REPO_ROOT/.gitattributes"; then
  pass ".gitattributes enforces *.sh text eol=lf"
else
  fail ".gitattributes missing '*.sh text eol=lf'"
fi

# 2. Verify all .sh files have LF line endings (zero CR bytes) and pass sh -n
TMP_LIST=""
FM_TMP=""
ORPHAN_LIST=""
# shellcheck disable=SC2329
cleanup() {
  if [ -n "${TMP_LIST:-}" ]; then rm -f "$TMP_LIST"; fi
  if [ -n "${FM_TMP:-}" ]; then rm -f "$FM_TMP"; fi
  if [ -n "${ORPHAN_LIST:-}" ]; then rm -f "$ORPHAN_LIST"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

TMP_LIST="$(mktemp)"
find "$REPO_ROOT/scripts" "$REPO_ROOT/tests" "$REPO_ROOT/skills" -type f -name '*.sh' | sort > "$TMP_LIST"

LF_BAD=0
SYN_BAD=0
DASH_BAD=0
SC_BAD=0
HAS_DASH="false"
HAS_SC="false"
command -v dash >/dev/null 2>&1 && HAS_DASH="true"
SC_BIN=""
if command -v shellcheck >/dev/null 2>&1; then
  HAS_SC="true"
  SC_BIN="shellcheck"
elif command -v uvx >/dev/null 2>&1; then
  if uvx --from shellcheck-py shellcheck --version >/dev/null 2>&1; then
    HAS_SC="true"
    SC_BIN="uvx --from shellcheck-py shellcheck"
  fi
fi

while IFS= read -r _sh; do
  [ -n "$_sh" ] || continue
  _cr="$(LC_ALL=C tr -cd '\r' < "$_sh" | wc -c | LC_ALL=C tr -d ' \t\r\n')"
  if [ "$_cr" -gt 0 ]; then
    fail "CRLF detected in $_sh ($_cr CR bytes)"
    LF_BAD="$((LF_BAD + 1))"
  fi
  if ! sh -n "$_sh" 2>&1; then
    fail "sh -n syntax check failed: $_sh"
    SYN_BAD="$((SYN_BAD + 1))"
  fi
  if [ "$HAS_DASH" = "true" ]; then
    if ! dash -n "$_sh" 2>&1; then
      fail "dash -n syntax check failed: $_sh"
      DASH_BAD="$((DASH_BAD + 1))"
    fi
  fi
  if [ "$HAS_SC" = "true" ]; then
    if [ "$SC_BIN" = "shellcheck" ]; then
      if ! shellcheck -s sh "$_sh" 2>&1; then
        fail "shellcheck -s sh failed: $_sh"
        SC_BAD="$((SC_BAD + 1))"
      fi
    else
      if ! uvx --from shellcheck-py shellcheck -s sh "$_sh" 2>&1; then
        fail "shellcheck -s sh failed: $_sh"
        SC_BAD="$((SC_BAD + 1))"
      fi
    fi
  fi
done < "$TMP_LIST"

[ "$LF_BAD" -eq 0 ] && pass "All shell scripts use strict LF line endings"
[ "$SYN_BAD" -eq 0 ] && pass "All shell scripts pass sh -n"
if [ "$HAS_DASH" = "true" ] && [ "$DASH_BAD" -eq 0 ]; then
  pass "All shell scripts pass dash -n"
fi
if [ "$HAS_SC" = "true" ]; then
  [ "$SC_BAD" -eq 0 ] && pass "All shell scripts pass shellcheck -s sh"
elif [ "$REQUIRE_SHELLCHECK" = "1" ]; then
  fail "shellcheck required (REQUIRE_SHELLCHECK=1) but not installed"
else
  printf '[INFO] shellcheck not installed locally; skipping shellcheck (enforced in CI)\n'
fi

# 3. Forbidden-construct static audit on skill scripts
FORBID_BAD=0
for _ss in "$SKILL_DIR"/scripts/*.sh; do
  [ -f "$_ss" ] || continue
  # Strip pure comment lines when checking command usage
  _code="$(grep -v '^[[:space:]]*#' "$_ss" || [ $? -eq 1 ])"
  if printf '%s\n' "$_code" | grep -Eq '(^|[[:space:];|&`\(])(flock|jq|python|python3|node)([[:space:]]|$)'; then
    fail "Forbidden external dependency found in $_ss"
    FORBID_BAD="$((FORBID_BAD + 1))"
  fi
  if printf '%s\n' "$_code" | grep -Eq 'stat[[:space:]]+-[cf]'; then
    fail "GNU/BSD-divergent stat flag found in $_ss"
    FORBID_BAD="$((FORBID_BAD + 1))"
  fi
  if printf '%s\n' "$_code" | grep -Eq 'export[[:space:]]+MSYS_NO_PATHCONV|MSYS_NO_PATHCONV=0'; then
    fail "Forbidden MSYS_NO_PATHCONV usage in $_ss"
    FORBID_BAD="$((FORBID_BAD + 1))"
  fi
  if printf '%s\n' "$_code" | grep -Eq 'set[[:space:]]+-.*pipefail|(^|[[:space:]])\[\[[[:space:]]|^[[:space:]]*local[[:space:]]'; then
    fail "Non-POSIX bashism (pipefail/[[/local) found in $_ss"
    FORBID_BAD="$((FORBID_BAD + 1))"
  fi
  if ! grep -Fq 'GIT_OPTIONAL_LOCKS=0' "$_ss"; then
    fail "Missing GIT_OPTIONAL_LOCKS=0 in $_ss"
    FORBID_BAD="$((FORBID_BAD + 1))"
  fi
done
if grep -v '^[[:space:]]*#' "$SKILL_DIR/scripts/git-rescue.sh" | grep -Eq 'add[[:space:]]+-[A-Za-z]*f'; then
  fail "git-rescue.sh must never pass -f to git add"
  FORBID_BAD="$((FORBID_BAD + 1))"
fi
[ "$FORBID_BAD" -eq 0 ] && pass "Skill scripts pass zero-dependency & POSIX portability static audit"

# 4. Agent Skills Open Standard (agentskills.io v1.0) checks
if command -v skills-ref >/dev/null 2>&1; then
  if skills-ref validate "$SKILL_DIR"; then
    pass "skills-ref validate passed for do-the-git-thing"
  else
    fail "skills-ref validate failed for do-the-git-thing"
  fi
elif command -v agentskills >/dev/null 2>&1; then
  if agentskills validate "$SKILL_DIR"; then
    pass "agentskills validate passed for do-the-git-thing"
  else
    fail "agentskills validate failed for do-the-git-thing"
  fi
elif command -v uvx >/dev/null 2>&1; then
  _sr_cmd=""
  if uvx --from "git+https://github.com/agentskills/agentskills.git#subdirectory=skills-ref" skills-ref --help >/dev/null 2>&1; then
    _sr_cmd="git"
  elif uvx --from skills-ref agentskills --help >/dev/null 2>&1; then
    _sr_cmd="pypi"
  fi
  if [ "$_sr_cmd" = "git" ]; then
    if uvx --from "git+https://github.com/agentskills/agentskills.git#subdirectory=skills-ref" skills-ref validate "$SKILL_DIR"; then
      pass "skills-ref validate (via uvx) passed for do-the-git-thing"
    else
      fail "skills-ref validate (via uvx) failed for do-the-git-thing"
    fi
  elif [ "$_sr_cmd" = "pypi" ]; then
    if uvx --from skills-ref agentskills validate "$SKILL_DIR"; then
      pass "skills-ref validate (via uvx) passed for do-the-git-thing"
    else
      fail "skills-ref validate (via uvx) failed for do-the-git-thing"
    fi
  elif [ "$REQUIRE_SKILLS_REF" = "1" ]; then
    fail "skills-ref validate (via uvx) failed or unavailable while REQUIRE_SKILLS_REF=1"
  else
    printf '[INFO] skills-ref via uvx unavailable (offline or not cached); running built-in spec assertions (skills-ref enforced in CI)\n'
  fi
elif [ "$REQUIRE_SKILLS_REF" = "1" ]; then
  fail "skills-ref required (REQUIRE_SKILLS_REF=1) but neither skills-ref nor uvx found"
else
  printf '[INFO] skills-ref not installed locally; running built-in spec assertions (skills-ref enforced in CI)\n'
fi

# 4a. SKILL.md line count strictly < 400
SKILL_LINES="$(wc -l < "$SKILL_MD" | tr -d ' \t\r\n')"
if [ "$SKILL_LINES" -lt 400 ]; then
  pass "SKILL.md line count is $SKILL_LINES (< 400)"
else
  fail "SKILL.md line count is $SKILL_LINES (must be < 400)"
fi

# 4b. Frontmatter validation (name, allowed keys, description <= 1024 + first 200 chars, compatibility <= 500, no allowed-tools)
FM_TMP="$(mktemp)"
awk '
  NR == 1 && $0 == "---" { in_fm = 1; next }
  in_fm && $0 == "---" { exit }
  in_fm { print }
' "$SKILL_MD" > "$FM_TMP"

# Check disallowed / unknown top-level frontmatter keys
BAD_KEYS="$(awk '
  /^[A-Za-z0-9_-]+:/ {
    k = $0
    sub(/:.*/, "", k)
    if (k != "name" && k != "description" && k != "license" && k != "compatibility" && k != "metadata") print k
  }
' "$FM_TMP")"
if [ -z "$BAD_KEYS" ]; then
  pass "Frontmatter uses only canonical agentskills.io v1.0 keys (no allowed-tools)"
else
  fail "Unexpected frontmatter key(s): $BAD_KEYS"
fi

FM_NAME="$(awk '/^name:[[:space:]]*/ { sub(/^name:[[:space:]]*/, ""); gsub(/^["'\'']|["'\'']$/, ""); print; exit }' "$FM_TMP")"
if [ "$FM_NAME" = "do-the-git-thing" ]; then
  pass "Frontmatter name matches directory name exactly (do-the-git-thing)"
else
  fail "Frontmatter name mismatch: got '$FM_NAME'"
fi

FM_LIC="$(awk '/^license:[[:space:]]*/ { sub(/^license:[[:space:]]*/, ""); gsub(/^["'\'']|["'\'']$/, ""); print; exit }' "$FM_TMP")"
if [ "$FM_LIC" = "Apache-2.0" ]; then
  pass "Frontmatter license is Apache-2.0"
else
  fail "Frontmatter license mismatch: got '$FM_LIC'"
fi

# Extract folded YAML block scalar value cleanly
extract_yaml_field() {
  awk -v key="$1" '
    $0 ~ "^" key ":" {
      val = $0
      sub("^" key ":[[:space:]]*", "", val)
      if (val == ">-" || val == ">" || val == "|-" || val == "|") {
        collecting = 1
        out = ""
        next
      }
      gsub(/^["'\'']|["'\'']$/, "", val)
      print val
      exit
    }
    collecting {
      if ($0 ~ /^[[:space:]]+/) {
        line = $0
        sub(/^[[:space:]]+/, "", line)
        out = (out == "" ? line : out " " line)
      } else {
        collecting = 0
        print out
        exit
      }
    }
    END {
      if (collecting) print out
    }
  ' "$FM_TMP"
}

FM_DESC="$(extract_yaml_field description)"
FM_COMPAT="$(extract_yaml_field compatibility)"
rm -f "$FM_TMP"

DESC_LEN="$(printf '%s' "$FM_DESC" | wc -c | tr -d ' \t\r\n')"
COMPAT_LEN="$(printf '%s' "$FM_COMPAT" | wc -c | tr -d ' \t\r\n')"
DESC_200="$(printf '%s' "$FM_DESC" | cut -c1-200)"

if [ "$DESC_LEN" -gt 0 ] && [ "$DESC_LEN" -le 1024 ]; then
  pass "Frontmatter description length is $DESC_LEN chars (<= 1024)"
else
  fail "Frontmatter description length invalid: $DESC_LEN chars"
fi

if printf '%s' "$DESC_200" | grep -Fq 'do the git thing' && \
   printf '%s' "$DESC_200" | grep -Fq 'setup' && \
   printf '%s' "$DESC_200" | grep -Fq 'checkpoints' && \
   printf '%s' "$DESC_200" | grep -Fq 'undo' && \
   printf '%s' "$DESC_200" | grep -Fq 'worktrees' && \
   printf '%s' "$DESC_200" | grep -Fq 'recovery' && \
   printf '%s' "$DESC_200" | grep -Fq 'push'; then
  pass "Core capabilities and trigger phrase packed within first 200 chars of description"
else
  fail "First 200 chars of description missing core capability triggers: $DESC_200"
fi

if [ "$COMPAT_LEN" -gt 0 ] && [ "$COMPAT_LEN" -le 500 ]; then
  pass "Frontmatter compatibility length is $COMPAT_LEN chars (<= 500)"
else
  fail "Frontmatter compatibility length invalid: $COMPAT_LEN chars"
fi

# 4c. Zero orphaned files check across scripts/, references/, assets/
ORPHAN_CNT=0
ORPHAN_LIST="$(mktemp)"
find "$SKILL_DIR/scripts" "$SKILL_DIR/references" "$SKILL_DIR/assets" -type f | sort > "$ORPHAN_LIST"
while IFS= read -r _af; do
  [ -n "$_af" ] || continue
  _rel="${_af#"$SKILL_DIR"/}"
  _found="false"
  if grep -Fq "$_rel" "$SKILL_MD"; then
    _found="true"
  else
    for _rf in "$SKILL_DIR"/references/*.md; do
      [ -f "$_rf" ] || continue
      if grep -Fq "$_rel" "$_rf" || grep -Fq "../$_rel" "$_rf"; then
        _found="true"
        break
      fi
    done
  fi
  if [ "$_found" = "false" ]; then
    fail "Orphaned file not referenced by SKILL.md or linked references: $_rel"
    ORPHAN_CNT="$((ORPHAN_CNT + 1))"
  fi
done < "$ORPHAN_LIST"
rm -f "$ORPHAN_LIST"
[ "$ORPHAN_CNT" -eq 0 ] && pass "Zero orphaned files under scripts/, references/, and assets/"

# 5. Run behavioral test matrix
if [ "$SKIP_TESTS" = "false" ]; then
  printf '\n=== Running behavioral test suite ===\n'
  if sh "$REPO_ROOT/tests/do-the-git-thing/run-tests.sh"; then
    pass "Behavioral test suite passed"
  else
    fail "Behavioral test suite failed"
  fi
fi

printf '\n=== Summary: %d passed, %d failed ===\n' "$PASS_CNT" "$FAIL_CNT"
[ "$FAIL_CNT" -eq 0 ]
