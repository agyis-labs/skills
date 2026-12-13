#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# git-guard.sh — Secret scan, LFS-aware binary/bloat gate, and ignore integrity audit.
# Zero external dependencies (POSIX sh + git 2.25+). Zero network calls.
set -eu

export GIT_OPTIONAL_LOCKS=0
export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+${GIT_CONFIG_PARAMETERS} }'color.ui=never'"

SCRIPT_NAME="git-guard"
CMD_NAME="guard"
REPO_ARG="."
GUARD_MODE="all"
MAX_MB=10
SKIP_IGNORE_AUDIT="false"
TMP_DIR=""

# shellcheck disable=SC2329
cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

json_escape() {
  printf '%s' "$1" | LC_ALL=C tr -d '\r' | LC_ALL=C awk '
    BEGIN {
      first = 1
      for (c = 1; c < 32; c++) {
        if (c == 8 || c == 9 || c == 10 || c == 12 || c == 13) continue
        ctrl[c] = sprintf("%c", c)
        hex[c] = sprintf("\\u%04x", c)
      }
    }
    {
      s = $0
      n = split(s, p, "\\")
      out = p[1]
      for (i = 2; i <= n; i++) out = out "\\\\" p[i]
      n = split(out, p, "\"")
      out = p[1]
      for (i = 2; i <= n; i++) out = out "\\\"" p[i]
      n = split(out, p, "\t")
      out = p[1]
      for (i = 2; i <= n; i++) out = out "\\t" p[i]
      n = split(out, p, "\b")
      out = p[1]
      for (i = 2; i <= n; i++) out = out "\\b" p[i]
      n = split(out, p, "\f")
      out = p[1]
      for (i = 2; i <= n; i++) out = out "\\f" p[i]
      for (c = 1; c < 32; c++) {
        if ((c in ctrl) && index(out, ctrl[c]) > 0) {
          n = split(out, p, ctrl[c])
          tmp = p[1]
          for (i = 2; i <= n; i++) tmp = tmp hex[c] p[i]
          out = tmp
        }
      }
      if (!first) printf "\\n"
      printf "%s", out
      first = 0
    }
  '
}

json_str() {
  printf '"%s"' "$(json_escape "$1")"
}

json_str_or_null() {
  if [ -z "$1" ]; then
    printf 'null'
  else
    json_str "$1"
  fi
}

append_json_item() {
  if [ -z "$1" ]; then
    printf '%s' "$2"
  else
    printf '%s,%s' "$1" "$2"
  fi
}

WARNINGS_JSON=""
add_warning() {
  WARNINGS_JSON="$(append_json_item "$WARNINGS_JSON" "$(json_str "$1")")"
}

emit_error() {
  _ee_code="$1"
  _ee_err="$2"
  _ee_msg="$3"
  _ee_off="${4:-}"
  printf '{"schema_version":"1.0","script":%s,"command":%s,"ok":false,"exit_code":%s,"error_code":%s,"offending_path":%s,"message":%s,"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "$CMD_NAME")" \
    "$_ee_code" \
    "$(json_str "$_ee_err")" \
    "$(json_str_or_null "$_ee_off")" \
    "$(json_str "$_ee_msg")" \
    "$WARNINGS_JSON"
  exit "$_ee_code"
}

has_utf8_bom() {
  [ -f "$1" ] || return 1
  _bh="$(od -An -tx1 -N3 "$1" 2>/dev/null | LC_ALL=C tr -d ' \t\r\n' | LC_ALL=C tr 'ABCDEF' 'abcdef')"
  [ "$_bh" = "efbbbf" ]
}

is_binary_file() {
  # Sample first 8 KiB; treat presence of any NUL byte as binary to skip text-regex scanning safely.
  _ibf_path="$1"
  _ibf_raw_cnt="$(dd bs=8192 count=1 < "$_ibf_path" 2>/dev/null | wc -c | LC_ALL=C tr -d ' \t\r\n')"
  _ibf_nonul_cnt="$(dd bs=8192 count=1 < "$_ibf_path" 2>/dev/null | LC_ALL=C tr -d '\000' | wc -c | LC_ALL=C tr -d ' \t\r\n')"
  [ "${_ibf_raw_cnt:-0}" -ne "${_ibf_nonul_cnt:-0}" ]
}

is_sensitive_filename() {
  _sf_low="$(printf '%s' "$1" | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')"
  _sf_base="$(basename -- "$_sf_low")"
  case "$_sf_base" in
    .env.example|.env.template|.env.sample|.env.dist) return 1 ;;
    .env|.env.*|*.pem|*.key|*.p12|*.pfx|*.jks|*.keystore|id_rsa|id_ed25519|id_dsa|.npmrc|.pypirc|credentials.json|*service-account*.json|*secrets*.json|*secret*.yaml|*secret*.yml)
      return 0
      ;;
  esac
  return 1
}

scan_stream_for_secrets() {
  # Reads text stream on stdin; outputs "<line>\t<rule_id>" (NEVER prints raw secret values).
  # Caps scanning at first 20000 lines and uses non-identifier left boundaries to avoid false positives.
  LC_ALL=C awk '
    NR > 20000 { exit }
    {
      line = $0
      low = tolower(line)
      if (line ~ /-----BEGIN (RSA |EC |DSA |OPENSSH |PGP )?PRIVATE KEY-----/) {
        print NR "\tprivate_key_block"; next
      }
      if (line ~ /(^|[^A-Za-z0-9_-])sk-ant-[A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-]/) {
        print NR "\tanthropic_api_key"; next
      }
      if (line ~ /(^|[^A-Za-z0-9_-])(sk_live_|sk_test_|sk-proj-)[A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-]/ || line ~ /(^|[^A-Za-z0-9_-])sk-[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]/) {
        if (low !~ /sk-example|sk-placeholder|sk-your[-_]/) {
          print NR "\topenai_or_sk_key"; next
        }
      }
      if (line ~ /(^|[^A-Za-z0-9_-])gh[pousr]_[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]/ || line ~ /(^|[^A-Za-z0-9_-])github_pat_[A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_][A-Za-z0-9_]/) {
        print NR "\tgithub_token"; next
      }
      if (line ~ /(^|[^A-Za-z0-9_-])glpat-[A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-][A-Za-z0-9_-]/) {
        print NR "\tgitlab_token"; next
      }
      if (line ~ /(^|[^A-Za-z0-9_-])AKIA[0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z][0-9A-Z]/) {
        print NR "\taws_access_key"; next
      }
      if (line ~ /(^|[^A-Za-z0-9_-])AIza[0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-][0-9A-Za-z_-]/) {
        print NR "\tgoogle_api_key"; next
      }
      if (line ~ /(^|[^A-Za-z0-9_-])xox[baprs]-[0-9A-Za-z-][0-9A-Za-z-][0-9A-Za-z-][0-9A-Za-z-][0-9A-Za-z-][0-9A-Za-z-][0-9A-Za-z-][0-9A-Za-z-][0-9A-Za-z-][0-9A-Za-z-]/) {
        print NR "\tslack_token"; next
      }
      if (line ~ /(postgres|postgresql|mysql|mongodb(\+srv)?|redis):\/\/[^:\/@[:space:]]+:[^@[:space:]]+@/) {
        if (low !~ /redacted|user:pass|username:password|<password>|changeme/) {
          print NR "\tdb_uri_with_password"; next
        }
      }
    }
  '
}

# Parse CLI args
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      shift
      [ $# -gt 0 ] || emit_error 1 "invalid_usage" "Missing value for --repo"
      REPO_ARG="$1"
      ;;
    --mode)
      shift
      [ $# -gt 0 ] || emit_error 1 "invalid_usage" "Missing value for --mode"
      case "$1" in
        staged|working|all) GUARD_MODE="$1" ;;
        *) emit_error 1 "invalid_usage" "Invalid --mode value (expected staged|working|all): $1" ;;
      esac
      ;;
    --max-mb)
      shift
      [ $# -gt 0 ] || emit_error 1 "invalid_usage" "Missing value for --max-mb"
      case "$1" in
        ''|*[!0-9]*) emit_error 1 "invalid_usage" "Invalid --max-mb integer: $1" ;;
      esac
      if [ "$1" -lt 1 ]; then
        emit_error 1 "invalid_usage" "--max-mb must be >= 1"
      fi
      MAX_MB="$1"
      ;;
    --skip-ignore-audit)
      SKIP_IGNORE_AUDIT="true"
      ;;
    -h|--help)
      printf 'Usage: sh scripts/git-guard.sh [--repo <path>] [--mode staged|working|all] [--max-mb <N>] [--skip-ignore-audit]\n' >&2
      exit 0
      ;;
    *)
      emit_error 1 "invalid_usage" "Unknown argument: $1"
      ;;
  esac
  shift
done

[ -d "$REPO_ARG" ] || emit_error 1 "path_not_found" "Target directory does not exist" "$REPO_ARG"
_td_raw="$(CDPATH='' cd -- "$REPO_ARG" 2>/dev/null && pwd)" || emit_error 1 "path_not_found" "Cannot enter directory" "$REPO_ARG"
TARGET_DIR="$(printf '%s' "$_td_raw" | LC_ALL=C tr -d '\r')"
command -v git >/dev/null 2>&1 || emit_error 1 "git_not_installed" "Git is not installed or not on PATH"

_in_wt=""
if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --is-inside-work-tree 2>/dev/null)"; then
  _in_wt="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r\n')"
fi
[ "$_in_wt" = "true" ] || emit_error 1 "not_a_git_repo" "Directory is not inside a Git working tree" "$TARGET_DIR"
_top_raw=""
if ! _top_raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --show-toplevel 2>/dev/null)"; then
  emit_error 1 "not_a_git_repo" "Cannot resolve Git working tree root" "$TARGET_DIR"
fi
WORK_ROOT="$(printf '%s' "$_top_raw" | LC_ALL=C tr -d '\r')"
[ -n "$WORK_ROOT" ] && [ -d "$WORK_ROOT" ] || emit_error 1 "not_a_git_repo" "Cannot resolve Git working tree root" "$TARGET_DIR"

MAX_BYTES="$((MAX_MB * 1048576))"
TEXT_SCAN_CAP=2097152

GIT_LFS_INSTALLED="false"
if command -v git-lfs >/dev/null 2>&1; then
  GIT_LFS_INSTALLED="true"
elif git lfs version >/dev/null 2>&1; then
  GIT_LFS_INSTALLED="true"
fi

TMP_DIR="$(mktemp -d)"

# Collect candidate paths (fail closed on git errors)
: > "$TMP_DIR/staged.list"
: > "$TMP_DIR/working.list"

if [ "$GUARD_MODE" = "staged" ] || [ "$GUARD_MODE" = "all" ]; then
  if ! git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false diff --cached --name-only --diff-filter=ACMR >"$TMP_DIR/staged.raw" 2>"$TMP_DIR/git.err"; then
    _gerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/git.err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to inspect staged files: $_gerr"
  fi
  LC_ALL=C tr -d '\r' < "$TMP_DIR/staged.raw" > "$TMP_DIR/staged.list"
fi

if [ "$GUARD_MODE" = "working" ] || [ "$GUARD_MODE" = "all" ]; then
  if ! git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false diff --name-only --diff-filter=ACMR >"$TMP_DIR/wd_diff.raw" 2>"$TMP_DIR/git.err"; then
    _gerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/git.err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to inspect working tree diff: $_gerr"
  fi
  if ! git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false ls-files --others --exclude-standard >"$TMP_DIR/wd_others.raw" 2>"$TMP_DIR/git.err"; then
    _gerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/git.err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to list untracked files: $_gerr"
  fi
  : > "$TMP_DIR/wd_unborn.raw"
  if ! git -C "$WORK_ROOT" --no-optional-locks rev-parse --verify HEAD >/dev/null 2>&1; then
    if ! git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false ls-files >"$TMP_DIR/wd_unborn.raw" 2>"$TMP_DIR/git.err"; then
      _gerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/git.err" 2>/dev/null || printf '')"
      emit_error 1 "runtime_error" "Failed to list index files on unborn repository: $_gerr"
    fi
  fi
  {
    LC_ALL=C tr -d '\r' < "$TMP_DIR/wd_diff.raw"
    LC_ALL=C tr -d '\r' < "$TMP_DIR/wd_others.raw"
    LC_ALL=C tr -d '\r' < "$TMP_DIR/wd_unborn.raw"
  } | awk '!seen[$0]++ && length($0) > 0' > "$TMP_DIR/working.list"
fi

SCANNED_COUNT=0
SECRET_COUNT=0
SECRET_JSON=""
OVERSIZED_COUNT=0
OVERSIZED_JSON=""
LFS_EXEMPT_COUNT=0
LFS_EXEMPT_JSON=""
LFS_MISSING_HIT="false"
FIRST_OFFENDING=""

add_secret_finding() {
  _asf_path="$1"
  _asf_src="$2"
  _asf_line="$3"
  _asf_rule="$4"
  _asf_rem="$5"
  SECRET_COUNT="$((SECRET_COUNT + 1))"
  if [ -z "$FIRST_OFFENDING" ]; then
    FIRST_OFFENDING="$_asf_path"
  fi
  _asf_obj="$(printf '{"path":%s,"source":%s,"line":%s,"rule":%s,"remediation":%s}' \
    "$(json_str "$_asf_path")" \
    "$(json_str "$_asf_src")" \
    "$_asf_line" \
    "$(json_str "$_asf_rule")" \
    "$(json_str "$_asf_rem")")"
  SECRET_JSON="$(append_json_item "$SECRET_JSON" "$_asf_obj")"
}

check_bloat_for_file() {
  _cb_path="$1"
  _cb_src="$2"
  _cb_size="$3"

  [ "$_cb_size" -gt "$MAX_BYTES" ] || return 0

  _cb_attr=""
  if _raw="$(git -C "$WORK_ROOT" --no-optional-locks check-attr filter -- "$_cb_path" 2>/dev/null)"; then
    _cb_attr="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  _cb_is_lfs="false"
  case "$_cb_attr" in
    *": filter: lfs") _cb_is_lfs="true" ;;
  esac

  printf '%s\n' "$_cb_path" >> "$TMP_DIR/bloat_flagged.list"

  if [ "$_cb_is_lfs" = "true" ] && [ "$GIT_LFS_INSTALLED" = "true" ]; then
    LFS_EXEMPT_COUNT="$((LFS_EXEMPT_COUNT + 1))"
    _le_obj="$(printf '{"path":%s,"size_bytes":%s,"lfs_filter":true}' "$(json_str "$_cb_path")" "$_cb_size")"
    LFS_EXEMPT_JSON="$(append_json_item "$LFS_EXEMPT_JSON" "$_le_obj")"
    return 0
  fi

  OVERSIZED_COUNT="$((OVERSIZED_COUNT + 1))"
  if [ -z "$FIRST_OFFENDING" ]; then
    FIRST_OFFENDING="$_cb_path"
  fi

  _cb_reason="exceeds_max_mb"
  _cb_low="$(printf '%s' "$_cb_path" | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')"
  case "$_cb_low" in
    *.rbxl|*.rbxlx)
      _cb_rem="Enable Git LFS (git lfs track '*.rbxl' '*.rbxlx') or adopt Rojo (default.project.json) to version source scripts instead of monolithic place binaries."
      ;;
    *)
      _cb_rem="Track large binary with Git LFS (git lfs track), add build/media artifacts to .gitignore, or keep files under ${MAX_MB} MiB."
      ;;
  esac

  if [ "$_cb_is_lfs" = "true" ] && [ "$GIT_LFS_INSTALLED" = "false" ]; then
    _cb_reason="lfs_configured_but_git_lfs_missing"
    LFS_MISSING_HIT="true"
    _cb_rem="File has filter=lfs in .gitattributes, but git-lfs is not installed. Install git-lfs and run 'git lfs install' before committing."
  fi

  _ov_obj="$(printf '{"path":%s,"source":%s,"size_bytes":%s,"lfs_filter":%s,"reason":%s,"remediation":%s}' \
    "$(json_str "$_cb_path")" \
    "$(json_str "$_cb_src")" \
    "$_cb_size" \
    "$_cb_is_lfs" \
    "$(json_str "$_cb_reason")" \
    "$(json_str "$_cb_rem")")"
  OVERSIZED_JSON="$(append_json_item "$OVERSIZED_JSON" "$_ov_obj")"
}

# Track files already flagged/exempted for bloat across staged+working
: > "$TMP_DIR/bloat_flagged.list"

# 1. Inspect staged files
while IFS= read -r _f; do
  [ -n "$_f" ] || continue
  SCANNED_COUNT="$((SCANNED_COUNT + 1))"

  # Filename secret check (git rm --cached works on both unborn and committed repos)
  if is_sensitive_filename "$_f"; then
    add_secret_finding "$_f" "staged" 0 "sensitive_filename" "Add to .gitignore (keep .env.example template) and unstage with: git rm --cached -- \"$_f\""
  fi

  # Skip symlinks (120000) and submodules (160000) for blob size/content scan
  _idx_mode=""
  if _im_raw="$(git -C "$WORK_ROOT" --no-optional-locks ls-files --stage -- "$_f" 2>/dev/null)"; then
    _idx_mode="$(printf '%s\n' "$_im_raw" | LC_ALL=C tr -d '\r' | awk 'NR==1 { print $1 }')"
  fi
  case "$_idx_mode" in
    120000|160000) continue ;;
  esac

  # Size check using git cat-file -s (zero stat flags)
  _sz_raw=""
  if ! _sz_raw="$(git -C "$WORK_ROOT" --no-optional-locks cat-file -s ":$_f" 2>"$TMP_DIR/git.err")"; then
    _gerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/git.err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to inspect staged object size for $_f: $_gerr" "$_f"
  fi
  _sz="$(printf '%s' "$_sz_raw" | LC_ALL=C tr -d ' \t\r\n')"
  case "$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
  check_bloat_for_file "$_f" "staged" "$_sz"

  # Content secret check on text-sized non-binary blobs
  if [ "$_sz" -gt 0 ] && [ "$_sz" -le "$TEXT_SCAN_CAP" ]; then
    if ! git -C "$WORK_ROOT" --no-optional-locks cat-file -p ":$_f" >"$TMP_DIR/blob.bin" 2>"$TMP_DIR/git.err"; then
      _gerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/git.err" 2>/dev/null || printf '')"
      emit_error 1 "runtime_error" "Failed to read staged object content for $_f: $_gerr" "$_f"
    fi
    if ! is_binary_file "$TMP_DIR/blob.bin"; then
      LC_ALL=C tr -d '\000\r' < "$TMP_DIR/blob.bin" | scan_stream_for_secrets > "$TMP_DIR/hits"
      while IFS='	' read -r _ln _rule; do
        [ -n "$_rule" ] || continue
        add_secret_finding "$_f" "staged" "$_ln" "$_rule" "Remove hardcoded secret, move it to an ignored .env variable, and rotate the credential if previously committed."
      done < "$TMP_DIR/hits"
    fi
  fi
done < "$TMP_DIR/staged.list"

# 2. Inspect working tree files
while IFS= read -r _f; do
  [ -n "$_f" ] || continue
  _full="$WORK_ROOT/$_f"
  [ ! -L "$_full" ] && [ -f "$_full" ] || continue
  SCANNED_COUNT="$((SCANNED_COUNT + 1))"

  _in_staged="false"
  if grep -Fx -- "$_f" "$TMP_DIR/staged.list" >/dev/null 2>&1; then
    _in_staged="true"
  fi

  # Avoid duplicate filename finding if already flagged in staged
  if is_sensitive_filename "$_f" && [ "$_in_staged" = "false" ]; then
    add_secret_finding "$_f" "working" 0 "sensitive_filename" "Add to .gitignore (keep .env.example template) so secrets never enter Git objects or rescue snapshots."
  fi

  _same_as_index="false"
  if [ "$_in_staged" = "true" ] && git -C "$WORK_ROOT" --no-optional-locks diff --quiet -- "$_f" 2>/dev/null; then
    _same_as_index="true"
  fi

  # Size check via POSIX wc -c (zero stat flags)
  _sz="$(wc -c < "$_full" 2>/dev/null | LC_ALL=C tr -d ' \t\r\n' || printf '0')"
  case "$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
  if [ "$_same_as_index" = "false" ] && ! grep -Fx -- "$_f" "$TMP_DIR/bloat_flagged.list" >/dev/null 2>&1; then
    check_bloat_for_file "$_f" "working" "$_sz"
  fi

  # Content secret scan (skip binary files or files already scanned identically in staged)
  if [ "$_sz" -gt 0 ] && [ "$_sz" -le "$TEXT_SCAN_CAP" ] && [ "$_same_as_index" = "false" ]; then
    if ! is_binary_file "$_full"; then
      LC_ALL=C tr -d '\000\r' < "$_full" | scan_stream_for_secrets > "$TMP_DIR/hits"
      while IFS='	' read -r _ln _rule; do
        [ -n "$_rule" ] || continue
        add_secret_finding "$_f" "working" "$_ln" "$_rule" "Remove hardcoded secret, load from environment variables, and rotate if previously committed."
      done < "$TMP_DIR/hits"
    fi
  fi
done < "$TMP_DIR/working.list"

# 3. Inline Ignore Integrity Audit
IGN_SKIPPED="false"
IGN_BOM="false"
IGN_SEC_CNT=0
IGN_SEC_JSON=""

if [ "$SKIP_IGNORE_AUDIT" = "true" ]; then
  IGN_SKIPPED="true"
else
  if [ -f "$WORK_ROOT/.gitignore" ] && has_utf8_bom "$WORK_ROOT/.gitignore"; then
    IGN_BOM="true"
    add_warning "UTF-8 BOM detected on .gitignore; run 'sh scripts/git-ignore.sh apply --strip-bom'."
  fi
  if ! git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false ls-files -ci --exclude-standard >"$TMP_DIR/tracked_ign.raw" 2>"$TMP_DIR/git.err"; then
    _gerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/git.err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to audit tracked ignored files: $_gerr"
  fi
  LC_ALL=C tr -d '\r' < "$TMP_DIR/tracked_ign.raw" > "$TMP_DIR/tracked_ign.list"
  while IFS= read -r _tf; do
    [ -n "$_tf" ] || continue
    if is_sensitive_filename "$_tf"; then
      IGN_SEC_CNT="$((IGN_SEC_CNT + 1))"
      IGN_SEC_JSON="$(append_json_item "$IGN_SEC_JSON" "$(json_str "$_tf")")"
      if [ -z "$FIRST_OFFENDING" ]; then
        FIRST_OFFENDING="$_tf"
      fi
      add_warning "Tracked ignored secret detected: $_tf. Untrack with 'git rm --cached -- \"$_tf\"' and rotate credentials if committed."
    fi
  done < "$TMP_DIR/tracked_ign.list"
fi

# Determine verdict & exit code
VIOLATION_KINDS=0
ERR_CODE=""
[ "$SECRET_COUNT" -gt 0 ] && { VIOLATION_KINDS="$((VIOLATION_KINDS + 1))"; ERR_CODE="secrets_detected"; }
if [ "$OVERSIZED_COUNT" -gt 0 ]; then
  VIOLATION_KINDS="$((VIOLATION_KINDS + 1))"
  if [ "$LFS_MISSING_HIT" = "true" ]; then
    ERR_CODE="lfs_missing_binary"
  else
    ERR_CODE="bloat_detected"
  fi
fi
[ "$IGN_SEC_CNT" -gt 0 ] && { VIOLATION_KINDS="$((VIOLATION_KINDS + 1))"; ERR_CODE="tracked_ignored_secrets"; }
[ "$IGN_BOM" = "true" ] && { VIOLATION_KINDS="$((VIOLATION_KINDS + 1))"; ERR_CODE="gitignore_bom_detected"; if [ -z "$FIRST_OFFENDING" ]; then FIRST_OFFENDING=".gitignore"; fi; }

OK_VAL="true"
EXIT_VAL=0
MSG_VAL="Guard passed: 0 secret findings, 0 oversized non-LFS files"

if [ "$VIOLATION_KINDS" -gt 0 ]; then
  OK_VAL="false"
  EXIT_VAL=2
  if [ "$VIOLATION_KINDS" -gt 1 ]; then
    ERR_CODE="multiple_policy_violations"
  fi
  MSG_VAL="Blocked: $SECRET_COUNT secret finding(s), $OVERSIZED_COUNT oversized file(s), $IGN_SEC_CNT tracked ignored secret(s)"
  if [ "$IGN_BOM" = "true" ]; then
    MSG_VAL="$MSG_VAL, .gitignore UTF-8 BOM"
  fi
fi

printf '{"schema_version":"1.0","script":%s,"command":%s,"ok":%s,"exit_code":%s,"error_code":%s,"offending_path":%s,"message":%s,"mode":%s,"max_mb":%s,"max_bytes":%s,"git_lfs_installed":%s,"scanned_files_count":%s,"secret_findings_count":%s,"secret_findings":[%s],"oversized_files_count":%s,"oversized_files":[%s],"lfs_exempted_count":%s,"lfs_exempted":[%s],"ignore_audit":{"skipped":%s,"bom_detected":%s,"tracked_ignored_secrets_count":%s,"tracked_ignored_secrets":[%s]},"warnings":[%s]}\n' \
  "$(json_str "$SCRIPT_NAME")" \
  "$(json_str "$CMD_NAME")" \
  "$OK_VAL" \
  "$EXIT_VAL" \
  "$(json_str_or_null "$ERR_CODE")" \
  "$(json_str_or_null "$FIRST_OFFENDING")" \
  "$(json_str "$MSG_VAL")" \
  "$(json_str "$GUARD_MODE")" \
  "$MAX_MB" \
  "$MAX_BYTES" \
  "$GIT_LFS_INSTALLED" \
  "$SCANNED_COUNT" \
  "$SECRET_COUNT" \
  "$SECRET_JSON" \
  "$OVERSIZED_COUNT" \
  "$OVERSIZED_JSON" \
  "$LFS_EXEMPT_COUNT" \
  "$LFS_EXEMPT_JSON" \
  "$IGN_SKIPPED" \
  "$IGN_BOM" \
  "$IGN_SEC_CNT" \
  "$IGN_SEC_JSON" \
  "$WARNINGS_JSON"
exit "$EXIT_VAL"
