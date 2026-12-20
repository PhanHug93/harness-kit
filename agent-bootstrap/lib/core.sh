#!/usr/bin/env bash
# agent-bootstrap/lib/core.sh
# Sourced by bootstrap-multi-agent-project.sh. Generic utilities + workflow gating.
# Do not execute directly. No `set` here; inherits the entrypoint's shell options.
#
# Shared-global contract (owned by the entrypoint, sourced into one shell; every
# lib may read these): TARGET_DIR, DETECT_ROOT (the tree detection reads; the
# real project when a preview generates into staging), WORKFLOW_PRESET, DRY_RUN,
# BACKUP, FORCE, CANDIDATE_ON_CONFLICT, STAMP, LAST_WRITTEN_FILE, KEEP_PATHS
# (--keep pins, one target-relative path per line), and the detection arrays
# TECH_STACKS, MODULES, VERIFY_COMMANDS, WARNINGS.

log() {
  printf '%s\n' "$*"
}

shell_quote() {
  printf '%q' "$1"
}

# Names the read policy never accepts, at any depth (see the Python policy).
bootstrap_path_component_is_excluded() {
  case "$1" in
    .git|.tools|.idea|.next|node_modules|Pods|vendor|build|dist|out|local.properties|keystore.properties|\
    .gradle*|.env*|*.jks|*.keystore|*.pem|*.p8|*.key)
      return 0
      ;;
  esac
  return 1
}

# Walks the target without descending into policy-excluded directories (nested
# build/, project Gradle homes, node_modules, ...): nothing below them is ever
# eligible, and a large Android tree keeps 100k+ files there. docs/ is always
# walked so unsafe required configuration is still reported.
bootstrap_find_pruned() {
  local start="$1"
  shift
  find "$start" -mindepth 1 \
    \( \( -name .git -o -name .tools -o -name .idea -o -name .next -o -name node_modules -o -name Pods \
    -o -name vendor -o -name build -o -name dist -o -name out -o -name '.gradle*' -o -name '.env*' \
    -o -path '*/.agents/runtime' -o -path '*/.agents/state' -o -path '*/.agents/cache' \) \
    ! -path "$start/docs/*" \) -prune -o "$@"
}

BOOTSTRAP_POLICY_ROOT_CHECKED=""
BOOTSTRAP_POLICY_ROOT_CANONICAL=false

# Same verdict as the Python policy without a process per path: a canonical
# absolute spelling under the canonical target with no linked component
# resolves to itself, so only the excluded-component rule applies. Links,
# relative or unusual spellings and a non-canonical target use the Python
# policy.
bootstrap_path_is_within_root() {
  local path="$1"
  local rel current part i count exists=true
  local -a parts
  if [[ "$BOOTSTRAP_POLICY_ROOT_CHECKED" != "$TARGET_DIR" ]]; then
    BOOTSTRAP_POLICY_ROOT_CANONICAL=false
    if [[ -d "$TARGET_DIR" && "$(cd "$TARGET_DIR" 2>/dev/null && pwd -P)" == "$TARGET_DIR" ]]; then
      BOOTSTRAP_POLICY_ROOT_CANONICAL=true
    fi
    BOOTSTRAP_POLICY_ROOT_CHECKED="$TARGET_DIR"
  fi
  [[ "$BOOTSTRAP_POLICY_ROOT_CANONICAL" == "true" ]] || { bootstrap_path_policy_python "$path"; return; }
  case "$path" in
    "$TARGET_DIR"/*) rel="${path#"$TARGET_DIR"/}" ;;
    *) bootstrap_path_policy_python "$path"; return ;;
  esac
  case "/$rel/" in
    */../*|*/./*|*//*|*$'\n'*) bootstrap_path_policy_python "$path"; return ;;
  esac
  IFS=/ read -r -a parts <<<"$rel"
  count=${#parts[@]}
  current="$TARGET_DIR"
  for ((i = 0; i < count; i++)); do
    part="${parts[$i]}"
    bootstrap_path_component_is_excluded "$part" && return 1
    if [[ "$part" == ".agents" ]]; then
      case "${parts[$((i + 1))]:-}" in runtime|state|cache) return 1 ;; esac
    fi
    if [[ "$exists" == "true" ]]; then
      current="$current/$part"
      if [[ -L "$current" ]]; then
        bootstrap_path_policy_python "$path"
        return
      fi
      [[ -e "$current" ]] || exists=false
    fi
  done
  return 0
}

bootstrap_path_policy_python() {
  local path="$1"
  AGENT_POLICY_ROOT="$TARGET_DIR" AGENT_POLICY_PATH="$path" python3 - <<'PY'
import os
import pathlib
import sys

root = pathlib.Path(os.environ["AGENT_POLICY_ROOT"]).resolve(strict=True)
path = pathlib.Path(os.environ["AGENT_POLICY_PATH"])
if not path.is_absolute():
    path = pathlib.Path.cwd() / path
try:
    # `Path.resolve()` follows links, so it cannot be the lexical pass: an
    # excluded link such as `.git/linked-package.json -> safe/package.json`
    # would lose its excluded component before policy checks run.  Normalize
    # the absolute spelling first, then resolve the same path separately.
    lexical = pathlib.Path(os.path.abspath(os.path.normpath(os.fspath(path))))
except (OSError, RuntimeError):
    sys.exit(1)
try:
    lexical.relative_to(root)
    resolved = pathlib.Path(os.path.realpath(str(path))).resolve(strict=False)
    resolved.relative_to(root)
except (OSError, RuntimeError, ValueError):
    sys.exit(1)
parts = pathlib.PurePath(lexical.relative_to(root)).parts
resolved_parts = pathlib.PurePath(resolved.relative_to(root)).parts
excluded = {".git", ".tools", ".idea", ".next", "node_modules", "Pods", "vendor", "build", "dist", "out", "local.properties", "keystore.properties"}
def excluded_path(items):
    return any(
        part in excluded or part.startswith(".gradle") or part.startswith(".env") or
        part.endswith((".jks", ".keystore", ".pem", ".p8", ".key")) or
        (part == ".agents" and idx + 1 < len(items) and items[idx + 1] in {"runtime", "state", "cache"})
        for idx, part in enumerate(items)
    )
if excluded_path(parts) or excluded_path(resolved_parts):
    sys.exit(1)
sys.exit(0)
PY
}

bootstrap_entry_exists() {
  [[ -e "$1" || -L "$1" ]]
}

bootstrap_existing_file_is_eligible() {
  local path="$1"
  bootstrap_entry_exists "$path" || return 1
  [[ -f "$path" ]] || return 1
  bootstrap_path_is_within_root "$path" || return 1
  [[ -r "$path" ]] || return 1
}

bootstrap_existing_directory_is_eligible() {
  local path="$1"
  [[ -d "$path" ]] || return 1
  bootstrap_path_is_within_root "$path"
}

bootstrap_write_parent_is_eligible() {
  local path="$1"
  local parent
  parent="$(dirname "$path")"
  bootstrap_path_is_within_root "$parent"
}

# Printable ASCII without a backslash needs no escaping.
bootstrap_text_is_plain() {
  local LC_ALL=C
  [[ "$1" != *\\* && "$1" =~ ^[[:print:]]*$ ]]
}

bootstrap_path_diagnostic() {
  if bootstrap_text_is_plain "$1"; then
    printf '%s' "$1"
    return 0
  fi
  AGENT_DIAGNOSTIC_PATH="$1" python3 - <<'PY'
import os

value = os.environ["AGENT_DIAGNOSTIC_PATH"]
out = []
for char in value:
    code = ord(char)
    if char == "\\":
        out.append("\\\\")
    elif char == "\n":
        out.append("\\n")
    elif char == "\r":
        out.append("\\r")
    elif char == "\t":
        out.append("\\t")
    elif code < 0x20 or 0x7f <= code <= 0x9f:
        out.append(f"\\u{code:04x}")
    else:
        out.append(char)
print("".join(out), end="")
PY
}

record_generated_file() {
  local path="$1"
  local relpath="$path"
  [[ -n "${AGENT_BOOTSTRAP_WRITE_LOG:-}" ]] || return 0
  case "$path" in
    "$TARGET_DIR"/*) relpath="${path#"$TARGET_DIR"/}" ;;
  esac
  printf '%s\n' "$relpath" >> "$AGENT_BOOTSTRAP_WRITE_LOG"
}

ensure_dir() {
  local dir="$1"
  if bootstrap_entry_exists "$dir"; then
    if [[ ! -d "$dir" ]] || ! bootstrap_existing_directory_is_eligible "$dir"; then
      log "warn: refusing unsafe directory path: $(bootstrap_path_diagnostic "$dir")"
      return 1
    fi
  else
    bootstrap_write_parent_is_eligible "$dir" || {
      log "warn: refusing unsafe directory parent: $(bootstrap_path_diagnostic "$dir")"
      return 1
    }
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    log "DRY-RUN mkdir -p $dir"
    return
  fi
  mkdir -p "$dir" || {
    log "warn: could not create directory: $(bootstrap_path_diagnostic "$dir")"
    return 1
  }
}

backup_existing() {
  local path="$1"
  bootstrap_entry_exists "$path" || return 0
  [[ "$BACKUP" == "true" ]] || return 0
  if [[ -L "$path" ]]; then
    bootstrap_write_parent_is_eligible "$path" || {
      log "warn: refusing unsafe symlink backup parent: $(bootstrap_path_diagnostic "$path")"
      return 1
    }
  else
    bootstrap_existing_file_is_eligible "$path" || {
      log "warn: refusing to read unsafe backup source: $(bootstrap_path_diagnostic "$path")"
      return 1
    }
  fi
  local dir
  dir="$(dirname "$path")"
  # Calls sharing one stamp (AGENT_BOOTSTRAP_STAMP) keep the first pre-image.
  bootstrap_entry_exists "$path.bak.$STAMP" && return 0
  if [[ -w "$dir" ]] && cp -Pp "$path" "$path.bak.$STAMP" 2>/dev/null; then
    return 0
  fi
  # Read-only target dir (e.g. sandboxed .codex/.agents): back up to a writable
  # side location instead of failing the whole run.
  # Keyed by the target-relative path, so files sharing a basename under one
  # stamp each keep their own backup.
  local fallback="${AGENT_STATE_DIR:-$TARGET_DIR/.tools/agent-state}/backups" rel
  rel="$(bootstrap_relpath_for "$path")"
  case "$rel" in /* | ../* | */../*) rel="_outside/$(basename "$path")" ;; esac
  bootstrap_entry_exists "$fallback/$rel.bak.$STAMP" && return 0
  if mkdir -p "$(dirname "$fallback/$rel")" 2>/dev/null && cp -Pp "$path" "$fallback/$rel.bak.$STAMP" 2>/dev/null; then
    log "backup (fallback): $fallback/$rel.bak.$STAMP"
    return 0
  fi
  log "warn: could not back up $path (read-only); proceeding"
  return 0
}

bootstrap_relpath_for() {
  local path="$1"
  case "$path" in
    "$TARGET_DIR"/*) printf '%s\n' "${path#"$TARGET_DIR"/}" ;;
    *) printf '%s\n' "$path" ;;
  esac
}

is_bootstrap_user_owned_relpath() {
  local relpath="$1"
  case "$relpath" in
    docs/agent-configs/project-agent-context.md|\
    docs/agent-configs/project-brief.md|\
    docs/superpowers/specs/project-tech-stack.md|\
    docs/superpowers/specs/project-tech-stack.json)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

bootstrap_user_owned_file_is_unfilled() {
  local path="$1"
  local relpath
  bootstrap_existing_file_is_eligible "$path" || return 1
  relpath="$(bootstrap_relpath_for "$path")"
  case "$relpath" in
    docs/agent-configs/project-brief.md|docs/superpowers/specs/project-tech-stack.md)
      grep -Fq '<!-- UNFILLED -->' "$path"
      ;;
    docs/superpowers/specs/project-tech-stack.json)
      if command -v python3 >/dev/null 2>&1; then
        [[ "$(
          python3 - "$path" <<'PY' 2>/dev/null || true
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as handle:
        print(json.load(handle).get("status", ""))
except Exception:
    print("")
PY
        )" == "unfilled" ]]
      else
        grep -Eq '"status"[[:space:]]*:[[:space:]]*"unfilled"' "$path"
      fi
      ;;
    docs/agent-configs/project-agent-context.md)
      grep -Fq '<!-- UNFILLED -->' "$path"
      ;;
    *)
      return 1
      ;;
  esac
}

bootstrap_user_owned_file_is_filled() {
  local path="$1"
  local relpath
  [[ -f "$path" ]] || return 1
  relpath="$(bootstrap_relpath_for "$path")"
  is_bootstrap_user_owned_relpath "$relpath" || return 1
  ! bootstrap_user_owned_file_is_unfilled "$path"
}

write_user_owned_file() {
  local path="$1"
  if harness_path_is_pinned "$path"; then
    write_file "$path"
    return
  fi
  if bootstrap_entry_exists "$path" && ! bootstrap_existing_file_is_eligible "$path"; then
    if is_bootstrap_user_owned_relpath "$(bootstrap_relpath_for "$path")"; then
      log "warn: preserving unsafe user-owned file: $(bootstrap_path_diagnostic "$path")"
      harness_skip_input preserved "$path"
      # A dry-run inventories preserved files too: previews stage them.
      [[ "$DRY_RUN" != "true" ]] || record_generated_file "$path"
      return 0
    fi
  fi
  if bootstrap_existing_file_is_eligible "$path" &&
    { [[ "$FORCE" != "true" ]] || harness_path_is_link "${path%/*}"; } && bootstrap_user_owned_file_is_filled "$path"; then
    log "User-owned file preserved: $path"
    harness_skip_input preserved "$path"
    # A dry-run inventories preserved files too: previews stage them.
    [[ "$DRY_RUN" != "true" ]] || record_generated_file "$path"
    return 0
  fi
  write_file "$path"
}

write_file() {
  local path="$1"
  local final_path="$path"
  local input_tmp tmp merged_tmp baseline_rel upgrade_action plan_action
  local FORCE="$FORCE" CANDIDATE_ON_CONFLICT="$CANDIDATE_ON_CONFLICT"
  local rel="${path#"$TARGET_DIR"/}" omitted=false
  LAST_WRITTEN_FILE=""
  LAST_WRITE_ACTION=""
  if harness_path_is_pinned "$path"; then
    # A pin wins over --force: no write, candidate, baseline or journal entry.
    log "Pinned file left untouched: $path"
    harness_skip_input pinned "$path"
    [[ "$DRY_RUN" != "true" ]] || record_generated_file "$path"
    return 0
  fi
  bootstrap_write_parent_is_eligible "$path" || {
    fail "refusing write outside eligible project parent: $(bootstrap_path_diagnostic "$(dirname "$path")")"
  }
  ensure_dir "$(dirname "$path")"
  if [[ "$DRY_RUN" == "true" ]]; then
    # The write log of a dry-run is the inventory previews stage from.
    log "DRY-RUN write $final_path"
    cat >/dev/null
    LAST_WRITTEN_FILE="$final_path"
    record_generated_file "$final_path"
    return
  fi
  # A reset may replace a leaf link, never a file below a linked folder.
  # --diff alone forces scratch output, without applying the real tree's links.
  if [[ "$FORCE" == true ]] && harness_path_is_link "${path%/*}"; then
    FORCE=false
    CANDIDATE_ON_CONFLICT=true
  fi
  # Unsafe entries omitted from the staging copy are not missing files.
  if [[ -n "${AGENT_BOOTSTRAP_PLAN_LOG:-}" && "${DETECT_ROOT:-$TARGET_DIR}" != "$TARGET_DIR" ]] &&
    ! bootstrap_entry_exists "$path" && bootstrap_entry_exists "$DETECT_ROOT/$rel"; then
    omitted=true
    if [[ "${AGENT_BOOTSTRAP_PLAN_FORCED:-}" == true ]]; then
      harness_skip_input unsafe "$path"
      return 0
    fi
  fi
  input_tmp="$(mktemp)"
  merged_tmp="$input_tmp.merged"
  cat > "$input_tmp"
  harness_fill_workflow_placeholder "$input_tmp"
  baseline_rel="$(harness_baseline_relpath "$path")" || baseline_rel=""
  if bootstrap_existing_file_is_eligible "$path" && cmp -s "$input_tmp" "$path"; then
    LAST_WRITE_ACTION=unchanged
    log "Existing file up to date: $path"
    harness_plan_log unchanged "$path" "$input_tmp"
    harness_baseline_record "$baseline_rel" "$input_tmp"
    rm -f "$input_tmp"
    harness_path_is_link "$path" || LAST_WRITTEN_FILE="$path"
    record_generated_file "$path"
    return
  fi
  upgrade_action="create"
  plan_action="create"
  if bootstrap_entry_exists "$path"; then
    upgrade_action="update"
    plan_action="overwrite"
  fi
  if [[ "$omitted" == true ]] || { bootstrap_entry_exists "$path" && ! bootstrap_existing_file_is_eligible "$path" && [[ "$FORCE" != "true" ]]; }; then
    upgrade_action="candidate"
    plan_action="unsafe"
    if [[ "$CANDIDATE_ON_CONFLICT" == "true" ]]; then
      final_path="$path.generated.$STAMP"
      log "Existing unsafe file preserved: $path"
    else
      log "Skipping unsafe existing file: $path"
      rm -f "$input_tmp"
      return 0
    fi
  elif bootstrap_existing_file_is_eligible "$path" && [[ "$FORCE" != "true" ]]; then
    upgrade_action="candidate"
    if [[ "$CANDIDATE_ON_CONFLICT" == "true" ]]; then
      # mktemp: a new file only its owner can read (a merge of private settings).
      merged_tmp="$(mktemp)"
      upgrade_action="$(harness_upgrade_decision "$path" "$baseline_rel" "$input_tmp" "$merged_tmp")"
    fi
    plan_action="$upgrade_action"
    case "$upgrade_action" in
      update) log "Updated unmodified file: $path" ;;
      merge) log "Merged kit changes into local edits: $path" ;;
      kept)
        LAST_WRITE_ACTION=kept
        log "Kept local edits (kit output unchanged): $path"
        harness_plan_log kept "$path" "$input_tmp"
        rm -f "$input_tmp" "$merged_tmp"
        harness_path_is_link "$path" || LAST_WRITTEN_FILE="$path"
        record_generated_file "$path"
        return
        ;;
    esac
    if [[ "$upgrade_action" != "candidate" ]]; then
      :
    elif [[ "$CANDIDATE_ON_CONFLICT" == "true" ]]; then
      plan_action="conflict"
      final_path="$path.generated.$STAMP"
      log "Existing file preserved: $path"
    else
      log "Skipping existing file: $path"
      rm -f "$input_tmp"
      return
    fi
  fi
  if [[ "$upgrade_action" == candidate ]]; then
    if ! bootstrap_write_parent_is_eligible "$final_path" || bootstrap_entry_exists "$final_path" ||
      bootstrap_entry_exists "${DETECT_ROOT:-$TARGET_DIR}/$rel.generated.$STAMP"; then
      rm -f "$input_tmp" "$merged_tmp"
      fail "refusing unsafe or existing candidate: $(bootstrap_path_diagnostic "$final_path")"
    fi
    log "Writing candidate: $final_path"
  else
    if [[ -d "$path" ]]; then
      rm -f "$input_tmp" "$merged_tmp"
      fail "refusing directory as file destination: $(bootstrap_path_diagnostic "$path")"
    fi
    backup_existing "$path" || {
      rm -f "$input_tmp" "$merged_tmp"
      return 1
    }
  fi
  harness_plan_log "$plan_action" "$path" "$input_tmp"
  if [[ "$path" == "$TARGET_DIR"/* ]]; then
    case "$upgrade_action" in
      candidate) : ;; # Journal only after exclusive creation succeeds.
      create) harness_journal_add create "${path#"$TARGET_DIR"/}" ;;
      *) harness_journal_add "$upgrade_action" "${path#"$TARGET_DIR"/}" "$path" ;;
    esac
  fi
  # Atomic write: stage in the same dir, then rename into place so an abort
  # mid-write (e.g. --force --no-backup) cannot truncate an existing file.
  # A new file only its owner can read, beside the target: private content
  # never sits in a readable file, and the rename stays atomic.
  tmp="$(mktemp "${final_path}.tmp.XXXXXX")" || {
    rm -f "$input_tmp" "$merged_tmp"
    fail "cannot create a temporary file beside $final_path"
  }
  if [[ "$upgrade_action" == "merge" ]]; then
    cat "$merged_tmp" > "$tmp"
  else
    cat "$input_tmp" > "$tmp"
  fi
  # Keep the mode of a file being replaced (a private 0600 settings file); a
  # new file gets the usual mode. A failed chmod leaves it private.
  if [[ -f "$final_path" && ! -L "$final_path" ]]; then
    harness_copy_mode "$final_path" "$tmp"
  else
    harness_default_mode "$tmp"
  fi
  if [[ "$upgrade_action" != "candidate" ]]; then
    harness_baseline_record "$baseline_rel" "$input_tmp"
  fi
  rm -f "$input_tmp" "$merged_tmp"
  if [[ "$upgrade_action" == candidate ]]; then
    # A concurrent creator must not turn the rename into a replacement or
    # redirect it into a directory. Both paths are in the same folder.
    if ! harness_publish_candidate "$tmp" "$final_path"; then
      rm -f "$tmp"
      fail "cannot publish candidate: $(bootstrap_path_diagnostic "$final_path")"
    fi
    rm -f "$tmp"
    harness_journal_add candidate "${final_path#"$TARGET_DIR"/}"
  else
    mv "$tmp" "$final_path"
  fi
  LAST_WRITTEN_FILE="$final_path"
  LAST_WRITE_ACTION="$plan_action"
  record_generated_file "$final_path"
}

# Prefer atomic publication. On filesystems without hard links, reserve the
# name exclusively and flush the whole copy before the caller drops the temp.
harness_publish_candidate() {
  python3 -I -S - "$1" "$2" <<'PY'
import errno, os, shutil, stat, sys

src, dst = sys.argv[1:]
try:
    os.link(src, dst)
except OSError as exc:
    if exc.errno not in (errno.EPERM, errno.ENOTSUP, errno.EOPNOTSUPP, errno.EMLINK, errno.EXDEV):
        raise
    with open(src, "rb") as source:
        mode = stat.S_IMODE(os.fstat(source.fileno()).st_mode)
        fd = os.open(dst, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, mode)
        created = os.fstat(fd)
        try:
            with os.fdopen(fd, "wb") as target:
                shutil.copyfileobj(source, target)
                target.flush()
                os.fsync(fd)
        except BaseException:
            # Never remove a replacement another writer installed.
            if os.path.samestat(created, os.lstat(dst)):
                os.unlink(dst)
            raise
PY
}

write_overlay_file() {
  local path="$1" tmp_new merged
  tmp_new="$(mktemp)"
  cat > "$tmp_new"
  if bootstrap_existing_file_is_eligible "$path"; then
    merged="${tmp_new}.merged"
    if overlay_merge "$path" "$tmp_new" > "$merged" && [[ -s "$merged" ]]; then
      mv "$merged" "$tmp_new"
    else
      rm -f "$merged"
    fi
  fi
  write_file "$path" < "$tmp_new"
  rm -f "$tmp_new"
}

copy_bundle_file() {
  local source_rel="$1"
  local target_path="$2"
  local source_path="$BUNDLE_DIR/$source_rel"
  [[ -f "$source_path" ]] || {
    echo "ERROR: missing bundle file: $source_rel" >&2
    exit 1
  }
  write_file "$target_path" < "$source_path"
}

# Runtime scripts that carry the workflow preset (agent-hook.sh and
# verify-ai-deps.sh): the bundle copy is the source and says full; the line
# becomes the placeholder that write_file fills for this target's preset.
copy_bundle_preset_file() {
  local source_rel="$1"
  local target_path="$2"
  local source_path="$BUNDLE_DIR/$source_rel"
  [[ -f "$source_path" ]] || {
    echo "ERROR: missing bundle file: $source_rel" >&2
    exit 1
  }
  grep -qx 'WORKFLOW_PRESET="full"' "$source_path" || {
    echo "ERROR: bundle file has no WORKFLOW_PRESET=\"full\" line: $source_rel" >&2
    exit 1
  }
  write_file "$target_path" < <(sed 's/^WORKFLOW_PRESET="full"$/WORKFLOW_PRESET="__WORKFLOW_PRESET__"/' "$source_path")
}

make_executable() {
  local path="$1" mode
  [[ -n "$path" ]] || return 0
  if [[ "$DRY_RUN" == "true" ]]; then
    log "DRY-RUN chmod +x $path"
    return
  fi
  mode="$(harness_file_mode "$path")" || return 1
  if (( (8#$mode & 0100) == 0 )); then
    chmod +x "$path"
  fi
}

format_bullets() {
  local item
  for item in "$@"; do
    printf -- '- %s\n' "\`$item\`"
  done
}

workflow_enabled() {
  [[ "$WORKFLOW_PRESET" != "infra" && "$WORKFLOW_PRESET" != "none" ]]
}

replace_placeholder() {
  local path="$1"
  local placeholder="$2"
  local value="$3"
  local content base
  [[ "$DRY_RUN" == "true" ]] && return 0
  bootstrap_existing_file_is_eligible "$path" || {
    bootstrap_entry_exists "$path" && log "warn: refusing unsafe placeholder read: $(bootstrap_path_diagnostic "$path")"
    return 0
  }
  # Pure-bash substitution (no python3 dependency). The value is a slash-free
  # preset token (full/infra) and the placeholder has no glob metacharacters, so
  # parameter expansion is safe. Generated files carry exactly one trailing
  # newline; `cat` strips it and `printf '%s\n'` restores it byte-for-byte.
  content="$(cat "$path")"
  printf '%s\n' "${content//$placeholder/$value}" > "$path"
  case "$path" in
    *.generated.*)
      base="${path%.generated.*}"
      if bootstrap_existing_file_is_eligible "$base" && cmp -s "$path" "$base"; then
        rm -f "$path"
        LAST_WRITTEN_FILE="$base"
        log "Generated candidate matched existing file after placeholder replacement: $base"
      fi
      ;;
  esac
}

hash_text() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
  else
    echo "ERROR: missing SHA-256 tool: install sha256sum, shasum, or python3" >&2
    return 1
  fi
}

# Harness baseline: the last kit output of every generated file, kept local-only
# under .tools/ so an upgrade can tell kit changes from local edits. The content
# policy excludes .tools/, so harness state paths get their own link check.
HARNESS_BASELINE_DIR=".tools/agent-state/harness-baseline"
HARNESS_JOURNAL_KEEP=10

harness_state_path_is_safe() {
  # Pure bash: called for every generated file, so no python round trip.
  local path="$1" rel current part
  local -a parts
  case "$path" in
    "$TARGET_DIR"/*) rel="${path#"$TARGET_DIR"/}" ;;
    *) return 1 ;;
  esac
  case "/$rel/" in
    */../*|*/./*) return 1 ;;
  esac
  IFS=/ read -r -a parts <<<"$rel"
  [[ ${#parts[@]} -gt 0 ]] || return 1
  current="$TARGET_DIR"
  for part in "${parts[@]}"; do
    [[ -n "$part" ]] || continue
    current="$current/$part"
    [[ -L "$current" ]] && return 1
    [[ -e "$current" ]] || break
  done
  return 0
}

harness_baseline_relpath() {
  local path="$1" relpath
  case "$path" in
    "$TARGET_DIR"/*) relpath="${path#"$TARGET_DIR"/}" ;;
    *) return 1 ;;
  esac
  case "$relpath" in
    *.generated.*|.tools/*) return 1 ;;
  esac
  is_bootstrap_user_owned_relpath "$relpath" && return 1
  printf '%s\n' "$relpath"
}

harness_baseline_file() {
  printf '%s/%s/files/%s\n' "$TARGET_DIR" "$HARNESS_BASELINE_DIR" "$1"
}

harness_baseline_readable() {
  local file
  file="$(harness_baseline_file "$1")"
  [[ -f "$file" && ! -L "$file" ]] && harness_state_path_is_safe "$file"
}

harness_state_copy() {
  local source="$1" dest="$2"
  [[ "$DRY_RUN" == "true" ]] && return 0
  harness_state_path_is_safe "$dest" || {
    log "warn: refusing unsafe harness state path: $dest"
    return 1
  }
  mkdir -p "$(dirname "$dest")" && cp -p "$source" "$dest.tmp.$$" && mv "$dest.tmp.$$" "$dest"
}

harness_baseline_record() {
  [[ -n "$1" ]] || return 0
  harness_state_copy "$2" "$(harness_baseline_file "$1")" || true
}

harness_plan_log() {
  # action path [file]: one line per file for --upgrade-plan --json; the file
  # holding the new kit output is kept beside the log so the plan can hash it.
  local rel new
  [[ -n "${AGENT_BOOTSTRAP_PLAN_LOG:-}" ]] || return 0
  rel="${2#"$TARGET_DIR"/}"
  printf '%s\t%s\n' "$1" "$rel" >> "$AGENT_BOOTSTRAP_PLAN_LOG"
  [[ -n "${3:-}" && "$2" == "$TARGET_DIR"/* ]] || return 0
  new="$AGENT_BOOTSTRAP_PLAN_LOG.new/$rel"
  mkdir -p "${new%/*}" && cp "$3" "$new"
}

harness_skip_input() {
  # Consumes the kit output of a file generation leaves alone (preserved,
  # pinned); a plan run still logs it with that output.
  local new
  if [[ -z "${AGENT_BOOTSTRAP_PLAN_LOG:-}" ]]; then
    cat >/dev/null
    return 0
  fi
  new="$(mktemp)"
  cat > "$new"
  harness_fill_workflow_placeholder "$new"
  harness_plan_log "$1" "$2" "$new"
  rm -f "$new"
}

harness_path_is_pinned() {
  local rel
  [[ -n "${KEEP_PATHS:-}" && "$1" == "$TARGET_DIR"/* ]] || return 1
  rel="${1#"$TARGET_DIR"/}"
  [[ $'\n'"$KEEP_PATHS" == *$'\n'"$rel"$'\n'* ]]
}

harness_fill_workflow_placeholder() {
  # Resolve the preset placeholder before comparing, so an unchanged hook is up
  # to date instead of a candidate that replace_placeholder later discards.
  local file="$1" content
  grep -q '__WORKFLOW_PRESET__' "$file" 2>/dev/null || return 0
  content="$(cat "$file")"
  printf '%s\n' "${content//__WORKFLOW_PRESET__/$WORKFLOW_PRESET}" > "$file"
}

harness_json_merge() {
  # path base new merged: true when the three-way merge is clean and its
  # result parses as JSON with no key twice in one object and no list entry
  # repeated more often than on either side (a hook would run twice); $merged then holds
  # it. The merge works on lines: when both sides add the same key in
  # different places it repeats the key, and a parser would keep the last one
  # and drop the other side's value without a word.
  local path="$1" base="$2" new="$3" merged="$4"
  if ! command -v git >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
    return 1
  fi
  git merge-file -p -L local -L previous-kit -L new-kit "$path" "$base" "$new" >"$merged" 2>/dev/null || return 1
  python3 -I -S -c '
import json, sys


def once(pairs):
    keys = [key for key, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("a key is repeated")
    return dict(pairs)


def load(name):
    return json.load(open(name, encoding="utf-8"), object_pairs_hook=once)


def lists(doc, path=()):
    # Lists reached through object keys, by key path.
    if isinstance(doc, dict):
        for key, value in doc.items():
            yield from lists(value, path + (key,))
    elif isinstance(doc, list):
        yield path, doc


def at(doc, path):
    for key in path:
        if not isinstance(doc, dict) or key not in doc:
            return []
        doc = doc[key]
    return doc if isinstance(doc, list) else []


merged = load(sys.argv[1])
sides = [load(name) for name in sys.argv[2:]]
text = lambda item: json.dumps(item, sort_keys=True)
for path, items in lists(merged):
    counts = {}
    for item in items:
        counts[text(item)] = counts.get(text(item), 0) + 1
    for item, count in counts.items():
        if count > 1 and all(count > [text(x) for x in at(side, path)].count(item) for side in sides):
            raise ValueError("an entry is repeated")' "$merged" "$path" "$new" >/dev/null 2>&1
}

harness_json_struct_merge() {
  # path base new merged: a three-way merge of the parsed JSON when the line
  # merge cannot (a tool reformatted the file). An empty base stands for an
  # empty object: the kit's entries are added to a project's own file. Objects
  # merge by key; lists keep local entries, drop what the kit removed and add
  # what the kit added in its place or beside its neighbour; a value both sides changed
  # differently, a list entry the kit changed that the project changed or
  # removed, a repeated list entry or a list the kit reordered is a conflict.
  # $merged then holds the result, indented by two spaces.
  local path="$1" base="$2" new="$3" merged="$4"
  command -v python3 >/dev/null 2>&1 || return 1
  python3 -I -S - "$path" "$base" "$new" "$merged" <<'PY' 2>/dev/null
import difflib
import json
import sys

MISSING = object()


class Conflict(Exception):
    pass


def once(pairs):
    keys = [key for key, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("a key is repeated")
    return dict(pairs)


def load(path):
    with open(path, encoding="utf-8") as handle:
        return json.load(handle, object_pairs_hook=once)


def merge(base, local, new):
    if local == new:
        return local
    if local == base:
        return new
    if new == base:
        return local
    if isinstance(local, dict) and isinstance(new, dict) and (base is MISSING or isinstance(base, dict)):
        base = {} if base is MISSING else base
        out = {}
        for key in list(local) + [key for key in new if key not in local]:
            value = merge(base.get(key, MISSING), local.get(key, MISSING), new.get(key, MISSING))
            if value is not MISSING:
                out[key] = value
        return out
    if isinstance(local, list) and isinstance(new, list) and (base is MISSING or isinstance(base, list)):
        base = [] if base is MISSING else base
        if any(lst.count(item) > 1 for lst in (base, local, new) for item in lst):
            # Repeated entries leave no way to tell whose copy goes.
            raise Conflict
        if [item for item in base if item in new] != [item for item in new if item in base]:
            # The kit reordered entries.
            raise Conflict
        if any(item not in local for item in base if item not in new):
            # The kit changed an entry the project changed or removed too.
            raise Conflict
        out = list(local)
        if base and [item for item in out if item in base] != [item for item in base if item in out]:
            # The project reordered kit entries: no place for the kit's change.
            raise Conflict
        key = lambda item: json.dumps(item, sort_keys=True)
        blocks = difflib.SequenceMatcher(None, [key(i) for i in base], [key(i) for i in new], autojunk=False)
        for tag, b1, b2, n1, n2 in blocks.get_opcodes():
            if tag == "equal":
                continue
            if tag == "delete":
                for item in base[b1:b2]:
                    out.remove(item)
                continue
            if tag == "replace":
                # The kit's new entries take the place of the ones they
                # replace, which must still stand together.
                spots = [out.index(item) for item in base[b1:b2]]
                if spots != list(range(spots[0], spots[0] + len(spots))):
                    raise Conflict
                at = spots[0]
            elif not base:
                # The project's own list: the kit's entries follow it.
                at = len(out)
            elif b1 > 0 and base[b1 - 1] in out:
                at = out.index(base[b1 - 1]) + 1
            elif b1 < len(base) and base[b1] in out:
                at = out.index(base[b1])
            else:
                # Both neighbours are gone: no place to put it.
                raise Conflict
            del out[at:at + b2 - b1]
            # In the kit's order; an entry the project already has is passed
            # over, and the next one follows it.
            for item in new[n1:n2]:
                if item in out:
                    at = out.index(item) + 1
                else:
                    out.insert(at, item)
                    at += 1
        if [item for item in out if item in new] != [item for item in new if item in out]:
            # A place the project chose contradicts the kit's order.
            raise Conflict
        return out
    raise Conflict


path, base, new, merged = sys.argv[1:5]
try:
    local_doc, new_doc = load(path), load(new)
    base_doc = load(base) if base else {}
    if not all(isinstance(doc, dict) for doc in (local_doc, new_doc, base_doc)):
        raise Conflict
    result = merge(base_doc, local_doc, new_doc)
except (OSError, ValueError, RecursionError, Conflict):
    sys.exit(1)
with open(merged, "w", encoding="utf-8") as handle:
    handle.write(json.dumps(result, indent=2, ensure_ascii=False) + "\n")
PY
}

harness_default_mode() {
  # path: the mode a new file gets under the current umask.
  chmod "$(printf '%o' "$((0666 & ~$(umask)))")" "$1" 2>/dev/null || true
}

harness_file_mode() {
  # GNU stat, then BSD stat. Only return octal permission bits.
  local mode
  mode="$(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null)" || return 1
  [[ "$mode" =~ ^[0-7]{1,4}$ ]] || return 1
  printf '%s\n' "$mode"
}

harness_copy_mode() {
  local mode
  mode="$(harness_file_mode "$1")" || return 0
  chmod "$mode" "$2" 2>/dev/null || true
}

harness_settings_runs_kit() {
  # path: a hook command of this Claude settings file runs the kit's hook
  # (a permission rule that names the script does not count).
  python3 -I -S - "$1" <<'PY' 2>/dev/null
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    doc = json.load(handle)
events = doc.get("hooks") if isinstance(doc, dict) else None
commands = [hook.get("command") for groups in (events.values() if isinstance(events, dict) else [])
            if isinstance(groups, list) for group in groups if isinstance(group, dict)
            for hook in (group.get("hooks") or []) if isinstance(hook, dict)]
sys.exit(0 if any("scripts/agent-hook.sh" in str(command) for command in commands) else 1)
PY
}

# Walk only below the project root. The plan's staging copy has regular
# files in place of links, so check the same components in the project.
harness_path_is_link() {
  local rel="${2:-${1#"$TARGET_DIR"/}}" current="$TARGET_DIR" original="" part
  local -a parts
  [[ "$1" == "$TARGET_DIR"/* ]] || return 1
  if [[ "${DETECT_ROOT:-$TARGET_DIR}" != "$TARGET_DIR" &&
    ( -n "${AGENT_BOOTSTRAP_PLAN_LOG:-}" || -z "${AGENT_BOOTSTRAP_WRITE_LOG:-}" ) ]]; then
    original="$DETECT_ROOT"
  fi
  IFS=/ read -r -a parts <<<"$rel"
  for part in ${parts[@]+"${parts[@]}"}; do
    current="$current/$part"
    [[ ! -L "$current" ]] || return 0
    if [[ -n "$original" ]]; then
      original="$original/$part"
      [[ ! -L "$original" ]] || return 0
    fi
  done
  return 1
}

harness_upgrade_decision() {
  # Prints update (no local edits), kept (kit output unchanged), merge (clean
  # three-way merge in $4) or candidate (conflict, or no usable baseline).
  local path="$1" relpath="$2" new="$3" merged="$4" base
  if [[ -z "$relpath" ]] || ! harness_baseline_readable "$relpath"; then
    # A project's own Claude settings, never written by the kit: add the kit's
    # entries to it. A file with kit hooks but no baseline (an older install)
    # still gets a candidate.
    if [[ "$relpath" == ".claude/settings.json" ]] && ! harness_path_is_link "$path" "$relpath" &&
      ! harness_settings_runs_kit "$path" &&
      harness_json_struct_merge "$path" "" "$new" "$merged"; then
      printf 'merge\n'
      return 0
    fi
    printf 'candidate\n'
    return 0
  fi
  base="$(harness_baseline_file "$relpath")"
  if harness_path_is_link "$path" "$relpath"; then
    # A link is never replaced or merged (the write would cut it): a kit
    # change goes to a candidate beside it.
    # A machine lock must match the kit, even if only the local copy changed.
    if [[ "$relpath" != docs/agent-configs/agent-bootstrap.lock.json ]] && cmp -s "$new" "$base"; then
      printf 'kept\n'
    else
      printf 'candidate\n'
    fi
  elif cmp -s "$path" "$base"; then
    printf 'update\n'
  elif cmp -s "$new" "$base"; then
    # The kit output did not change: local edits are kept, JSON included.
    printf 'kept\n'
  elif [[ "$relpath" == ".claude/settings.json" ]] &&
    { harness_json_merge "$path" "$base" "$new" "$merged" ||
      harness_json_struct_merge "$path" "$base" "$new" "$merged"; }; then
    # Projects edit this file by hand (their own hooks, permissions), and
    # the kit changes it too: a clean merge that is still JSON is taken. A
    # file a tool reformatted is merged by its parsed structure.
    printf 'merge\n'
  elif [[ "$relpath" == *.json ]]; then
    # Structured (often machine-owned) files are never merged line by line:
    # an edited one with a kit change gets a candidate, as before baselines.
    printf 'candidate\n'
  elif command -v git >/dev/null 2>&1 &&
    git merge-file -p -L local -L previous-kit -L new-kit "$path" "$base" "$new" >"$merged" 2>/dev/null; then
    printf 'merge\n'
  else
    printf 'candidate\n'
  fi
}

harness_journal_dir() {
  printf '%s/%s/upgrades/%s\n' "$TARGET_DIR" "$HARNESS_BASELINE_DIR" "$STAMP"
}

harness_journal_add() {
  # action relpath [pre-image]: record one change of this run for --rollback.
  local action="$1" relpath="$2" pre="${3:-}" dir
  [[ "$DRY_RUN" == "true" ]] && return 0
  dir="$(harness_journal_dir)"
  if [[ -f "$dir/entries.tsv" ]] && grep -Fxq -- "$relpath" < <(cut -f2 "$dir/entries.tsv"); then
    return 0
  fi
  # Calls sharing one stamp share this journal: the first pre-image of a file
  # (and of its baseline) wins, so --rollback returns to the state before the
  # first call.
  if [[ -n "$pre" ]] && ! bootstrap_entry_exists "$dir/pre/$relpath"; then
    harness_state_copy "$pre" "$dir/pre/$relpath" || return 0
  fi
  if [[ "$action" != "candidate" ]] && harness_baseline_readable "$relpath" &&
    ! bootstrap_entry_exists "$dir/base-pre/$relpath"; then
    harness_state_copy "$(harness_baseline_file "$relpath")" "$dir/base-pre/$relpath" || return 0
  fi
  harness_state_path_is_safe "$dir/entries.tsv" || return 0
  mkdir -p "$dir"
  printf '%s\t%s\n' "$action" "$relpath" >> "$dir/entries.tsv"
}

harness_journal_finalize() {
  # Seal this run's journal with post-change hashes: --rollback only undoes
  # files that still match them. Older journals beyond the newest
  # HARNESS_JOURNAL_KEEP are pruned.
  local dir
  [[ "$DRY_RUN" == "true" ]] && return 0
  dir="$(harness_journal_dir)"
  [[ -f "$dir/entries.tsv" && ! -L "$dir/entries.tsv" ]] || return 0
  harness_state_path_is_safe "$dir/entries.tsv" || return 0
  python3 - "$TARGET_DIR" "$dir" "$AGENT_BOOTSTRAP_VERSION" "$WORKFLOW_PRESET" "$HARNESS_JOURNAL_KEEP" <<'PY' || return 0
import hashlib
import json
import os
import shutil
import sys

root, jdir, version, workflow, keep = sys.argv[1:6]
# One row per file: a later call under the same stamp keeps the file's first
# action (and pre-image) and only moves its post-change hash forward.
journal = os.path.join(jdir, "journal.tsv")
rows = {}
if os.path.isfile(journal):
    with open(journal, encoding="utf-8") as handle:
        for line in handle:
            if line.strip():
                action, rel, post = line.rstrip("\n").split("\t", 2)
                rows[rel] = [action, post]
with open(os.path.join(jdir, "entries.tsv"), encoding="utf-8") as handle:
    for line in handle:
        action, rel = line.rstrip("\n").split("\t", 1)
        path = os.path.join(root, rel)
        post = "-"
        if os.path.isfile(path) and not os.path.islink(path):
            with open(path, "rb") as data:
                post = hashlib.sha256(data.read()).hexdigest()
        rows.setdefault(rel, [action, post])[1] = post
with open(journal + ".tmp", "w", encoding="utf-8") as handle:
    handle.writelines(f"{action}\t{rel}\t{post}\n" for rel, (action, post) in rows.items())
os.replace(journal + ".tmp", journal)
os.remove(os.path.join(jdir, "entries.tsv"))
meta = os.path.join(jdir, "meta.json")
if not os.path.exists(meta):
    with open(meta, "w", encoding="utf-8") as handle:
        json.dump({"id": os.path.basename(jdir), "kit_version": version, "workflow_preset": workflow}, handle)
        handle.write("\n")
upgrades = os.path.dirname(jdir)
ids = sorted(name for name in os.listdir(upgrades)
             if os.path.isdir(os.path.join(upgrades, name)) and not os.path.islink(os.path.join(upgrades, name)))
for name in ids[: max(0, len(ids) - int(keep))]:
    shutil.rmtree(os.path.join(upgrades, name), ignore_errors=True)
PY
  log "Upgrade id: $STAMP (undo with --rollback $STAMP)"
}

json_escape() {
  if command -v python3 >/dev/null 2>&1; then
    JSON_ESCAPE_VALUE="$1" python3 - <<'PY'
import json
import os

print(json.dumps(os.environ.get("JSON_ESCAPE_VALUE", ""), ensure_ascii=False)[1:-1], end="")
PY
    return
  fi
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  value="${value//$'\b'/\\b}"
  value="${value//$'\f'/\\f}"
  value="${value//$'\n'/\\n}"
  value="${value//$'\r'/\\r}"
  value="${value//$'\t'/\\t}"
  printf '%s' "$value"
}

render_bundle_template() {
  local relative="$1"
  local template_path="$BUNDLE_DIR/$relative"
  [[ -f "$template_path" ]] || fail "missing bundle template: $relative"
  cat "$template_path"
}
