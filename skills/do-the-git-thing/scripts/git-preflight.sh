#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# git-preflight.sh — Offline environment, repo, lock, identity, Roblox, and remote health probe.
# Zero external dependencies (POSIX sh + git 2.25+). Zero network calls.
set -eu

export GIT_OPTIONAL_LOCKS=0
export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+${GIT_CONFIG_PARAMETERS} }'color.ui=never'"

SCRIPT_NAME="git-preflight"
CMD_NAME="preflight"
REPO_ARG="."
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

# --- POSIX helpers ---

is_windows_env() {
  case "$(uname -s 2>/dev/null || printf 'unknown')" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
    *) return 1 ;;
  esac
}

detect_os() {
  _os_u="$(uname -s 2>/dev/null || printf 'unknown')"
  case "$_os_u" in
    Linux*) printf 'linux' ;;
    Darwin*) printf 'macos' ;;
    MINGW*|MSYS*|CYGWIN*) printf 'windows_git_bash' ;;
    *) printf 'other' ;;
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
  _aji_list="$1"
  _aji_item="$2"
  if [ -z "$_aji_list" ]; then
    printf '%s' "$_aji_item"
  else
    printf '%s,%s' "$_aji_list" "$_aji_item"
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
  _bom_file="$1"
  if [ ! -f "$_bom_file" ]; then
    return 1
  fi
  _bom_hex="$(od -An -tx1 -N3 "$_bom_file" 2>/dev/null | LC_ALL=C tr -d ' \t\r\n' | LC_ALL=C tr 'ABCDEF' 'abcdef')"
  [ "$_bom_hex" = "efbbbf" ]
}

epoch_to_touch_ts() {
  awk -v t="$1" '
    BEGIN {
      sec = t % 60; t = int(t / 60)
      min = t % 60; t = int(t / 60)
      hr  = t % 24; z = int(t / 24)
      z = z + 719468
      era = int((z >= 0 ? z : z - 146096) / 146097)
      doe = z - era * 146097
      yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
      y = yoe + era * 400
      doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
      mp = int((5 * doy + 2) / 153)
      d = doy - int((153 * mp + 2) / 5) + 1
      m = mp + (mp < 10 ? 3 : -9)
      if (m <= 2) y = y + 1
      printf "%04d%02d%02d%02d%02d.%02d\n", y, m, d, hr, min, sec
    }
  '
}

is_git_process_alive() {
  if is_windows_env; then
    _ps_out="$(ps -W 2>/dev/null || ps -e 2>/dev/null || printf '')"
    if printf '%s\n' "$_ps_out" | awk '
      {
        line = tolower($0)
        if (line ~ /git-preflight|git-ignore|git-guard|git-rescue|git-worktree-lane/) next
        if (line ~ /(^|[\/\\[:space:]])git(\.exe)?([[:space:]]|$)/) found = 1
      }
      END { exit(found ? 0 : 1) }
    '; then
      return 0
    fi
    return 1
  else
    _ps_out="$(ps -eo pid=,comm= 2>/dev/null || printf '')"
    if printf '%s\n' "$_ps_out" | awk -v self="$$" '
      {
        if ($1 == self) next
        c = $2
        sub(/^.*\//, "", c)
        if (c == "git" || c ~ /^git-(remote-|upload-|receive-|lfs)/) found = 1
      }
      END { exit(found ? 0 : 1) }
    '; then
      return 0
    fi
    return 1
  fi
}

classify_provider() {
  if [ -z "$1" ]; then
    printf 'none'
    return
  fi
  _cp_host="$(printf '%s' "$1" | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz' | LC_ALL=C awk '
    {
      u = $0
      if (u ~ /^file:\/\//) { print ""; exit }
      if (u ~ /^[a-z][a-z0-9+.-]*:\/\//) {
        sub(/^[a-z][a-z0-9+.-]*:\/\//, "", u)
        sub(/\/.*$/, "", u)
        sub(/^.*@/, "", u)
        if (u !~ /^\[/) sub(/:.*$/, "", u)
        print u
        exit
      }
      if (u ~ /^(\/|\.\.?\/|[a-z]:[\/\\])/) { print ""; exit }
      if (index(u, ":") > 0) {
        sub(/:.*$/, "", u)
        sub(/^.*@/, "", u)
        print u
        exit
      }
      print ""
    }
  ')"
  case "$_cp_host" in
    github.com|*.github.com|github.*|*.github.*) printf 'github' ;;
    gitlab.com|*.gitlab.com|gitlab.*|*.gitlab.*) printf 'gitlab' ;;
    codeberg.org|*.codeberg.org) printf 'codeberg' ;;
    bitbucket.org|*.bitbucket.org) printf 'bitbucket' ;;
    *) printf 'custom' ;;
  esac
}

redact_url() {
  # Redact credentials in http(s)://user:pass@host, http(s)://token@host, ssh://user:pass@host (case-insensitive scheme, greedy authority).
  # Normal SSH username (git@host:org/repo.git or ssh://git@host/...) without :pass is NOT redacted.
  _ru_url="$1"
  printf '%s' "$_ru_url" | LC_ALL=C awk '
    {
      u = $0
      if (u ~ /^[Hh][Tt][Tt][Pp][Ss]?:\/\/[^\/]+@/) {
        sub(/^[Hh][Tt][Tt][Pp][Ss]?:\/\/[^\/]+@/, substr(u, 1, index(u, "://") + 2) "REDACTED@", u)
        print "1\t" u
      } else if (u ~ /^[Ss][Ss][Hh]:\/\/[^\/@:]+:[^\/]+@/) {
        sub(/^[Ss][Ss][Hh]:\/\/[^\/@:]+:[^\/]+@/, substr(u, 1, index(u, "://") + 2) "REDACTED@", u)
        print "1\t" u
      } else {
        print "0\t" u
      }
    }
  '
}

# --- Argument parsing ---
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      shift
      if [ $# -eq 0 ]; then
        emit_error 1 "invalid_usage" "Missing value for --repo"
      fi
      REPO_ARG="$1"
      ;;
    -h|--help)
      printf 'Usage: sh scripts/git-preflight.sh [--repo <path>]\n' >&2
      exit 0
      ;;
    *)
      emit_error 1 "invalid_usage" "Unknown argument: $1"
      ;;
  esac
  shift
done

if [ ! -d "$REPO_ARG" ]; then
  emit_error 1 "path_not_found" "Target directory does not exist" "$REPO_ARG"
fi

_td_raw="$(CDPATH='' cd -- "$REPO_ARG" 2>/dev/null && pwd)" || emit_error 1 "path_not_found" "Cannot enter directory" "$REPO_ARG"
TARGET_DIR="$(printf '%s' "$_td_raw" | LC_ALL=C tr -d '\r')"
CWD_NORM="$(norm_path "$TARGET_DIR")"
OS_NAME="$(detect_os)"
IS_WIN_JSON="false"
if is_windows_env; then
  IS_WIN_JSON="true"
fi

# Cloud sync path detection
CLOUD_SYNC=""
CWD_LOWER="$(printf '%s' "$CWD_NORM" | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')"
case "$CWD_LOWER" in
  */onedrive*|*/one\ drive*)
    CLOUD_SYNC="onedrive"
    add_warning "Repository sits inside a OneDrive-synced folder; move it to a local folder to avoid Git index corruption and file locks."
    ;;
  */dropbox*)
    CLOUD_SYNC="dropbox"
    add_warning "Repository sits inside a Dropbox-synced folder; move it to a local folder to avoid Git index corruption."
    ;;
  */icloud*|*/library/mobile\ documents/com~apple~clouddocs*)
    CLOUD_SYNC="icloud"
    add_warning "Repository sits inside an iCloud-synced folder; move it to a local folder to avoid Git index corruption."
    ;;
esac

# Check git installation & version
GIT_INSTALLED="false"
GIT_VERSION=""
GIT_VERSION_SUPPORTED="false"
GIT_LFS_INSTALLED="false"

if command -v git >/dev/null 2>&1; then
  GIT_INSTALLED="true"
  _gv_raw=""
  if _raw="$(git --version 2>/dev/null)"; then
    _gv_raw="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  GIT_VERSION="$(printf '%s' "$_gv_raw" | awk '{ for (i=1; i<=NF; i++) if ($i ~ /^[0-9]+\.[0-9]+/) { sub(/\.windows\..*$/, "", $i); print $i; exit } }')"
  if [ -n "$GIT_VERSION" ]; then
    if printf '%s\n' "$GIT_VERSION" | awk -F. '{ maj=$1+0; min=$2+0; exit((maj > 2 || (maj == 2 && min >= 25)) ? 0 : 1) }'; then
      GIT_VERSION_SUPPORTED="true"
    else
      add_warning "Git version $GIT_VERSION is older than recommended 2.25+; upgrade Git for full worktree and merge-tree support."
    fi
  fi
fi

if command -v git-lfs >/dev/null 2>&1; then
  GIT_LFS_INSTALLED="true"
elif [ "$GIT_INSTALLED" = "true" ] && git lfs version >/dev/null 2>&1; then
  GIT_LFS_INSTALLED="true"
fi

if [ "$GIT_INSTALLED" = "false" ]; then
  printf '{"schema_version":"1.0","script":%s,"command":%s,"ok":false,"exit_code":1,"error_code":"git_not_installed","offending_path":null,"message":%s,"git_installed":false,"git_version":null,"git_version_supported":false,"git_lfs_installed":false,"os":%s,"is_windows":%s,"cwd":%s,"cloud_sync_path":%s,"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "$CMD_NAME")" \
    "$(json_str "Git is not installed or not on PATH")" \
    "$(json_str "$OS_NAME")" \
    "$IS_WIN_JSON" \
    "$(json_str "$CWD_NORM")" \
    "$(json_str_or_null "$CLOUD_SYNC")" \
    "$WARNINGS_JSON"
  exit 1
fi

# core.longpaths check
CORE_LONGPATHS=""
if _raw="$(git -C "$TARGET_DIR" --no-optional-locks config --get core.longpaths 2>/dev/null)"; then
  CORE_LONGPATHS="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r' | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')"
fi
if [ -z "$CORE_LONGPATHS" ]; then
  CORE_LONGPATHS="unset"
fi
if [ "$IS_WIN_JSON" = "true" ] && [ "$CORE_LONGPATHS" != "true" ]; then
  add_warning "Windows detected and core.longpaths is not true (currently: $CORE_LONGPATHS). Run: git config --local core.longpaths true"
fi

# Repo inspection
IN_GIT_REPO="false"
REPO_ROOT=""
GIT_DIR_NORM=""
GIT_COMMON_DIR_NORM=""
IS_LINKED_WORKTREE="false"
IS_BARE="false"
IS_SHALLOW="false"
HAS_COMMITS="false"
BRANCH=""
HEAD_SHA=""
HEAD_DETACHED="false"
IN_PROGRESS_OP="none"
DIRTY_STAGED=0
DIRTY_UNSTAGED=0
DIRTY_UNTRACKED=0
DIRTY_CONFLICTS=0
IS_DIRTY="false"
ID_NAME=""
ID_EMAIL=""
ID_CONFIGURED="false"
ID_SCOPE="none"
RESCUE_REF_COUNT=0

LOCKS_HAS="false"
LOCKS_ACTIVE=0
LOCKS_STALE=0
LOCKS_JSON=""

REMOTES_COUNT=0
REMOTES_JSON=""
PRIMARY_REMOTE=""
HOST_PROVIDER="none"
ANY_EMBEDDED_CRED="false"

CLI_GH="false"
CLI_GLAB="false"
CLI_TEA="false"
command -v gh >/dev/null 2>&1 && CLI_GH="true"
command -v glab >/dev/null 2>&1 && CLI_GLAB="true"
command -v tea >/dev/null 2>&1 && CLI_TEA="true"

CRED_HELPER=""
if _raw="$(git -C "$TARGET_DIR" --no-optional-locks config --get credential.helper 2>/dev/null)"; then
  CRED_HELPER="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
fi

SSH_PUBKEYS_JSON=""
if [ -n "${HOME:-}" ] && [ -d "$HOME/.ssh" ]; then
  for _pk in "$HOME/.ssh"/*.pub; do
    if [ -f "$_pk" ]; then
      SSH_PUBKEYS_JSON="$(append_json_item "$SSH_PUBKEYS_JSON" "$(json_str "$(basename -- "$_pk")")")"
    fi
  done
fi

detect_config_scope() {
  _dcs_key="$1"
  _dcs_in_repo="$2"
  if _dcs_raw="$(git -C "$TARGET_DIR" --no-optional-locks config --show-scope --get "$_dcs_key" 2>/dev/null)"; then
    printf '%s' "$_dcs_raw" | LC_ALL=C tr -d '\r' | awk '{print $1}'
    return 0
  fi
  if [ "$_dcs_in_repo" = "true" ] && git -C "$TARGET_DIR" --no-optional-locks config --local --get "$_dcs_key" >/dev/null 2>&1; then
    printf 'local'
  elif git -C "$TARGET_DIR" --no-optional-locks config --global --get "$_dcs_key" >/dev/null 2>&1; then
    printf 'global'
  elif git -C "$TARGET_DIR" --no-optional-locks config --system --get "$_dcs_key" >/dev/null 2>&1; then
    printf 'system'
  elif git -C "$TARGET_DIR" --no-optional-locks config --get "$_dcs_key" >/dev/null 2>&1; then
    printf 'unknown'
  else
    printf ''
  fi
}

_in_wt="false"
_is_bare_raw="false"
_in_git_dir="false"
if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --is-inside-work-tree 2>/dev/null)"; then
  _in_wt="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r\n')"
fi
if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --is-bare-repository 2>/dev/null)"; then
  _is_bare_raw="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r\n')"
fi
if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --is-inside-git-dir 2>/dev/null)"; then
  _in_git_dir="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r\n')"
fi

IN_WORK_TREE="false"
if [ "$_in_wt" = "true" ]; then
  _top_raw=""
  if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --show-toplevel 2>/dev/null)"; then
    _top_raw="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  if [ -n "$_top_raw" ] && [ -d "$_top_raw" ]; then
    IN_WORK_TREE="true"
    IN_GIT_REPO="true"
    REPO_ROOT="$(norm_path "$_top_raw")"
  fi
elif [ "$_is_bare_raw" = "true" ] || [ "$_in_git_dir" = "true" ]; then
  IN_GIT_REPO="true"
  REPO_ROOT=""
  if [ "$_is_bare_raw" = "true" ]; then
    IS_BARE="true"
    add_warning "Target directory is a bare Git repository (no work tree)."
  else
    add_warning "Current directory is inside a .git metadata directory (no work tree); run from the repository working tree root."
  fi
fi

if [ "$IN_GIT_REPO" = "true" ]; then
  _gd_raw=""
  if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --absolute-git-dir 2>/dev/null)"; then
    _gd_raw="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  _gcd_raw=""
  if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --git-common-dir 2>/dev/null)"; then
    _gcd_raw="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  _gcd_abs=""
  if [ -n "$_gcd_raw" ]; then
    case "$_gcd_raw" in
      /*|[A-Za-z]:/*|[A-Za-z]:\\*) _gcd_abs="$_gcd_raw" ;;
      *)
        if _raw="$(CDPATH='' cd -- "$TARGET_DIR/$_gcd_raw" 2>/dev/null && pwd)"; then
          _gcd_abs="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
        else
          _gcd_abs="$_gcd_raw"
        fi
        ;;
    esac
  fi

  GIT_DIR_NORM="$(norm_path "$_gd_raw")"
  GIT_COMMON_DIR_NORM="$(norm_path "$_gcd_abs")"
  if [ -n "$GIT_DIR_NORM" ] && [ -n "$GIT_COMMON_DIR_NORM" ] && [ "$GIT_DIR_NORM" != "$GIT_COMMON_DIR_NORM" ]; then
    IS_LINKED_WORKTREE="true"
  fi
  if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --is-shallow-repository 2>/dev/null)"; then
    if [ "$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r\n')" = "true" ]; then
      IS_SHALLOW="true"
    fi
  fi

  if _hs_raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --verify HEAD 2>/dev/null)"; then
    _hs="$(printf '%s' "$_hs_raw" | LC_ALL=C tr -d '\r')"
    if [ -n "$_hs" ]; then
      HAS_COMMITS="true"
      HEAD_SHA="$_hs"
    fi
  fi

  _sym_branch=""
  if _raw="$(git -C "$TARGET_DIR" --no-optional-locks symbolic-ref --short -q HEAD 2>/dev/null)"; then
    _sym_branch="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  if [ -n "$_sym_branch" ]; then
    BRANCH="$_sym_branch"
    HEAD_DETACHED="false"
  elif [ "$HAS_COMMITS" = "true" ]; then
    BRANCH=""
    HEAD_DETACHED="true"
    add_warning "HEAD is detached at $HEAD_SHA."
  fi

  resolve_git_path() {
    case "$1" in
      /*|[A-Za-z]:/*|[A-Za-z]:\\*) printf '%s' "$1" ;;
      *) printf '%s/%s' "$TARGET_DIR" "$1" ;;
    esac
  }

  get_git_path() {
    if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --git-path "$1" 2>/dev/null)"; then
      printf '%s' "$_raw" | LC_ALL=C tr -d '\r'
    fi
  }

  if [ "$IN_WORK_TREE" = "true" ]; then
    # In-progress operation detection via worktree-aware --git-path
    _p_merge="$(get_git_path MERGE_HEAD)"
    _p_rebm="$(get_git_path rebase-merge)"
    _p_reba="$(get_git_path rebase-apply)"
    _p_cp="$(get_git_path CHERRY_PICK_HEAD)"
    _p_rev="$(get_git_path REVERT_HEAD)"
    _p_bis="$(get_git_path BISECT_LOG)"

    if [ -n "$_p_merge" ] && [ -f "$(resolve_git_path "$_p_merge")" ]; then
      IN_PROGRESS_OP="merge"
    elif [ -n "$_p_rebm" ] && [ -d "$(resolve_git_path "$_p_rebm")" ]; then
      IN_PROGRESS_OP="rebase-merge"
    elif [ -n "$_p_reba" ] && [ -d "$(resolve_git_path "$_p_reba")" ]; then
      IN_PROGRESS_OP="rebase-apply"
    elif [ -n "$_p_cp" ] && [ -f "$(resolve_git_path "$_p_cp")" ]; then
      IN_PROGRESS_OP="cherry-pick"
    elif [ -n "$_p_rev" ] && [ -f "$(resolve_git_path "$_p_rev")" ]; then
      IN_PROGRESS_OP="revert"
    elif [ -n "$_p_bis" ] && [ -f "$(resolve_git_path "$_p_bis")" ]; then
      IN_PROGRESS_OP="bisect"
    fi

    # Status counts (work-tree only)
    _st_out=""
    if _raw="$(git -C "$TARGET_DIR" --no-optional-locks status --porcelain=v1 2>/dev/null)"; then
      _st_out="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
    fi
    if [ -n "$_st_out" ]; then
      _counts="$(printf '%s\n' "$_st_out" | awk '
        {
          xy = substr($0, 1, 2)
          x = substr(xy, 1, 1)
          y = substr(xy, 2, 1)
          if (xy == "??") { u++ }
          else if (xy == "UU" || xy == "AA" || xy == "DD" || xy == "AU" || xy == "UA" || xy == "DU" || xy == "UD") { c++ }
          else {
            if (x != " " && x != "?") s++
            if (y != " " && y != "?") m++
          }
        }
        END { printf "%d %d %d %d\n", s+0, m+0, u+0, c+0 }
      ')"
      DIRTY_STAGED="$(printf '%s' "$_counts" | awk '{print $1}')"
      DIRTY_UNSTAGED="$(printf '%s' "$_counts" | awk '{print $2}')"
      DIRTY_UNTRACKED="$(printf '%s' "$_counts" | awk '{print $3}')"
      DIRTY_CONFLICTS="$(printf '%s' "$_counts" | awk '{print $4}')"
      if [ "$((DIRTY_STAGED + DIRTY_UNSTAGED + DIRTY_UNTRACKED + DIRTY_CONFLICTS))" -gt 0 ]; then
        IS_DIRTY="true"
      fi
    fi
  fi

  # Identity inspection (with Git 2.25 fallback when --show-scope is unsupported)
  if _raw="$(git -C "$TARGET_DIR" --no-optional-locks config --get user.name 2>/dev/null)"; then
    ID_NAME="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  if _raw="$(git -C "$TARGET_DIR" --no-optional-locks config --get user.email 2>/dev/null)"; then
    ID_EMAIL="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  if [ -n "$ID_NAME" ] && [ -n "$ID_EMAIL" ]; then
    ID_CONFIGURED="true"
  fi
  _sc_n="$(detect_config_scope user.name "true")"
  _sc_e="$(detect_config_scope user.email "true")"
  if [ -n "$_sc_n" ] && [ "$_sc_n" = "$_sc_e" ]; then
    ID_SCOPE="$_sc_n"
  elif [ -n "$_sc_n" ] || [ -n "$_sc_e" ]; then
    ID_SCOPE="mixed"
  else
    ID_SCOPE="none"
  fi

  # Rescue ref count
  _rrefs=""
  if _raw="$(git -C "$TARGET_DIR" --no-optional-locks for-each-ref --format='%(refname)' refs/agyis-rescue 2>/dev/null)"; then
    _rrefs="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  if [ -n "$_rrefs" ]; then
    RESCUE_REF_COUNT="$(printf '%s\n' "$_rrefs" | wc -l | LC_ALL=C tr -d ' \t\r\n')"
  fi
  if [ "$RESCUE_REF_COUNT" -gt 20 ]; then
    add_warning "Rescue snapshot count ($RESCUE_REF_COUNT) exceeds 20; consider running: sh scripts/git-rescue.sh prune --keep 10"
  fi

  # Worktree-aware lock discovery (never auto-deletes locks)
  TMP_DIR="$(mktemp -d)"
  _now_epoch="$(date +%s)"
  _ts_60="$(epoch_to_touch_ts "$((_now_epoch - 60))")"
  _ts_300="$(epoch_to_touch_ts "$((_now_epoch - 300))")"
  TZ=UTC touch -t "$_ts_60" "$TMP_DIR/ref60" 2>/dev/null || touch "$TMP_DIR/ref60"
  TZ=UTC touch -t "$_ts_300" "$TMP_DIR/ref300" 2>/dev/null || touch "$TMP_DIR/ref300"

  _git_alive="false"
  if is_git_process_alive; then
    _git_alive="true"
  fi

  record_lock() {
    _rl_path="$1"
    _rl_kind="$2"
    _rl_age_sec="null"
    _rl_bucket="60s_to_5m"
    if [ "$_rl_kind" = "agyis_write" ] && [ -f "$_rl_path/epoch" ]; then
      _le="$(LC_ALL=C tr -d ' \t\r\n' < "$_rl_path/epoch" 2>/dev/null || printf '')"
      case "$_le" in
        ''|*[!0-9]*) _le="" ;;
      esac
      if [ -n "$_le" ]; then
        _diff="$((_now_epoch - _le))"
        if [ "$_diff" -lt 0 ]; then _diff=0; fi
        _rl_age_sec="$_diff"
        if [ "$_diff" -lt 60 ]; then
          _rl_bucket="under_60s"
        elif [ "$_diff" -gt 300 ]; then
          _rl_bucket="over_5m"
        else
          _rl_bucket="60s_to_5m"
        fi
      fi
    else
      if [ -n "$(find "$_rl_path" -prune -newer "$TMP_DIR/ref60" 2>/dev/null || printf '')" ]; then
        _rl_bucket="under_60s"
      elif [ -n "$(find "$_rl_path" -prune -newer "$TMP_DIR/ref300" 2>/dev/null || printf '')" ]; then
        _rl_bucket="60s_to_5m"
      else
        _rl_bucket="over_5m"
      fi
    fi

    _rl_class="indeterminate"
    if [ "$_rl_bucket" = "under_60s" ] || [ "$_git_alive" = "true" ]; then
      _rl_class="active"
      LOCKS_ACTIVE="$((LOCKS_ACTIVE + 1))"
    elif [ "$_rl_bucket" = "over_5m" ] && [ "$_git_alive" = "false" ]; then
      _rl_class="stale_suspected"
      LOCKS_STALE="$((LOCKS_STALE + 1))"
    fi

    LOCKS_HAS="true"
    _rl_item="$(printf '{"path":%s,"kind":%s,"age_bucket":%s,"age_seconds":%s,"git_process_alive":%s,"classification":%s}' \
      "$(json_str "$(norm_path "$_rl_path")")" \
      "$(json_str "$_rl_kind")" \
      "$(json_str "$_rl_bucket")" \
      "$_rl_age_sec" \
      "$_git_alive" \
      "$(json_str "$_rl_class")")"
    LOCKS_JSON="$(append_json_item "$LOCKS_JSON" "$_rl_item")"
  }

  _idx_raw="$(get_git_path index.lock)"
  if [ -n "$_idx_raw" ]; then
    _idx_lock="$(resolve_git_path "$_idx_raw")"
    if [ -e "$_idx_lock" ]; then record_lock "$_idx_lock" "index"; fi
  fi
  _head_raw="$(get_git_path HEAD.lock)"
  if [ -n "$_head_raw" ]; then
    _head_lock="$(resolve_git_path "$_head_raw")"
    if [ -e "$_head_lock" ]; then record_lock "$_head_lock" "head"; fi
  fi
  if [ -n "$_gcd_abs" ]; then
    if [ -e "$_gcd_abs/packed-refs.lock" ]; then record_lock "$_gcd_abs/packed-refs.lock" "packed_refs"; fi
    if [ -d "$_gcd_abs/agyis-write.lock.d" ]; then record_lock "$_gcd_abs/agyis-write.lock.d" "agyis_write"; fi
    if [ -d "$_gcd_abs/refs" ]; then
      find "$_gcd_abs/refs" -name '*.lock' 2>/dev/null | head -n 50 | LC_ALL=C tr -d '\r' > "$TMP_DIR/ref_locks.list" || true
      while IFS= read -r _rlf; do
        [ -n "$_rlf" ] || continue
        if [ -e "$_rlf" ]; then record_lock "$_rlf" "ref"; fi
      done < "$TMP_DIR/ref_locks.list"
    fi
  fi

  if [ "$LOCKS_HAS" = "true" ]; then
    add_warning "Git lockfile(s) detected (active: $LOCKS_ACTIVE, stale_suspected: $LOCKS_STALE). Never auto-delete lockfiles without Tier 2 confirmation."
  fi

  # Offline remote inspection (zero network calls)
  : > "$TMP_DIR/remotes.list"
  if git -C "$TARGET_DIR" --no-optional-locks remote >"$TMP_DIR/remotes.raw" 2>/dev/null; then
    LC_ALL=C tr -d '\r' < "$TMP_DIR/remotes.raw" > "$TMP_DIR/remotes.list"
  fi
  while IFS= read -r _rn; do
    [ -n "$_rn" ] || continue
    REMOTES_COUNT="$((REMOTES_COUNT + 1))"
    _f_raw=""
    if _raw="$(git -C "$TARGET_DIR" --no-optional-locks remote get-url "$_rn" 2>/dev/null)"; then
      _f_raw="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
    fi
    _p_raw=""
    if _raw="$(git -C "$TARGET_DIR" --no-optional-locks remote get-url --push "$_rn" 2>/dev/null)"; then
      _p_raw="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
    fi
    _f_res="$(redact_url "$_f_raw")"
    _p_res="$(redact_url "$_p_raw")"
    _f_cred="$(printf '%s' "$_f_res" | awk -F'\t' '{print $1}')"
    _f_clean="$(printf '%s' "$_f_res" | awk -F'\t' '{print $2}')"
    _p_cred="$(printf '%s' "$_p_res" | awk -F'\t' '{print $1}')"
    _p_clean="$(printf '%s' "$_p_res" | awk -F'\t' '{print $2}')"
    _r_cred="false"
    if [ "$_f_cred" = "1" ] || [ "$_p_cred" = "1" ]; then
      _r_cred="true"
      ANY_EMBEDDED_CRED="true"
    fi
    _r_prov="$(classify_provider "$_f_clean")"
    if [ -z "$PRIMARY_REMOTE" ] || [ "$_rn" = "origin" ]; then
      PRIMARY_REMOTE="$_rn"
      HOST_PROVIDER="$_r_prov"
    fi
    _r_obj="$(printf '{"name":%s,"fetch_url":%s,"push_url":%s,"host_provider":%s,"embedded_credential_detected":%s}' \
      "$(json_str "$_rn")" \
      "$(json_str "$_f_clean")" \
      "$(json_str "$_p_clean")" \
      "$(json_str "$_r_prov")" \
      "$_r_cred")"
    REMOTES_JSON="$(append_json_item "$REMOTES_JSON" "$_r_obj")"
  done < "$TMP_DIR/remotes.list"
  if [ "$ANY_EMBEDDED_CRED" = "true" ]; then
    add_warning "Embedded credential detected in remote URL (redacted in output). Strip token/password from git remote URL and use credential helper or SSH."
  fi
else
  # Still inspect global identity when outside a repo
  if _raw="$(git config --get user.name 2>/dev/null)"; then
    ID_NAME="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  if _raw="$(git config --get user.email 2>/dev/null)"; then
    ID_EMAIL="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
  fi
  if [ -n "$ID_NAME" ] && [ -n "$ID_EMAIL" ]; then
    ID_CONFIGURED="true"
  fi
  _sc_n="$(detect_config_scope user.name "false")"
  _sc_e="$(detect_config_scope user.email "false")"
  if [ -n "$_sc_n" ] && [ "$_sc_n" = "$_sc_e" ]; then
    ID_SCOPE="$_sc_n"
  elif [ -n "$_sc_n" ] || [ -n "$_sc_e" ]; then
    ID_SCOPE="mixed"
  else
    ID_SCOPE="none"
  fi
fi

# Scan root for Roblox Studio / Rojo & .gitignore (skip inside bare repos or .git metadata dirs)
ROBLOX_MODE="none"
STUDIO_LOCK_ACTIVE="false"
STUDIO_LOCK_JSON=""
GITIGNORE_PRESENT="false"
GITIGNORE_HAS_BOM="false"

if [ "$IN_GIT_REPO" = "false" ] || [ "$IN_WORK_TREE" = "true" ]; then
  SCAN_ROOT="$TARGET_DIR"
  if [ -n "$REPO_ROOT" ] && [ -d "$REPO_ROOT" ]; then
    SCAN_ROOT="$REPO_ROOT"
  fi

  if [ -f "$SCAN_ROOT/default.project.json" ]; then
    ROBLOX_MODE="rojo"
  else
    _rbxl_found="$(find "$SCAN_ROOT" -maxdepth 3 \( -path '*/.git' -o -path '*/node_modules' \) -prune -o -type f \( -name '*.rbxl' -o -name '*.rbxlx' \) -print 2>/dev/null | head -n 5 | LC_ALL=C tr -d '\r' || printf '')"
    if [ -n "$_rbxl_found" ]; then
      ROBLOX_MODE="studio_place_file"
    fi
  fi

  if [ -z "$TMP_DIR" ]; then
    TMP_DIR="$(mktemp -d)"
  fi
  find "$SCAN_ROOT" -maxdepth 4 \( -path '*/.git' -o -path '*/node_modules' \) -prune -o -type f \( -name '*.rbxl.lock' -o -name '*.rbxlx.lock' \) -print 2>/dev/null | head -n 20 | LC_ALL=C tr -d '\r' > "$TMP_DIR/slocks.list" || true
  while IFS= read -r _slf; do
    [ -n "$_slf" ] || continue
    STUDIO_LOCK_ACTIVE="true"
    STUDIO_LOCK_JSON="$(append_json_item "$STUDIO_LOCK_JSON" "$(json_str "$(norm_path "$_slf")")")"
  done < "$TMP_DIR/slocks.list"
  if [ "$STUDIO_LOCK_ACTIVE" = "true" ]; then
    add_warning "Roblox Studio lock file(s) active (*.rbxl*.lock). Close Roblox Studio before running rescue restore or branch switches."
  fi

  if [ -f "$SCAN_ROOT/.gitignore" ]; then
    GITIGNORE_PRESENT="true"
    if has_utf8_bom "$SCAN_ROOT/.gitignore"; then
      GITIGNORE_HAS_BOM="true"
      add_warning "UTF-8 BOM detected on .gitignore; line 1 ignore rules may silently fail on Windows. Run: sh scripts/git-ignore.sh apply --strip-bom"
    fi
  fi
fi

MSG="Preflight complete"
if [ "$IN_GIT_REPO" = "false" ]; then
  MSG="Preflight complete (directory is not yet a Git repository)"
elif [ "$IS_BARE" = "true" ]; then
  MSG="Preflight complete (bare Git repository; no work tree)"
elif [ "$IN_WORK_TREE" = "false" ]; then
  MSG="Preflight complete (inside .git metadata directory; no work tree)"
fi

printf '{"schema_version":"1.0","script":%s,"command":%s,"ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"git_installed":%s,"git_version":%s,"git_version_supported":%s,"git_lfs_installed":%s,"os":%s,"is_windows":%s,"cwd":%s,"cloud_sync_path":%s,"core_longpaths":%s,"in_git_repo":%s,"repo_root":%s,"git_dir":%s,"git_common_dir":%s,"is_linked_worktree":%s,"is_bare_repo":%s,"is_shallow":%s,"has_commits":%s,"branch":%s,"head_sha":%s,"head_detached":%s,"in_progress_op":%s,"dirty":{"staged":%s,"unstaged":%s,"untracked":%s,"conflicts":%s,"is_dirty":%s},"identity":{"user_name":%s,"user_email":%s,"configured":%s,"scope":%s},"locks":{"has_locks":%s,"active_count":%s,"stale_suspected_count":%s,"items":[%s]},"roblox_mode":%s,"studio_lock_active":%s,"studio_lock_files":[%s],"gitignore_present":%s,"gitignore_has_bom":%s,"rescue_ref_count":%s,"remote":{"count":%s,"primary_remote":%s,"host_provider":%s,"embedded_credential_detected":%s,"remotes":[%s],"cli":{"gh":%s,"glab":%s,"tea":%s},"credential_helper":%s,"ssh_pubkeys":[%s]},"warnings":[%s]}\n' \
  "$(json_str "$SCRIPT_NAME")" \
  "$(json_str "$CMD_NAME")" \
  "$(json_str "$MSG")" \
  "$GIT_INSTALLED" \
  "$(json_str_or_null "$GIT_VERSION")" \
  "$GIT_VERSION_SUPPORTED" \
  "$GIT_LFS_INSTALLED" \
  "$(json_str "$OS_NAME")" \
  "$IS_WIN_JSON" \
  "$(json_str "$CWD_NORM")" \
  "$(json_str_or_null "$CLOUD_SYNC")" \
  "$(json_str "$CORE_LONGPATHS")" \
  "$IN_GIT_REPO" \
  "$(json_str_or_null "$REPO_ROOT")" \
  "$(json_str_or_null "$GIT_DIR_NORM")" \
  "$(json_str_or_null "$GIT_COMMON_DIR_NORM")" \
  "$IS_LINKED_WORKTREE" \
  "$IS_BARE" \
  "$IS_SHALLOW" \
  "$HAS_COMMITS" \
  "$(json_str_or_null "$BRANCH")" \
  "$(json_str_or_null "$HEAD_SHA")" \
  "$HEAD_DETACHED" \
  "$(json_str "$IN_PROGRESS_OP")" \
  "$DIRTY_STAGED" \
  "$DIRTY_UNSTAGED" \
  "$DIRTY_UNTRACKED" \
  "$DIRTY_CONFLICTS" \
  "$IS_DIRTY" \
  "$(json_str_or_null "$ID_NAME")" \
  "$(json_str_or_null "$ID_EMAIL")" \
  "$ID_CONFIGURED" \
  "$(json_str "$ID_SCOPE")" \
  "$LOCKS_HAS" \
  "$LOCKS_ACTIVE" \
  "$LOCKS_STALE" \
  "$LOCKS_JSON" \
  "$(json_str "$ROBLOX_MODE")" \
  "$STUDIO_LOCK_ACTIVE" \
  "$STUDIO_LOCK_JSON" \
  "$GITIGNORE_PRESENT" \
  "$GITIGNORE_HAS_BOM" \
  "$RESCUE_REF_COUNT" \
  "$REMOTES_COUNT" \
  "$(json_str_or_null "$PRIMARY_REMOTE")" \
  "$(json_str "$HOST_PROVIDER")" \
  "$ANY_EMBEDDED_CRED" \
  "$REMOTES_JSON" \
  "$CLI_GH" \
  "$CLI_GLAB" \
  "$CLI_TEA" \
  "$(json_str_or_null "$CRED_HELPER")" \
  "$SSH_PUBKEYS_JSON" \
  "$WARNINGS_JSON"
