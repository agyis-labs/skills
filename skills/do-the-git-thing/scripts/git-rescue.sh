#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# git-rescue.sh — Immutable rescue snapshots (refs/agyis-rescue/*) without touching real index or git stash.
# Zero external dependencies (POSIX sh + git 2.25+). Zero network calls.
set -eu

export GIT_OPTIONAL_LOCKS=0
export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+${GIT_CONFIG_PARAMETERS} }'color.ui=never'"

SCRIPT_NAME="git-rescue"
CMD_NAME=""
REPO_ARG="."
POS_ARG=""
KEEP_N=10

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
    *"unlink of file"*|*"unable to unlink old"*|*"The process cannot access the file"*|*"Device or resource busy"*|*"Text file busy"*)
      _off="$(extract_locked_path_from_stderr "$_cwe_err" "$_cwe_fallback")"
      emit_error 1 "win_file_handle_locked" "Operation blocked by open file handle; close applications locking this path and retry." "$_off"
      ;;
    *"Permission denied"*)
      if is_windows_env; then
        _off="$(extract_locked_path_from_stderr "$_cwe_err" "$_cwe_fallback")"
        emit_error 1 "win_file_handle_locked" "Windows file handle locked (Permission denied); close editors/terminals/antivirus locking this path." "$_off"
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

sanitize_slug() {
  printf '%s' "$1" | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz' | sed 's/[_ .]/-/g' | LC_ALL=C tr -cd 'a-z0-9-' | sed 's/^-*//;s/-*$//;s/--*/-/g' | cut -c1-48
}

tree_estimated_bytes() {
  _teb_ref="$1"
  git -C "$WORK_ROOT" --no-optional-locks ls-tree -r -l "$_teb_ref" 2>/dev/null | LC_ALL=C tr -d '\r' | awk '
    { if ($4 ~ /^[0-9]+$/) sum += $4 }
    END { printf "%.0f\n", sum + 0 }
  '
}

create_snapshot_internal() {
  # Args: $1 = slug, $2 = index_path (MUST NOT exist beforehand!)
  # Sets: SNAP_REF, SNAP_SHORT, SNAP_SHA, SNAP_PARENT, SNAP_TREE, SNAP_BYTES
  _cs_slug="$1"
  _cs_idx="$2"
  _cs_ts="$(date -u +%Y%m%d-%H%M%S)"
  _cs_short="${_cs_ts}-${_cs_slug}"
  _cs_ref="refs/agyis-rescue/${_cs_short}"
  _cs_sfx=2
  while git -C "$WORK_ROOT" --no-optional-locks rev-parse --verify "$_cs_ref" >/dev/null 2>&1; do
    _cs_short="${_cs_ts}-${_cs_slug}-${_cs_sfx}"
    _cs_ref="refs/agyis-rescue/${_cs_short}"
    _cs_sfx="$((_cs_sfx + 1))"
  done

  SNAP_PARENT=""
  if _hp_raw="$(git -C "$WORK_ROOT" --no-optional-locks rev-parse --verify HEAD 2>/dev/null)"; then
    SNAP_PARENT="$(printf '%s' "$_hp_raw" | LC_ALL=C tr -d '\r')"
  fi

  # Temp index MUST NOT pre-exist (never 0-byte mktemp file — Windows/Git fails with "index file smaller than expected")
  if [ -e "$_cs_idx" ]; then
    rm -f "$_cs_idx"
  fi

  if [ -n "$SNAP_PARENT" ]; then
    GIT_INDEX_FILE="$_cs_idx" git -C "$WORK_ROOT" --no-optional-locks read-tree "$SNAP_PARENT" 2>"$TMP_DIR/idx_err" || {
      _ierr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/idx_err" 2>/dev/null || printf '')"
      emit_error 1 "runtime_error" "Failed to seed temp rescue index: $_ierr"
    }
  fi

  # Strictly respect .gitignore (NEVER pass -f)
  GIT_INDEX_FILE="$_cs_idx" git -C "$WORK_ROOT" -c gc.auto=0 add -A 2>"$TMP_DIR/add_err" || {
    _aerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/add_err" 2>/dev/null || printf '')"
    check_win_handle_error "$_aerr" "$WORK_ROOT"
    emit_error 1 "runtime_error" "Failed to stage files into temp rescue index: $_aerr"
  }

  _wt_raw=""
  if ! _wt_raw="$(GIT_INDEX_FILE="$_cs_idx" git -C "$WORK_ROOT" -c gc.auto=0 write-tree 2>"$TMP_DIR/wt_err")"; then
    _werr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/wt_err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to write rescue tree: $_werr"
  fi
  SNAP_TREE="$(printf '%s' "$_wt_raw" | LC_ALL=C tr -d '\r')"
  [ -n "$SNAP_TREE" ] || emit_error 1 "runtime_error" "Empty tree SHA returned by git write-tree"

  _au_name=""
  if _raw="$(git -C "$WORK_ROOT" --no-optional-locks config --get user.name 2>/dev/null)"; then
    _au_name="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  _au_email=""
  if _raw="$(git -C "$WORK_ROOT" --no-optional-locks config --get user.email 2>/dev/null)"; then
    _au_email="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  [ -n "$_au_name" ] || _au_name="Agyis Rescue"
  [ -n "$_au_email" ] || _au_email="rescue@agyis.local"

  _cs_msg="agyis-rescue: ${_cs_slug} (${_cs_ts})"
  _ct_raw=""
  if [ -n "$SNAP_PARENT" ]; then
    if ! _ct_raw="$(GIT_AUTHOR_NAME="$_au_name" GIT_AUTHOR_EMAIL="$_au_email" GIT_COMMITTER_NAME="$_au_name" GIT_COMMITTER_EMAIL="$_au_email" \
      git -C "$WORK_ROOT" -c gc.auto=0 commit-tree "$SNAP_TREE" -p "$SNAP_PARENT" -m "$_cs_msg" 2>"$TMP_DIR/ct_err")"; then
      _cerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/ct_err" 2>/dev/null || printf '')"
      emit_error 1 "runtime_error" "Failed to create rescue commit: $_cerr"
    fi
  else
    if ! _ct_raw="$(GIT_AUTHOR_NAME="$_au_name" GIT_AUTHOR_EMAIL="$_au_email" GIT_COMMITTER_NAME="$_au_name" GIT_COMMITTER_EMAIL="$_au_email" \
      git -C "$WORK_ROOT" -c gc.auto=0 commit-tree "$SNAP_TREE" -m "$_cs_msg" 2>"$TMP_DIR/ct_err")"; then
      _cerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/ct_err" 2>/dev/null || printf '')"
      emit_error 1 "runtime_error" "Failed to create initial rescue commit: $_cerr"
    fi
  fi
  SNAP_SHA="$(printf '%s' "$_ct_raw" | LC_ALL=C tr -d '\r')"
  [ -n "$SNAP_SHA" ] || emit_error 1 "runtime_error" "Empty commit SHA returned by git commit-tree"

  git -C "$WORK_ROOT" -c gc.auto=0 update-ref "$_cs_ref" "$SNAP_SHA" 2>"$TMP_DIR/ur_err" || {
    _uerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/ur_err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to write rescue ref $_cs_ref: $_uerr"
  }

  SNAP_REF="$_cs_ref"
  SNAP_SHORT="$_cs_short"
  SNAP_BYTES="$(tree_estimated_bytes "$SNAP_REF")"
}

# Parse CLI args
if [ $# -eq 0 ]; then
  emit_error 1 "invalid_usage" "Usage: git-rescue.sh <create|list|restore|prune> [options]"
fi

case "$1" in
  create|list|restore|prune)
    CMD_NAME="$1"
    shift
    ;;
  -h|--help)
    printf 'Usage: sh scripts/git-rescue.sh <create <slug>|list|restore <ref>|prune [--keep <N>]> [--repo <path>]\n' >&2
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
    --keep)
      shift
      [ $# -gt 0 ] || emit_error 1 "invalid_usage" "Missing value for --keep"
      case "$1" in
        ''|*[!0-9]*) emit_error 1 "invalid_usage" "Invalid --keep non-negative integer: $1" ;;
      esac
      KEEP_N="$1"
      ;;
    -h|--help)
      printf 'Usage: sh scripts/git-rescue.sh <create <slug>|list|restore <ref>|prune [--keep <N>]> [--repo <path>]\n' >&2
      exit 0
      ;;
    -*)
      emit_error 1 "invalid_usage" "Unknown flag: $1"
      ;;
    *)
      if [ -z "$POS_ARG" ]; then
        POS_ARG="$1"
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

# ========================
# SUBCOMMAND: create
# ========================
if [ "$CMD_NAME" = "create" ]; then
  [ -n "$POS_ARG" ] || emit_error 1 "invalid_usage" "create requires a <slug> argument"
  CLEAN_SLUG="$(sanitize_slug "$POS_ARG")"
  [ -n "$CLEAN_SLUG" ] || emit_error 1 "invalid_usage" "Slug sanitized to empty string; use letters, digits, or hyphens"

  acquire_write_mutex "$GIT_COMMON_DIR" "git-rescue:create:$CLEAN_SLUG"

  create_snapshot_internal "$CLEAN_SLUG" "$TMP_DIR/index"

  _rcnt="$(git -C "$WORK_ROOT" --no-optional-locks for-each-ref --format='%(refname)' refs/agyis-rescue 2>/dev/null | wc -l | LC_ALL=C tr -d ' \t\r\n')"
  BLOAT_WARN="false"
  if [ "$_rcnt" -gt 20 ]; then
    BLOAT_WARN="true"
    add_warning "Rescue snapshot count ($_rcnt) exceeds 20; run 'sh scripts/git-rescue.sh prune --keep 10' to prevent object bloat."
  fi

  RB_CMD="sh scripts/git-rescue.sh restore $SNAP_REF"
  printf '{"schema_version":"1.0","script":%s,"command":"create","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"ref":%s,"short_ref":%s,"commit_sha":%s,"parent_sha":%s,"tree_sha":%s,"estimated_bytes":%s,"rescue_ref_count":%s,"bloat_warning":%s,"rollback_command":%s,"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "Created rescue snapshot $SNAP_REF")" \
    "$(json_str "$SNAP_REF")" \
    "$(json_str "$SNAP_SHORT")" \
    "$(json_str "$SNAP_SHA")" \
    "$(json_str_or_null "$SNAP_PARENT")" \
    "$(json_str "$SNAP_TREE")" \
    "$SNAP_BYTES" \
    "$_rcnt" \
    "$BLOAT_WARN" \
    "$(json_str "$RB_CMD")" \
    "$WARNINGS_JSON"
  exit 0
fi

# ========================
# SUBCOMMAND: list
# ========================
if [ "$CMD_NAME" = "list" ]; then
  _us="$(printf '\037')"
  if ! git -C "$WORK_ROOT" --no-optional-locks for-each-ref --sort=-refname \
    --format="%(refname)%x1f%(objectname)%x1f%(committerdate:iso-strict)%x1f%(subject)" \
    refs/agyis-rescue >"$TMP_DIR/refs.raw" 2>"$TMP_DIR/fe_err"; then
    _ferr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/fe_err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to list rescue refs: $_ferr"
  fi
  LC_ALL=C tr -d '\r' < "$TMP_DIR/refs.raw" > "$TMP_DIR/refs.list"

  CNT=0
  TOTAL_BYTES=0
  SNAPS_JSON=""
  while IFS="$_us" read -r _ref _sha _dt _subj; do
    [ -n "$_ref" ] || continue
    CNT="$((CNT + 1))"
    _short="${_ref#refs/agyis-rescue/}"
    _par=""
    if _par_raw="$(git -C "$WORK_ROOT" --no-optional-locks rev-parse --verify "${_sha}^" 2>/dev/null)"; then
      _par="$(printf '%s' "$_par_raw" | LC_ALL=C tr -d '\r')"
    fi
    _b="$(tree_estimated_bytes "$_ref")"
    TOTAL_BYTES="$((TOTAL_BYTES + _b))"
    _obj="$(printf '{"ref":%s,"short_ref":%s,"commit_sha":%s,"parent_sha":%s,"created_at":%s,"subject":%s,"estimated_bytes":%s}' \
      "$(json_str "$_ref")" \
      "$(json_str "$_short")" \
      "$(json_str "$_sha")" \
      "$(json_str_or_null "$_par")" \
      "$(json_str "$_dt")" \
      "$(json_str "$_subj")" \
      "$_b")"
    SNAPS_JSON="$(append_json_item "$SNAPS_JSON" "$_obj")"
  done < "$TMP_DIR/refs.list"

  BLOAT_WARN="false"
  if [ "$CNT" -gt 20 ]; then
    BLOAT_WARN="true"
    add_warning "Rescue snapshot count ($CNT) exceeds 20; run 'sh scripts/git-rescue.sh prune --keep 10'."
  fi

  printf '{"schema_version":"1.0","script":%s,"command":"list","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"count":%s,"total_estimated_bytes":%s,"bloat_warning":%s,"snapshots":[%s],"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "Found $CNT rescue snapshot(s)")" \
    "$CNT" \
    "$TOTAL_BYTES" \
    "$BLOAT_WARN" \
    "$SNAPS_JSON" \
    "$WARNINGS_JSON"
  exit 0
fi

# ========================
# SUBCOMMAND: restore
# ========================
if [ "$CMD_NAME" = "restore" ]; then
  [ -n "$POS_ARG" ] || emit_error 1 "invalid_usage" "restore requires a <ref> argument"

  case "$POS_ARG" in
    refs/agyis-rescue/*) TARGET_REF="$POS_ARG" ;;
    *) TARGET_REF="refs/agyis-rescue/$POS_ARG" ;;
  esac

  # Validate exact ref strictly (rejects foo~1 / rev-parse suffixes)
  git -C "$WORK_ROOT" --no-optional-locks show-ref --verify --quiet "$TARGET_REF" 2>/dev/null || emit_error 1 "ref_not_found" "Rescue snapshot ref not found: $TARGET_REF"
  _tsha_raw=""
  if ! _tsha_raw="$(git -C "$WORK_ROOT" --no-optional-locks rev-parse --verify "${TARGET_REF}^{commit}" 2>/dev/null)"; then
    emit_error 1 "ref_not_found" "Rescue snapshot ref is not a valid commit: $TARGET_REF"
  fi
  TARGET_SHA="$(printf '%s' "$_tsha_raw" | LC_ALL=C tr -d '\r')"
  [ -n "$TARGET_SHA" ] || emit_error 1 "ref_not_found" "Rescue snapshot ref not found: $TARGET_REF"

  # Roblox Studio Lock Hard-Block (exit 2, NO bypass)
  find "$WORK_ROOT" -maxdepth 4 \( -path '*/.git' -o -path '*/node_modules' \) -prune -o -type f \( -name '*.rbxl.lock' -o -name '*.rbxlx.lock' \) -print 2>/dev/null | head -n 20 | LC_ALL=C tr -d '\r' > "$TMP_DIR/slocks.list" || true
  STUDIO_LOCK_ACTIVE="false"
  STUDIO_LOCK_JSON=""
  FIRST_SLOCK=""
  while IFS= read -r _sl; do
    [ -n "$_sl" ] || continue
    STUDIO_LOCK_ACTIVE="true"
    _sl_n="$(norm_path "$_sl")"
    if [ -z "$FIRST_SLOCK" ]; then FIRST_SLOCK="$_sl_n"; fi
    STUDIO_LOCK_JSON="$(append_json_item "$STUDIO_LOCK_JSON" "$(json_str "$_sl_n")")"
  done < "$TMP_DIR/slocks.list"

  if [ "$STUDIO_LOCK_ACTIVE" = "true" ]; then
    _has_tracked_rbxl="false"
    if git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false ls-files 2>/dev/null | LC_ALL=C tr -d '\r' | grep -Ei '\.rbxlx?$' >/dev/null 2>&1; then
      _has_tracked_rbxl="true"
    elif git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false ls-tree -r --name-only "$TARGET_REF" 2>/dev/null | LC_ALL=C tr -d '\r' | grep -Ei '\.rbxlx?$' >/dev/null 2>&1; then
      _has_tracked_rbxl="true"
    fi
    if [ "$_has_tracked_rbxl" = "true" ]; then
      printf '{"schema_version":"1.0","script":%s,"command":"restore","ok":false,"exit_code":2,"error_code":"studio_lock_active","offending_path":%s,"message":%s,"studio_lock_active":true,"studio_lock_files":[%s],"warnings":[%s]}\n' \
        "$(json_str "$SCRIPT_NAME")" \
        "$(json_str "$FIRST_SLOCK")" \
        "$(json_str "HARD BLOCK: Roblox Studio lockfile active while .rbxl/.rbxlx files are tracked. Save and close Roblox Studio before restoring so in-RAM state does not overwrite the restored commit.")" \
        "$STUDIO_LOCK_JSON" \
        "$WARNINGS_JSON"
      exit 2
    fi
  fi

  acquire_write_mutex "$GIT_COMMON_DIR" "git-rescue:restore:$TARGET_REF"

  # Capture pre-restore safety snapshot first (using non-existent temp index)
  create_snapshot_internal "pre-restore" "$TMP_DIR/pre_index"
  PRE_RESTORE_REF="$SNAP_REF"

  # Compute current.list and snap.list BEFORE checkout-index so restoring an older .gitignore
  # can NEVER permanently delete files that were ignored before restore (and absent from pre_restore_ref).
  # Fail closed if any ls-files or ls-tree command errors.
  if ! git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false ls-files >"$TMP_DIR/cur_tracked.raw" 2>"$TMP_DIR/ls_err"; then
    _lserr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/ls_err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to enumerate tracked files before restore: $_lserr"
  fi
  if ! git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false ls-files --others --exclude-standard >"$TMP_DIR/cur_others.raw" 2>"$TMP_DIR/ls_err"; then
    _lserr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/ls_err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to enumerate untracked files before restore: $_lserr"
  fi
  if ! git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false ls-tree -r --name-only "$TARGET_REF" >"$TMP_DIR/snap.raw" 2>"$TMP_DIR/ls_err"; then
    _lserr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/ls_err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to enumerate snapshot tree $TARGET_REF before restore: $_lserr"
  fi

  {
    LC_ALL=C tr -d '\r' < "$TMP_DIR/cur_tracked.raw"
    LC_ALL=C tr -d '\r' < "$TMP_DIR/cur_others.raw"
  } | awk '!seen[$0]++ && length($0) > 0' > "$TMP_DIR/current.list"
  LC_ALL=C tr -d '\r' < "$TMP_DIR/snap.raw" > "$TMP_DIR/snap.list"

  awk 'NR == FNR { snap[$0] = 1; next } !($0 in snap) { print $0 }' "$TMP_DIR/snap.list" "$TMP_DIR/current.list" > "$TMP_DIR/remove.list"

  # Restore snapshot files to working tree using a fresh non-existent temp index (never touching real index or stash)
  RESTORE_IDX="$TMP_DIR/restore_index"
  GIT_INDEX_FILE="$RESTORE_IDX" git -C "$WORK_ROOT" -c gc.auto=0 read-tree "$TARGET_REF" 2>"$TMP_DIR/rt_err" || {
    _rerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/rt_err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to read rescue tree: $_rerr"
  }

  if ! GIT_INDEX_FILE="$RESTORE_IDX" git -C "$WORK_ROOT" -c gc.auto=0 checkout-index -a -f 2>"$TMP_DIR/co_err"; then
    _cerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/co_err" 2>/dev/null || printf '')"
    check_win_handle_error "$_cerr" "$WORK_ROOT"
    emit_error 1 "runtime_error" "Failed to restore files from rescue snapshot: $_cerr"
  fi

  REMOVED_CNT=0
  while IFS= read -r _rf; do
    [ -n "$_rf" ] || continue
    _full_rf="$WORK_ROOT/$_rf"
    if [ -e "$_full_rf" ] || [ -L "$_full_rf" ]; then
      if ! rm -f -- "$_full_rf" 2>"$TMP_DIR/rm_err"; then
        _rmerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/rm_err" 2>/dev/null || printf '')"
        check_win_handle_error "$_rmerr" "$_full_rf"
        emit_error 1 "runtime_error" "Failed to remove post-snapshot file $_rf: $_rmerr" "$(norm_path "$_full_rf")"
      fi
      REMOVED_CNT="$((REMOVED_CNT + 1))"
      # Clean empty parent dirs strictly inside WORK_ROOT
      _pdir="$(dirname -- "$_rf")"
      while [ "$_pdir" != "." ] && [ "$_pdir" != "/" ] && [ -d "$WORK_ROOT/$_pdir" ]; do
        rmdir "$WORK_ROOT/$_pdir" 2>/dev/null || break
        _pdir="$(dirname -- "$_pdir")"
      done
    fi
  done < "$TMP_DIR/remove.list"

  SNAP_PAR=""
  if _raw="$(git -C "$WORK_ROOT" --no-optional-locks rev-parse --verify "${TARGET_SHA}^" 2>/dev/null)"; then
    SNAP_PAR="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  CUR_HEAD=""
  if _raw="$(git -C "$WORK_ROOT" --no-optional-locks rev-parse --verify HEAD 2>/dev/null)"; then
    CUR_HEAD="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi

  RB_CMD="sh scripts/git-rescue.sh restore $PRE_RESTORE_REF"
  printf '{"schema_version":"1.0","script":%s,"command":"restore","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"restored_ref":%s,"restored_commit_sha":%s,"snapshot_parent_sha":%s,"current_head_sha":%s,"pre_restore_ref":%s,"removed_post_snapshot_files":%s,"studio_lock_active":%s,"studio_lock_files":[%s],"rollback_command":%s,"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "Restored working tree from $TARGET_REF")" \
    "$(json_str "$TARGET_REF")" \
    "$(json_str "$TARGET_SHA")" \
    "$(json_str_or_null "$SNAP_PAR")" \
    "$(json_str_or_null "$CUR_HEAD")" \
    "$(json_str "$PRE_RESTORE_REF")" \
    "$REMOVED_CNT" \
    "$STUDIO_LOCK_ACTIVE" \
    "$STUDIO_LOCK_JSON" \
    "$(json_str "$RB_CMD")" \
    "$WARNINGS_JSON"
  exit 0
fi

# ========================
# SUBCOMMAND: prune
# ========================
if [ "$CMD_NAME" = "prune" ]; then
  acquire_write_mutex "$GIT_COMMON_DIR" "git-rescue:prune:$KEEP_N"

  if ! git -C "$WORK_ROOT" --no-optional-locks for-each-ref --sort=-refname --format='%(refname)' refs/agyis-rescue >"$TMP_DIR/all_refs.raw" 2>"$TMP_DIR/fe_err"; then
    _ferr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/fe_err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to list rescue refs for prune: $_ferr"
  fi
  LC_ALL=C tr -d '\r' < "$TMP_DIR/all_refs.raw" > "$TMP_DIR/all_refs.list"

  IDX=0
  KEPT=0
  PRUNED=0
  PRUNED_JSON=""
  while IFS= read -r _r; do
    [ -n "$_r" ] || continue
    IDX="$((IDX + 1))"
    if [ "$IDX" -le "$KEEP_N" ]; then
      KEPT="$((KEPT + 1))"
    else
      git -C "$WORK_ROOT" -c gc.auto=0 update-ref -d "$_r" 2>"$TMP_DIR/del_err" || {
        _derr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/del_err" 2>/dev/null || printf '')"
        emit_error 1 "runtime_error" "Failed to prune rescue ref $_r: $_derr"
      }
      PRUNED="$((PRUNED + 1))"
      PRUNED_JSON="$(append_json_item "$PRUNED_JSON" "$(json_str "$_r")")"
    fi
  done < "$TMP_DIR/all_refs.list"

  printf '{"schema_version":"1.0","script":%s,"command":"prune","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"keep":%s,"kept_count":%s,"pruned_count":%s,"remaining_count":%s,"pruned_refs":[%s],"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "Pruned $PRUNED old rescue snapshot(s); kept $KEPT")" \
    "$KEEP_N" \
    "$KEPT" \
    "$PRUNED" \
    "$KEPT" \
    "$PRUNED_JSON" \
    "$WARNINGS_JSON"
  exit 0
fi
