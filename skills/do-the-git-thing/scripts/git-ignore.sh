#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# git-ignore.sh — Multi-stack .gitignore detect, non-destructive apply (--local), audit, and explain.
# Zero external dependencies (POSIX sh + git 2.25+). Zero network calls.
set -eu

export GIT_OPTIONAL_LOCKS=0
export GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+${GIT_CONFIG_PARAMETERS} }'color.ui=never'"

SCRIPT_NAME="git-ignore"
_sd_raw="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
SCRIPT_DIR="$(printf '%s' "$_sd_raw" | LC_ALL=C tr -d '\r')"
PRESETS_DIR="$SCRIPT_DIR/../assets/gitignore-presets"
SENTINEL_START="# >>> agyis-do-the-git-thing (managed-ignore-start) >>>"
SENTINEL_END="# <<< agyis-do-the-git-thing (managed-ignore-end) <<<"

CMD_NAME=""
REPO_ARG="."
LOCAL_MODE="false"
STACKS_CSV=""
STRIP_BOM="false"
STRICT_MODE="false"
EXPLAIN_TARGET=""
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

has_utf8_bom() {
  [ -f "$1" ] || return 1
  _bh="$(od -An -tx1 -N3 "$1" 2>/dev/null | LC_ALL=C tr -d ' \t\r\n' | LC_ALL=C tr 'ABCDEF' 'abcdef')"
  [ "$_bh" = "efbbbf" ]
}

is_secret_like_path() {
  _sp_low="$(printf '%s' "$1" | LC_ALL=C tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')"
  _sp_base="$(basename -- "$_sp_low")"
  case "$_sp_base" in
    .env.example|.env.template|.env.sample|.env.dist) return 1 ;;
    .env|.env.*|*.pem|*.key|*.p12|*.pfx|*.jks|*.keystore|id_rsa|id_ed25519|id_dsa|.npmrc|.pypirc|credentials.json|*service-account*.json|*secrets*.json|*secret*.yaml|*secret*.yml)
      return 0
      ;;
  esac
  return 1
}

# Parse CLI arguments
if [ $# -eq 0 ]; then
  emit_error 1 "invalid_usage" "Usage: git-ignore.sh <detect|apply|audit|explain> [options]"
fi

case "$1" in
  detect|apply|audit|explain)
    CMD_NAME="$1"
    shift
    ;;
  -h|--help)
    printf 'Usage: sh scripts/git-ignore.sh <detect|apply|audit|explain> [--repo <path>] [--local] [--stacks <csv>] [--strip-bom] [--strict] [<path>]\n' >&2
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
    --local)
      LOCAL_MODE="true"
      ;;
    --stacks)
      shift
      [ $# -gt 0 ] || emit_error 1 "invalid_usage" "Missing value for --stacks"
      STACKS_CSV="$1"
      ;;
    --strip-bom)
      STRIP_BOM="true"
      ;;
    --strict)
      STRICT_MODE="true"
      ;;
    -h|--help)
      printf 'Usage: sh scripts/git-ignore.sh <detect|apply|audit|explain> [options]\n' >&2
      exit 0
      ;;
    -*)
      emit_error 1 "invalid_usage" "Unknown flag: $1"
      ;;
    *)
      if [ "$CMD_NAME" = "explain" ] && [ -z "$EXPLAIN_TARGET" ]; then
        EXPLAIN_TARGET="$1"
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

IN_GIT_REPO="false"
WORK_ROOT="$TARGET_DIR"
_in_wt=""
if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --is-inside-work-tree 2>/dev/null)"; then
  _in_wt="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r\n')"
fi
if [ "$_in_wt" = "true" ]; then
  _top_raw=""
  if ! _top_raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --show-toplevel 2>/dev/null)"; then
    emit_error 1 "not_a_git_repo" "Cannot resolve Git working tree root" "$TARGET_DIR"
  fi
  _top="$(printf '%s' "$_top_raw" | LC_ALL=C tr -d '\r')"
  if [ -z "$_top" ] || [ ! -d "$_top" ]; then
    emit_error 1 "not_a_git_repo" "Cannot resolve Git working tree root" "$TARGET_DIR"
  fi
  IN_GIT_REPO="true"
  WORK_ROOT="$_top"
else
  _in_gdir=""
  _is_bare=""
  if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --is-inside-git-dir 2>/dev/null)"; then
    _in_gdir="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r\n')"
  fi
  if _raw="$(git -C "$TARGET_DIR" --no-optional-locks rev-parse --is-bare-repository 2>/dev/null)"; then
    _is_bare="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r\n')"
  fi
  if [ "$_in_gdir" = "true" ] || [ "$_is_bare" = "true" ]; then
    emit_error 1 "not_a_git_repo" "Directory is a bare repository or .git metadata directory (no work tree)" "$TARGET_DIR"
  fi
fi

# Detect stacks helper (sets DETECTED_STACKS space-separated and SIGNALS_JSON)
DETECTED_STACKS=""
SIGNALS_JSON=""

add_detected_stack() {
  _ads_s="$1"
  _ads_sig="$2"
  case " $DETECTED_STACKS " in
    *" $_ads_s "*) ;;
    *) DETECTED_STACKS="${DETECTED_STACKS:+$DETECTED_STACKS }$_ads_s" ;;
  esac
  if [ -n "$_ads_sig" ]; then
    SIGNALS_JSON="$(append_json_item "$SIGNALS_JSON" "$(printf '{"stack":%s,"matched_by":%s}' "$(json_str "$_ads_s")" "$(json_str "$_ads_sig")")")"
  fi
}

run_stack_detection() {
  DETECTED_STACKS="base-secrets"
  SIGNALS_JSON=""
  # node-web
  for _f in package.json pnpm-lock.yaml yarn.lock bun.lock bun.lockb tsconfig.json vite.config.ts vite.config.js next.config.js next.config.mjs next.config.ts index.html; do
    if [ -f "$WORK_ROOT/$_f" ]; then
      add_detected_stack "node-web" "$_f"
      break
    fi
  done
  # python
  _py_hit=""
  for _f in pyproject.toml requirements.txt requirements-dev.txt setup.py Pipfile poetry.lock uv.lock; do
    if [ -f "$WORK_ROOT/$_f" ]; then
      _py_hit="$_f"
      break
    fi
  done
  if [ -z "$_py_hit" ]; then
    _py_any="$(find "$WORK_ROOT" -maxdepth 2 \( -path '*/.git' -o -path '*/node_modules' -o -path '*/.venv' \) -prune -o -type f -name '*.py' -print 2>/dev/null | head -n 1 | LC_ALL=C tr -d '\r' || printf '')"
    if [ -n "$_py_any" ]; then
      _py_hit="$(basename -- "$_py_any")"
    fi
  fi
  if [ -n "$_py_hit" ]; then
    add_detected_stack "python" "$_py_hit"
  fi
  # rust
  for _f in Cargo.toml Cargo.lock; do
    if [ -f "$WORK_ROOT/$_f" ]; then
      add_detected_stack "rust" "$_f"
      break
    fi
  done
  # go-java-dotnet
  _gjd_hit=""
  for _f in go.mod pom.xml build.gradle build.gradle.kts; do
    if [ -f "$WORK_ROOT/$_f" ]; then
      _gjd_hit="$_f"
      break
    fi
  done
  if [ -z "$_gjd_hit" ]; then
    _dn_any="$(find "$WORK_ROOT" -maxdepth 2 \( -path '*/.git' -o -path '*/node_modules' \) -prune -o -type f \( -name '*.csproj' -o -name '*.sln' -o -name '*.fsproj' \) -print 2>/dev/null | head -n 1 | LC_ALL=C tr -d '\r' || printf '')"
    if [ -n "$_dn_any" ]; then
      _gjd_hit="$(basename -- "$_dn_any")"
    fi
  fi
  if [ -n "$_gjd_hit" ]; then
    add_detected_stack "go-java-dotnet" "$_gjd_hit"
  fi
  # gamedev-roblox-unity-godot
  _gd_hit=""
  for _f in default.project.json project.godot ProjectSettings/ProjectVersion.txt; do
    if [ -f "$WORK_ROOT/$_f" ]; then
      _gd_hit="$_f"
      break
    fi
  done
  if [ -z "$_gd_hit" ]; then
    _rb_any="$(find "$WORK_ROOT" -maxdepth 3 \( -path '*/.git' -o -path '*/node_modules' \) -prune -o -type f \( -name '*.rbxl' -o -name '*.rbxlx' -o -name '*.rbxl.lock' -o -name '*.rbxlx.lock' \) -print 2>/dev/null | head -n 1 | LC_ALL=C tr -d '\r' || printf '')"
    if [ -n "$_rb_any" ]; then
      _gd_hit="$(basename -- "$_rb_any")"
    fi
  fi
  if [ -n "$_gd_hit" ]; then
    add_detected_stack "gamedev-roblox-unity-godot" "$_gd_hit"
  fi
}

preset_file_for_stack() {
  case "$1" in
    base-secrets|node-web|python|rust|go-java-dotnet|gamedev-roblox-unity-godot)
      printf '%s/%s.gitignore' "$PRESETS_DIR" "$1"
      ;;
    *)
      printf ''
      ;;
  esac
}

# Collect active non-comment non-empty rules from a file into stdout (LF, BOM stripped)
extract_rules_from_file() {
  if [ ! -f "$1" ]; then
    return 0
  fi
  # Strip optional UTF-8 BOM from first line if present, strip CR, drop blank/comment lines
  if has_utf8_bom "$1"; then
    tail -c +4 "$1"
  else
    cat "$1"
  fi | LC_ALL=C tr -d '\r' | awk '
    {
      if ($0 == "" || $0 ~ /^[[:space:]]*#/) next
      print $0
    }
  '
}

TMP_DIR="$(mktemp -d)"

# ========================
# SUBCOMMAND: detect
# ========================
if [ "$CMD_NAME" = "detect" ]; then
  run_stack_detection
  TARGET_FILE="$WORK_ROOT/.gitignore"
  GI_EXISTS="false"
  BOM_DET="false"
  if [ -f "$TARGET_FILE" ]; then
    GI_EXISTS="true"
    if has_utf8_bom "$TARGET_FILE"; then
      BOM_DET="true"
      add_warning "UTF-8 BOM detected on .gitignore; run 'git-ignore.sh apply --strip-bom' so line 1 rules work reliably on Windows."
    fi
  fi

  extract_rules_from_file "$TARGET_FILE" > "$TMP_DIR/existing_rules"
  : > "$TMP_DIR/candidate_rules"
  STACKS_JSON=""
  STACK_NUM=0
  printf '%s\n' "$DETECTED_STACKS" | LC_ALL=C tr ' ' '\n' > "$TMP_DIR/stacks.list"
  while IFS= read -r _st; do
    [ -n "$_st" ] || continue
    STACK_NUM="$((STACK_NUM + 1))"
    STACKS_JSON="$(append_json_item "$STACKS_JSON" "$(json_str "$_st")")"
    _pf="$(preset_file_for_stack "$_st")"
    if [ -n "$_pf" ] && [ -f "$_pf" ]; then
      extract_rules_from_file "$_pf" >> "$TMP_DIR/candidate_rules"
    fi
  done < "$TMP_DIR/stacks.list"

  MISSING_CNT="$(awk '
    NR == FNR { have[$0] = 1; next }
    !seen[$0]++ { if (!($0 in have)) miss++ }
    END { print miss + 0 }
  ' "$TMP_DIR/existing_rules" "$TMP_DIR/candidate_rules")"
  printf '{"schema_version":"1.0","script":%s,"command":"detect","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"target_file":%s,"gitignore_exists":%s,"bom_detected":%s,"detected_stacks":[%s],"signals":[%s],"missing_rule_count":%s,"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "Detected $STACK_NUM stack preset(s)")" \
    "$(json_str "$(norm_path "$TARGET_FILE")")" \
    "$GI_EXISTS" \
    "$BOM_DET" \
    "$STACKS_JSON" \
    "$SIGNALS_JSON" \
    "$MISSING_CNT" \
    "$WARNINGS_JSON"
  exit 0
fi

# ========================
# SUBCOMMAND: apply
# ========================
if [ "$CMD_NAME" = "apply" ]; then
  APPLY_MODE="repo"
  TARGET_FILE="$WORK_ROOT/.gitignore"
  if [ "$LOCAL_MODE" = "true" ]; then
    [ "$IN_GIT_REPO" = "true" ] || emit_error 1 "not_a_git_repo" "--local requires an initialized Git repository"
    APPLY_MODE="local"
    _ex_raw=""
    if ! _ex_raw="$(git -C "$WORK_ROOT" --no-optional-locks rev-parse --git-path info/exclude 2>/dev/null)"; then
      emit_error 1 "runtime_error" "Cannot resolve Git info/exclude path" "$WORK_ROOT"
    fi
    _ex_rel="$(printf '%s' "$_ex_raw" | LC_ALL=C tr -d '\r')"
    [ -n "$_ex_rel" ] || emit_error 1 "runtime_error" "Empty Git info/exclude path" "$WORK_ROOT"
    case "$_ex_rel" in
      /*|[A-Za-z]:/*|[A-Za-z]:\\*) TARGET_FILE="$_ex_rel" ;;
      *) TARGET_FILE="$WORK_ROOT/$_ex_rel" ;;
    esac
    if ! mkdir -p "$(dirname -- "$TARGET_FILE")" 2>"$TMP_DIR/mk_err"; then
      _merr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/mk_err" 2>/dev/null || printf '')"
      case "$_merr" in
        *"Permission denied"*)
          if is_windows_env; then
            emit_error 1 "win_file_handle_locked" "Failed to create info directory for local exclude (Permission denied)" "$(norm_path "$TARGET_FILE")"
          fi
          ;;
      esac
      emit_error 1 "runtime_error" "Failed to create info directory for local exclude: $_merr" "$(norm_path "$TARGET_FILE")"
    fi
  fi

  # Determine stacks to apply
  SELECTED_STACKS=""
  if [ -n "$STACKS_CSV" ]; then
    printf '%s\n' "$STACKS_CSV" | LC_ALL=C tr ',' '\n' > "$TMP_DIR/sel_csv.list"
    while IFS= read -r _tok; do
      _clean_tok="$(printf '%s' "$_tok" | LC_ALL=C tr -d ' \t\r\n')"
      [ -n "$_clean_tok" ] || continue
      _pf="$(preset_file_for_stack "$_clean_tok")"
      if [ -z "$_pf" ] || [ ! -f "$_pf" ]; then
        emit_error 1 "invalid_usage" "Unknown stack preset: $_clean_tok"
      fi
      case " $SELECTED_STACKS " in
        *" $_clean_tok "*) ;;
        *) SELECTED_STACKS="${SELECTED_STACKS:+$SELECTED_STACKS }$_clean_tok" ;;
      esac
    done < "$TMP_DIR/sel_csv.list"
  else
    if [ "$LOCAL_MODE" = "true" ]; then
      SELECTED_STACKS="base-secrets"
    else
      run_stack_detection
      SELECTED_STACKS="$DETECTED_STACKS"
    fi
  fi

  CREATED="false"
  BOM_DET="false"
  BOM_STRIPPED="false"
  if [ ! -f "$TARGET_FILE" ]; then
    CREATED="true"
    : > "$TMP_DIR/clean_existing"
  else
    if has_utf8_bom "$TARGET_FILE"; then
      BOM_DET="true"
      BOM_STRIPPED="true"
      tail -c +4 "$TARGET_FILE" | LC_ALL=C tr -d '\r' > "$TMP_DIR/clean_existing"
      if [ "$STRIP_BOM" = "false" ]; then
        add_warning "Stripped UTF-8 BOM from existing ignore file so line 1 rules function properly on Windows."
      fi
    else
      LC_ALL=C tr -d '\r' < "$TARGET_FILE" > "$TMP_DIR/clean_existing"
    fi
  fi

  # Separate user custom lines (outside managed sentinels) ONLY when every SENTINEL_START has a subsequent SENTINEL_END.
  # If an orphan SENTINEL_START is found without a closing SENTINEL_END, preserve all existing lines untouched and warn.
  _sent_rc=0
  awk -v s="$SENTINEL_START" -v e="$SENTINEL_END" '
    { lines[NR] = $0 }
    END {
      in_b = 0
      unmatched = 0
      for (i = 1; i <= NR; i++) {
        if (lines[i] == s) {
          if (in_b) unmatched = 1
          in_b = 1
        } else if (lines[i] == e) {
          if (in_b) in_b = 0
        }
      }
      if (in_b) unmatched = 1
      if (unmatched) exit 2
      in_b = 0
      for (i = 1; i <= NR; i++) {
        if (lines[i] == s) { in_b = 1; continue }
        if (lines[i] == e && in_b) { in_b = 0; continue }
        if (!in_b) print lines[i]
      }
    }
  ' "$TMP_DIR/clean_existing" > "$TMP_DIR/user_lines" || _sent_rc=$?
  if [ "$_sent_rc" -eq 2 ]; then
    cp "$TMP_DIR/clean_existing" "$TMP_DIR/user_lines"
    add_warning "Orphan managed-ignore start sentinel found without matching end sentinel; preserved all existing lines untouched."
  elif [ "$_sent_rc" -ne 0 ]; then
    emit_error 1 "runtime_error" "Failed to parse existing ignore file sentinels" "$(norm_path "$TARGET_FILE")"
  fi

  # Collect active rules already defined in user custom lines
  awk '
    {
      if ($0 == "" || $0 ~ /^[[:space:]]*#/) next
      print $0
    }
  ' "$TMP_DIR/user_lines" > "$TMP_DIR/user_rules"

  # Build deduplicated managed block (never omit '!' negation rules because of user_rules so managed block stays self-consistent)
  : > "$TMP_DIR/managed_rules"
  : > "$TMP_DIR/managed_block"
  printf '%s\n' "$SENTINEL_START" >> "$TMP_DIR/managed_block"
  printf '# Managed by do-the-git-thing (stacks: %s)\n' "$SELECTED_STACKS" >> "$TMP_DIR/managed_block"

  APPLIED_JSON=""
  RULES_ADDED=0
  RULES_DEDUP=0

  printf '%s\n' "$SELECTED_STACKS" | LC_ALL=C tr ' ' '\n' > "$TMP_DIR/apply_stacks.list"
  while IFS= read -r _st; do
    [ -n "$_st" ] || continue
    APPLIED_JSON="$(append_json_item "$APPLIED_JSON" "$(json_str "$_st")")"
    _pf="$(preset_file_for_stack "$_st")"
    extract_rules_from_file "$_pf" > "$TMP_DIR/stack_rules"
    _section_header_written="false"
    while IFS= read -r _rule; do
      [ -n "$_rule" ] || continue
      _is_neg="false"
      case "$_rule" in
        !*) _is_neg="true" ;;
      esac
      if grep -Fx -- "$_rule" "$TMP_DIR/managed_rules" >/dev/null 2>&1; then
        RULES_DEDUP="$((RULES_DEDUP + 1))"
      elif [ "$_is_neg" = "false" ] && grep -Fx -- "$_rule" "$TMP_DIR/user_rules" >/dev/null 2>&1; then
        RULES_DEDUP="$((RULES_DEDUP + 1))"
      else
        if [ "$_section_header_written" = "false" ]; then
          printf '# --- %s ---\n' "$_st" >> "$TMP_DIR/managed_block"
          _section_header_written="true"
        fi
        printf '%s\n' "$_rule" >> "$TMP_DIR/managed_block"
        printf '%s\n' "$_rule" >> "$TMP_DIR/managed_rules"
        RULES_ADDED="$((RULES_ADDED + 1))"
      fi
    done < "$TMP_DIR/stack_rules"
  done < "$TMP_DIR/apply_stacks.list"
  printf '%s\n' "$SENTINEL_END" >> "$TMP_DIR/managed_block"

  # Assemble final BOM-free UTF-8 LF file: managed block FIRST + blank separator + user custom lines SECOND
  # so user rules and user negations (!.env.example, !dist/vendor.js, !*.log) always outrank managed defaults.
  cat "$TMP_DIR/managed_block" > "$TMP_DIR/final_out"
  if [ -s "$TMP_DIR/user_lines" ]; then
    awk '
      { lines[NR] = $0 }
      END {
        first = 1
        while (first <= NR && lines[first] == "") first++
        last = NR
        while (last >= first && lines[last] == "") last--
        for (i = first; i <= last; i++) print lines[i]
      }
    ' "$TMP_DIR/user_lines" > "$TMP_DIR/user_trimmed"
    if [ -s "$TMP_DIR/user_trimmed" ]; then
      printf '\n' >> "$TMP_DIR/final_out"
      cat "$TMP_DIR/user_trimmed" >> "$TMP_DIR/final_out"
    fi
  fi

  # Write atomically / detect Windows open-handle lock failure
  if ! cp "$TMP_DIR/final_out" "$TARGET_FILE" 2>"$TMP_DIR/cp_err"; then
    _cerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/cp_err" 2>/dev/null || printf '')"
    case "$_cerr" in
      *"Device or resource busy"*|*"The process cannot access the file"*|*"Text file busy"*)
        emit_error 1 "win_file_handle_locked" "Cannot write ignore file (file locked by open handle)" "$(norm_path "$TARGET_FILE")"
        ;;
      *"Permission denied"*)
        if is_windows_env; then
          emit_error 1 "win_file_handle_locked" "Cannot write ignore file (Windows file handle locked: Permission denied)" "$(norm_path "$TARGET_FILE")"
        else
          emit_error 1 "runtime_error" "Failed to write ignore file: $_cerr" "$(norm_path "$TARGET_FILE")"
        fi
        ;;
      *)
        emit_error 1 "runtime_error" "Failed to write ignore file: $_cerr" "$(norm_path "$TARGET_FILE")"
        ;;
    esac
  fi

  printf '{"schema_version":"1.0","script":%s,"command":"apply","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"mode":%s,"target_file":%s,"applied_stacks":[%s],"rules_added":%s,"rules_deduplicated":%s,"bom_detected":%s,"bom_stripped":%s,"created":%s,"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "Applied ignore rules to $(basename -- "$TARGET_FILE")")" \
    "$(json_str "$APPLY_MODE")" \
    "$(json_str "$(norm_path "$TARGET_FILE")")" \
    "$APPLIED_JSON" \
    "$RULES_ADDED" \
    "$RULES_DEDUP" \
    "$BOM_DET" \
    "$BOM_STRIPPED" \
    "$CREATED" \
    "$WARNINGS_JSON"
  exit 0
fi

# ========================
# SUBCOMMAND: audit
# ========================
if [ "$CMD_NAME" = "audit" ]; then
  [ "$IN_GIT_REPO" = "true" ] || emit_error 1 "not_a_git_repo" "audit requires an initialized Git repository"
  TARGET_FILE="$WORK_ROOT/.gitignore"
  GI_EXISTS="false"
  BOM_DET="false"
  if [ -f "$TARGET_FILE" ]; then
    GI_EXISTS="true"
    if has_utf8_bom "$TARGET_FILE"; then
      BOM_DET="true"
      add_warning "UTF-8 BOM detected on .gitignore; run 'sh scripts/git-ignore.sh apply --strip-bom' to fix line-1 rule breakage on Windows."
    fi
  else
    add_warning "No .gitignore file found at repository root."
  fi

  HAS_COMMITS="false"
  if git -C "$WORK_ROOT" --no-optional-locks rev-parse --verify HEAD >/dev/null 2>&1; then
    HAS_COMMITS="true"
  fi

  TRACKED_IGN_CNT=0
  TRACKED_SEC_CNT=0
  ROTATION_REQ="false"
  FIRST_OFFENDING=""
  TRACKED_JSON=""

  if ! git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false ls-files -ci --exclude-standard >"$TMP_DIR/audit_tracked.raw" 2>"$TMP_DIR/git.err"; then
    _gerr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/git.err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "Failed to list tracked ignored files: $_gerr"
  fi
  LC_ALL=C tr -d '\r' < "$TMP_DIR/audit_tracked.raw" > "$TMP_DIR/audit_tracked.list"
  while IFS= read -r _tf; do
    [ -n "$_tf" ] || continue
    TRACKED_IGN_CNT="$((TRACKED_IGN_CNT + 1))"
    _is_sec="false"
    if is_secret_like_path "$_tf"; then
      _is_sec="true"
      TRACKED_SEC_CNT="$((TRACKED_SEC_CNT + 1))"
      if [ -z "$FIRST_OFFENDING" ]; then
        FIRST_OFFENDING="$_tf"
      fi
    fi
    _in_hist="false"
    _latest_sha=""
    _rot="false"
    if [ "$HAS_COMMITS" = "true" ]; then
      if _raw="$(git -C "$WORK_ROOT" --no-optional-locks log -n 1 --format=%H -- "$_tf" 2>/dev/null)"; then
        _latest_sha="$(printf '%s' "$_raw" | LC_ALL=C tr -d '\r')"
      fi
      if [ -n "$_latest_sha" ]; then
        _in_hist="true"
      fi
    fi
    if [ "$_is_sec" = "true" ] && [ "$_in_hist" = "true" ]; then
      _rot="true"
      ROTATION_REQ="true"
      add_warning "Secret file $_tf already exists in commit history ($_latest_sha); untrack with 'git rm --cached' and rotate exposed credentials immediately."
    fi
    _rem="git rm --cached -- \"$_tf\""
    _item="$(printf '{"path":%s,"is_secret_like":%s,"in_commit_history":%s,"latest_commit_sha":%s,"rotation_required":%s,"remediation":%s}' \
      "$(json_str "$_tf")" \
      "$_is_sec" \
      "$_in_hist" \
      "$(json_str_or_null "$_latest_sha")" \
      "$_rot" \
      "$(json_str "$_rem")")"
    TRACKED_JSON="$(append_json_item "$TRACKED_JSON" "$_item")"
  done < "$TMP_DIR/audit_tracked.list"

  OK_VAL="true"
  EXIT_VAL=0
  ERR_VAL=""
  MSG_VAL="Ignore audit passed"

  if [ "$TRACKED_SEC_CNT" -gt 0 ]; then
    OK_VAL="false"
    EXIT_VAL=2
    ERR_VAL="tracked_ignored_secrets"
    MSG_VAL="Found $TRACKED_SEC_CNT tracked ignored secret file(s)"
  elif [ "$BOM_DET" = "true" ]; then
    OK_VAL="false"
    EXIT_VAL=2
    ERR_VAL="gitignore_bom_detected"
    FIRST_OFFENDING=".gitignore"
    MSG_VAL="UTF-8 BOM detected on .gitignore"
  elif [ "$STRICT_MODE" = "true" ] && [ "$TRACKED_IGN_CNT" -gt 0 ]; then
    OK_VAL="false"
    EXIT_VAL=2
    ERR_VAL="tracked_ignored_files"
    MSG_VAL="Found $TRACKED_IGN_CNT tracked ignored file(s) under --strict"
  elif [ "$TRACKED_IGN_CNT" -gt 0 ]; then
    add_warning "Found $TRACKED_IGN_CNT tracked non-secret file(s) matching .gitignore; review and run 'git rm --cached' if unintended."
    MSG_VAL="Ignore audit passed with $TRACKED_IGN_CNT tracked non-secret warning(s)"
  fi

  printf '{"schema_version":"1.0","script":%s,"command":"audit","ok":%s,"exit_code":%s,"error_code":%s,"offending_path":%s,"message":%s,"gitignore_exists":%s,"bom_detected":%s,"tracked_ignored_count":%s,"tracked_ignored_secrets_count":%s,"rotation_required":%s,"tracked_ignored":[%s],"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$OK_VAL" \
    "$EXIT_VAL" \
    "$(json_str_or_null "$ERR_VAL")" \
    "$(json_str_or_null "$FIRST_OFFENDING")" \
    "$(json_str "$MSG_VAL")" \
    "$GI_EXISTS" \
    "$BOM_DET" \
    "$TRACKED_IGN_CNT" \
    "$TRACKED_SEC_CNT" \
    "$ROTATION_REQ" \
    "$TRACKED_JSON" \
    "$WARNINGS_JSON"
  exit "$EXIT_VAL"
fi

# ========================
# SUBCOMMAND: explain
# ========================
if [ "$CMD_NAME" = "explain" ]; then
  [ "$IN_GIT_REPO" = "true" ] || emit_error 1 "not_a_git_repo" "explain requires an initialized Git repository"
  [ -n "$EXPLAIN_TARGET" ] || emit_error 1 "invalid_usage" "explain requires a <target-path> argument"

  TRACKED="false"
  if git -C "$WORK_ROOT" --no-optional-locks ls-files --error-unmatch -- "$EXPLAIN_TARGET" >/dev/null 2>&1; then
    TRACKED="true"
  fi

  IGNORED="false"
  SRC=""
  LINE_NUM="null"
  PAT=""
  IS_NEG="false"
  MSG_VAL="Path is not matched by any ignore rule"

  _ci_rc=0
  _ci_raw=""
  _ci_raw="$(git -C "$WORK_ROOT" --no-optional-locks -c core.quotepath=false check-ignore -v --no-index --non-matching -- "$EXPLAIN_TARGET" 2>"$TMP_DIR/ci.err")" || _ci_rc=$?
  if [ "$_ci_rc" -gt 1 ]; then
    _cierr="$(LC_ALL=C tr -d '\r' < "$TMP_DIR/ci.err" 2>/dev/null || printf '')"
    emit_error 1 "runtime_error" "git check-ignore failed: $_cierr" "$EXPLAIN_TARGET"
  fi
  _ci_out="$(printf '%s' "$_ci_raw" | LC_ALL=C tr -d '\r')"
  if [ -n "$_ci_out" ]; then
    # Format: <source>:<linenum>:<pattern>\t<pathname> (Windows drive-letter aware: C:/...)
    _meta="$(printf '%s\n' "$_ci_out" | awk -F'\t' 'NR==1 {print $1}')"
    if [ "$_meta" != "::" ] && [ -n "$_meta" ]; then
      _us="$(printf '\037')"
      _parsed="$(printf '%s\n' "$_meta" | LC_ALL=C awk '
        NR == 1 {
          m = $0
          start = 1
          if (m ~ /^[A-Za-z]:/) {
            start = 3
          }
          rest = substr(m, start)
          c1 = index(rest, ":")
          if (c1 == 0) exit
          src = substr(m, 1, start - 1 + c1 - 1)
          after1 = substr(rest, c1 + 1)
          c2 = index(after1, ":")
          if (c2 == 0) exit
          ln = substr(after1, 1, c2 - 1)
          pat = substr(after1, c2 + 1)
          printf "%s\037%s\037%s\n", src, ln, pat
        }
      ')"
      if [ -n "$_parsed" ]; then
        SRC="$(printf '%s' "$_parsed" | LC_ALL=C awk -F"$_us" '{print $1}')"
        LINE_NUM="$(printf '%s' "$_parsed" | LC_ALL=C awk -F"$_us" '{print $2}')"
        PAT="$(printf '%s' "$_parsed" | LC_ALL=C awk -F"$_us" '{print $3}')"
        case "$PAT" in
          !*)
            IS_NEG="true"
            IGNORED="false"
            if [ "$TRACKED" = "true" ]; then
              MSG_VAL="Path is explicitly un-ignored by negation rule at $SRC:$LINE_NUM (and is currently tracked in Git index)"
            else
              MSG_VAL="Path is explicitly un-ignored by negation rule at $SRC:$LINE_NUM"
            fi
            ;;
          *)
            IGNORED="true"
            if [ "$TRACKED" = "true" ]; then
              MSG_VAL="Path matches ignore rule at $SRC:$LINE_NUM, but tracked:true shadows the ignore rule (untrack with 'git rm --cached')"
            else
              MSG_VAL="Path is ignored by $SRC:$LINE_NUM"
            fi
            ;;
        esac
        case "$LINE_NUM" in
          ''|*[!0-9]*) LINE_NUM="null" ;;
        esac
      fi
    fi
  fi

  printf '{"schema_version":"1.0","script":%s,"command":"explain","ok":true,"exit_code":0,"error_code":null,"offending_path":null,"message":%s,"path":%s,"ignored":%s,"tracked":%s,"source":%s,"line":%s,"pattern":%s,"is_negated":%s,"warnings":[%s]}\n' \
    "$(json_str "$SCRIPT_NAME")" \
    "$(json_str "$MSG_VAL")" \
    "$(json_str "$EXPLAIN_TARGET")" \
    "$IGNORED" \
    "$TRACKED" \
    "$(json_str_or_null "$SRC")" \
    "$LINE_NUM" \
    "$(json_str_or_null "$PAT")" \
    "$IS_NEG" \
    "$WARNINGS_JSON"
  exit 0
fi
