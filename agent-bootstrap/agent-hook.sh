#!/usr/bin/env bash
# AGENT_BOOTSTRAP_GENERATED
set -euo pipefail

WORKFLOW_PRESET="full"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
DETECTOR="$SCRIPT_DIR/detect-agent-tech-stack.sh"
LOCK_FILE="$PROJECT_ROOT/docs/agent-configs/agent-bootstrap.lock.json"
CODEX_HELPER="$PROJECT_ROOT/.codex/codex-mode.sh"
VERIFY_AI_DEPS="$PROJECT_ROOT/scripts/verify-ai-deps.sh"
AGENT_GUARD="$SCRIPT_DIR/agent-guard.sh"

NO_SCAN_PATHS=(
  ".claude/worktrees/"
  ".tools/"
  ".gradle/"
  ".gradle-ci/"
  ".gradle-ci-real/"
  ".gradle-codex/"
  ".gradle-local/"
  ".codex/environments/"
  ".superpowers/brainstorm/"
  ".cursor/rules-local/"
  ".gemini/"
  ".windsurf/"
  ".openclaude/"
  ".agents/runtime/"
  ".agents/state/"
  ".agents/cache/"
  "build/"
  "*/build/"
  "*/out/"
)

LOCAL_ONLY_PATHS=(
  "AGENTS.local.md"
  "CLAUDE.local.md"
  "GEMINI.local.md"
  "*.local.agents.md"
  "*.local.claude.md"
  "*.local.gemini.md"
  "docs/agent-configs/*.local.md"
  ".claude/settings.local.json"
  ".claude/*/settings.local.json"
  ".claude/worktrees/"
  ".codex-mode-lock"
  ".codex/.setup-codex-project.state"
  ".codex/.setup-codex-project.bootstrap"
  ".codex/environments/"
  ".codex/config.toml.bak.*"
  ".tools/"
  ".cursor/rules-local/"
  ".cursor/**/*.local.mdc"
  ".gemini/"
  ".windsurf/"
  ".openclaude/"
  ".openclaude-profile.json"
  ".superpowers/brainstorm/"
  ".agents/runtime/"
  ".agents/state/"
  ".agents/cache/"
)

SENSITIVE_LOCAL_PATHS=(
  "local.properties"
  "*/local.properties"
  "keystore.properties"
  "*/keystore.properties"
  ".env"
  ".env.*"
  "*/.env"
  "*/.env.*"
  "*.jks"
  "*.keystore"
  "*.pem"
  "*.p8"
  "*.key"
)

fail() {
  echo "agent-hook: ERROR: $*" >&2
  exit 1
}

required_file() {
  [[ -f "$1" ]] || fail "missing required file: ${1#"$PROJECT_ROOT"/}"
}

required_executable() {
  [[ -x "$1" ]] || fail "missing executable file: ${1#"$PROJECT_ROOT"/}"
}

hash_text() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  elif command -v python3 >/dev/null 2>&1; then
    python3 -I -S -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
  else
    echo "ERROR: missing SHA-256 tool: install sha256sum, shasum, or python3" >&2
    return 1
  fi
}

lock_value() {
  local key="$1"
  command -v python3 >/dev/null 2>&1 || fail "python3 is required to read bootstrap lock"
  python3 -I -S - "$LOCK_FILE" "$key" <<'PY' 2>/dev/null || true
import json
import sys

path, wanted = sys.argv[1], sys.argv[2]
try:
    with open(path, "r", encoding="utf-8") as handle:
        document = json.load(handle)
except Exception:
    sys.exit(0)


def walk(value):
    if isinstance(value, dict):
        if wanted in value:
            found = value[wanted]
            if isinstance(found, str):
                print(found)
                return True
            if isinstance(found, bool):
                print("true" if found else "false")
                return True
            if isinstance(found, (int, float)):
                print(found)
                return True
        for child in value.values():
            if walk(child):
                return True
    elif isinstance(value, list):
        for child in value:
            if walk(child):
                return True
    return False


walk(document)
PY
}

verify_detector_lock() {
  local on_drift="${1:-fail}"
  required_file "$LOCK_FILE"
  local expected actual summary
  expected="$(lock_value detector_summary_sha256)"
  [[ -n "$expected" ]] || fail "missing detector_summary_sha256 in ${LOCK_FILE#"$PROJECT_ROOT"/}"
  summary="$("$DETECTOR" --summary)"
  actual="$(printf '%s' "$summary" | hash_text)"
  if [[ "$actual" != "$expected" ]]; then
    if [[ "$on_drift" == "warn" ]]; then
      echo "agent-hook: warn: detector summary drifted from lock. Re-run bootstrap/lock refresh intentionally before launching agents. expected=$expected actual=$actual" >&2
      return 0
    fi
    fail "detector summary drifted from lock. Re-run bootstrap/lock refresh intentionally before launching agents. expected=$expected actual=$actual"
  fi
}

is_tracked() {
  local pathspec="$1"
  local tracked_path
  if command -v git >/dev/null 2>&1 &&
    git -C "$PROJECT_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    while IFS= read -r tracked_path; do
      [[ -n "$tracked_path" ]] || continue
      if [[ -e "$PROJECT_ROOT/$tracked_path" ]]; then
        return 0
      fi
    done < <(git -C "$PROJECT_ROOT" ls-files -- "$pathspec")
  fi
  return 1
}

print_no_scan_paths() {
  printf '%s\n' \
    "${NO_SCAN_PATHS[@]}" \
    "${LOCAL_ONLY_PATHS[@]}" \
    "${SENSITIVE_LOCAL_PATHS[@]}" |
    awk '!seen[$0]++'
}

guard_local_state() {
  local relative tracked_path found=false
  command -v git >/dev/null 2>&1 || return 0
  git -C "$PROJECT_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  # One ls-files for every pattern. Only a hit (rare) is mapped back to the
  # pattern that names it, one pattern at a time, for the same message.
  while IFS= read -r tracked_path; do
    if [[ -n "$tracked_path" && -e "$PROJECT_ROOT/$tracked_path" ]]; then
      found=true
      break
    fi
  done < <(git -C "$PROJECT_ROOT" ls-files -- "${LOCAL_ONLY_PATHS[@]}")
  [[ "$found" == "true" ]] || return 0
  for relative in "${LOCAL_ONLY_PATHS[@]}"; do
    if is_tracked "$relative"; then
      fail "local-only agent state is tracked: $relative"
    fi
  done
}

# One python3 run parses the Claude hook input and, when no envelope exists
# yet, mints it from host-provided data (session_id, CLAUDE_PROJECT_DIR). It
# never derives the envelope from the current directory or overwrites one.
read -r -d '' READ_HOOK_PY <<'PY' || true
import base64
import json
import os
import re
import sys

# Stdin, not the environment: a large Write would not fit in one variable,
# python would not start, and the edit would skip the guard.
try:
    payload = json.loads(sys.stdin.buffer.read().decode("utf-8", "surrogateescape") or "{}")
except Exception:
    payload = None
tool_name = file_path = session = context = ""
if isinstance(payload, dict):
    name = payload.get("tool_name") or payload.get("tool")
    tool_input = payload.get("tool_input") or payload.get("input") or {}
    if not isinstance(tool_input, dict):
        tool_input = {}
    path = tool_input.get("file_path") or tool_input.get("notebook_path") or tool_input.get("path") or ""
    tool_name = name if isinstance(name, str) else ""
    file_path = path if isinstance(path, str) else ""
    root = os.environ.get("CLAUDE_PROJECT_DIR", "")
    sid = payload.get("session_id")
    if (os.environ.get("HOOK_MINT") == "true" and isinstance(sid, str)
            and re.fullmatch(r"[A-Za-z0-9._:-]+", sid) and os.path.isabs(root) and os.path.isdir(root)):
        envelope = dict(original_workspace=root, target_repository=root, target_source="user", session_id=sid)
        session = sid
        context = "base64:" + base64.b64encode(json.dumps(envelope, ensure_ascii=False).encode("utf-8")).decode("ascii")
for field in (tool_name, file_path, session, context):
    try:
        data = field.encode("utf-8", "surrogateescape")
    except UnicodeEncodeError:
        # A lone surrogate ("\ud800") from the JSON: keep the path, do not crash.
        data = field.encode("utf-8", "surrogatepass")
    sys.stdout.buffer.write(data.replace(b"\0", b"\\0") + b"\0")
PY

CODEX_PATCH_MAX_PATHS=100
read -r -d '' READ_CODEX_PATCH_PY <<'PY' || true
import json
import os
import sys

# Stdin, not the environment: a large patch would not fit in one variable
# (Linux caps each at 128 KiB) and the guard would be skipped.
try:
    payload = json.loads(sys.stdin.buffer.read().decode("utf-8", "surrogateescape") or "{}")
except Exception:
    payload = None
out = sys.stdout.buffer


def done():
    # An empty record ends a successful read; paths are never empty.
    out.write(b"\0")
    sys.exit(0)


if not isinstance(payload, dict):
    print("agent-hook: warn: Codex hook input is not JSON; skipping the edit guard", file=sys.stderr)
    done()
tool_name = payload.get("tool_name")
if tool_name not in ("apply_patch", "Edit", "Write"):
    done()
tool_input = payload.get("tool_input")
if not isinstance(tool_input, dict):
    tool_input = {}
command = tool_input.get("command")
if isinstance(command, list):
    command = "\n".join(part for part in command if isinstance(part, str))
cwd = payload.get("cwd")
seen = set()


def emit(path):
    # Repeats count once; a NUL would end the record and hide later paths.
    path = path.replace("\0", "\\0")
    variants = [path]
    if path == "~" or path.startswith("~/"):
        # Codex may expand "~"; check both readings.
        variants.append(os.path.expanduser(path))
    for value in variants:
        if not os.path.isabs(value) and isinstance(cwd, str) and os.path.isabs(cwd):
            value = os.path.join(cwd, value)
        if value and value not in seen:
            seen.add(value)
            out.write(value.encode("utf-8", "surrogateescape") + b"\0")


if not isinstance(command, str):
    path = tool_input.get("file_path") or tool_input.get("path")
    if tool_name != "apply_patch" and isinstance(path, str) and path:
        emit(path)
        done()
    print("agent-hook: warn: %s input has no command or file_path; skipping the edit guard" % tool_name,
          file=sys.stderr)
    done()
# Codex splits on "\n" and trims Unicode whitespace around a header line, so
# "  *** Delete File: CLAUDE.md\u00a0" deletes CLAUDE.md. Trim the same set (Rust
# char::is_whitespace) and take every header-like line, also an indented one
# Codex reads as context: checking a path too many only blocks more.
space = "\t\n\x0b\x0c\r \x85\xa0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000"
markers = ("*** Add File: ", "*** Update File: ", "*** Delete File: ", "*** Move to: ")
for line in command.split("\n"):
    line = line.strip(space)
    marker = next((m for m in markers if line.startswith(m)), None)
    if marker is None:
        continue
    emit(line[len(marker):])
done()
PY

read_claude_hook_input() {
  local input="$1" mint=false session="" context=""
  CLAUDE_ANCHOR_MINTED=false
  HOOK_TOOL_NAME=""
  HOOK_EDIT_PATH=""
  command -v python3 >/dev/null 2>&1 || return 0
  if [[ -z "${AGENT_WORKSPACE_CONTEXT:-}" && -z "${AGENT_HOST_SESSION_ID:-}" && -n "${CLAUDE_PROJECT_DIR:-}" ]]; then
    mint=true
  fi
  exec 3< <(printf '%s' "$input" | HOOK_MINT="$mint" python3 -I -S -c "$READ_HOOK_PY" 2>/dev/null || true)
  IFS= read -r -d '' HOOK_TOOL_NAME <&3 || true
  IFS= read -r -d '' HOOK_EDIT_PATH <&3 || true
  IFS= read -r -d '' session <&3 || true
  IFS= read -r -d '' context <&3 || true
  exec 3<&-
  if [[ -n "$session" && -n "$context" ]]; then
    AGENT_HOST_SESSION_ID="$session"
    AGENT_WORKSPACE_CONTEXT="$context"
    export AGENT_HOST_SESSION_ID AGENT_WORKSPACE_CONTEXT
    CLAUDE_ANCHOR_MINTED=true
  fi
}

guard_claude_edit_tool() {
  local edit_path="$1" ask_reason="${2:-}" rc=0 classification=""
  if [[ -z "$edit_path" ]]; then
    # Claude Code only blocks on exit 2.
    echo "agent-hook: ERROR: edit blocked: the Claude hook input has no tool_input.file_path or notebook_path" >&2
    exit 2
  fi
  if [[ -n "${AGENT_GUARD_EDIT_ACK:-}" ]]; then
    classification="$(AGENT_GUARD_HOST=claude "$AGENT_GUARD" pre-edit --strict --use-ack-log --workspace-checked --ack "$AGENT_GUARD_EDIT_ACK" "$edit_path")" || rc=$?
  else
    classification="$(AGENT_GUARD_HOST=claude "$AGENT_GUARD" pre-edit --strict --use-ack-log --workspace-checked "$edit_path")" || rc=$?
  fi
  # Stdout must be pure JSON when the hook asks the user; otherwise keep the
  # classification on stdout (debug log only), so denials stay two stderr lines.
  if [[ -z "$ask_reason" && "$rc" -ne 5 && -n "$classification" ]]; then
    printf '%s\n' "$classification"
  fi
  case "$rc" in
    0) return 0 ;;
    3) exit 2 ;;
    4) return 0 ;; # outside the project: Claude Code's permissions decide
    5)
      # Agent instructions outside the project: always the user's call.
      EDIT_ASK_REASON="$edit_path holds agent instructions or config outside this project; confirm this write with the user (prompt-injection guard)"
      return 0
      ;;
    *)
      # Claude Code only blocks on exit 2; any other guard refusal (outside the
      # project root, missing context, a policy error) must block the edit too.
      echo "agent-hook: ERROR: edit blocked: agent-guard pre-edit exited $rc" >&2
      exit 2
      ;;
  esac
}

claude_anchor_env() {
  read_claude_hook_input "$1"
}

workspace_ask_reason() {
  # Print a reason only when Claude Code should ask the user: a cross-repository
  # mismatch. Worktree mismatches and unattested sessions stay advisory.
  local report
  report="$("$AGENT_GUARD" workspace-check 2>/dev/null)" && return 0
  REPORT="$report" python3 -I -S - <<'PY' 2>/dev/null || true
import json
import os

try:
    doc = json.loads(os.environ.get("REPORT", "").strip().splitlines()[-1])
except Exception:
    raise SystemExit(0)
if doc.get("status") == "mismatch" and doc.get("mismatch_kind") == "repository":
    print("Workspace-repository guard: " + str(doc.get("reason")) + "; context="
          + json.dumps(doc.get("context"), ensure_ascii=False)
          + "; confirm the target repository with the user before writing.")
PY
}

claude_ask() {
  ASK_REASON="$1" python3 -I -S - <<'PY'
import json
import os

# ASCII escapes: a path that is not valid UTF-8 must not crash the ask (exit 1
# would let the write through).
print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "ask",
                                         "permissionDecisionReason": os.environ["ASK_REASON"]}}))
PY
}

hook_input_field() {
  # Print a string or boolean field of the Claude hook JSON; empty otherwise.
  command -v python3 >/dev/null 2>&1 || return 0
  HOOK_INPUT="$1" python3 -I -S - "$2" <<'PY' 2>/dev/null || true
import json
import os
import sys

try:
    value = json.loads(os.environ.get("HOOK_INPUT", "") or "{}").get(sys.argv[1])
except Exception:
    value = None
if isinstance(value, bool):
    print("true" if value else "false")
elif isinstance(value, str):
    print(value)
PY
}

# Same order as agent_resolve_state_dir in scripts/agent-guard.sh, so session
# snapshots live next to the guard's reports: $AGENT_STATE_DIR, .agents/state,
# then a per-project dir under TMPDIR. Sets HOOK_STATE_DIR.
hook_state_dir_usable() {
  local d="$1" parent
  if [[ -d "$d" ]]; then
    [[ -w "$d" ]]
    return
  fi
  parent="$(dirname "$d")"
  while [[ ! -d "$parent" && "$parent" != "/" && "$parent" != "." ]]; do
    parent="$(dirname "$parent")"
  done
  [[ -w "$parent" ]]
}

resolve_hook_state_dir() {
  local candidate
  HOOK_STATE_DIR=""
  for candidate in \
    "${AGENT_STATE_DIR:-}" \
    "$PROJECT_ROOT/.agents/state" \
    "${TMPDIR:-/tmp}/agent-bootstrap-state/$(printf '%s' "$PROJECT_ROOT" | cksum | tr -d ' \t')"; do
    [[ -n "$candidate" ]] || continue
    if hook_state_dir_usable "$candidate"; then
      HOOK_STATE_DIR="$candidate"
      return 0
    fi
  done
  return 1
}

# Sets SESSION_SNAPSHOT, SESSION_TAG (first 12 hex of sha256(session_id), which
# names this session's close-out report and error log) and HOOK_STATE_DIR; fails
# for ids that are not ^[A-Za-z0-9._-]+$ or when no state dir is usable.
set_session_snapshot() {
  local session="$1" pattern='^[A-Za-z0-9._-]+$' tag_pattern='^[0-9a-f]{12}$'
  SESSION_SNAPSHOT=""
  SESSION_TAG=""
  [[ "$session" =~ $pattern ]] || return 1
  resolve_hook_state_dir || return 1
  SESSION_TAG="$(printf '%s' "$session" | hash_text 2>/dev/null)" || return 1
  SESSION_TAG="${SESSION_TAG:0:12}"
  [[ "$SESSION_TAG" =~ $tag_pattern ]] || return 1
  SESSION_SNAPSHOT="$HOOK_STATE_DIR/sessions/$session.snapshot"
}

change_map() {
  # change_map write|same <snapshot>: the change map starts with "HEAD\t<commit
  # or none>" (so a commit counts as a change), then one sorted line per path
  # that `git status` reports (untracked included, ignored and the hook state
  # dir excluded) as "<path>\t<sha256|deleted|unreadable>"; backslash, tab, CR
  # and newline in paths are escaped. The digest covers the content and the
  # executable bit (a link: its target; a submodule or nested repository: its
  # HEAD and status). `write` replaces the snapshot atomically; `same` exits 0
  # only when the snapshot equals the current map, stopping at the first
  # difference (1 differs, 2 map unavailable).
  python3 -I -S - "$PROJECT_ROOT" "$1" "$2" "$HOOK_STATE_DIR" <<'PY'
import hashlib
import os
import stat
import subprocess
import sys

root, mode, snapshot, state_dir = (os.fsencode(sys.argv[1]), sys.argv[2], sys.argv[3],
                                   os.fsencode(sys.argv[4]))


def git(args, cwd):
    return subprocess.run(["git", "--no-optional-locks", "-C", cwd] + args, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, check=True, timeout=120).stdout


try:
    top = os.path.realpath(git(["rev-parse", "--show-toplevel"], root).rstrip(b"\n"))
    raw = git(["status", "--porcelain=v1", "-z", "--untracked-files=all"], root)
except Exception:
    sys.exit(2)
try:
    head = git(["rev-parse", "--verify", "-q", "HEAD"], root).strip() or b"none"
except Exception:
    head = b"none"
# Paths under the hook state dir (AGENT_STATE_DIR inside the tree) never count.
skip = os.path.relpath(os.path.realpath(state_dir), top) if state_dir else b".."
skip = None if skip == b"." or skip.startswith(b"..") else skip + b"/"
fields = raw.split(b"\0")
paths = set()
index = 0
while index < len(fields):
    entry = fields[index]
    index += 1
    if len(entry) < 4:
        continue
    found = [entry[3:]]
    if b"R" in entry[:2] or b"C" in entry[:2]:
        # Rename/copy: the source path follows as its own field.
        if index < len(fields) and fields[index]:
            found.append(fields[index])
        index += 1
    paths.update(p for p in found if not (skip and (p + b"/").startswith(skip)))


def digest(rel):
    path = os.path.join(top, rel.rstrip(b"/"))
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        return b"deleted"
    except OSError:
        return b"unreadable"
    sha = hashlib.sha256()
    try:
        if stat.S_ISLNK(info.st_mode):
            sha.update(b"link\0" + os.readlink(path))
        elif stat.S_ISDIR(info.st_mode):
            sha.update(b"repo\0")
            # Only a directory with its own .git (a submodule or nested repo)
            # is probed; a plain directory must not hash the parent's status.
            if os.path.lexists(os.path.join(path, b".git")):
                for args in (["rev-parse", "HEAD"], ["status", "--porcelain", "-z"]):
                    try:
                        sha.update(git(args, path) + b"\0")
                    except Exception:
                        sha.update(b"?\0")
            else:
                sha.update(b"dir\0")
        else:
            sha.update(b"file\0x\0" if info.st_mode & 0o111 else b"file\0-\0")
            with open(path, "rb") as handle:
                for chunk in iter(lambda: handle.read(1 << 20), b""):
                    sha.update(chunk)
    except OSError:
        return b"unreadable"
    return sha.hexdigest().encode()


def escape(rel):
    return (rel.replace(b"\\", b"\\\\").replace(b"\t", b"\\t")
            .replace(b"\r", b"\\r").replace(b"\n", b"\\n"))


if os.path.basename(snapshot).startswith("run-"):
    # The decision and scope can change while the coordinator is waiting.
    task = os.fsencode(os.environ.get("AGENT_VERIFY_TASK", ""))
    if not task or not task.replace(b"-", b"").isalnum():
        sys.exit(2)
    packet = os.path.join(root, b".agents", b"tasks", task)
    if os.path.realpath(packet) != packet:
        sys.exit(2)
    for name in (b"task.md", b"user-decision.md"):
        source = os.path.join(packet, name)
        if os.path.islink(source):
            sys.exit(2)
        paths.add(os.path.relpath(source, top))
    # Verification configuration can be local-only and invisible to git status.
    for rel in (b"docs/superpowers/specs/project-tech-stack.json", b"docs/agent-configs/context-policy.json",
                b"docs/agent-configs/agent-bootstrap.lock.json", b"scripts/agent-guard.sh",
                b"scripts/agent-resources.py", b"scripts/detect-agent-tech-stack.sh"):
        paths.add(os.path.relpath(os.path.join(root, rel), top))
rows = sorted((escape(p), p) for p in paths)
if os.path.basename(snapshot).startswith("run-"):
    head += b":" + hashlib.sha256(os.fsencode(os.environ.get("AGENT_VERIFY_ENVIRONMENT", ""))).hexdigest().encode()
header = b"HEAD\t" + head + b"\n"
if mode == "same":
    try:
        with open(snapshot, "rb") as handle:
            lines = handle.read().split(b"\n")
    except OSError:
        sys.exit(1)
    if lines[0] + b"\n" != header or lines[-1] != b"" or len(lines) - 2 != len(rows):
        sys.exit(1)
    saved = {}
    for line in lines[1:-1]:
        name, sep, value = line.rpartition(b"\t")
        if not sep:
            sys.exit(1)
        saved[name] = value
    if set(saved) != set(name for name, _ in rows):
        sys.exit(1)
    for name, path in rows:
        if digest(path) != saved[name]:
            sys.exit(1)
    sys.exit(0)
content = header + b"".join(name + b"\t" + digest(path) + b"\n" for name, path in rows)
os.makedirs(os.path.dirname(snapshot), exist_ok=True)
temp = "{}.tmp.{}".format(snapshot, os.getpid())
try:
    with open(temp, "wb") as handle:
        handle.write(content)
    os.replace(temp, snapshot)
finally:
    if os.path.lexists(temp):
        os.unlink(temp)
PY
}

write_session_snapshot() {
  # Record which paths are already changed when the session starts, so the Stop
  # hook verifies only this session's changes. An existing snapshot is kept:
  # SessionStart also fires on resume and compact for the same session id.
  local session snapshot
  command -v python3 >/dev/null 2>&1 || {
    echo "agent-hook: warn: python3 is unavailable; no session snapshot, close-out will be skipped" >&2
    return 0
  }
  session="$(hook_input_field "$1" session_id)"
  if ! set_session_snapshot "$session"; then
    echo "agent-hook: warn: no usable session_id or state dir; no session snapshot, close-out will be skipped" >&2
    return 0
  fi
  snapshot="$SESSION_SNAPSHOT"
  [[ ! -f "$snapshot" ]] || return 0
  # Snapshots and close-out reports/logs of finished sessions are pruned after 30 days.
  find "$HOOK_STATE_DIR/sessions" -type f \( -name '*.snapshot' -o -name '*.snapshot.tmp.*' \) \
    -mtime +30 -exec rm -f {} + 2>/dev/null || true
  find "$HOOK_STATE_DIR" -maxdepth 1 -type f \( -name 'closeout-*-verify.json' -o -name 'closeout-*.err' \) \
    -mtime +30 -exec rm -f {} + 2>/dev/null || true
  change_map write "$snapshot" ||
    echo "agent-hook: warn: could not record the session snapshot; close-out will be skipped" >&2
  return 0
}

session_instructions() {
  local host="$1" hint=""
  echo "Follow AGENTS.md. Work in this session. Never start another model automatically."
  [[ "$WORKFLOW_PRESET" == full ]] || return 0
  echo "For a packet, verify the live seat and host before acting. Reuse current evidence, never a verdict."
  if [[ ! -f "$PROJECT_ROOT/docs/agent-configs/agent-mode-contracts.md" ||
        ! -f "$PROJECT_ROOT/docs/agent-configs/agent-handoff-schema.md" ]]; then
    echo "STOP before packet work. Restore missing seat contracts and handoff schema."
    return 0
  fi
  if [[ "$host" == codex ]]; then
    echo "If sandbox rules block a packet write, report the handoff as blocked. Do not retry or widen permissions."
  fi
  if hint="$("$SCRIPT_DIR/agent-seats.sh" session --host "$host" 2>/dev/null)"; then
    printf '%s\n' "$hint"
  else
    echo "STOP before packet work. The seat check is unavailable."
  fi
}

# SessionStart: clear a turn left active by a conversation that ended without
# Stop or Interrupt, so its first prompt is not paused. Never blocks.
reset_turn() {
  [[ "$WORKFLOW_PRESET" == full && "$2" == *'"hook_event_name"'* && -d "$PROJECT_ROOT/.agents/state/turns" ]] || return 0
  # A warning (a damaged turn record) stays on stderr; the start never fails.
  printf '%s' "$2" | python3 -I -S "$SCRIPT_DIR/agent-tier.py" context "$1" >/dev/null || true
}

codex_session_start() {
  # A launcher supplies the chosen seat, packet and preflight already.
  [[ "${CODEX_HARNESS_SESSION:-}" != 1 ]] || return 0
  local context input
  if [[ ! -t 0 ]]; then
    # Read the payload even when Codex already set CODEX_THREAD_ID: a resume
    # must still end the turn a crash left open.
    input="$(cat || true)"
    if [[ -z "${CODEX_THREAD_ID:-}" ]]; then
      CODEX_THREAD_ID="$(hook_input_field "$input" session_id)"
      export CODEX_THREAD_ID
    fi
  fi
  reset_turn codex "${input:-}"
  # Run the launcher's checks in a separate process so a failed requirement
  # becomes a stop instruction instead of terminating the startup hook.
  if "$SCRIPT_DIR/agent-hook.sh" codex-preflight direct >/dev/null 2>&1; then
    context="$(session_instructions codex)"
  else
    context="Follow AGENTS.md. STOP before work. Check the workspace and run scripts/agent-hook.sh codex-preflight direct."
  fi
  CONTEXT="$context" python3 -I -S - <<'PY'
import json
import os

print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart",
                                         "additionalContext": os.environ["CONTEXT"]}}))
PY
}

claude_session_start() {
  # SessionStart hook: anchor the session, persist the envelope for later Bash
  # tool commands through CLAUDE_ENV_FILE, report the status to Claude, then
  # record the session's change snapshot for close-out (after the JSON, so the
  # report is not held behind hashing). Never blocks the session.
  local input="" report context
  if [[ ! -t 0 ]]; then
    input="$(cat || true)"
  fi
  claude_anchor_env "$input"
  reset_turn claude "$input"
  if [[ "$CLAUDE_ANCHOR_MINTED" == "true" && -n "${CLAUDE_ENV_FILE:-}" ]]; then
    printf 'export AGENT_HOST_SESSION_ID=%s\nexport AGENT_WORKSPACE_CONTEXT=%s\n' \
      "$AGENT_HOST_SESSION_ID" "$AGENT_WORKSPACE_CONTEXT" >>"$CLAUDE_ENV_FILE" 2>/dev/null || true
  fi
  report="$("$AGENT_GUARD" workspace-check 2>/dev/null || true)"
  # Bash calls no longer refresh the context pack; refresh it once per session.
  if "$AGENT_GUARD" preflight >/dev/null 2>&1; then
    context="$(session_instructions claude)"
  else
    context="Follow AGENTS.md. STOP before work. Check the workspace and run scripts/agent-guard.sh preflight."
  fi
  REPORT="$report" CONTEXT="$context" python3 -I -S - <<'PY' 2>/dev/null || true
import json
import os

try:
    doc = json.loads(os.environ.get("REPORT", "").strip().splitlines()[-1])
except Exception:
    doc = {"status": "unknown"}
status = str(doc.get("status", "unknown"))
line = "Workspace-repository guard (advisory): " + status
if status == "verified":
    line += "; target " + str(doc.get("target_repository"))
elif status == "mismatch":
    line += " (" + str(doc.get("mismatch_kind")) + "): " + str(doc.get("reason")) \
        + "; confirm the target repository with the user before writing"
if status != "mismatch":
    line += "\n" + os.environ["CONTEXT"]
print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": line}},
                 ensure_ascii=False), flush=True)
PY
  write_session_snapshot "$input" || true
  exit 0
}

# Separate exact Agent/Task matcher. Never persist permission or trust a
# packet, prompt or previous decision. A broken hook must not start work.
claude_delegate() {
  local reason
  if ! reason="$(python3 -I -S -c '
import hashlib, json, pathlib, sys
request = json.load(sys.stdin)
sid = request.get("session_id")
if sid:
    key = "claude-" + hashlib.sha256(sid.encode()).hexdigest()
    for path in pathlib.Path(sys.argv[1]).glob("*/tier.json"):
        if path.is_symlink() or path.parent.is_symlink():
            sys.exit(1)
        tier = json.loads(path.read_text(encoding="utf-8"))
        if tier.get("status") == "open" and tier.get("mode") == "orchestrator" and tier.get("coordinator") == key:
            sys.exit(1)
tool = request.get("tool_input")
if (request.get("tool_name") not in ("Agent", "Task")
        or request.get("permission_mode") not in ("default", "acceptEdits", "plan", "auto")
        or "agent_id" in request or not isinstance(tool, dict)
        or tool.get("run_in_background", False) is not False or "resume" in tool):
    sys.exit(1)
description = tool.get("description")
if not isinstance(description, str) or not description.strip():
    sys.exit(1)
print("".join(c for c in description if c.isprintable()).strip()[:160])
' "$PROJECT_ROOT/.agents/tasks" 2>/dev/null)" || [[ -z "$reason" ]]; then
    echo "Delegation blocked. Provide a manual handoff. Do not retry through another host." >&2
    exit 2
  fi
  claude_ask "Confirm this single foreground agent. Check the scope in the tool input. Proposed task: $reason" || exit 2
}

claude_pretool() {
  required_executable "$DETECTOR"
  # Internal errors must not lock all edits: without python3 or the guard the
  # policy cannot be evaluated, so warn and allow.
  if ! command -v "${AGENT_HOOK_PYTHON:-python3}" >/dev/null 2>&1 || [[ ! -x "$AGENT_GUARD" ]]; then
    echo "agent-hook: warn: python3 or scripts/agent-guard.sh is unavailable; skipping the edit guard" >&2
    exit 0
  fi
  local hook_input="" ask_reason="" preflight_rc=0
  if [[ ! -t 0 ]]; then
    hook_input="$(cat || true)"
  fi
  read_claude_hook_input "$hook_input"
  if [[ -z "$hook_input" ]]; then
    # A manual run without hook input checks everything once, as before.
    "$AGENT_GUARD" preflight >/dev/null || preflight_rc=$?
    [[ "$preflight_rc" -eq 0 ]] || exit "$preflight_rc"
    ask_reason="$(workspace_ask_reason)"
    verify_detector_lock warn
    [[ -z "$ask_reason" ]] || claude_ask "$ask_reason"
    exit 0
  fi
  # One workspace check per tool call. Edit, Write, MultiEdit and NotebookEdit
  # go through the guard, whose pre-edit also refreshes the context pack. A
  # Bash call skips preflight and the detector check: neither could block it
  # (Claude Code blocks only on exit 2), and session start, pre-final and the
  # Codex preflight still run them.
  ask_reason="$(workspace_ask_reason)"
  EDIT_ASK_REASON=""
  case "$HOOK_TOOL_NAME" in
    Edit|Write|MultiEdit|NotebookEdit) guard_claude_edit_tool "$HOOK_EDIT_PATH" "$ask_reason" ;;
  esac
  [[ -z "$EDIT_ASK_REASON" ]] || ask_reason="${ask_reason:+$ask_reason; }$EDIT_ASK_REASON"
  [[ -z "$ask_reason" ]] || claude_ask "$ask_reason"
  exit 0
}

codex_preflight() {
  local check_only=false
  if [[ "${1:-}" == "--check-only" ]]; then
    check_only=true
    shift
  fi
  if [[ "$check_only" != "true" ]]; then
    # The launcher includes a mismatch warning in its prompt. Direct sessions
    # have no launcher prompt and must surface this before packet hints.
    "$AGENT_GUARD" workspace-check >/dev/null || [[ "${1:-}" != direct ]] || return 1
  fi
  local mode="${1:-unknown}"
  local flow="${2:-unknown}"
  required_file "$PROJECT_ROOT/AGENTS.md"
  required_file "$PROJECT_ROOT/CLAUDE.md"
  required_file "$PROJECT_ROOT/docs/agent-configs/project-agent-context.md"
  if [[ "$WORKFLOW_PRESET" != "infra" && "$WORKFLOW_PRESET" != "none" ]]; then
    required_file "$PROJECT_ROOT/docs/agent-configs/agent-mode-contracts.md"
    required_file "$PROJECT_ROOT/docs/agent-configs/agent-handoff-schema.md"
    required_file "$PROJECT_ROOT/.codex/config.toml"
  fi
  required_executable "$DETECTOR"
  required_executable "$AGENT_GUARD"
  guard_local_state
  if [[ "$check_only" == "true" ]]; then
    "$AGENT_GUARD" check >/dev/null
  else
    "$AGENT_GUARD" preflight >/dev/null
  fi
  verify_detector_lock
  echo "agent-hook: codex preflight ok (mode=$mode flow=$flow)" >&2
}

codex_pretool() {
  # Codex PreToolUse hook (.codex/hooks.json): every file an apply_patch adds,
  # updates, deletes or moves goes through pre-edit, as a Claude Edit does.
  # Exit 2 blocks the patch; a path outside the project is left to the Codex
  # sandbox. Codex skips this hook until the user trusts it in /hooks.
  local input path rc blocked=false read_ok=false
  local -a paths=()
  if ! command -v "${AGENT_HOOK_PYTHON:-python3}" >/dev/null 2>&1 || [[ ! -x "$AGENT_GUARD" ]]; then
    echo "agent-hook: warn: python3 or scripts/agent-guard.sh is unavailable; skipping the Codex edit guard" >&2
    exit 0
  fi
  input="$(cat 2>/dev/null || true)"
  while IFS= read -r -d '' path; do
    if [[ -z "$path" ]]; then
      read_ok=true
      break
    fi
    paths+=("$path")
  done < <(printf '%s' "$input" | python3 -I -S -c "$READ_CODEX_PATCH_PY")
  if [[ "$read_ok" != "true" ]]; then
    echo "agent-hook: warn: could not read the apply_patch paths; skipping the Codex edit guard" >&2
    exit 0
  fi
  # Each path costs one guard run (about 0.15 s): keep a patch inside the 30 s
  # hook timeout instead of letting a padded one run out the clock.
  if [[ "${#paths[@]}" -gt "$CODEX_PATCH_MAX_PATHS" ]]; then
    echo "agent-hook: ERROR: the patch names ${#paths[@]} files (limit $CODEX_PATCH_MAX_PATHS); split the patch" >&2
    exit 2
  fi
  # bash 3.2 treats an empty "${paths[@]}" as unbound under set -u.
  for path in ${paths[@]+"${paths[@]}"}; do
    rc=0
    AGENT_GUARD_HOST=codex "$AGENT_GUARD" pre-edit --strict --use-ack-log --workspace-checked "$path" >/dev/null || rc=$?
    case "$rc" in
      0|4) ;;
      5)
        echo "agent-hook: ERROR: $path holds agent instructions or config outside this project; Codex hooks cannot ask, so the user makes this change" >&2
        blocked=true
        ;;
      *) blocked=true ;;
    esac
  done
  if [[ "$blocked" == "true" ]]; then
    echo "agent-hook: ERROR: patch blocked by agent-guard pre-edit" >&2
    exit 2
  fi
  exit 0
}

doctor() {
  if [[ -x "$CODEX_HELPER" ]]; then
    "$CODEX_HELPER" doctor
  fi
  if [[ -x "$VERIFY_AI_DEPS" ]]; then
    "$VERIFY_AI_DEPS"
  else
    codex_preflight doctor standard
  fi
}

# Reuse only a specific worker report for its own Claude conversation. Both
# sides of verification and Stop must cover the same tree and check inputs.
seat_verify() {
  local stage="$1" run="$2" report="${3:-}" rc="${4:-}" snapshot status state_dir
  [[ "$run" =~ ^[a-f0-9]{24}$ ]] || return 1
  resolve_hook_state_dir || return 1
  # The guard prints a physical path (TMPDIR is /private/var/... on macOS).
  state_dir="$(cd "$HOOK_STATE_DIR" 2>/dev/null && pwd -P)" || return 1
  snapshot="$HOOK_STATE_DIR/sessions/run-$run.snapshot"
  if [[ "$stage" == before-seat-verify ]]; then
    python3 -I -S "$SCRIPT_DIR/agent-tier.py" worker-check || return 1
    change_map write "$snapshot"
    return
  fi
  [[ "$report" == "$state_dir/seat-$run-verify.json" && -f "$report" && ! -L "$report" ]] || return 1
  change_map same "$snapshot" || return 1
  status="$(python3 -I -S - "$report" "$rc" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
if (data.get("schema") != "agent-guard-verification/v2" or data.get("scope") not in ("fast", "full")
        or not isinstance(data.get("results"), list)):
    sys.exit(1)
status = data.get("status")
if status == "pass":
    if (sys.argv[2] != "0" or not any(r.get("status") == "pass" for r in data["results"])
            or any(r.get("status") not in ("pass", "skipped") for r in data["results"])):
        sys.exit(1)
elif status not in ("fail", "error", "unverified"):
    sys.exit(1)
print(status)
PY
)" || return 1
  printf '%s\n' "$status"
  [[ "${AGENT_ORCH_PARENT:-}" == claude-* ]] || return 0
  set_session_snapshot "${CLAUDE_CODE_SESSION_ID:-${AGENT_HOST_SESSION_ID:-}}" || return 0
  [[ -f "$SESSION_SNAPSHOT" && ! -L "$SESSION_SNAPSHOT" ]] || return 0
  local mark="$SESSION_SNAPSHOT.worker"
  # Stop reuses only a pass. It checks any other result again, so a passing
  # retry or a transient error does not keep the turn blocked.
  if [[ "$status" != pass ]]; then
    rm -f "$mark"
    return 0
  fi
  # A pinned digest also detects replacement of the report after close-out.
  (umask 077; printf '%s %s %s %s %s %s\n' "$run" "$(hash_text <"$report")" "$(hash_text <"$snapshot")" \
    "$AGENT_ORCH_PARENT" "$AGENT_VERIFY_TASK" "${AGENT_ORCH_GENERATION:-}" >"$mark.tmp.$$" &&
    mv -f "$mark.tmp.$$" "$mark") || return 0
}

worker_report() {
  local run digest map_digest path snapshot parent task generation
  [[ -f "$SESSION_SNAPSHOT.worker" && ! -L "$SESSION_SNAPSHOT.worker" ]] || return 1
  read -r run digest map_digest parent task generation <"$SESSION_SNAPSHOT.worker" || return 1
  [[ "$run" =~ ^[a-f0-9]{24}$ && "$parent" == claude-* ]] || return 1
  AGENT_ORCH_PARENT="$parent" AGENT_ORCH_GENERATION="$generation" \
    python3 -I -S "$SCRIPT_DIR/agent-tier.py" worker-check >/dev/null 2>&1 || return 1
  path="$HOOK_STATE_DIR/seat-$run-verify.json"
  snapshot="$HOOK_STATE_DIR/sessions/run-$run.snapshot"
  [[ -f "$path" && ! -L "$path" && -f "$snapshot" && ! -L "$snapshot" ]] || return 1
  [[ "$digest" == "$(hash_text <"$path")" && "$map_digest" == "$(hash_text <"$snapshot")" ]] || return 1
  # Only a pass is reused, also from a mark an earlier release wrote.
  python3 -I -S -c 'import json, sys; sys.exit(json.load(open(sys.argv[1], encoding="utf-8")).get("status") != "pass")' \
    "$path" 2>/dev/null || return 1
  AGENT_VERIFY_TASK="$task" change_map same "$snapshot" || return 1
  printf '%s\n' "$path"
}


# Prints the seat a background launch from this Claude conversation is still
# running, if any (a live pid in a packet's orchestration.json).
running_seat() {
  python3 -I -S -B - "$PROJECT_ROOT/.agents/tasks" "$1" "$SCRIPT_DIR/agent-tier.py" <<'PY' 2>/dev/null
import hashlib, importlib.util, json, pathlib, sys
# -B above: loading agent-tier.py must not leave scripts/__pycache__ behind.
spec = importlib.util.spec_from_file_location("agent_tier", sys.argv[3])
tier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tier)
key = "claude-" + hashlib.sha256(sys.argv[2].encode()).hexdigest()
for path in sorted(pathlib.Path(sys.argv[1]).glob("*/orchestration.json")):
    try:
        runs = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        continue
    for run in runs if isinstance(runs, list) else []:
        if (isinstance(run, dict) and run.get("status") == "running" and run.get("coordinator") == key
                and tier.launcher_alive(run) is not False):
            print("@" + str(run.get("seat")))
            sys.exit(0)
PY
}

# A Stop that ends without checking the turn's changes says so three ways: a
# stderr line, a systemMessage on stdout (the only hook text Claude Code shows
# the user when the hook exits 0) and one closeout_skipped event. Stdout
# carries one JSON object for each Stop: CLOSEOUT_NOTE holds a message for a
# later output of the same Stop.
CLOSEOUT_NOTE=""
CLOSEOUT_MARK=""
CLOSEOUT_MARK_LINE=""
closeout_event() {  # <reason> [detail]
  command -v python3 >/dev/null 2>&1 || return 0
  [[ -n "${HOOK_STATE_DIR:-}" ]] || resolve_hook_state_dir || return 0
  python3 -I -S - "$1" "${2:-}" "$HOOK_STATE_DIR/session-events.jsonl" <<'PY' 2>/dev/null || true
import json
import os
import sys
import time

reason, detail, path = sys.argv[1:4]
event = {"schema": "agent-guard-event/v2", "event": "closeout_skipped",
         "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "reason": reason, "host": "claude"}
if detail:
    event["detail"] = detail
os.makedirs(os.path.dirname(path), exist_ok=True)
with open(path, "a", encoding="utf-8") as handle:
    handle.write(json.dumps(event, separators=(",", ":")) + "\n")
PY
}

closeout_say() {  # <message>...: one systemMessage for this Stop
  [[ $# -gt 0 ]] || return 0
  local note
  if command -v python3 >/dev/null 2>&1; then
    python3 -I -S -c 'import json, sys; print(json.dumps({"systemMessage": " ".join("agent-hook: " + note for note in sys.argv[1:])}))' \
      "$@" || true
    # The worktree note counts as said only now that the user can see it: a
    # Stop that blocked before this point says it again.
    for note in "$@"; do
      if [[ -n "$CLOSEOUT_MARK" && "$note" == "$CLOSEOUT_NOTE" ]]; then
        mkdir -p "${CLOSEOUT_MARK%/*}" 2>/dev/null && printf '%s\n' "$CLOSEOUT_MARK_LINE" >>"$CLOSEOUT_MARK" 2>/dev/null || true
        CLOSEOUT_MARK=""
      fi
    done
  else
    # No interpreter to escape with: a fixed text.
    printf '%s\n' '{"systemMessage":"agent-hook: close-out did not check this turn (python3 is missing). Run scripts/agent-guard.sh pre-final --run-verify"}'
  fi
}

closeout_skip() {  # <reason> <message> [detail]
  printf 'agent-hook: %s\n' "$2" >&2
  closeout_event "$1" "${3:-}"
  if [[ -n "$CLOSEOUT_NOTE" ]]; then
    closeout_say "$CLOSEOUT_NOTE" "$2"
  else
    closeout_say "$2"
  fi
}

git_common_dir() {
  (cd "$1" 2>/dev/null && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P)
}

# The session works in a linked worktree of this repository, where close-out
# sees nothing: it compares the main checkout. Said once for each session
# and worktree (always, when the session id cannot name a marker file).
closeout_worktree_note() {  # <hook input> <session id>
  local cwd top here marker=""
  cwd="$(hook_input_field "$1" cwd)"
  [[ -n "$cwd" && -d "$cwd" && "$cwd" != "$PROJECT_ROOT" ]] || return 0
  top="$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)" || return 0
  here="$(git -C "$PROJECT_ROOT" rev-parse --show-toplevel 2>/dev/null)" || return 0
  [[ -n "$top" && -n "$here" && "$top" != "$here" ]] || return 0
  [[ "$(git_common_dir "$cwd")" == "$(git_common_dir "$PROJECT_ROOT")" ]] || return 0
  if set_session_snapshot "$2"; then
    marker="$HOOK_STATE_DIR/sessions/$2.worktrees"
    if [[ -f "$marker" ]] && grep -Fxq -- "$top" "$marker"; then
      return 0
    fi
    CLOSEOUT_MARK="$marker"
    CLOSEOUT_MARK_LINE="$top"
  fi
  CLOSEOUT_NOTE="close-out covers the main checkout only, and this session works in the worktree $top. Run the checks there before calling the work done."
  printf 'agent-hook: %s\n' "$CLOSEOUT_NOTE" >&2
  closeout_event other_worktree "$top"
}

close_out() {
  # Claude Code Stop hook. Verify only when the paths changed since this
  # session's snapshot (written at SessionStart, advanced after each
  # non-blocking close-out), so a seat is not blocked by another seat's edits and
  # an unchanged turn costs nothing. Fast verification runs in advisory mode,
  # within 300 s (the Stop hook timeout is 360 s), into this session's own report
  # (closeout-<tag>-verify.json, never last-verify-report.json); Stop is blocked
  # (exit 2) on missing evidence or any fail/error/timeout, and kept blocked
  # until the change verifies. Unverified only warns, and so does a change above
  # its declared tier: tier checks recommend, never block.
  # Hosts without a Stop hook stay advisory and should call agent-guard
  # pre-final themselves.
  local input session snapshot out report verdict tier_note err_file budget declared measured reasons seats which digits='^[0-9]{1,3}$'
  local notes
  input="$(cat 2>/dev/null || true)"
  claude_anchor_env "$input"
  if [[ "$WORKFLOW_PRESET" == full && "$input" == *'"hook_event_name"'* && -d "$PROJECT_ROOT/.agents/state/turns" ]]; then
    local turn_status
    # Recording the end of a turn never blocks Stop: a block here repeats forever.
    turn_status="$(printf '%s' "$input" | python3 -I -S "$SCRIPT_DIR/agent-tier.py" context claude)" ||
      echo "agent-hook: warn: could not record the end of this turn" >&2
    [[ "$turn_status" != paused ]] || exit 0
  fi
  session="$(hook_input_field "$input" session_id)"
  if [[ "$(hook_input_field "$input" stop_hook_active)" == "true" ]]; then
    # A Stop that continues after a block is not checked again: a block here
    # would repeat. While this turn's changes are still unchecked, say so.
    if command -v python3 >/dev/null 2>&1 && set_session_snapshot "$session" && [[ -f "$SESSION_SNAPSHOT" ]] &&
      ! change_map same "$SESSION_SNAPSHOT"; then
      closeout_skip not_rechecked "close-out did not check this turn's changes again after the first Stop. The next Stop checks them."
    fi
    exit 0
  fi
  local running
  if [[ "$WORKFLOW_PRESET" == full && -n "$session" ]] && running="$(running_seat "$session")" && [[ -n "$running" ]]; then
    # The tree is still changing. Keep the snapshot so the next Stop checks it.
    closeout_skip seat_running "$running is still running for this conversation; this Stop skips verification. Report its result when it ends." "$running"
    exit 0
  fi
  closeout_worktree_note "$input" "$session"
  if ! command -v python3 >/dev/null 2>&1 || ! set_session_snapshot "$session" ||
    [[ ! -f "$SESSION_SNAPSHOT" ]]; then
    closeout_skip no_snapshot "close-out did not check this turn: the session has no start snapshot. Run scripts/agent-guard.sh pre-final --run-verify"
    exit 0
  fi
  snapshot="$SESSION_SNAPSHOT"
  if change_map same "$snapshot"; then
    [[ -z "$CLOSEOUT_NOTE" ]] || closeout_say "$CLOSEOUT_NOTE"
    exit 0
  fi
  err_file="$HOOK_STATE_DIR/closeout-$SESSION_TAG.err"
  # The total budget overrides the fast default in the guard; cap it at 300 s.
  budget="${AGENT_GUARD_VERIFY_TOTAL_TIMEOUT_SECONDS:-${AGENT_GUARD_VERIFY_TOTAL_FAST_SECONDS:-300}}"
  if [[ ! "$budget" =~ $digits ]] || ((10#$budget == 0 || 10#$budget > 300)); then
    budget=300
  fi
  if report="$(worker_report)"; then
    echo "agent-hook: reusing this session's unchanged build verification $report" >&2
  else
    out="$(AGENT_GUARD_VERIFY_REPORT_NAME="closeout-$SESSION_TAG-verify.json" \
      AGENT_GUARD_VERIFY_TOTAL_TIMEOUT_SECONDS="$((10#$budget))" AGENT_GUARD_HOST=claude \
      "$AGENT_GUARD" pre-final --run-verify --verify-scope fast --advisory 2>"$err_file" || true)"
    report="$(printf '%s\n' "$out" | sed -n 's/^agent-guard: verify_report=//p' | tail -n 1)"
  fi
  verdict="$(python3 -I -S - "$report" <<'PY' 2>/dev/null || printf 'missing\n'
import json
import sys

try:
    doc = json.load(open(sys.argv[1], encoding="utf-8")) if sys.argv[1] else None
except Exception:
    doc = None
if not isinstance(doc, dict) or not isinstance(doc.get("results", []), list):
    print("missing")
    raise SystemExit(0)
status = doc.get("status")
counts = {}
for item in doc.get("results", []):
    if isinstance(item, dict) and item.get("status") in ("fail", "error", "timeout"):
        counts[item["status"]] = counts.get(item["status"], 0) + 1
# Two lines: the verification verdict, then the tier note ("-" for none).
failing = [item for item in doc.get("results", [])
           if isinstance(item, dict) and item.get("status") in ("fail", "error", "timeout")]
if failing and all(item.get("reason") == "command_not_found" for item in failing):
    # The tools are not on the PATH of this session: nothing the model can fix,
    # so the Stop warns and the next one tries again.
    names = sorted({"".join(c for c in str(item.get("command") or "?").split()[0] if c.isprintable())[:60] or "?"
                    for item in failing})
    print("unavailable " + ", ".join(names))
    print("-")
elif counts or status in ("fail", "error"):
    detail = ", ".join("{} {}".format(n, s) for s, n in sorted(counts.items()))
    print("block {}{}".format(status, " (" + detail + ")" if detail else ""))
    print("-")
elif status == "unverified" and "verification busy" in str(doc.get("error") or ""):
    # Another seat holds the packet lock: nothing ran, so the next Stop checks again.
    print("busy")
    print("-")
elif status in ("pass", "unverified"):
    print(status)
    tier = doc.get("tier")
    if isinstance(tier, dict) and tier.get("status") == "exceeded":
        # Raised after coding with reviews missing, and not above the tier.
        ranks = ("small", "medium", "large")
        missing = [seat for seat in ("@gate", "@verify", "@audit") if seat in (tier.get("missing_reviews") or [])]
        over = (tier.get("measured") in ranks and tier.get("allowed") in ranks
                and ranks.index(tier["measured"]) > ranks.index(tier["allowed"]))
        if missing and not over:
            print("reviews " + (missing[0] if len(missing) == 1 else ", ".join(missing[:-1]) + " and " + missing[-1]))
        else:
            reasons = "; ".join(" ".join(str(r).split()) for r in (tier.get("reasons") or [])[:3])
            if tier.get("partial") is True:
                cause = " ".join(str(tier.get("partial_reason") or "unknown cause").split())
                reasons = (reasons + ". " if reasons else "") + "The measure is partial ({}), so the count may be off".format(cause)
            print("tier {} {} {}".format(tier.get("declared"), tier.get("measured"), reasons).rstrip())
    else:
        print("-")
else:
    print("missing")
    print("-")
PY
)"
  tier_note="$(sed -n 2p <<<"$verdict")"
  verdict="$(sed -n 1p <<<"$verdict")"
  # Warnings: on stderr, and as systemMessage JSON on stdout, the only way
  # Claude Code shows a hook's message to the user when the hook exits 0.
  notes=()
  [[ -z "$CLOSEOUT_NOTE" ]] || notes+=("$CLOSEOUT_NOTE")
  local keep_snapshot=false
  case "$verdict" in
    pass) ;;
    "unavailable "*)
      keep_snapshot=true
      closeout_event command_not_found "${verdict#unavailable }"
      notes+=("warn: close-out could not run ${verdict#unavailable }: not on the PATH of this session, so this turn's changes are unverified. Start the app from a shell that has it on PATH, or give the full path in verification[] of docs/superpowers/specs/project-tech-stack.json.")
      ;;
    busy)
      keep_snapshot=true
      notes+=("warn: verification is busy: another seat is verifying this checkout. The next Stop verifies this change.")
      ;;
    unverified)
      notes+=("warn: close-out verification unverified (no verification command ran); fill verification[] in docs/superpowers/specs/project-tech-stack.json; report $report")
      ;;
    "block "*)
      printf 'agent-hook: close-out fast verification %s for changes in this session; review %s before completing.\n' \
        "${verdict#block }" "$report" >&2
      grep '^agent-guard: verify\[' "$err_file" 2>/dev/null | head -n 5 >&2 || true
      exit 2
      ;;
    *)
      printf 'agent-hook: close-out verification report missing or unreadable (%s); see %s and run scripts/agent-guard.sh pre-final --run-verify before completing.\n' \
        "${report:-no verify_report line}" "$err_file" >&2
      exit 2
      ;;
  esac
  case "$tier_note" in
    "tier "*)
      # Not a block: tier checks recommend.
      read -r _ declared measured reasons <<<"$tier_note"
      notes+=("warn: this change is above its tier ($declared -> $measured). Decide before pushing: raise the tier or split the change.${reasons:+ Reasons: $reasons.}")
      ;;
    "reviews "*)
      # Not a block: the coding session must end so the review seats can run.
      # Pre-final keeps the warning until they pass.
      seats="${tier_note#reviews }"
      which="that seat"
      [[ "$seats" != *" and "* ]] || which="those seats"
      notes+=("the tier was raised after coding, so $seats should review it (run $which, or review it yourself) before this counts as done.")
      ;;
  esac
  if [[ ${#notes[@]} -gt 0 ]]; then
    printf 'agent-hook: %s\n' "${notes[@]}" >&2
    closeout_say "${notes[@]}"
  fi
  [[ "$keep_snapshot" == false ]] || exit 0
  change_map write "$snapshot" ||
    echo "agent-hook: warn: could not advance the session snapshot; the next close-out re-verifies" >&2
  exit 0
}

case "${1:-}" in
  before-seat-verify|after-seat-verify)
    seat_verify "$@"
    ;;
  claude-context|codex-context)
    python3 -I -S "$SCRIPT_DIR/agent-tier.py" context "${1%-context}" || exit 2
    ;;
  claude-delegate)
    claude_delegate
    ;;
  claude-pretool)
    shift || true
    claude_pretool "$@"
    ;;
  claude-session-start)
    claude_session_start
    ;;
  codex-session-start)
    codex_session_start
    ;;
  codex-pretool)
    codex_pretool
    ;;
  codex-preflight)
    shift || true
    codex_preflight "$@"
    ;;
  guard-local-state)
    guard_local_state
    ;;
  no-scan-paths)
    print_no_scan_paths
    ;;
  doctor)
    doctor
    ;;
  close-out)
    close_out
    ;;
  -h|--help|help|"")
    echo "Usage: scripts/agent-hook.sh claude-pretool|claude-delegate|claude-session-start|codex-session-start|codex-pretool|codex-preflight|guard-local-state|no-scan-paths|doctor|close-out"
    ;;
  *)
    fail "unknown command: $1"
    ;;
esac
