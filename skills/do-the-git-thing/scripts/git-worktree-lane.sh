#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# git-worktree-lane.sh — Isolated parallel-agent worktree lanes with cross-platform mutex & lock safety.
# Zero external dependencies (POSIX sh + git 2.25+). Zero network calls.
set -eu

export GIT_OPTIONAL_LOCKS=0
export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+${GIT_CONFIG_PARAMETERS} }'color.ui=never'"

SCRIPT_NAME="git-worktree-lane"
CMD_NAME=""
REPO_ARG="."
POS1=""
POS2=""
FORCE_FLAG="false"
DELETE_BRANCH="false"

TMP_DIR=""
LOCK_DIR=""
LOCK_HELD=0

# shellcheck disable=SC2329
cleanup() {
  if [ "$LOCK_HELD" -eq 1 ]; then
    LOCK_HELD=0
    if [ -n "$LOCK_DIR" ] && [ -d "$LOCK_DIR" ]; then
      rm -rf "$LOCK_DIR"
    fi
  fi
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

is_windows_env() {
  case "$(uname -s 2>/dev/null || printf 'unknown')" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
    *) return 1 ;;
  esac
}

norm_path() {
  _np_in="$1"
  if [ -z "$_np_in" ]; then
    printf ''
    return
  fi
  if is_windows_env && command -v cygpath >/dev/null 2>&1; then
    _np_raw=""
    if _np_raw="$(cygpath -m -- "$_np_in" 2>/dev/null)"; then
      _np_out="$(printf '%s' "$_np_raw" | LC_ALL=C tr -d '\r')"
      if [ -n "$_np_out" ]; then
        printf '%s' "$_np_out"
        return
      fi
    fi
  fi
  printf '%s' "$_np_in" | LC_ALL=C tr -d '\r'
}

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
    "$(json_str "${CMD_NAME:-unknown}")" \
    "$_ee_code" \
    "$(json_str "$_ee_err")" \
    "$(json_str_or_null "$_ee_off")" \
    "$(json_str "$_ee_msg")" \
    "$WARNINGS_JSON"
  exit "$_ee_code"
}

extract_locked_path_from_stderr() {
  _err_text="$1"
  _fallback="$2"
  _found="$(printf '%s\n' "$_err_text" | awk '
    match($0, /\047[^\047]+\047/) {
      print substr($0, RSTART + 1, RLENGTH - 2)
      exit
    }
  ')"
  if [ -n "$_found" ]; then
    norm_path "$_found"
  else
    norm_path "$_fallback"
  fi
}

check_win_handle_error() {
  _cwe_err="$1"
  _cwe_fallback="$2"
  case "$_cwe_err" in
    *"unlink of file"*|*"unable to unlink old"*|*"The process cannot access the file"*|*"Device or resource busy"*|*"Text file busy"*|*"failed to delete"*)
      _off="$(extract_locked_path_from_stderr "$_cwe_err" "$_cwe_fallback")"
      emit_error 1 "win_file_handle_locked" "Operation blocked by open file handle; close shells/editors inside this worktree and retry." "$_off"
      ;;
    *"Permission denied"*)
      if is_windows_env; then
        _off="$(extract_locked_path_from_stderr "$_cwe_err" "$_cwe_fallback")"
        emit_error 1 "win_file_handle_locked" "Windows file handle locked (Permission denied); close shells/editors inside this worktree." "$_off"
      fi
      ;;
  esac
}

acquire_write_mutex() {
  _awm_common="$1"
  _awm_cmd="$2"
  LOCK_DIR="$_awm_common/agyis-write.lock.d"
  _awm_timeout="${AGYIS_LOCK_TIMEOUT_SEC:-10}"
  case "$_awm_timeout" in
    ''|*[!0-9]*) _awm_timeout=10 ;;
  esac
  _awm_start="$(date +%s)"
  _awm_frac="false"
  if sleep 0.05 >/dev/null 2>&1; then
    _awm_frac="true"
  fi
  _awm_try=0
  while true; do
    if mkdir "$LOCK_DIR" 2>/dev/null; then
      LOCK_HELD=1
      printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || true
      printf '%s\n' "$(date +%s)" > "$LOCK_DIR/epoch" 2>/dev/null || true
      printf '%s\n' "$_awm_cmd" > "$LOCK_DIR/cmd" 2>/dev/null || true
      return 0
    fi
    if [ ! -d "$LOCK_DIR" ]; then
      # Either holder released in the microsecond race, or EACCES/EROFS/ENOENT; retry once to distinguish
      if mkdir "$LOCK_DIR" 2>"$TMP_DIR/lock_err"; then
        LOCK_HELD=1
        printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null || true
        printf '%s\n' "$(date +%s)" > "$LOCK_DIR/epoch" 2>/dev/null || true
        printf '%s\n' "$_awm_cmd" > "$LOCK_DIR/cmd" 2>/dev/null || true
        return 0
      fi
      if [ ! -d "$LOCK_DIR" ]; then
        _lerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/lock_err" 2>/dev/null || printf '')"
        emit_error 1 "runtime_error" "Cannot create write mutex directory $LOCK_DIR: ${_lerr:-permission or path error}" "$(norm_path "$LOCK_DIR")"
      fi
    fi
    _awm_now="$(date +%s)"
    if [ "$((_awm_now - _awm_start))" -ge "$_awm_timeout" ]; then
      _h_pid="$(LC_ALL=C tr -d ' \t\r\n' < "$LOCK_DIR/pid" 2>/dev/null || printf 'unknown')"
      _h_ep="$(LC_ALL=C tr -d ' \t\r\n' < "$LOCK_DIR/epoch" 2>/dev/null || printf 'unknown')"
      _h_cmd="$(LC_ALL=C tr -d '\r\n' < "$LOCK_DIR/cmd" 2>/dev/null || printf 'unknown')"
      printf '{"schema_version":"1.0","script":%s,"command":%s,"ok":false,"exit_code":3,"error_code":"busy_retryable","offending_path":%s,"message":%s,"lock_holder":{"pid":%s,"epoch":%s,"cmd":%s},"warnings":[%s]}\n' \
        "$(json_str "$SCRIPT_NAME")" \
        "$(json_str "$CMD_NAME")" \
        "$(json_str "$(norm_path "$LOCK_DIR")")" \
        "$(json_str "Write mutex busy past ${_awm_timeout}s timeout (held by pid $_h_pid); retry shortly.")" \
        "$(json_str "$_h_pid")" \
        "$(json_str "$_h_ep")" \
        "$(json_str "$_h_cmd")" \
        "$WARNINGS_JSON"
      exit 3
    fi
    _awm_try="$((_awm_try + 1))"
    if [ "$_awm_frac" = "true" ]; then
      case "$(( ($$ + _awm_try) % 4 ))" in
        0) sleep 0.2 ;;
        1) sleep 0.35 ;;
        2) sleep 0.5 ;;
        *) sleep 0.65 ;;
      esac
    else
      sleep 1
    fi
  done
}

validate_slug() {
  _vs_raw="$1"
  [ -n "$_vs_raw" ] || emit_error 2 "invalid_or_reserved_slug" "Worktree slug cannot be empty"

  # Reject trailing dot or trailing space (Windows FS hazard) and leading dot/dash or path traversal
  case "$_vs_raw" in
    *.|*" ")
      emit_error 2 "invalid_or_reserved_slug" "Worktree slug must not end with a dot or space (Windows NTFS hazard): $_vs_raw" "$_vs_raw"
      ;;
    .*|-*|*/*|*\\*|*..*)
      emit_error 2 "invalid_or_reserved_slug" "Worktree slug must not start with '.' or '-' or contain path separators / '..': $_vs_raw" "$_vs_raw"
      ;;
  esac

  # Reject Windows reserved device names (with or without extension, case-insensitive)
  _vs_base="$(printf '%s' "$_vs_raw" | cut -d. -f1 | LC_ALL=C tr 'abcdefghijklmnopqrstuvwxyz' 'ABCDEFGHIJKLMNOPQRSTUVWXYZ')"
  case "$_vs_base" in
    CON|PRN|AUX|NUL|COM1|COM2|COM3|COM4|COM5|COM6|COM7|COM8|COM9|LPT1|LPT2|LPT3|LPT4|LPT5|LPT6|LPT7|LPT8|LPT9)
      emit_error 2 "invalid_or_reserved_slug" "Worktree slug '$_vs_raw' uses a reserved Windows device name" "$_vs_raw"
      ;;
  esac

  # Must contain only safe ASCII slug chars [A-Za-z0-9._-] (no spaces)
  _vs_bad="$(printf '%s' "$_vs_raw" | LC_ALL=C tr -d 'A-Za-z0-9._-')"
  if [ -n "$_vs_bad" ]; then
    emit_error 2 "invalid_or_reserved_slug" "Worktree slug contains invalid characters (use letters, digits, '.', '_', '-'): $_vs_raw" "$_vs_raw"
  fi
}

sanitize_slug_for_branch() {
  printf '%s' "$1" | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz' | sed 's/[_ .]/-/g' | LC_ALL=C tr -cd 'a-z0-9-' | sed 's/^-*//;s/-*$//;s/--*/-/g' | cut -c1-40
}

US="$(printf '\037')"

# Parse `git worktree list --porcelain` into US-separated (0x1F) records in $1 file:
# path US is_main US slug US head US branch US detached US bare US locked US lock_reason US prunable
parse_worktrees_to_file() {
  _pw_out="$1"
  if ! git -C "$WORK_ROOT" --no-optional-locks worktree list --porcelain >"$TMP_DIR/wt_porc.raw" 2>"$TMP_DIR/wt_err"; then
    _werr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/wt_err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to list Git worktrees: $_werr"
  fi
  LC_ALL=C tr -d '\r' < "$TMP_DIR/wt_porc.raw" | awk -v sep="$US" '
    function flush() {
      if (wt == "") return
      idx++
      is_main = (idx == 1 ? "true" : "false")
      slug = wt
      sub(/^.*\//, "", slug)
      sub(/^.*\\/, "", slug)
      if (idx == 1) slug = "main"
      printf "%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s\n", wt, sep, is_main, sep, slug, sep, head, sep, br, sep, det, sep, bare, sep, lck, sep, lck_r, sep, prun
      wt = ""; head = ""; br = ""; det = "false"; bare = "false"; lck = "false"; lck_r = ""; prun = "false"
    }
    BEGIN { det = "false"; bare = "false"; lck = "false"; prun = "false" }
    /^worktree / { flush(); wt = substr($0, 10); next }
    /^HEAD / { head = substr($0, 6); next }
    /^branch / {
      br = substr($0, 8)
      sub(/^refs\/heads\//, "", br)
      next
    }
    /^detached$/ { det = "true"; next }
    /^bare$/ { bare = "true"; next }
    /^locked$/ { lck = "true"; lck_r = "locked"; next }
    /^locked / { lck = "true"; lck_r = substr($0, 8); next }
    /^prunable/ { prun = "true"; next }
    /^$/ { flush(); next }
    END { flush() }
  ' > "$_pw_out"
}

find_lane_record() {
  # Args: $1 = parsed file, $2 = slug
  # Matches exact slug ($3 == s) or exact branch ($5 == s) first; falls back strictly to
  # generated lane/<slug>-<HHMMSS>(-N)? so 'agent' never collides with 'agent-ui'.
  _flr_file="$1"
  _flr_slug="$2"
  AGYIS_SLUG="$_flr_slug" LC_ALL=C awk -F"$US" '
    function matches_lane_branch(br, slug,    pfx, tail) {
      pfx = "lane/" slug "-"
      if (index(br, pfx) != 1) return 0
      tail = substr(br, length(pfx) + 1)
      return (tail ~ /^[0-9][0-9][0-9][0-9][0-9][0-9](-[0-9]+)?$/)
    }
    BEGIN { s = ENVIRON["AGYIS_SLUG"] }
    $2 == "false" {
      if ($3 == s || $5 == s) {
        exact = $0
        exit
      }
      if (fallback == "" && matches_lane_branch($5, s)) {
        fallback = $0
      }
    }
    END {
      if (exact != "") print exact
      else if (fallback != "") print fallback
    }
  ' "$_flr_file"
}

# Parse CLI arguments
if [ $# -eq 0 ]; then
  emit_error 1 "invalid_usage" "Usage: git-worktree-lane.sh <create|list|status|merge-check|remove> [options]"
fi

case "$1" in
  create|list|status|merge-check|remove)
    CMD_NAME="$1"
    shift
    ;;
  -h|--help)
    printf 'Usage: sh scripts/git-worktree-lane.sh <create <slug> [base]|list|status [<slug>]|merge-check <slug> [target]|remove <slug> [--force] [--delete-branch]> [--repo <path>]\n' >&2
    exit 0
    ;;
  *)
    emit_error 1 "invalid_usage" "Unknown subcommand: $1"
    ;;
esac

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      shift
      [ $# -gt 0 ] || emit_error 1 "invalid_usage" "Missing value for --repo"
      REPO_ARG="$1"
      ;;
    --force)
      FORCE_FLAG="true"
      ;;
    --delete-branch)
      DELETE_BRANCH="true"
      ;;
    -h|--help)
      printf 'Usage: sh scripts/git-worktree-lane.sh <create|list|status|merge-check|remove> [options]\n' >&2
      exit 0
      ;;
    -*)
      emit_error 1 "invalid_usage" "Unknown flag: $1"
      ;;
    *)
      if [ -z "$POS1" ]; then
        POS1="$1"
      elif [ -z "$POS2" ]; then
        POS2="$1"
      else
        emit_error 1 "invalid_usage" "Unexpected argument: $1"
      fi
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

_gcd_raw=""
if ! _gcd_raw="$(git -C "$WORK_ROOT" --no-optional-locks rev-parse --git-common-dir 2>/dev/null)"; then
  emit_error 1 "runtime_error" "Cannot resolve Git common directory" "$WORK_ROOT"
fi
_gcd_raw="$(printf '%s' "$_gcd_raw" | LC_ALL=C tr -d '\r')"
[ -n "$_gcd_raw" ] || emit_error 1 "runtime_error" "Empty Git common directory" "$WORK_ROOT"
case "$_gcd_raw" in
  /*|[A-Za-z]:/*|[A-Za-z]:\\*) GIT_COMMON_DIR="$_gcd_raw" ;;
  *)
    _gcd_pwd=""
    if ! _gcd_pwd="$(CDPATH='' cd -- "$WORK_ROOT/$_gcd_raw" 2>/dev/null && pwd)"; then
      emit_error 1 "runtime_error" "Cannot enter Git common directory: $_gcd_raw" "$WORK_ROOT"
    fi
    GIT_COMMON_DIR="$(printf '%s' "$_gcd_pwd" | LC_ALL=C tr -d '\r')"
    ;;
esac
[ -n "$GIT_COMMON_DIR" ] && [ -d "$GIT_COMMON_DIR" ] || emit_error 1 "runtime_error" "Resolved Git common directory does not exist" "$WORK_ROOT"

TMP_DIR="$(mktemp -d)"
parse_worktrees_to_file "$TMP_DIR/wt.tsv"
MAIN_WT="$(awk -F"$US" 'NR==1 { print $1 }' "$TMP_DIR/wt.tsv")"
[ -n "$MAIN_WT" ] || MAIN_WT="$WORK_ROOT"

# ========================
# SUBCOMMAND: create
# ========================
if [ "$CMD_NAME" = "create" ]; then
  validate_slug "$POS1"
  RAW_SLUG="$POS1"
  BASE_REF="${POS2:-HEAD}"

  git -C "$WORK_ROOT" --no-optional-locks rev-parse --verify "$BASE_REF" >/dev/null 2>&1 || emit_error 1 "ref_not_found" "Base ref does not exist (commit once before creating worktree lanes): $BASE_REF"

  REPO_BASE="$(basename -- "$MAIN_WT")"
  REPO_TAG="$(printf '%s' "$REPO_BASE" | LC_ALL=C tr -cd 'A-Za-z0-9_-' | cut -c1-20)"
  [ -n "$REPO_TAG" ] || REPO_TAG="repo"

  PARENT_DIR="$(dirname -- "$MAIN_WT")"
  WT_CONTAINER="$PARENT_DIR/.wt-$REPO_TAG"
  LANE_PATH="$WT_CONTAINER/$RAW_SLUG"

  if [ -e "$LANE_PATH" ]; then
    emit_error 2 "lane_already_exists" "Worktree lane directory already exists: $(norm_path "$LANE_PATH")" "$(norm_path "$LANE_PATH")"
  fi

  BRANCH_SLUG="$(sanitize_slug_for_branch "$RAW_SLUG")"
  [ -n "$BRANCH_SLUG" ] || emit_error 2 "invalid_or_reserved_slug" "Slug cannot form a valid branch name: $RAW_SLUG" "$RAW_SLUG"

  HHMMSS="$(date -u +%H%M%S)"
  LANE_BRANCH="lane/${BRANCH_SLUG}-${HHMMSS}"
  _bsfx=2
  while git -C "$WORK_ROOT" --no-optional-locks show-ref --verify --quiet "refs/heads/$LANE_BRANCH" 2>/dev/null; do
    LANE_BRANCH="lane/${BRANCH_SLUG}-${HHMMSS}-${_bsfx}"
    _bsfx="$((_bsfx + 1))"
  done

  if ! git -C "$WORK_ROOT" --no-optional-locks check-ref-format --branch "$LANE_BRANCH" >/dev/null 2>&1; then
    emit_error 2 "invalid_or_reserved_slug" "Generated branch name failed git check-ref-format: $LANE_BRANCH" "$RAW_SLUG"
  fi

  acquire_write_mutex "$GIT_COMMON_DIR" "git-worktree-lane:create:$RAW_SLUG"

  mkdir -p "$WT_CONTAINER" 2>"$TMP_DIR/mk_err" || {
    _merr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/mk_err" 2>/dev/null || printf '')"
    check_win_handle_error "$_merr" "$WT_CONTAINER"
    emit_error 1 "runtime_error" "Failed to create sibling worktree folder: $_merr" "$(norm_path "$WT_CONTAINER")"
  }

  if ! git -C "$WORK_ROOT" -c gc.auto=0 worktree add -b "$LANE_BRANCH" "$LANE_PATH" "$BASE_REF" >"$TMP_DIR/wa_out" 2>"$TMP_DIR/wa_err"; then
    _werr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/wa_err" 2>/dev/null || printf '')"
    check_win_handle_error "$_werr" "$LANE_PATH"
    emit_error 1 "runtime_error" "git worktree add failed: $_werr" "$(norm_path "$LANE_PATH")"
  fi

  LANE_HEAD=""
  if _raw="$(git -C "$LANE_PATH" --no-optional-locks rev-parse --verify HEAD 2>/dev/null)"; then
    LANE_HEAD="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi

  # Detect unshared .env* files in main worktree (excluding safe templates)
  UNSHARED_ENV="false"
  UNSHARED_ENV_JSON=""
  for _ef in "$MAIN_WT"/.env "$MAIN_WT"/.env.*; do
    [ -f "$_ef" ] || continue
    _eb="$(basename -- "$_ef")"
    case "$_eb" in
      .env.example|.env.template|.env.sample|.env.dist) continue ;;
    esac
    if [ ! -f "$LANE_PATH/$_eb" ]; then
      UNSHARED_ENV="true"
      UNSHARED_ENV_JSON="$(append_json_item "$UNSHARED_ENV_JSON" "$(json_str "$_eb")")"
    fi
  done
  if [ "$UNSHARED_ENV" = "true" ]; then
    add_warning "Main worktree contains .env* file(s) not present in the new worktree lane; copy or link local env config if needed for tests."
  fi

  printf '{"schema_version":"1.0","script":%s,"command":"create","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"slug":%s,"branch":%s,"base_ref":%s,"head_sha":%s,"worktree_path":%s,"main_worktree_path":%s,"unshared_env_detected":%s,"unshared_env_files":[%s],"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "Created worktree lane $RAW_SLUG on branch $LANE_BRANCH")" \
    "$(json_str "$RAW_SLUG")" \
    "$(json_str "$LANE_BRANCH")" \
    "$(json_str "$BASE_REF")" \
    "$(json_str_or_null "$LANE_HEAD")" \
    "$(json_str "$(norm_path "$LANE_PATH")")" \
    "$(json_str "$(norm_path "$MAIN_WT")")" \
    "$UNSHARED_ENV" \
    "$UNSHARED_ENV_JSON" \
    "$WARNINGS_JSON"
  exit 0
fi

# ========================
# SUBCOMMAND: list
# ========================
if [ "$CMD_NAME" = "list" ]; then
  CNT=0
  WT_JSON=""
  while IFS="$US" read -r _wt _ismain _slug _head _br _det _bare _lck _lckr _prun; do
    [ -n "$_wt" ] || continue
    CNT="$((CNT + 1))"
    _obj="$(printf '{"path":%s,"is_main":%s,"slug":%s,"head_sha":%s,"branch":%s,"detached":%s,"bare":%s,"locked":%s,"lock_reason":%s,"prunable":%s}' \
      "$(json_str "$(norm_path "$_wt")")" \
      "$_ismain" \
      "$(json_str "$_slug")" \
      "$(json_str_or_null "$_head")" \
      "$(json_str_or_null "$_br")" \
      "$_det" \
      "$_bare" \
      "$_lck" \
      "$(json_str_or_null "$_lckr")" \
      "$_prun")"
    WT_JSON="$(append_json_item "$WT_JSON" "$_obj")"
  done < "$TMP_DIR/wt.tsv"

  printf '{"schema_version":"1.0","script":%s,"command":"list","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"count":%s,"worktrees":[%s],"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "Found $CNT worktree(s)")" \
    "$CNT" \
    "$WT_JSON" \
    "$WARNINGS_JSON"
  exit 0
fi

# ========================
# SUBCOMMAND: status
# ========================
if [ "$CMD_NAME" = "status" ]; then
  COMMON_LOCKS_JSON=""
  if [ -e "$GIT_COMMON_DIR/packed-refs.lock" ]; then
    COMMON_LOCKS_JSON="$(append_json_item "$COMMON_LOCKS_JSON" "$(json_str "$(norm_path "$GIT_COMMON_DIR/packed-refs.lock")")")"
  fi
  if [ -d "$GIT_COMMON_DIR/agyis-write.lock.d" ]; then
    COMMON_LOCKS_JSON="$(append_json_item "$COMMON_LOCKS_JSON" "$(json_str "$(norm_path "$GIT_COMMON_DIR/agyis-write.lock.d")")")"
  fi

  _status_src="$TMP_DIR/wt.tsv"
  if [ -n "$POS1" ]; then
    AGYIS_SLUG="$POS1" LC_ALL=C awk -F"$US" '
      function matches_lane_branch(br, slug,    pfx, tail) {
        pfx = "lane/" slug "-"
        if (index(br, pfx) != 1) return 0
        tail = substr(br, length(pfx) + 1)
        return (tail ~ /^[0-9][0-9][0-9][0-9][0-9][0-9](-[0-9]+)?$/)
      }
      BEGIN { s = ENVIRON["AGYIS_SLUG"] }
      {
        if ($3 == s || $5 == s) {
          exact[++ec] = $0
        } else if (matches_lane_branch($5, s)) {
          fb[++fc] = $0
        }
      }
      END {
        if (ec > 0) {
          for (i = 1; i <= ec; i++) print exact[i]
        } else {
          for (i = 1; i <= fc; i++) print fb[i]
        }
      }
    ' "$TMP_DIR/wt.tsv" > "$TMP_DIR/status_wt.tsv"
    _status_src="$TMP_DIR/status_wt.tsv"
  fi

  MATCH_CNT=0
  ST_JSON=""
  while IFS="$US" read -r _wt _ismain _slug _head _br _det _bare _lck _lckr _prun; do
    [ -n "$_wt" ] || continue
    MATCH_CNT="$((MATCH_CNT + 1))"

    _s=0; _m=0; _u=0; _c=0; _dirty="false"
    _wlocks=""
    if [ -d "$_wt" ]; then
      _porc=""
      if _raw="$(git -C "$_wt" --no-optional-locks status --porcelain=v1 2>/dev/null)"; then
        _porc="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
      fi
      if [ -n "$_porc" ]; then
        _cnts="$(printf '%s\n' "$_porc" | awk '
          {
            xy = substr($0, 1, 2); x = substr(xy, 1, 1); y = substr(xy, 2, 1)
            if (xy == "??") u++
            else if (xy == "UU" || xy == "AA" || xy == "DD" || xy == "AU" || xy == "UA" || xy == "DU" || xy == "UD") c++
            else {
              if (x != " " && x != "?") s++
              if (y != " " && y != "?") m++
            }
          }
          END { printf "%d %d %d %d\n", s+0, m+0, u+0, c+0 }
        ')"
        _s="$(printf '%s' "$_cnts" | awk '{print $1}')"
        _m="$(printf '%s' "$_cnts" | awk '{print $2}')"
        _u="$(printf '%s' "$_cnts" | awk '{print $3}')"
        _c="$(printf '%s' "$_cnts" | awk '{print $4}')"
        if [ "$((_s + _m + _u + _c))" -gt 0 ]; then _dirty="true"; fi
      fi

      _il=""
      if _raw="$(git -C "$_wt" --no-optional-locks rev-parse --git-path index.lock 2>/dev/null)"; then
        _il="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
      fi
      if [ -n "$_il" ]; then
        case "$_il" in /*|[A-Za-z]:/*|[A-Za-z]:\\*) ;; *) _il="$_wt/$_il" ;; esac
        [ -e "$_il" ] && _wlocks="$(append_json_item "$_wlocks" "$(json_str "$(norm_path "$_il")")")"
      fi
      _hl=""
      if _raw="$(git -C "$_wt" --no-optional-locks rev-parse --git-path HEAD.lock 2>/dev/null)"; then
        _hl="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
      fi
      if [ -n "$_hl" ]; then
        case "$_hl" in /*|[A-Za-z]:/*|[A-Za-z]:\\*) ;; *) _hl="$_wt/$_hl" ;; esac
        [ -e "$_hl" ] && _wlocks="$(append_json_item "$_wlocks" "$(json_str "$(norm_path "$_hl")")")"
      fi
    fi

    _obj="$(printf '{"path":%s,"slug":%s,"branch":%s,"head_sha":%s,"locked":%s,"lock_reason":%s,"staged":%s,"unstaged":%s,"untracked":%s,"conflicts":%s,"is_dirty":%s,"worktree_locks":[%s]}' \
      "$(json_str "$(norm_path "$_wt")")" \
      "$(json_str "$_slug")" \
      "$(json_str_or_null "$_br")" \
      "$(json_str_or_null "$_head")" \
      "$_lck" \
      "$(json_str_or_null "$_lckr")" \
      "$_s" \
      "$_m" \
      "$_u" \
      "$_c" \
      "$_dirty" \
      "$_wlocks")"
    ST_JSON="$(append_json_item "$ST_JSON" "$_obj")"
  done < "$_status_src"

  if [ -n "$POS1" ] && [ "$MATCH_CNT" -eq 0 ]; then
    emit_error 1 "lane_not_found" "Worktree lane not found: $POS1"
  fi

  printf '{"schema_version":"1.0","script":%s,"command":"status","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"common_locks":[%s],"worktrees":[%s],"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "Inspected $MATCH_CNT worktree(s)")" \
    "$COMMON_LOCKS_JSON" \
    "$ST_JSON" \
    "$WARNINGS_JSON"
  exit 0
fi

# ========================
# SUBCOMMAND: merge-check
# ========================
if [ "$CMD_NAME" = "merge-check" ]; then
  [ -n "$POS1" ] || emit_error 1 "invalid_usage" "merge-check requires a <slug> argument"
  REC="$(find_lane_record "$TMP_DIR/wt.tsv" "$POS1")"
  [ -n "$REC" ] || emit_error 1 "lane_not_found" "Worktree lane not found: $POS1"

  LANE_WT="$(printf '%s' "$REC" | awk -F"$US" '{print $1}')"
  LANE_SLUG="$(printf '%s' "$REC" | awk -F"$US" '{print $3}')"
  LANE_BR="$(printf '%s' "$REC" | awk -F"$US" '{print $5}')"
  [ -n "$LANE_BR" ] || emit_error 1 "runtime_error" "Worktree lane $LANE_SLUG is on a detached HEAD"

  TARGET_BR="$POS2"
  if [ -z "$TARGET_BR" ]; then
    TARGET_BR="$(awk -F"$US" 'NR==1 { print $5 }' "$TMP_DIR/wt.tsv")"
    [ -n "$TARGET_BR" ] || TARGET_BR="HEAD"
  fi
  git -C "$WORK_ROOT" --no-optional-locks rev-parse --verify "$TARGET_BR" >/dev/null 2>&1 || emit_error 1 "ref_not_found" "Target branch/ref not found: $TARGET_BR"

  LANE_DIRTY="false"
  if [ -d "$LANE_WT" ]; then
    _lane_st=""
    if _raw="$(git -C "$LANE_WT" --no-optional-locks status --porcelain=v1 2>/dev/null)"; then
      _lane_st="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
    fi
    if [ -n "$_lane_st" ]; then
      LANE_DIRTY="true"
      add_warning "Lane $LANE_SLUG has uncommitted changes; commit or rescue-snapshot them before merging."
    fi
  fi

  _lr="0 0"
  if _raw="$(git -C "$WORK_ROOT" --no-optional-locks rev-list --left-right --count "${TARGET_BR}...${LANE_BR}" 2>/dev/null)"; then
    _lr="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  BEHIND="$(printf '%s' "$_lr" | awk '{print $1+0}')"
  AHEAD="$(printf '%s' "$_lr" | awk '{print $2+0}')"
  CAN_FF="false"
  if [ "$BEHIND" -eq 0 ]; then
    CAN_FF="true"
  fi

  MERGEABLE="true"
  CONFLICTS_JSON=""

  # Dry-run merge simulation (Git 2.38+ merge-tree --write-tree, fallback to 3-way merge-tree for 2.25-2.37)
  if git -C "$WORK_ROOT" --no-optional-locks -c gc.auto=0 -c core.quotepath=false merge-tree --write-tree --name-only --no-messages "$TARGET_BR" "$LANE_BR" >"$TMP_DIR/mt.out" 2>"$TMP_DIR/mt.err"; then
    MERGEABLE="true"
  else
    _mt_rc=$?
    _mt_err="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/mt.err" 2>/dev/null || printf '')"
    case "$_mt_err" in
      *"unknown option"*|*"usage: git merge-tree"*)
        # Fallback for Git 2.25 - 2.37: 3-way merge-tree detecting conflict markers and preserving spaces in paths
        _mb=""
        if _raw="$(git -C "$WORK_ROOT" --no-optional-locks merge-base "$TARGET_BR" "$LANE_BR" 2>/dev/null)"; then
          _mb="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
        fi
        if [ -n "$_mb" ]; then
          if ! git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false merge-tree "$_mb" "$TARGET_BR" "$LANE_BR" >"$TMP_DIR/mt3.raw" 2>"$TMP_DIR/mt3.err"; then
            _mt3err="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/mt3.err" 2>/dev/null || printf '')"
            emit_error 1 "runtime_error" "git merge-tree (3-way fallback) failed: $_mt3err"
          fi
          LC_ALL=C tr -d '\r' < "$TMP_DIR/mt3.raw" > "$TMP_DIR/mt3.out"
          awk '
            function extract_path(line,    p) {
              p = line
              sub(/^[[:space:]]+(base|our|their|result)[[:space:]]+[0-7]+[[:space:]]+[0-9a-fA-F]+[[:space:]]+/, "", p)
              return p
            }
            function flush_block() {
              if (cur_path != "") {
                if (has_marker) has_conflict = 1
                else if (cur_kind == "added in both" && our_oid != "" && their_oid != "" && our_oid != their_oid) has_conflict = 1
                else if (cur_kind == "removed in local" && base_oid != "" && their_oid != "" && base_oid != their_oid) has_conflict = 1
                else if (cur_kind == "removed in remote" && base_oid != "" && our_oid != "" && base_oid != our_oid) has_conflict = 1
                if (has_conflict && !seen[cur_path]++) print cur_path
              }
              cur_kind = ""; cur_path = ""; base_oid = ""; our_oid = ""; their_oid = ""; has_marker = 0; has_conflict = 0
            }
            /^(changed in both|added in both|removed in local|removed in remote|merged)$/ {
              flush_block()
              cur_kind = $0
              next
            }
            /^[[:space:]]+(base|our|their|result)[[:space:]]+[0-7]+[[:space:]]+[0-9a-fA-F]+[[:space:]]+/ {
              if (cur_kind != "") {
                if (cur_path == "") cur_path = extract_path($0)
                if ($1 == "base") base_oid = $3
                else if ($1 == "our") our_oid = $3
                else if ($1 == "their") their_oid = $3
              }
              next
            }
            /^\+<<<<<<</ {
              if (cur_kind != "") has_marker = 1
              next
            }
            END { flush_block() }
          ' "$TMP_DIR/mt3.out" > "$TMP_DIR/conf.list"
          if [ -s "$TMP_DIR/conf.list" ]; then
            MERGEABLE="false"
          fi
        fi
        ;;
      *)
        if [ "$_mt_rc" -eq 1 ]; then
          MERGEABLE="false"
          # Output lines after tree SHA until first blank line are conflicting filenames
          LC_ALL=C tr -d '\r' < "$TMP_DIR/mt.out" | awk 'NR == 1 { next } length($0) == 0 { exit } { print $0 }' > "$TMP_DIR/conf.list"
        else
          emit_error 1 "runtime_error" "git merge-tree failed: $_mt_err"
        fi
        ;;
    esac
  fi

  if [ -f "$TMP_DIR/conf.list" ]; then
    while IFS= read -r _cf; do
      [ -n "$_cf" ] || continue
      CONFLICTS_JSON="$(append_json_item "$CONFLICTS_JSON" "$(json_str "$_cf")")"
    done < "$TMP_DIR/conf.list"
  fi

  MSG_VAL="Lane $LANE_SLUG merges cleanly into $TARGET_BR"
  if [ "$MERGEABLE" = "false" ]; then
    MSG_VAL="Lane $LANE_SLUG has merge conflicts against $TARGET_BR"
  fi

  printf '{"schema_version":"1.0","script":%s,"command":"merge-check","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"slug":%s,"lane_branch":%s,"target_branch":%s,"lane_dirty":%s,"ahead":%s,"behind":%s,"can_fast_forward":%s,"mergeable":%s,"conflicting_files":[%s],"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "$MSG_VAL")" \
    "$(json_str "$LANE_SLUG")" \
    "$(json_str "$LANE_BR")" \
    "$(json_str "$TARGET_BR")" \
    "$LANE_DIRTY" \
    "$AHEAD" \
    "$BEHIND" \
    "$CAN_FF" \
    "$MERGEABLE" \
    "$CONFLICTS_JSON" \
    "$WARNINGS_JSON"
  exit 0
fi

# ========================
# SUBCOMMAND: remove
# ========================
if [ "$CMD_NAME" = "remove" ]; then
  [ -n "$POS1" ] || emit_error 1 "invalid_usage" "remove requires a <slug> argument"
  REC="$(find_lane_record "$TMP_DIR/wt.tsv" "$POS1")"
  [ -n "$REC" ] || emit_error 1 "lane_not_found" "Worktree lane not found: $POS1"

  LANE_WT="$(printf '%s' "$REC" | awk -F"$US" '{print $1}')"
  LANE_SLUG="$(printf '%s' "$REC" | awk -F"$US" '{print $3}')"
  LANE_BR="$(printf '%s' "$REC" | awk -F"$US" '{print $5}')"
  LANE_LOCKED="$(printf '%s' "$REC" | awk -F"$US" '{print $8}')"
  LANE_LOCK_REASON="$(printf '%s' "$REC" | awk -F"$US" '{print $9}')"

  # Parse administrative lock BEFORE attempting removal (fail cleanly with exit 2)
  if [ "$LANE_LOCKED" = "true" ]; then
    printf '{"schema_version":"1.0","script":%s,"command":"remove","ok":false,"exit_code":2,"error_code":"worktree_admin_locked","offending_path":%s,"message":%s,"slug":%s,"worktree_path":%s,"branch":%s,"locked":true,"lock_reason":%s,"warnings":[%s]}\n' \
      "$(json_str "$SCRIPT_NAME")" \
      "$(json_str "$(norm_path "$LANE_WT")")" \
      "$(json_str "Worktree lane $LANE_SLUG is administratively locked (${LANE_LOCK_REASON}); unlock explicitly with 'git worktree unlock' before removing.")" \
      "$(json_str "$LANE_SLUG")" \
      "$(json_str "$(norm_path "$LANE_WT")")" \
      "$(json_str_or_null "$LANE_BR")" \
      "$(json_str_or_null "$LANE_LOCK_REASON")" \
      "$WARNINGS_JSON"
    exit 2
  fi

  # Check dirty state when --force is not passed
  if [ "$FORCE_FLAG" = "false" ] && [ -d "$LANE_WT" ]; then
    _rm_st=""
    if _raw="$(git -C "$LANE_WT" --no-optional-locks status --porcelain=v1 2>/dev/null)"; then
      _rm_st="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
    fi
    if [ -n "$_rm_st" ]; then
      emit_error 2 "worktree_dirty" "Worktree lane $LANE_SLUG has uncommitted changes; commit/rescue-snapshot first or pass --force after user confirmation." "$(norm_path "$LANE_WT")"
    fi
  fi

  acquire_write_mutex "$GIT_COMMON_DIR" "git-worktree-lane:remove:$LANE_SLUG"

  if [ "$FORCE_FLAG" = "true" ]; then
    if ! git -C "$MAIN_WT" -c gc.auto=0 worktree remove --force "$LANE_WT" 2>"$TMP_DIR/rm_err"; then
      _rerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/rm_err" 2>/dev/null || printf '')"
      check_win_handle_error "$_rerr" "$LANE_WT"
      emit_error 1 "runtime_error" "git worktree remove --force failed: $_rerr" "$(norm_path "$LANE_WT")"
    fi
  else
    if ! git -C "$MAIN_WT" -c gc.auto=0 worktree remove "$LANE_WT" 2>"$TMP_DIR/rm_err"; then
      _rerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/rm_err" 2>/dev/null || printf '')"
      check_win_handle_error "$_rerr" "$LANE_WT"
      emit_error 1 "runtime_error" "git worktree remove failed: $_rerr" "$(norm_path "$LANE_WT")"
    fi
  fi

  # Prune empty .wt-<repo> parent container only (never arbitrary parent directories)
  _wt_parent="$(dirname -- "$LANE_WT")"
  case "$(basename -- "$_wt_parent")" in
    .wt-*) rmdir "$_wt_parent" 2>/dev/null || true ;;
  esac

  BRANCH_DELETED="false"
  if [ "$DELETE_BRANCH" = "true" ] && [ -n "$LANE_BR" ]; then
    if git -C "$MAIN_WT" -c gc.auto=0 branch -d "$LANE_BR" >/dev/null 2>"$TMP_DIR/bd_err"; then
      BRANCH_DELETED="true"
    else
      _bderr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/bd_err" 2>/dev/null || printf '')"
      case "$_bderr" in
        *"not fully merged"*)
          emit_error 2 "branch_unmerged" "Worktree removed, but branch $LANE_BR is not fully merged; Tier 2 user confirmation required before deleting unmerged branch." "$LANE_BR"
          ;;
        *)
          emit_error 1 "runtime_error" "Worktree removed, but failed to delete branch $LANE_BR: $_bderr" "$LANE_BR"
          ;;
      esac
    fi
  fi

  printf '{"schema_version":"1.0","script":%s,"command":"remove","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"slug":%s,"worktree_path":%s,"branch":%s,"branch_deleted":%s,"locked":false,"lock_reason":null,"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "Removed worktree lane $LANE_SLUG")" \
    "$(json_str "$LANE_SLUG")" \
    "$(json_str "$(norm_path "$LANE_WT")")" \
    "$(json_str_or_null "$LANE_BR")" \
    "$BRANCH_DELETED" \
    "$WARNINGS_JSON"
  exit 0
fi
