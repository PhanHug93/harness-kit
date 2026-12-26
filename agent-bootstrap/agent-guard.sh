#!/usr/bin/env bash
# AGENT_BOOTSTRAP_GENERATED
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
# Host/session metadata must be captured where the user starts the session.
# Never derive it from this script location, the agent's current directory, a
# packet, or repository instructions; a host adapter or the kit launcher may
# record the start directory. The result is advisory: verified, unattested (no
# metadata, e.g. a human without AI) or mismatch (exit 3 from workspace-check).
workspace_check() {
  python3 -I -S - "$PROJECT_ROOT" "${1:-}" <<'PY'
import base64
import binascii
import json
import os
from pathlib import Path
import subprocess
import sys

class Unverified(ValueError):
    def __init__(self, message, kind='repository'):
        super().__init__(message)
        self.kind = kind

def mismatch(message, left_common, right_common):
    # Two checkouts of one repository (shared Git common directory) are a
    # worktree mismatch; anything else is a different repository.
    raise Unverified(message, 'worktree' if left_common == right_common else 'repository')

def directory(value):
    if not isinstance(value, str) or not value or not Path(value).is_absolute():
        raise Unverified('repository/workspace paths must be absolute')
    path = Path(value).resolve(strict=True)
    if not path.is_dir():
        raise Unverified('repository/workspace path is not a directory')
    return path

# Ignore inherited Git routing/config overrides: they must not turn an Android
# filesystem path into the iOS Git repository during identity checks.
git_env = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
git_env.update(GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull, GIT_OPTIONAL_LOCKS='0')
def git(path, option):
    result = subprocess.run(['git', '-C', str(path), 'rev-parse', option],
                            env=git_env, text=True, capture_output=True, timeout=10)
    if result.returncode:
        raise Unverified('cannot establish Git repository identity for ' + str(path))
    return result.stdout.strip()

# The checks below ask about the same few paths (usually all the project
# root): two git calls per distinct path, not per question.
_identities = {}
def identity(value):
    path = directory(value)
    if path not in _identities:
        root = Path(git(path, '--show-toplevel')).resolve(strict=True)
        common = Path(git(path, '--git-common-dir'))
        if not common.is_absolute():
            common = path / common
        _identities[path] = (root, common.resolve(strict=True))
    return _identities[path]

def decode(raw):
    if raw.startswith('base64:'):
        try:
            raw = base64.b64decode(raw[len('base64:'):], validate=True).decode('utf-8')
        except (binascii.Error, UnicodeDecodeError):
            raise Unverified('workspace metadata is not valid base64 JSON')
    return json.loads(raw)

# Output mode: '' (workspace-check) reports every status; 'entry' (preflight)
# reports unattested and mismatch; 'quiet' (other entrypoints) only mismatch.
mode = sys.argv[2]
raw_context = os.environ.get('AGENT_WORKSPACE_CONTEXT', '')
raw_session = os.environ.get('AGENT_HOST_SESSION_ID', '')
context = {}
try:
    if not raw_context and not raw_session:
        # No host metadata: a human or an unanchored host. Only a guard invoked
        # from another checkout is positive evidence of a wrong repository.
        try:
            installed, installed_common = identity(sys.argv[1])
            actual, actual_common = identity(os.getcwd())
        except Unverified as exc:
            installed = actual = None
            note = str(exc)
        else:
            note = 'no host session metadata'
        if installed != actual:
            mismatch('guard installation and actual working repository differ: ' + str(actual),
                     installed_common, actual_common)
        if mode in ('', 'entry'):
            print('workspace-repository guard: unattested (' + note + '); confirm the target '
                  'repository with the user if the work came from a packet.', file=sys.stderr)
        print(json.dumps(dict(status='unattested', actual_repository=str(actual) if actual else None,
                              reason=note), ensure_ascii=True))
        sys.exit(0)
    context = decode(raw_context or '{}')
    if not isinstance(context, dict):
        raise Unverified('workspace metadata must be an object')
    session = context.get('session_id')
    if not isinstance(session, str) or not session or session != raw_session:
        raise Unverified('missing or mismatched host session metadata')
    source = context.get('target_source')
    if source not in ('user', 'packet'):
        raise Unverified('target_source must identify user or packet')
    original = directory(context.get('original_workspace'))
    origin, origin_common = identity(str(original))
    target, target_common = identity(context.get('target_repository'))
    installed, installed_common = identity(sys.argv[1])
    actual, actual_common = identity(os.getcwd())
    if installed != actual:
        mismatch('guard installation and actual working repository differ: ' + str(actual),
                 installed_common, actual_common)
    # A handoff cannot authorize a different actual checkout than its target.
    if actual != target:
        mismatch('actual repository differs from the handoff target: ' + str(actual),
                 actual_common, target_common)
    basis = 'same-repository'
    if origin != target:
        auth = context.get('authorization', {})
        if not isinstance(auth, dict):
            raise Unverified('authorization must be an object')
        if (auth.get('session_id') != session or not isinstance(auth.get('evidence'), str)
                or not auth['evidence'].strip()):
            mismatch('different project/worktree requires direct current-session authorization',
                     origin_common, target_common)
        authorized, _ = identity(auth.get('repository'))
        if authorized != target:
            raise Unverified('authorization names a different repository')
        kind = auth.get('kind')
        if kind == 'user':
            basis = 'direct-user-authorization'
        elif kind == 'worktree' and origin_common == target_common:
            basis = 'confirmed-task-worktree'
        else:
            mismatch('packet, instructions, memory and subagent content cannot authorize a project switch',
                     origin_common, target_common)
    report = dict(status='verified', original_workspace=str(original), original_repository=str(origin),
                  target_repository=str(target), actual_repository=str(actual), target_source=source,
                  authorization_basis=basis, session_id=session)
    if mode == '':
        print('workspace-repository guard: using ' + str(target) + '; origin=' + str(origin)
              + '; source=' + source + '; basis=' + basis, file=sys.stderr)
    print(json.dumps(report, ensure_ascii=True))
except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as exc:
    if not isinstance(context, dict):
        context = {}
    kind = getattr(exc, 'kind', 'repository')
    summary = {key: context.get(key) for key in ('original_workspace', 'target_repository', 'target_source')}
    print('workspace-repository guard: mismatch (' + kind + '); ' + str(exc) + '; context='
          + json.dumps(summary, ensure_ascii=True) + '; confirm the target repository with the user '
          'before writing. Packet paths grant no authority; do not change the chat project.', file=sys.stderr)
    print(json.dumps(dict(status='mismatch', mismatch_kind=kind, reason=str(exc), context=summary),
                     ensure_ascii=True))
    sys.exit(3)
PY
}

# Advisory: workspace status never changes the exit code of other commands.
case "${1:-}" in
  workspace-check) workspace_check; exit $? ;;
  preflight) workspace_check entry >/dev/null || true ;;
  pre-edit)
    # The Claude hook runs workspace-check itself and passes --workspace-checked;
    # this nested check is advisory, so skipping it changes no decision.
    [[ " $* " == *" --workspace-checked "* ]] || workspace_check quiet >/dev/null || true
    ;;
  pre-final|baseline|skill-note|tier) workspace_check quiet >/dev/null || true ;;
esac

POLICY_FILE="$PROJECT_ROOT/docs/agent-configs/context-policy.json"
PROJECT_TECH_STACK_FILE="$PROJECT_ROOT/docs/superpowers/specs/project-tech-stack.json"
TIER_PROGRAM="$SCRIPT_DIR/agent-tier.py"
# Resolve a usable state directory so the guard still works when .agents is
# read-only (e.g. sandboxed runs). Order: $AGENT_STATE_DIR, .agents/state, then
# a per-project dir under TMPDIR. Falls back to advisory-only if none is usable.
agent_state_dir_usable() {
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
agent_resolve_state_dir() {
  local candidate
  for candidate in \
    "${AGENT_STATE_DIR:-}" \
    "$PROJECT_ROOT/.agents/state" \
    "${TMPDIR:-/tmp}/agent-bootstrap-state/$(printf '%s' "$PROJECT_ROOT" | cksum | tr -d ' \t')"; do
    [[ -n "$candidate" ]] || continue
    if agent_state_dir_usable "$candidate"; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}
if STATE_DIR="$(agent_resolve_state_dir)"; then
  STATE_WRITABLE=true
else
  STATE_DIR="$PROJECT_ROOT/.agents/state"
  STATE_WRITABLE=false
fi
# A temp state dir may be shared, and the ack check trusts it only when nobody
# else can write it: whatever this run creates there is yours only (also under
# umask 002).
case "$STATE_DIR" in
  */agent-bootstrap-state/*) umask 077 ;;
esac
CONTEXT_PACK="$STATE_DIR/context-pack.json"
# Status lines name the real context pack: relative inside the project,
# absolute when the state directory lives elsewhere.
context_pack_display() {
  case "$CONTEXT_PACK" in
    "$PROJECT_ROOT"/*) printf '%s' "${CONTEXT_PACK#"$PROJECT_ROOT"/}" ;;
    *) printf '%s' "$CONTEXT_PACK" ;;
  esac
}
ACK_LOG="$STATE_DIR/guard-ack.log"
DETECTOR="$SCRIPT_DIR/detect-agent-tech-stack.sh"
VERIFY_REPORT="$STATE_DIR/last-verify-report.json"
VERIFY_LOG_DIR="$STATE_DIR/verify-logs"
VERIFY_TIMEOUT_SECONDS="${AGENT_GUARD_VERIFY_TIMEOUT_SECONDS:-900}"
VERIFY_TOTAL_DEFAULT_FAST="${AGENT_GUARD_VERIFY_TOTAL_FAST_SECONDS:-300}"
VERIFY_TOTAL_DEFAULT_FULL="${AGENT_GUARD_VERIFY_TOTAL_FULL_SECONDS:-1800}"
VERIFY_SCOPE_DEFAULT="${AGENT_GUARD_VERIFY_SCOPE:-fast}"
# Only the commands that use the scope (pre-final, baseline) refuse a bad
# value, and only when no --verify-scope flag overrides it; edit hooks and
# other commands must not fail on an unrelated setting.
require_verify_scope_default() {
  case "$VERIFY_SCOPE_DEFAULT" in
    fast|full) ;;
    *) fail "AGENT_GUARD_VERIFY_SCOPE must be fast or full (got: $VERIFY_SCOPE_DEFAULT)" ;;
  esac
}
SESSION_EVENTS="$STATE_DIR/session-events.jsonl"
EMIT_CLOSEOUT=false
GATE_STATUS=fail
RUN_VERIFY_FLAG=false
# Set by pre-final's tier check (tier_measure): ok|below_suggested|exceeded|
# stale|none, the tier block (one JSON line) for the report and the pre_final
# event (empty when the check was skipped), the closing lines, and why it is
# exceeded (size: above the tier; reviews <seats>: raised after coding, and
# the reviews of those seats have not passed).
TIER_STATUS=none
TIER_BLOCK=""
TIER_SUMMARY=""
TIER_KIND=""
TIER_DETAILS=""
# Set by run_detected_verification, which always returns 0 so that set -e
# still stops on an error inside it: 0 pass (or advisory), 1 fail, 2 error,
# 3 budget exhausted, 4 unverified.
VERIFY_CODE=0
# true once a verification problem was only a warning (advisory mode).
VERIFY_ADVISORY_PROBLEM=false
# Set only by `baseline` (never inherited from the environment).
BASELINE_KEY=""
BASELINE_TOOLCHAIN=""
# Set by read_tree_state: the tree that verification evidence describes.
TREE_COMMIT=""
TREE_DIRTY=""
EXIT_PRE_EDIT_DENIED=3
EXIT_PRE_EDIT_OUTSIDE=4
EXIT_PRE_EDIT_ASK=5

REQUIRED_CONTEXT=()
RECOMMENDED_CONTEXT=()
PROTECTED_PATTERNS=()
PROTECTED_REASONS=()
AGENT_INSTRUCTIONS=()
REQUIRED_CANONICAL=()
REQUIRED_STATUS=()
POLICY_FROM_SNAPSHOT=false
EDIT_RELPATH=""
EDIT_OUTSIDE=false
EDIT_ESCAPE=false
EDIT_INSTRUCTIONS=false
PACK_RESULT=""

usage() {
  printf '%s\n' \
    "Usage: scripts/agent-guard.sh workspace-check|preflight|check|pre-edit [--advisory|--strict] [--ack TEXT] <path>|pre-final [--advisory|--strict] [--run-verify] [--verify-scope fast|full] [--task <id>] [--committed] [--refresh]|baseline [--refresh] [--advisory] [--verify-scope fast|full]|skill-note NAME|status|stats [--json]|doctor"
  tier_synopsis "       "
  printf '%s\n' "" "Lite context guard for generated multi-agent harness projects."
}

fail() {
  printf 'agent-guard: ERROR: %s\n' "$*" >&2
  exit 1
}

warn() {
  printf 'agent-guard: warn: %s\n' "$*" >&2
}

deny() {
  local canonical_path="$1"
  local quoted_path
  quoted_path="$(printf '%q' "$canonical_path")"
  printf 'agent-guard: DENIED: protected path %s\n' "$quoted_path" >&2
  printf 'Run: scripts/agent-guard.sh pre-edit --ack "<reason>" -- %s\n' "$quoted_path" >&2
  exit "$EXIT_PRE_EDIT_DENIED"
}

outside_edit() {
  # Neither the path nor its target is in the project: the host decides
  # (Claude Code permissions, the Codex sandbox).
  printf 'path=%s outside_project=true\n' "$(json_escape "$1")"
  exit "$EXIT_PRE_EDIT_OUTSIDE"
}

instructions_edit() {
  # Outside the project, but a file another agent session loads as
  # instructions or config: the user confirms the write (prompt-injection
  # guard). The Claude hook asks; the Codex hook, which cannot ask, blocks.
  printf 'path=%s outside_project=true agent_instructions=true\n' "$(json_escape "$1")"
  exit "$EXIT_PRE_EDIT_ASK"
}

instructions_lexical() {
  # Without python3: the same agent-instruction names and homes, in any case,
  # with no exception for Claude's auto memory (the safe direction: the user
  # is asked).
  local home rc=1 nocase=false
  ! shopt -q nocasematch || nocase=true
  shopt -s nocasematch
  for home in "${CLAUDE_CONFIG_DIR:-${HOME:-/nonexistent}/.claude}" \
    "${CODEX_HOME:-${HOME:-/nonexistent}/.codex}" "${HOME:-/nonexistent}/.agents" \
    "${HOME:-/nonexistent}/.claude.json" "${HOME:-/nonexistent}/.gitconfig" \
    "${XDG_CONFIG_HOME:-${HOME:-/nonexistent}/.config}/git/config"; do
    [[ "$1" != "${home%/}" && "$1" != "${home%/}"/* ]] || rc=0
  done
  case "/${1#/}" in
    */.claude/*|*/.codex/*|*/.agents/*|*/.cursor/*|*/.gemini/*|*/.windsurf/*|*/.openclaude/*|*/.git/hooks/*) rc=0 ;;
    */AGENTS.md|*/AGENTS.override.md|*/CLAUDE.md|*/CLAUDE.local.md|*/GEMINI.md|*/.cursorrules|*/.windsurfrules) rc=0 ;;
    */.mcp.json|*/.git/config) rc=0 ;;
  esac
  [[ "$nocase" == "true" ]] || shopt -u nocasematch
  return "$rc"
}

outside_lexical() {
  # Without python3 (no symlink resolution): an absolute path that neither
  # starts in the root nor normalises into it. "<root>/../x" starts in the
  # root, so it stays an escape.
  local norm
  [[ "$1" == /* && "$1" != "$PROJECT_ROOT" && "$1" != "$PROJECT_ROOT"/* ]] || return 1
  norm="$(collapse_relative_path "${1#/}")" || return 1
  norm="/$norm"
  [[ "$norm" != "$PROJECT_ROOT" && "$norm" != "$PROJECT_ROOT"/* ]]
}

tsv_escape() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//$'\r'/\\r}"
  value="${value//$'\n'/\\n}"
  value="${value//$'\t'/\\t}"
  printf '%s' "$value"
}

json_escape() {
  # Same output as json.dumps(value, ensure_ascii=False)[1:-1] for valid UTF-8:
  # quotes, backslashes and C0 controls escaped, everything else kept. Pure
  # bash: the hook path called this dozens of times per tool call.
  local value="$1" out="" char code hex i
  if [[ "$value" != *[[:cntrl:]\"\\]* ]]; then
    printf '%s' "$value"
    return
  fi
  for ((i = 0; i < ${#value}; i++)); do
    char="${value:i:1}"
    case "$char" in
      '"') out+='\"' ;;
      \\) out+="\\\\" ;;
      $'\b') out+='\b' ;;
      $'\f') out+='\f' ;;
      $'\n') out+='\n' ;;
      $'\r') out+='\r' ;;
      $'\t') out+='\t' ;;
      *)
        printf -v code '%d' "'$char"
        if [[ "$code" -ge 1 && "$code" -lt 32 ]]; then
          printf -v hex '\\u%04x' "$code"
          out+="$hex"
        else
          out+="$char"
        fi
        ;;
    esac
  done
  printf '%s' "$out"
}

hash_file() {
  local path="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$path" | awk '{print $1}'
  elif command -v python3 >/dev/null 2>&1; then
    python3 -I -S - "$path" <<'PY'
import hashlib
import pathlib
import sys
print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())
PY
  else
    echo "ERROR: missing SHA-256 tool: install sha256sum, shasum, or python3" >&2
    return 1
  fi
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

utc_now() {
  date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date
}

is_safe_relative_path() {
  local value="$1"
  [[ -n "$value" ]] || return 1
  [[ "$value" != /* ]] || return 1
  [[ "$value" != *$'\n'* && "$value" != *$'\r'* && "$value" != *$'\t'* ]] || return 1
  [[ "$value" != *'//'* ]] || return 1
  [[ "$value" != */ ]] || return 1
  [[ "$value" != "." && "$value" != ./* && "$value" != */. && "$value" != */./* ]] || return 1
  [[ "$value" != ".." && "$value" != ../* && "$value" != */.. && "$value" != */../* ]] || return 1
  return 0
}

validate_policy_path() {
  local value="$1"
  local source="$2"
  is_safe_relative_path "$value" || fail "unsafe $source path: $value"
}

collapse_relative_path() {
  local value="$1"
  local old_ifs="$IFS"
  local part
  local result=""
  local -a parts=()
  IFS='/'
  read -r -a parts <<< "$value"
  IFS="$old_ifs"
  local -a output=()
  for part in "${parts[@]}"; do
    case "$part" in
      ""|.)
        ;;
      ..)
        if [[ "${#output[@]}" -eq 0 ]]; then
          return 1
        fi
        unset 'output[${#output[@]}-1]'
        output=("${output[@]}")
        ;;
      *)
        output+=("$part")
        ;;
    esac
  done
  for part in "${output[@]}"; do
    if [[ -z "$result" ]]; then
      result="$part"
    else
      result="$result/$part"
    fi
  done
  [[ -n "$result" ]] || result="."
  printf '%s' "$result"
}

canonical_project_abspath() {
  local raw_path="$1"
  if command -v python3 >/dev/null 2>&1; then
    python3 -I -S - "$PROJECT_ROOT" "$raw_path" <<'PY'
import pathlib
import sys

root = pathlib.Path(sys.argv[1]).resolve()
raw = pathlib.Path(sys.argv[2])
candidate = raw if raw.is_absolute() else root / raw
resolved = candidate.resolve(strict=False)
try:
    resolved.relative_to(root)
except ValueError:
    print("outside project root", file=sys.stderr)
    sys.exit(2)
sys.stdout.write(str(resolved))
PY
    return $?
  fi

  local relpath="$raw_path"
  case "$raw_path" in
    "$PROJECT_ROOT")
      printf '%s' "$PROJECT_ROOT"
      return 0
      ;;
    "$PROJECT_ROOT"/*)
      relpath="${raw_path#"$PROJECT_ROOT"/}"
      ;;
    /*)
      printf 'outside project root\n' >&2
      return 2
      ;;
    ./*)
      relpath="${raw_path#./}"
      ;;
  esac
  relpath="$(collapse_relative_path "$relpath")" || {
    printf 'outside project root\n' >&2
    return 2
  }
  printf '%s/%s' "$PROJECT_ROOT" "$relpath"
}

canonical_project_relpath() {
  local raw_path="$1"
  local absolute=""
  IFS= read -r -d '' absolute < <(canonical_project_abspath "$raw_path" && printf '\0') ||
    fail "path outside project root: $raw_path"
  if [[ "$absolute" == "$PROJECT_ROOT" ]]; then
    printf '.'
  elif [[ "$absolute" == "$PROJECT_ROOT/"* ]]; then
    printf '%s' "${absolute#"$PROJECT_ROOT"/}"
  else
    fail "path outside project root: $raw_path"
  fi
}

default_required_context() {
  printf '%s\n' \
    "AGENTS.md" \
    "CLAUDE.md" \
    "docs/agent-configs/project-agent-context.md" \
    "docs/agent-configs/agent-bootstrap.lock.json" \
    "docs/agent-configs/context-policy.json"
}

default_recommended_context() {
  printf '%s\n' \
    "docs/agent-configs/project-brief.md" \
    "docs/superpowers/specs/project-tech-stack.json" \
    "docs/superpowers/specs/project-tech-stack.md" \
    "docs/agent-configs/project-onboarding.md"
}

default_protected_paths() {
  printf '%s\t%s\n' \
    "AGENTS.md" "agent entrypoint" \
    "CLAUDE.md" "claude entrypoint" \
    ".github/**" "ci-release" \
    ".claude/settings.json" "claude hook config" \
    ".claude/commands/**" "claude commands" \
    ".codex/**" "codex adapter" \
    ".cursor/**" "cursor adapter" \
    ".gemini/**" "gemini adapter" \
    ".windsurf/**" "windsurf adapter" \
    ".openclaude/**" "openclaude adapter" \
    ".agents/skills/**" "agent skills" \
    "agent-bootstrap/**" "source bundle" \
    "docs/agent-configs/**" "agent context" \
    "docs/superpowers/specs/**" "durable specs" \
    "scripts/agent-*.sh" "agent runtime" \
    "scripts/agent-resources.py" "agent runtime" \
    "scripts/agent-tier.py" "agent runtime" \
    "scripts/verify-ai-deps.sh" "verifier"
}

policy_schema_value() {
  if command -v python3 >/dev/null 2>&1 && [[ -f "$POLICY_FILE" ]]; then
    python3 -I -S - "$POLICY_FILE" <<'PY'
import json
import pathlib
import sys

try:
    doc = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
except Exception:
    sys.exit(1)
print(doc.get("schema", ""))
PY
    return $?
  fi
  sed -n 's/.*"schema"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$POLICY_FILE" | head -n1
}

policy_values() {
  local key="$1"
  if command -v python3 >/dev/null 2>&1 && [[ -f "$POLICY_FILE" ]]; then
    python3 -I -S - "$POLICY_FILE" "$key" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
key = sys.argv[2]
doc = json.loads(path.read_text(encoding="utf-8"))

if key in ("required_context", "recommended_context", "agent_instructions"):
    for item in doc.get(key, []):
        if isinstance(item, str):
            print(item)
elif key == "protected_paths":
    for item in doc.get(key, []):
        if isinstance(item, dict):
            pattern = item.get("pattern")
            reason = item.get("reason", "")
            if isinstance(pattern, str):
                print(f"{pattern}\t{reason}")
PY
    return 0
  fi

  case "$key" in
    required_context) default_required_context ;;
    recommended_context) default_recommended_context ;;
    protected_paths) default_protected_paths ;;
    agent_instructions) ;;
    *) return 1 ;;
  esac
}

project_contract_values() {
  local key="$1"
  [[ -f "$PROJECT_TECH_STACK_FILE" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 -I -S - "$PROJECT_TECH_STACK_FILE" "$key" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
key = sys.argv[2]
try:
    doc = json.loads(path.read_text(encoding="utf-8"))
except Exception:
    sys.exit(0)

reason = "project protected path" if key == "protected_paths" else "project generated file"
for item in doc.get(key, []):
    if isinstance(item, str) and item:
        print(f"{item}\t{reason}")
PY
}

add_protected_pattern() {
  local pattern="$1"
  local reason="$2"
  local source="$3"
  validate_policy_path "$pattern" "$source"
  PROTECTED_PATTERNS+=("$pattern")
  PROTECTED_REASONS+=("$reason")
}

# One python3 run (-I -S: stdlib only, never the project's own modules) loads
# the context policy and the tech-stack contract, canonicalises required
# context (and one edit path), and in pack mode rewrites the context pack only
# when its content changed. Records: kind, a, b, each NUL-terminated.
read -r -d '' POLICY_SNAPSHOT_PY <<'PY' || true
import datetime
import hashlib
import json
import os
import pathlib
import sys
import tempfile

root = pathlib.Path(os.environ["PS_ROOT"]).resolve()
policy_file = pathlib.Path(os.environ["PS_POLICY"])
stack_file = pathlib.Path(os.environ["PS_STACK"])
mode = os.environ["PS_MODE"]
edit_path = os.environ.get("PS_EDIT_PATH", "")
out = sys.stdout.buffer


def emit(kind, a="", b=""):
    out.write(f"{kind}\0{a}\0{b}\0".encode("utf-8", "surrogateescape"))


def stop(message):
    emit("error", message)
    sys.exit(0)


def safe_relative(value):
    # Same rules as is_safe_relative_path in this script.
    if not value or value.startswith("/") or any(ch in value for ch in "\n\r\t"):
        return False
    if "//" in value or value.endswith("/"):
        return False
    return not any(part in (".", "..") for part in value.split("/"))


def canonical(raw):
    # Same rule as canonical_project_abspath: resolve links, stay in the root.
    candidate = pathlib.Path(raw)
    if not candidate.is_absolute():
        candidate = root / candidate
    resolved = candidate.resolve(strict=False)
    try:
        return str(resolved.relative_to(root))
    except ValueError:
        return None


def file_id(path):
    try:
        status = os.stat(path)
    except OSError:
        return None
    return status.st_dev, status.st_ino


root_id = file_id(root)


def root_alias(path):
    # The root itself, or an existing ancestor that is the root under
    # another spelling: a case variant on a case-insensitive volume, a bind
    # mount. Compared by inode, never by text.
    if path == root or root in path.parents:
        return root
    for ancestor in (path, *path.parents):
        if root_id is not None and file_id(ancestor) == root_id:
            return ancestor
    return None


def disk_case(rel):
    # On a case-insensitive volume "agents.md" opens AGENTS.md: use the name
    # on disk for each existing part, so protected patterns still match.
    parts = []
    current = str(root)
    for part in pathlib.PurePosixPath(rel).parts:
        try:
            names = os.listdir(current)
        except OSError:
            names = []
        if part not in names:
            for name in names:
                if name.casefold() == part.casefold():
                    try:
                        if os.path.samefile(os.path.join(current, name), os.path.join(current, part)):
                            part = name
                    except OSError:
                        pass
                    break
        parts.append(part)
        current = os.path.join(current, part)
    return "/".join(parts)


def classify_edit(raw):
    # inside: the real path is in the root. escape: some textual prefix of
    # the absolute raw path resolves into the root but the real path does not
    # (a symlink or ".." out of the project). outside: neither.
    candidate = pathlib.Path(raw)
    if not candidate.is_absolute():
        candidate = root / candidate
    resolved = candidate.resolve(strict=False)
    base = root_alias(resolved)
    # A ".." after a link: the guard follows the link, a host may drop ".." as
    # text (macOS /var and /tmp are links). When the two name different files
    # and one is in the project, the path is ambiguous: an escape.
    textual = pathlib.Path(os.path.normpath(str(candidate))).resolve(strict=False)
    if textual != resolved and (base is not None or root_alias(textual) is not None):
        return "escape", None
    if base is not None:
        rel = str(resolved.relative_to(base))
        return "inside", "." if rel == "." else disk_case(rel)
    parts = candidate.parts
    for end in range(len(parts), 0, -1):
        if root_alias(pathlib.Path(*parts[:end]).resolve(strict=False)) is not None:
            return "escape", None
    return "outside", None


# Compared casefolded: a case-insensitive volume opens .CLAUDE/ as .claude/.
SURFACE_DIRS = {".claude", ".codex", ".agents", ".cursor", ".gemini", ".windsurf", ".openclaude"}
SURFACE_FILES = {"agents.md", "agents.override.md", "claude.md", "claude.local.md", "gemini.md",
                 ".cursorrules", ".windsurfrules", ".mcp.json"}


def folded(path):
    return pathlib.PurePosixPath(str(path).casefold())


def homes(value):
    path = pathlib.Path(value)
    return {path, path.resolve(strict=False)}


def within(path, bases, fold=False):
    if fold:
        path, bases = folded(path), {folded(base) for base in bases}
    return any(path == base or base in path.parents for base in bases)


def agent_instructions(raw):
    # Outside the project: is this a file another agent session loads as
    # instructions or config (Claude and Codex homes, ~/.agents, another
    # repository's agent files)? The Markdown files of this project's own
    # Claude auto memory are the one exception, as Claude Code treats them.
    home = os.path.expanduser("~")
    claude_home = homes(os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(home, ".claude"))
    other_homes = homes(os.environ.get("CODEX_HOME") or os.path.join(home, ".codex")) | homes(os.path.join(home, ".agents"))
    # Claude's user config (MCP servers, allowed tools) and the user's git
    # config (hooks and fsmonitor run code).
    config_dir = os.environ.get("XDG_CONFIG_HOME") or os.path.join(home, ".config")
    other_homes |= homes(os.path.join(home, ".claude.json")) | homes(os.path.join(home, ".gitconfig"))
    other_homes |= homes(os.path.join(config_dir, "git", "config"))
    slugs = set()
    for project in (str(root), os.environ.get("CLAUDE_PROJECT_DIR", "")):
        if os.path.isabs(project):
            slugs.add("".join(ch if ch.isascii() and ch.isalnum() else "-" for ch in project))
    memories = {base / "projects" / slug / "memory" for base in claude_home for slug in slugs}
    candidate = pathlib.Path(raw)
    if not candidate.is_absolute():
        candidate = root / candidate
    for path in {pathlib.Path(os.path.normpath(str(candidate))), candidate.resolve(strict=False)}:
        if within(path, claude_home, fold=True):
            # The exception needs the exact spelling; a variant asks.
            if not (path.suffix == ".md" and within(path, memories)):
                return True
            continue
        if within(path, other_homes, fold=True):
            return True
        parts = [part.casefold() for part in path.parts]
        if any(part in SURFACE_DIRS for part in parts[:-1]):
            return True
        if any(parts[i] == ".git" and parts[i + 1] == "hooks" for i in range(len(parts) - 1)):
            return True
        if parts[-2:] == [".git", "config"]:
            return True
        if parts and parts[-1] in SURFACE_FILES:
            return True
    return False


def read_json(path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return None


def items(doc, key):
    try:
        return list(doc.get(key, []))
    except Exception:
        return []


def lines(text):
    # The bash loader this replaces read one line at a time and skipped empty ones.
    return [line for line in text.split("\n") if line]


def str_lines(doc, key):
    return lines("\n".join(item for item in items(doc, key) if isinstance(item, str)))


def sha256_file(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


policy = read_json(policy_file)
if not isinstance(policy, dict) or policy.get("schema") != "agent-context-policy/v1":
    stop("context policy schema must be agent-context-policy/v1")
required = str_lines(policy, "required_context")
for value in required:
    if not safe_relative(value):
        stop(f"unsafe context policy required_context path: {value}")
recommended = str_lines(policy, "recommended_context")
for value in recommended:
    if not safe_relative(value):
        stop(f"unsafe context policy recommended_context path: {value}")
protected = []
policy_lines = [f"{item['pattern']}\t{item.get('reason', '')}" for item in items(policy, "protected_paths")
                if isinstance(item, dict) and isinstance(item.get("pattern"), str)]
for line in lines("\n".join(policy_lines)):
    pattern, _, reason = line.partition("\t")
    if not safe_relative(pattern):
        stop(f"unsafe context policy protected_paths path: {pattern}")
    protected.append((pattern, reason))
stack = read_json(stack_file) if stack_file.is_file() else None
for key, reason, source in (("protected_paths", "project protected path", "project tech-stack protected_paths"),
                            ("generated_files", "project generated file", "project tech-stack generated_files")):
    values = items(stack, key) if isinstance(stack, dict) else []
    for line in lines("\n".join(f"{item}\t{reason}" for item in values if isinstance(item, str) and item)):
        pattern, tab, tail = line.partition("\t")
        if not tab:
            tail = line
        if not safe_relative(pattern):
            stop(f"unsafe {source} path: {pattern}")
        protected.append((pattern, tail))
instructions = str_lines(policy, "agent_instructions")
if not required:
    stop("context policy required_context is empty")
if not protected:
    stop("context policy protected_paths is empty")

statuses = []
for value in required:
    rel = canonical(value)
    if rel is None:
        status = "outside"
    elif (root / rel).is_file():
        status = "present"
    else:
        status = "missing"
    statuses.append((rel, status))
    emit("required", value, rel or "")
    emit("required_status", status)
for value in recommended:
    emit("recommended", value)
for pattern, reason in protected:
    emit("protected", pattern, reason)
for text in instructions:
    emit("instruction", text)
if edit_path:
    kind, rel = classify_edit(edit_path)
    if kind == "inside":
        emit("relpath", rel)
    elif kind == "escape":
        emit("relpath_escape", edit_path)
    else:
        emit("relpath_outside", edit_path)
        if agent_instructions(edit_path):
            emit("relpath_instructions", edit_path)

if mode == "pack":
    if any(status != "present" for _, status in statuses):
        emit("pack", "skipped")
        sys.exit(0)
    content = {
        "schema": "agent-context-pack/v1",
        "generated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "policy_path": "docs/agent-configs/context-policy.json",
        "policy_sha256": sha256_file(policy_file),
        "agent_instructions_sha256": hashlib.sha256(
            "".join(text + "\n" for text in instructions).encode("utf-8", "surrogateescape")).hexdigest(),
        "required_context": [{"path": rel, "status": "present", "sha256": sha256_file(root / rel)}
                             for rel, _ in statuses],
        "protected_paths": [{"pattern": pattern, "reason": reason} for pattern, reason in protected],
        "detector_summary": os.environ.get("PS_DETECTOR_SUMMARY", ""),
    }
    pack_path = pathlib.Path(os.environ["PS_PACK"])
    current = read_json(pack_path)
    if (isinstance(current, dict) and list(current) == list(content)
            and all(current[key] == content[key] for key in content if key != "generated_at")):
        emit("pack", "unchanged")
        sys.exit(0)
    data = (json.dumps(content, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8", "surrogateescape")
    try:
        pack_path.parent.mkdir(parents=True, exist_ok=True)
        # Readers may open the pack at any time: write aside, then rename.
        fd, tmp = tempfile.mkstemp(prefix=pack_path.name + ".", dir=str(pack_path.parent))
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
        os.replace(tmp, pack_path)
    except OSError as exc:
        stop(f"cannot write context pack: {exc}")
    emit("pack", "written")
PY

load_policy() {
  load_policy_snapshot load
}

# Usage: load_policy_snapshot load|pack [EDIT_PATH]. Pack mode refreshes the
# context pack (only when the state dir is writable and required context is
# complete); EDIT_PATH is canonicalised into EDIT_RELPATH / EDIT_OUTSIDE.
load_policy_snapshot() {
  local mode="$1" edit_path="${2:-}" kind a b status="" summary=""
  REQUIRED_CONTEXT=()
  REQUIRED_CANONICAL=()
  REQUIRED_STATUS=()
  RECOMMENDED_CONTEXT=()
  PROTECTED_PATTERNS=()
  PROTECTED_REASONS=()
  AGENT_INSTRUCTIONS=()
  EDIT_RELPATH=""
  EDIT_OUTSIDE=false
  EDIT_ESCAPE=false
  EDIT_INSTRUCTIONS=false
  PACK_RESULT=""
  POLICY_FROM_SNAPSHOT=false
  [[ -f "$POLICY_FILE" ]] || fail "missing context policy: docs/agent-configs/context-policy.json"
  if ! command -v python3 >/dev/null 2>&1; then
    load_policy_without_python
    return
  fi
  [[ "$mode" != "pack" || "$STATE_WRITABLE" == "true" ]] || mode=load
  if [[ "$mode" == "pack" && -x "$DETECTOR" ]]; then
    summary="$("$DETECTOR" --summary 2>/dev/null || true)"
  fi
  while IFS= read -r -d '' kind && IFS= read -r -d '' a && IFS= read -r -d '' b; do
    case "$kind" in
      required) REQUIRED_CONTEXT+=("$a"); REQUIRED_CANONICAL+=("$b") ;;
      required_status) REQUIRED_STATUS+=("$a") ;;
      recommended) RECOMMENDED_CONTEXT+=("$a") ;;
      protected) PROTECTED_PATTERNS+=("$a"); PROTECTED_REASONS+=("$b") ;;
      instruction) AGENT_INSTRUCTIONS+=("$a") ;;
      relpath) EDIT_RELPATH="$a" ;;
      relpath_outside) EDIT_OUTSIDE=true ;;
      relpath_escape) EDIT_ESCAPE=true ;;
      relpath_instructions) EDIT_INSTRUCTIONS=true ;;
      pack) PACK_RESULT="$a" ;;
      error) fail "$a" ;;
      exit) status="$a" ;;
    esac
  done < <(PS_ROOT="$PROJECT_ROOT" PS_POLICY="$POLICY_FILE" PS_STACK="$PROJECT_TECH_STACK_FILE" PS_MODE="$mode" \
    PS_PACK="$CONTEXT_PACK" PS_EDIT_PATH="$edit_path" PS_DETECTOR_SUMMARY="$summary" \
    python3 -I -S -c "$POLICY_SNAPSHOT_PY"; printf 'exit\0%s\0\0' "$?")
  [[ "$status" == "0" ]] || fail "could not load the context policy (python3 exited ${status:-unknown})"
  POLICY_FROM_SNAPSHOT=true
}

load_policy_without_python() {
  REQUIRED_CONTEXT=()
  RECOMMENDED_CONTEXT=()
  PROTECTED_PATTERNS=()
  PROTECTED_REASONS=()
  AGENT_INSTRUCTIONS=()

  [[ -f "$POLICY_FILE" ]] || fail "missing context policy: docs/agent-configs/context-policy.json"
  local schema
  schema="$(policy_schema_value || true)"
  [[ "$schema" == "agent-context-policy/v1" ]] ||
    fail "context policy schema must be agent-context-policy/v1"

  local item line pattern reason
  while IFS= read -r item; do
    [[ -n "$item" ]] || continue
    validate_policy_path "$item" "context policy required_context"
    REQUIRED_CONTEXT+=("$item")
  done < <(policy_values required_context)

  while IFS= read -r item; do
    [[ -n "$item" ]] || continue
    validate_policy_path "$item" "context policy recommended_context"
    RECOMMENDED_CONTEXT+=("$item")
  done < <(policy_values recommended_context)

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    pattern="${line%%$'\t'*}"
    if [[ "$line" == *$'\t'* ]]; then
      reason="${line#*$'\t'}"
    else
      reason=""
    fi
    add_protected_pattern "$pattern" "$reason" "context policy protected_paths"
  done < <(policy_values protected_paths)

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    pattern="${line%%$'\t'*}"
    reason="${line#*$'\t'}"
    add_protected_pattern "$pattern" "$reason" "project tech-stack protected_paths"
  done < <(project_contract_values protected_paths)

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    pattern="${line%%$'\t'*}"
    reason="${line#*$'\t'}"
    add_protected_pattern "$pattern" "$reason" "project tech-stack generated_files"
  done < <(project_contract_values generated_files)

  while IFS= read -r item; do
    [[ -n "$item" ]] || continue
    AGENT_INSTRUCTIONS+=("$item")
  done < <(policy_values agent_instructions)

  [[ ${#REQUIRED_CONTEXT[@]} -gt 0 ]] || fail "context policy required_context is empty"
  [[ ${#PROTECTED_PATTERNS[@]} -gt 0 ]] || fail "context policy protected_paths is empty"
}

pattern_matches() {
  local pattern="$1"
  local path="$2"
  local prefix
  case "$pattern" in
    */\*\*)
      prefix="${pattern%/\*\*}"
      [[ "$path" == "$prefix" || "$path" == "$prefix/"* ]]
      ;;
    *'*'*|*'?'*|*'['*)
      # shellcheck disable=SC2053 # Project policy patterns intentionally use shell globs.
      [[ "$path" == $pattern ]]
      ;;
    *)
      [[ "$path" == "$pattern" ]]
      ;;
  esac
}

protected_reason_for_path() {
  local path="$1"
  local index=0
  while [[ "$index" -lt "${#PROTECTED_PATTERNS[@]}" ]]; do
    if pattern_matches "${PROTECTED_PATTERNS[$index]}" "$path"; then
      printf '%s\t%s' "${PROTECTED_PATTERNS[$index]}" "${PROTECTED_REASONS[$index]}"
      return 0
    fi
    index=$((index + 1))
  done
  return 1
}

changed_protected_paths() {
  command -v git >/dev/null 2>&1 || return 0
  git -C "$PROJECT_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  local relpath match pattern reason
  while IFS= read -r relpath; do
    [[ -n "$relpath" ]] || continue
    case "$relpath" in
      .agents/*|.tools/*) continue ;;
    esac
    if match="$(protected_reason_for_path "$relpath")"; then
      pattern="${match%%$'\t'*}"
      if [[ "$match" == *$'\t'* ]]; then
        reason="${match#*$'\t'}"
      else
        reason=""
      fi
      printf '%s\t%s\t%s\n' "$relpath" "$pattern" "$reason"
    fi
  done < <(git -C "$PROJECT_ROOT" diff --name-only HEAD -- 2>/dev/null || true)
}

is_bootstrap_generated_base() {
  local relpath="$1"
  case "$relpath" in
    AGENTS.md|CLAUDE.md|.gitignore)
      return 0
      ;;
    .claude/README.md|.claude/settings.json|.claude/commands/*)
      return 0
      ;;
    .codex/*)
      return 0
      ;;
    .agents/skills/*)
      return 0
      ;;
    docs/agent-configs/*)
      return 0
      ;;
    docs/superpowers/specs/*|docs/superpowers/plans/*)
      return 0
      ;;
    scripts/agent-*.sh|scripts/agent-tier.py|scripts/agent-resources.py|scripts/detect-agent-tech-stack.sh|scripts/verify-ai-deps.sh|\
    scripts/harness-kit.sh|scripts/githooks/pre-push|scripts/install-git-hooks.sh|.cursor/rules/mobile-optimization.mdc|.windsurf/rules/mobile-optimization.md)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

pending_bootstrap_generated_candidate() {
  # Probe the kit's directories by their project names. Do not follow links
  # recursively or walk a linked directory outside the project.
  local root="$PROJECT_ROOT" dir physical candidate rel key seen=$'\n'
  local catalog=docs/agent-configs/bootstrap-multi-agent-project
  for dir in "$root" "$root"/{.claude,.claude/commands,.claude/commands/codex,.codex,scripts,scripts/githooks} \
    "$root"/{.cursor,.windsurf}/rules "$root"/docs/{agent-configs,superpowers/specs,superpowers/plans} \
    "$root/$catalog" "$root/$catalog"/{schemas,templates/base,templates/ci,templates/overlays,templates/tool-contract,templates/workflows/*} \
    "$root"/{.agents/skills,"$catalog"/templates/skills}/*{,/*}; do
    [[ -d "$dir" ]] || continue
    physical="$(cd "$dir" && pwd -P)" || continue
    [[ "$physical" == "$root" || "$physical" == "$root"/* ]] || continue
    case "${physical#"$root"}/" in
      */.git/*|*/.tools/*|*/.gradle*/*|*/build/*|*/node_modules/*|*/vendor/*|*/Pods/*) continue ;;
    esac
    for candidate in "$dir"/*.generated.* "$dir"/.gitignore.generated.*; do
      [[ -f "$candidate" && ! -L "$candidate" && "${candidate##*.}" =~ ^[0-9]{8}-?[0-9]{6}$ ]] || continue
      rel="${candidate#"$root"/}"
      is_bootstrap_generated_base "${rel%.generated.*}" || continue
      key="$physical/${candidate##*/}"
      [[ "$seen" != *$'\n'"$key"$'\n'* ]] || continue
      seen+="$key"$'\n'
      printf '%s\n' "$rel"
      [[ "${1:-}" == all ]] || return 0
    done
  done
  [[ -n "${seen#*$'\n'}" ]]
}

append_ack_log() {
  local relpath="$1"
  local pattern="$2"
  local reason="$3"
  local ack="$4"
  local escaped_pattern escaped_reason escaped_ack
  if [[ "$STATE_WRITABLE" != "true" ]]; then
    warn "state dir not writable; skipping ack log"
    return 0
  fi
  if [[ "$relpath" == *$'\r'* || "$relpath" == *$'\n'* || "$relpath" == *$'\t'* ]]; then
    warn "ack path contains a tab/newline; acknowledgement will not be reusable"
    return 0
  fi
  escaped_pattern="$(tsv_escape "$pattern")"
  escaped_reason="$(tsv_escape "$reason")"
  escaped_ack="$(tsv_escape "$ack")"
  # A new log and state dir are yours only; ack_log_usable trusts a log in a
  # temp dir only when nobody else can write it.
  (
    umask 077
    mkdir -p "$(dirname "$ACK_LOG")"
    # An older release made the temp dirs with the process umask; close yours.
    case "$ACK_LOG" in
      */agent-bootstrap-state/*/guard-ack.log)
        for dir in "$(dirname "$ACK_LOG")" "$(dirname "$(dirname "$ACK_LOG")")"; do
          [[ ! -O "$dir" || -L "$dir" ]] || chmod go-w "$dir" 2>/dev/null || true
        done
        ;;
    esac
    printf '%s\tpath=%s\tpattern=%s\treason=%s\tack=%s\n' \
      "$(utc_now)" \
      "$relpath" \
      "$escaped_pattern" \
      "$escaped_reason" \
      "$escaped_ack" >> "$ACK_LOG"
  )
}

# Where the guard runs, for its events. A hook names the host it serves
# (AGENT_GUARD_HOST); a direct call is read like host_name in agent-tier.py.
guard_host() {
  case "${AGENT_GUARD_HOST:-}" in
    claude|codex)
      printf '%s' "$AGENT_GUARD_HOST"
      return 0
      ;;
  esac
  if [[ -n "${CODEX_THREAD_ID:-}" || "${CODEX_HARNESS_SESSION:-}" == "1" ]]; then
    printf 'codex'
  elif [[ "${CLAUDECODE:-}" == "1" || -n "${CLAUDE_CODE_SESSION_ID:-}" ]]; then
    printf 'claude'
  else
    printf 'terminal'
  fi
}

# One edit_guard event for each denial and each acknowledgement, so stats
# shows how often the guard was opened. Pure bash: no interpreter is started
# on the edit path. The doctor's self-test (AGENT_GUARD_SELFTEST=1) logs nothing.
append_edit_guard_event() {
  local action="$1" relpath="$2" pattern="$3"
  [[ "$STATE_WRITABLE" == "true" && "${AGENT_GUARD_SELFTEST:-}" != "1" ]] || return 0
  mkdir -p "$(dirname "$SESSION_EVENTS")" 2>/dev/null || return 0
  # The log stays valid UTF-8: a path that is not gets ? for each byte
  # outside printable ASCII.
  if ! printf '%s' "$relpath" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; then
    relpath="$(printf '%s' "$relpath" | LC_ALL=C tr -c ' -~' '?')"
  fi
  printf '{"schema":"agent-guard-event/v2","event":"edit_guard","generated_at":"%s","action":"%s","path":"%s","pattern":"%s","host":"%s"}\n' \
    "$(utc_now)" "$action" "$(json_escape "$relpath")" "$(json_escape "$pattern")" "$(guard_host)" \
    >>"$SESSION_EVENTS" 2>/dev/null || true
}

ack_log_usable() {
  local relpath="$1"
  local ttl="${AGENT_GUARD_ACK_TTL_SECONDS:-3600}" key tmp_log shared_log primary_kind=state
  [[ "$ttl" =~ ^-?[0-9]+$ ]] ||
    fail "invalid AGENT_GUARD_ACK_TTL_SECONDS: $ttl"
  # Codex keeps .agents/ read-only in its sandbox, so an ack from a Codex
  # shell lands in the TMPDIR (or /tmp) state dir, while the hook runs outside
  # the sandbox and uses .agents/state. Read those logs too. A log in a temp
  # dir counts only when it is private, also when it is the current state.
  key="$(printf '%s' "$PROJECT_ROOT" | cksum | tr -d ' \t')"
  tmp_log="${TMPDIR:-/tmp}/agent-bootstrap-state/$key/guard-ack.log"
  shared_log="/tmp/agent-bootstrap-state/$key/guard-ack.log"
  [[ "$ACK_LOG" != "$tmp_log" && "$ACK_LOG" != "$shared_log" ]] || primary_kind=temp
  [[ -r "$ACK_LOG" || -r "$tmp_log" || -r "$shared_log" ]] || return 1
  python3 -I -S - "$relpath" "$ttl" "$ACK_LOG" "$primary_kind" "$tmp_log" temp "$shared_log" temp <<'PY'
import calendar
import datetime
import os
import re
import stat
import sys
import time

target_path = sys.argv[1]
ttl = int(sys.argv[2], 10)
timestamp_pattern = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\Z")
latest = None

if ttl <= 0:
    sys.exit(1)


class Untrusted(Exception):
    pass


def private(fd, kind):
    status = os.fstat(fd)
    if not kind(status.st_mode) or status.st_uid != os.getuid() or status.st_mode & 0o022:
        raise Untrusted()


def open_temp_log(path):
    # A temp dir may be shared. Walk agent-bootstrap-state/<key>/guard-ack.log
    # without following links, and check each opened descriptor: yours, and
    # nobody else can write it. A swap between check and read cannot pass.
    state_dir, name = os.path.split(path)
    parent, key = os.path.split(state_dir)
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    parent_fd = os.open(parent, flags)
    try:
        private(parent_fd, stat.S_ISDIR)
        dir_fd = os.open(key, flags, dir_fd=parent_fd)
    finally:
        os.close(parent_fd)
    try:
        private(dir_fd, stat.S_ISDIR)
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
    finally:
        os.close(dir_fd)
    try:
        private(fd, stat.S_ISREG)
    except BaseException:
        os.close(fd)
        raise
    return os.fdopen(fd, "r", encoding="utf-8", newline="")


seen_paths = set()
seen_files = set()
args = sys.argv[3:]
for log_path, kind in zip(args[0::2], args[1::2]):
    if log_path in seen_paths:
        continue
    seen_paths.add(log_path)
    try:
        handle = open_temp_log(log_path) if kind == "temp" else open(log_path, "r", encoding="utf-8", newline="")
    except FileNotFoundError:
        continue
    except (OSError, Untrusted):
        if kind == "temp":
            print("agent-guard: warn: ignoring ack log %s: not yours, a link, or others can write it" % log_path,
                  file=sys.stderr)
        continue
    with handle:
        status = os.fstat(handle.fileno())
        if (status.st_dev, status.st_ino) in seen_files:
            continue
        seen_files.add((status.st_dev, status.st_ino))
        try:
            for raw_line in handle:
                line = raw_line[:-1] if raw_line.endswith("\n") else raw_line
                if "\r" in line:
                    continue
                fields = line.split("\t")
                if len(fields) != 5:
                    continue
                if not fields[1].startswith("path="):
                    continue
                if not fields[2].startswith("pattern="):
                    continue
                if not fields[3].startswith("reason="):
                    continue
                if not fields[4].startswith("ack=") or fields[4][4:] == "":
                    continue
                if not timestamp_pattern.fullmatch(fields[0]):
                    continue
                try:
                    parsed = datetime.datetime.strptime(fields[0], "%Y-%m-%dT%H:%M:%SZ")
                except ValueError:
                    continue
                if fields[1][len("path="):] != target_path:
                    continue
                epoch = calendar.timegm(parsed.timetuple())
                if latest is None or epoch > latest:
                    latest = epoch
        except (OSError, UnicodeError):
            continue

if latest is not None and int(time.time()) - latest <= ttl:
    sys.exit(0)
sys.exit(1)
PY
}

required_context_json() {
  local first=true
  local relpath rel_canonical path status digest
  printf '['
  for relpath in "${REQUIRED_CONTEXT[@]}"; do
    rel_canonical="$(canonical_project_relpath "$relpath")"
    path="$PROJECT_ROOT/$rel_canonical"
    if [[ -f "$path" ]]; then
      status="present"
      digest="$(hash_file "$path")"
    else
      status="missing"
      digest=""
    fi
    if [[ "$first" == "true" ]]; then
      first=false
    else
      printf ','
    fi
    printf '{"path":"%s","status":"%s","sha256":"%s"}' \
      "$(json_escape "$rel_canonical")" \
      "$(json_escape "$status")" \
      "$(json_escape "$digest")"
  done
  printf ']'
}

protected_paths_json() {
  local first=true
  local index=0
  printf '['
  while [[ "$index" -lt "${#PROTECTED_PATTERNS[@]}" ]]; do
    if [[ "$first" == "true" ]]; then
      first=false
    else
      printf ','
    fi
    printf '{"pattern":"%s","reason":"%s"}' \
      "$(json_escape "${PROTECTED_PATTERNS[$index]}")" \
      "$(json_escape "${PROTECTED_REASONS[$index]}")"
    index=$((index + 1))
  done
  printf ']'
}

agent_instructions_sha256() {
  local instruction
  for instruction in "${AGENT_INSTRUCTIONS[@]}"; do
    printf '%s\n' "$instruction"
  done | hash_text
}

detector_summary_json() {
  local summary=""
  if [[ -x "$DETECTOR" ]]; then
    summary="$("$DETECTOR" --summary 2>/dev/null || true)"
  fi
  printf '"%s"' "$(json_escape "$summary")"
}

ensure_required_context() {
  [[ "$POLICY_FROM_SNAPSHOT" == "true" ]] || { ensure_required_context_without_python; return; }
  local missing=0 index=0
  while [[ "$index" -lt "${#REQUIRED_CONTEXT[@]}" ]]; do
    case "${REQUIRED_STATUS[$index]}" in
      outside) fail "path outside project root: ${REQUIRED_CONTEXT[$index]}" ;;
      missing)
        warn "missing required context: ${REQUIRED_CANONICAL[$index]}"
        missing=$((missing + 1))
        ;;
    esac
    index=$((index + 1))
  done
  [[ "$missing" -eq 0 ]] || fail "required context is incomplete"
}

ensure_required_context_without_python() {
  local missing=0
  local relpath rel_canonical path
  for relpath in "${REQUIRED_CONTEXT[@]}"; do
    rel_canonical="$(canonical_project_relpath "$relpath")"
    path="$PROJECT_ROOT/$rel_canonical"
    if [[ ! -f "$path" ]]; then
      warn "missing required context: $rel_canonical"
      missing=$((missing + 1))
    fi
  done
  if [[ "$missing" -gt 0 ]]; then
    fail "required context is incomplete"
  fi
}

write_context_pack() {
  if [[ "$STATE_WRITABLE" != "true" ]]; then
    warn "state dir not writable ($STATE_DIR); guard advisory-only, skipping context pack"
    return 0
  fi
  local policy_hash pack_tmp
  policy_hash="$(hash_file "$POLICY_FILE")"
  mkdir -p "$(dirname "$CONTEXT_PACK")"
  # check, doctor, pre-final and host hooks may read the pack while preflight
  # runs: build it aside and rename it into place, never truncate it in place.
  pack_tmp="$(mktemp "$CONTEXT_PACK.XXXXXX")"
  {
    printf '{"schema":"agent-context-pack/v1"'
    printf ',"generated_at":"%s"' "$(json_escape "$(utc_now)")"
    printf ',"policy_path":"docs/agent-configs/context-policy.json"'
    printf ',"policy_sha256":"%s"' "$(json_escape "$policy_hash")"
    printf ',"agent_instructions_sha256":"%s"' "$(json_escape "$(agent_instructions_sha256)")"
    printf ',"required_context":'
    required_context_json
    printf ',"protected_paths":'
    protected_paths_json
    printf ',"detector_summary":'
    detector_summary_json
    printf '}\n'
  } > "$pack_tmp"
  mv -f "$pack_tmp" "$CONTEXT_PACK"
}

check_context_pack_freshness() {
  if [[ "$STATE_WRITABLE" != "true" ]]; then
    warn "state dir not writable; skipping context-pack freshness check (advisory)"
    return 0
  fi
  [[ -f "$CONTEXT_PACK" ]] || fail "missing context pack; run scripts/agent-guard.sh preflight"
  command -v python3 >/dev/null 2>&1 ||
    fail "python3 is required to verify context-pack freshness"
  local current_policy_hash
  current_policy_hash="$(hash_file "$POLICY_FILE")"
  python3 -I -S - "$PROJECT_ROOT" "$CONTEXT_PACK" "$current_policy_hash" <<'PY'
import hashlib
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1]).resolve()
pack_path = pathlib.Path(sys.argv[2])
current_policy_hash = sys.argv[3]
errors = []


def safe_relative(value):
    if not isinstance(value, str) or not value:
        return False
    path = pathlib.PurePosixPath(value)
    if path.is_absolute():
        return False
    if any(part in ("", ".", "..") for part in path.parts):
        return False
    if any(ord(ch) < 32 for ch in value):
        return False
    return True


try:
    pack = json.loads(pack_path.read_text(encoding="utf-8"))
except Exception as exc:
    print(f"stale context pack: cannot read context pack: {exc}", file=sys.stderr)
    sys.exit(1)

if pack.get("schema") != "agent-context-pack/v1":
    errors.append("stale context pack: schema is not agent-context-pack/v1")
if pack.get("policy_sha256") != current_policy_hash:
    errors.append("stale context pack: context-policy.json changed")

entries = pack.get("required_context")
if not isinstance(entries, list):
    errors.append("stale context pack: required_context is missing")
    entries = []

for entry in entries:
    if not isinstance(entry, dict):
        errors.append("stale context pack: required_context entry is not an object")
        continue
    rel = entry.get("path")
    if not safe_relative(rel):
        errors.append(f"stale context pack: unsafe required context path {rel!r}")
        continue
    candidate = (root / rel).resolve(strict=False)
    try:
        candidate.relative_to(root)
    except ValueError:
        errors.append(f"stale context pack: required context escapes project root: {rel}")
        continue
    if candidate.is_file():
        status = "present"
        digest = hashlib.sha256(candidate.read_bytes()).hexdigest()
    else:
        status = "missing"
        digest = ""
    if status != entry.get("status") or digest != entry.get("sha256"):
        errors.append(f"stale required context: {rel}")

if errors:
    for error in errors:
        print(f"agent-guard: ERROR: {error}", file=sys.stderr)
    sys.exit(1)
PY
}

preflight() {
  load_policy_snapshot pack
  ensure_required_context
  if [[ "$POLICY_FROM_SNAPSHOT" != "true" ]]; then
    write_context_pack
  elif [[ "$STATE_WRITABLE" != "true" ]]; then
    warn "state dir not writable ($STATE_DIR); guard advisory-only, skipping context pack"
  fi
  printf 'agent-guard: preflight ok (context_pack=%s)\n' "$(context_pack_display)"
}

check_guard() {
  load_policy
  ensure_required_context
  if [[ -f "$CONTEXT_PACK" ]]; then
    check_context_pack_freshness
  fi
  printf 'agent-guard: check ok (configuration only; workspace alignment not evaluated)\n'
}

pre_edit() {
  local strict=true
  local use_ack_log=false
  local ack=""
  local raw_path=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --strict)
        strict=true
        shift
        ;;
      --advisory)
        strict=false
        shift
        ;;
      --ack)
        ack="${2:-}"
        [[ -n "$ack" ]] || fail "--ack requires text"
        shift 2
        ;;
      --use-ack-log)
        use_ack_log=true
        shift
        ;;
      --workspace-checked)
        shift
        ;;
      --)
        shift
        raw_path="${1:-}"
        shift || true
        ;;
      -*)
        fail "unknown pre-edit option: $1"
        ;;
      *)
        if [[ -n "$raw_path" ]]; then
          fail "pre-edit accepts exactly one path"
        fi
        raw_path="$1"
        shift
        ;;
    esac
  done
  [[ -n "$raw_path" ]] || fail "pre-edit requires a path"
  # pre-edit also refreshes the context pack, so an Edit call needs no preflight.
  load_policy_snapshot pack "$raw_path"
  ensure_required_context
  local relpath="" canonical_path match pattern reason ack_source
  [[ "$EDIT_ESCAPE" != "true" ]] || fail "path escapes the project root (symlink or ..): $raw_path"
  [[ "$EDIT_INSTRUCTIONS" != "true" ]] || instructions_edit "$raw_path"
  [[ "$EDIT_OUTSIDE" != "true" ]] || outside_edit "$raw_path"
  if [[ "$POLICY_FROM_SNAPSHOT" == "true" ]]; then
    relpath="$EDIT_RELPATH"
  else
    if outside_lexical "$raw_path"; then
      ! instructions_lexical "$raw_path" || instructions_edit "$raw_path"
      outside_edit "$raw_path"
    fi
    IFS= read -r -d '' relpath < <(canonical_project_relpath "$raw_path" && printf '\0') ||
      fail "path escapes the project root (symlink or ..): $raw_path"
  fi
  canonical_path="$PROJECT_ROOT/$relpath"
  [[ "$relpath" == "." ]] && canonical_path="$PROJECT_ROOT"
  if match="$(protected_reason_for_path "$relpath")"; then
    pattern="${match%%$'\t'*}"
    if [[ "$match" == *$'\t'* ]]; then
      reason="${match#*$'\t'}"
    else
      reason=""
    fi
    ack_source=none
    if [[ "$strict" == "true" && -n "$ack" ]]; then
      append_ack_log "$relpath" "$pattern" "$reason" "$ack"
      append_edit_guard_event acknowledged "$relpath" "$pattern"
      ack_source=ack
    elif [[ "$strict" == "true" && "$use_ack_log" == "true" ]]; then
      if [[ "$relpath" != *$'\r'* && "$relpath" != *$'\n'* && "$relpath" != *$'\t'* ]] &&
        ack_log_usable "$relpath"; then
        ack_source=log
      elif [[ "$STATE_WRITABLE" != "true" ]]; then
        warn "ack log unavailable; protected edit allowed advisory-only"
        ack_source=advisory
      fi
    elif [[ "$strict" != "true" ]]; then
      ack_source=advisory
    fi
    printf 'path=%s protected_path=true pattern=%s reason=%s ack_source=%s\n' \
      "$(json_escape "$relpath")" \
      "$(json_escape "$pattern")" \
      "$(json_escape "$reason")" \
      "$ack_source"
    if [[ "$ack_source" == "none" ]]; then
      append_edit_guard_event denied "$relpath" "$pattern"
      deny "$canonical_path"
    fi
  else
    printf 'path=%s protected_path=false\n' "$(json_escape "$relpath")"
  fi
}

context_pack_policy_hash() {
  if command -v python3 >/dev/null 2>&1 && [[ -f "$CONTEXT_PACK" ]]; then
    python3 -I -S - "$CONTEXT_PACK" <<'PY'
import json
import pathlib
import sys
doc = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
print(doc.get("policy_sha256", ""))
PY
    return 0
  fi
  sed -n 's/.*"policy_sha256":"\([^"]*\)".*/\1/p' "$CONTEXT_PACK" | head -n1
}

lock_value() {
  local key="$1"
  local file="$PROJECT_ROOT/docs/agent-configs/agent-bootstrap.lock.json"
  [[ -f "$file" ]] || return 0
  command -v python3 >/dev/null 2>&1 || fail "python3 is required to read bootstrap lock"
  python3 -I -S - "$file" "$key" <<'PY' 2>/dev/null || true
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

check_detector_summary_drift() {
  local strict="$1"
  [[ -x "$DETECTOR" ]] || { warn "missing detector; skipping stack drift check"; return 0; }
  local expected actual summary
  expected="$(lock_value detector_summary_sha256)"
  [[ -n "$expected" ]] || { warn "missing detector_summary_sha256 in bootstrap lock"; return 0; }
  summary="$("$DETECTOR" --summary 2>/dev/null || true)"
  actual="$(printf '%s' "$summary" | hash_text)"
  if [[ "$expected" != "$actual" ]]; then
    if [[ "$strict" == "true" ]]; then
      fail "detector summary drifted from bootstrap lock; run scripts/detect-agent-tech-stack.sh --markdown and refresh with agent-refresh (the kit home bootstrap-multi-agent-project.sh --target . --refresh-lock)"
    fi
    warn "detector summary drifted from bootstrap lock; refresh intentionally before completion"
  fi
}

append_pre_final_event() {
  local gate_status="$1"
  local verification_ran="${2:-false}"
  [[ "$STATE_WRITABLE" == "true" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  SESSION_EVENTS="$SESSION_EVENTS" VERIFY_REPORT="$VERIFY_REPORT" GATE_STATUS_VALUE="$gate_status" VERIFICATION_RAN="$verification_ran" PROJECT_ROOT="$PROJECT_ROOT" TIER_BLOCK="$TIER_BLOCK" python3 -I -S - <<'PY'
import json
import os
import pathlib
import re
import subprocess
import time

events_path = pathlib.Path(os.environ["SESSION_EVENTS"])
verify_path = pathlib.Path(os.environ["VERIFY_REPORT"])
root = pathlib.Path(os.environ.get("PROJECT_ROOT", "."))
ran = os.environ.get("VERIFICATION_RAN") == "true"
verification = {"ran": ran, "available": False, "status": "none"}
if ran and verify_path.is_file():
    try:
        doc = json.loads(verify_path.read_text(encoding="utf-8"))
        verification = {
            "ran": True,
            "status": doc.get("status", "none"),
            "summary": doc.get("summary", {}),
            "available": True,
            "report_path": str(verify_path),
        }
    except Exception as exc:
        verification = {"ran": True, "available": False, "status": "error", "error": str(exc)}

gate = os.environ["GATE_STATUS_VALUE"]
if verification.get("status") == "fail" and gate == "pass":
    gate = "warn"


def count_changed_files(project_root):
    try:
        result = subprocess.run(
            ["git", "-C", str(project_root), "status", "--porcelain"],
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=5,
        )
    except Exception:
        return None
    if result.returncode != 0:
        return None
    return sum(1 for line in result.stdout.splitlines() if line.strip())


def estimate_tokens(size, words):
    # Same estimate as scripts/verify-ai-deps.sh: the larger of bytes/4 and words*1.3.
    return int(max(size / 4, words * 1.3))


USER_OWNED_CONTEXT = {"docs/agent-configs/project-brief.md", "docs/agent-configs/project-agent-context.md"}
# USER regions and detector-filled managed blocks hold project content.
PROJECT_BLOCK_MARKER = re.compile(
    rb"<!-- (BEGIN|END) (USER:|MANAGED: multi-agent-bootstrap:"
    rb"(detected-stack|detected-modules|verification-candidates|detection-warnings) )"
)


def split_tokens_for_file(project_root, relpath):
    """(kit, project) estimates, split as scripts/verify-ai-deps.sh does."""
    path = project_root / relpath
    if not path.is_file():
        return 0, 0
    try:
        data = path.read_bytes()
    except Exception:
        return 0, 0
    if relpath in USER_OWNED_CONTEXT:
        return 0, estimate_tokens(len(data), len(data.split()))
    kit = [0, 0]
    project = [0, 0]
    in_user = False
    for line in data.split(b"\n")[: -1 if data.endswith(b"\n") else None]:
        marker = PROJECT_BLOCK_MARKER.search(line)
        if marker:
            part, in_user = kit, marker.group(1) == b"BEGIN"
        else:
            part = project if in_user else kit
        part[0] += len(line) + 1
        part[1] += len(line.split())
    return estimate_tokens(*kit), estimate_tokens(*project)


def core_startup_token_estimate(project_root):
    relpaths = (
        "AGENTS.md",
        "docs/agent-configs/project-agent-context.md",
        "docs/agent-configs/project-brief.md",
    )
    parts = [split_tokens_for_file(project_root, relpath) for relpath in relpaths]
    kit = sum(part[0] for part in parts)
    return {"core_startup": kit + sum(part[1] for part in parts), "core_startup_kit": kit}


event = {
    "schema": "agent-guard-event/v2",
    "event": "pre_final",
    "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "mode": (
        os.environ.get("AGENT_GUARD_MODE")
        or os.environ.get("CODEX_MODE")
        or os.environ.get("CLAUDE_MODE")
        or os.environ.get("AGENT_MODE")
        or "unknown"
    ),
    "files_changed": count_changed_files(root),
    "token_estimate": core_startup_token_estimate(root),
    "gate_status": gate,
    "verification": verification,
}
if os.environ.get("TIER_BLOCK"):
    try:
        event["tier"] = json.loads(os.environ["TIER_BLOCK"])
    except ValueError:
        pass
events_path.parent.mkdir(parents=True, exist_ok=True)
with events_path.open("a", encoding="utf-8") as handle:
    handle.write(json.dumps(event, separators=(",", ":")) + "\n")
PY
}

append_skill_note_event() {
  local skill="$1"
  [[ "$STATE_WRITABLE" == "true" ]] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  SESSION_EVENTS="$SESSION_EVENTS" SKILL_NAME="$skill" python3 -I -S - <<'PY'
import json
import os
import pathlib
import time

events_path = pathlib.Path(os.environ["SESSION_EVENTS"])
event = {
    "schema": "agent-guard-event/v2",
    "event": "skill_note",
    "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "skill": os.environ["SKILL_NAME"],
    "telemetry": "self-report",
    "measurement": "convention",
    "mode": (
        os.environ.get("AGENT_GUARD_MODE")
        or os.environ.get("CODEX_MODE")
        or os.environ.get("CLAUDE_MODE")
        or os.environ.get("AGENT_MODE")
        or "unknown"
    ),
}
events_path.parent.mkdir(parents=True, exist_ok=True)
with events_path.open("a", encoding="utf-8") as handle:
    handle.write(json.dumps(event, separators=(",", ":")) + "\n")
PY
}

skill_note() {
  local skill="${1:-}"
  [[ -n "$skill" ]] || fail "skill-note requires a skill name"
  [[ "${2:-}" == "" ]] || fail "skill-note accepts exactly one skill name"
  case "$skill" in
    mobile-optimization) ;;
    *) fail "unsupported skill-note skill: $skill" ;;
  esac
  append_skill_note_event "$skill" || true
  printf 'agent-guard: skill-note recorded skill=%s telemetry=self-report measurement=convention\n' "$skill"
}

closeout_trap() {
  local code=$?
  trap - EXIT
  [[ "$EMIT_CLOSEOUT" == "true" ]] || exit "$code"
  [[ "$code" -ne 0 ]] && GATE_STATUS=fail
  append_pre_final_event "$GATE_STATUS" "$RUN_VERIFY_FLAG" || true
  exit "$code"
}

# Command source and grading are centralized in the Python runner below (single
# source of truth). Commands come from the contract's `verification[]` when it
# declares any (class = the entry's `scope`, default fast), otherwise from the
# detector (class guessed by `command_class`). A command is skipped when it is
# empty, contains a token-shaped placeholder such as `<scheme>`, starts with
# "Add project-specific", is a discovery command (`-list`, `--version`, `--help`)
# or is full-class under the default `fast` scope. Runner exit codes: 0 pass,
# 1 fail, 2 error, 3 budget exhausted, 4 unverified (no command ran).

# Report file: last-verify-report.json, or a safe AGENT_GUARD_VERIFY_REPORT_NAME
# so other callers (Stop hook, baseline) never overwrite pre-final evidence. The
# suffix rule keeps other state files (context-pack.json, ...) out of reach.
select_verify_report() {
  local name="${AGENT_GUARD_VERIFY_REPORT_NAME:-}" pattern='^[a-z0-9-]+-(verify|report)\.json$'
  [[ -n "$name" ]] || return 0
  [[ "$name" =~ $pattern ]] ||
    fail "AGENT_GUARD_VERIFY_REPORT_NAME must match ^[a-z0-9-]+-(verify|report)\\.json\$ (got: $name)"
  VERIFY_REPORT="$STATE_DIR/$name"
}

# Sets TREE_COMMIT (HEAD, empty when none) and TREE_DIRTY (true|false) for the
# tree that verification evidence describes. A tree whose status cannot be
# read (no Git, timeout) is unknown, so it counts as dirty, never clean.
read_tree_state() {
  local state=""
  state="$(PROJECT_ROOT="$PROJECT_ROOT" python3 -I -S - <<'PY'
import os
import subprocess


def git_output(*args):
    try:
        result = subprocess.run(
            ["git", "-C", os.environ["PROJECT_ROOT"], *args],
            env=dict(os.environ, GIT_OPTIONAL_LOCKS="0"),
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=30,
        )
    except Exception:
        return None
    return result.stdout if result.returncode == 0 else None


status_lines = git_output("status", "--porcelain")
print((git_output("rev-parse", "--verify", "-q", "HEAD") or "").strip())
print("true" if status_lines is None or status_lines.strip() else "false")
PY
)" || state=""
  TREE_COMMIT="" TREE_DIRTY=""
  {
    IFS= read -r TREE_COMMIT || true
    IFS= read -r TREE_DIRTY || true
  } <<<"$state"
  [[ "$TREE_DIRTY" == "false" ]] || TREE_DIRTY=true
}

# Makes VERIFY_REPORT absolute and removes a report left by an earlier run, so
# it is never read as this run's evidence (best effort without a writable state).
reset_verify_report() {
  local dir abs
  dir="$(dirname "$VERIFY_REPORT")"
  if [[ "$STATE_WRITABLE" == "true" ]]; then
    mkdir -p "$dir" 2>/dev/null || true
  fi
  if abs="$(cd "$dir" 2>/dev/null && pwd -P)"; then
    VERIFY_REPORT="$abs/${VERIFY_REPORT##*/}"
  fi
  rm -f "$VERIFY_REPORT" 2>/dev/null || true
}

# Nothing ran, so it is never a pass: strict mode fails with exit 4
# (unverified); advisory mode warns.
no_verification_ran() {
  local strict="$1" reason="$2" fix="$3"
  warn "$reason; skipping verification execution"
  if [[ "$strict" == "true" ]]; then
    GATE_STATUS=fail
    printf 'agent-guard: ERROR: unverified: no verification command ran (0 skipped); %s\n' "$fix" >&2
    return 4
  fi
  GATE_STATUS=warn
  VERIFY_ADVISORY_PROBLEM=true
  warn "no verification command ran in advisory mode (unverified); gate_status=warn"
  return 0
}

# Prints yes when the contract declares a verification entry, invalid when it
# is unreadable JSON, otherwise no.
contract_verification_state() {
  [[ -f "$PROJECT_TECH_STACK_FILE" ]] || { printf 'no\n'; return 0; }
  python3 -I -S - "$PROJECT_TECH_STACK_FILE" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        doc = json.load(handle)
except Exception:
    print("invalid")
    sys.exit(0)
entries = doc.get("verification") if isinstance(doc, dict) else None
print("yes" if isinstance(entries, list) and entries else "no")
PY
}

run_detected_verification() {
  local strict="$1"
  local verify_scope="$2"
  VERIFY_CODE=0
  reset_verify_report
  if [[ "$STATE_WRITABLE" != "true" ]]; then
    no_verification_ran "$strict" "state dir not writable" \
      "set AGENT_STATE_DIR to a writable directory" || VERIFY_CODE=$?
    return 0
  fi
  command -v python3 >/dev/null 2>&1 || fail "python3 is required to run detected verification"
  local detector_json="" code=0 total contract_state runner_mode=run report_tier=""
  # pre-final's tier check, known before the run, is written with the report.
  [[ "$TIER_STATUS" == "none" ]] || report_tier="$TIER_BLOCK"
  contract_state="$(contract_verification_state)"
  if [[ "$contract_state" == "no" ]]; then
    if [[ -x "$DETECTOR" ]]; then
      detector_json="$("$DETECTOR" --json 2>/dev/null || true)"
    else
      # Nothing can run: the runner only records an unverified report, so a
      # caller reading it sees "unverified" rather than a missing report.
      runner_mode=record-unverified
    fi
  fi
  [[ -n "$TREE_DIRTY" ]] || read_tree_state
  mkdir -p "$VERIFY_LOG_DIR"
  total="${AGENT_GUARD_VERIFY_TOTAL_TIMEOUT_SECONDS:-}"
  if [[ -z "$total" ]]; then
    if [[ "$verify_scope" == "full" ]]; then
      total="$VERIFY_TOTAL_DEFAULT_FULL"
    else
      total="$VERIFY_TOTAL_DEFAULT_FAST"
    fi
  fi
  VERIFY_TASK="${3:-}" \
  VERIFY_REFRESH="${4:-false}" \
  VERIFY_RESOURCES="$SCRIPT_DIR/agent-resources.py" \
  RUNNER_MODE="$runner_mode" \
  TREE_COMMIT="$TREE_COMMIT" \
  TREE_DIRTY="$TREE_DIRTY" \
  BASELINE_KEY="$BASELINE_KEY" \
  BASELINE_TOOLCHAIN="$BASELINE_TOOLCHAIN" \
  CONTRACT_STATE="$contract_state" \
  CONTRACT_PATH="$PROJECT_TECH_STACK_FILE" \
  DETECTOR_JSON="$detector_json" \
  VERIFY_REPORT="$VERIFY_REPORT" \
  VERIFY_LOG_DIR="$VERIFY_LOG_DIR" \
  VERIFY_TIMEOUT_SECONDS="$VERIFY_TIMEOUT_SECONDS" \
  VERIFY_TOTAL_TIMEOUT_SECONDS="$total" \
  VERIFY_SCOPE="$verify_scope" \
  REPORT_TIER="$report_tier" \
  PROJECT_ROOT="$PROJECT_ROOT" \
  python3 -I -S - <<'PY' || code=$?
import contextlib
import json
import math
import os
import pathlib
import re
import signal
import shlex
import subprocess
import sys
import tempfile
import time

root = pathlib.Path(os.environ["PROJECT_ROOT"])
report_path = pathlib.Path(os.environ["VERIFY_REPORT"])
log_dir = pathlib.Path(os.environ["VERIFY_LOG_DIR"])
timeout = int(os.environ["VERIFY_TIMEOUT_SECONDS"])
total_timeout = int(os.environ.get("VERIFY_TOTAL_TIMEOUT_SECONDS", "0"))
scope = os.environ["VERIFY_SCOPE"]
log_dir.mkdir(parents=True, exist_ok=True)
results = []
summary = {"pass": 0, "fail": 0, "skipped": 0, "error": 0}
placeholder_token = re.compile(r"<[A-Za-z0-9_.:-]+>")
# Listing targets or printing versions/help proves nothing about the change.
discovery_flag = re.compile(r"(^|\s)(-list|--list|-version|--version|--help)(\s|$)")
deadline = time.time() + total_timeout if total_timeout > 0 else None
source = "detector" if os.environ.get("CONTRACT_STATE") == "no" else "contract"


# The tree this evidence describes (read_tree_state): HEAD and local changes.
commit = os.environ["TREE_COMMIT"]
dirty = os.environ["TREE_DIRTY"] != "false"


def diagnostic_escape(value):
    """Escape only characters that could break the one-line diagnostic."""
    escaped = []
    for char in str(value):
        code = ord(char)
        if char == "\\":
            escaped.append("\\\\")
        elif char == "\r":
            escaped.append("\\r")
        elif char == "\n":
            escaped.append("\\n")
        elif char == "\t":
            escaped.append("\\t")
        elif code < 0x20 or 0x7f <= code <= 0x9f:
            escaped.append(f"\\u{code:04x}")
        elif code in (0x2028, 0x2029):
            escaped.append(f"\\u{code:04x}")
        else:
            escaped.append(char)
    return "".join(escaped)


def write_report(status, extra=None):
    report = {
        "schema": "agent-guard-verification/v2",
        "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "scope": scope,
        "source": source,
        "commit": commit,
        "dirty": dirty,
        "status": status,
        "summary": summary,
        "results": results,
        "budget_seconds": total_timeout,
    }
    # Baseline runs record their cache key and toolchain fingerprint.
    if os.environ.get("BASELINE_KEY"):
        report["baseline_key"] = os.environ["BASELINE_KEY"]
        report["toolchain"] = json.loads(os.environ.get("BASELINE_TOOLCHAIN") or '"undeclared"')
    if extra:
        report.update(extra)
    if os.environ.get("REPORT_TIER"):
        try:
            report["tier"] = json.loads(os.environ["REPORT_TIER"])
        except ValueError as exc:
            print(f"agent-guard: warn: the tier check is not in the report: {exc}", file=sys.stderr)
    # Written once: a temp file of its own in the same directory, then rename,
    # so parallel runs never share a temp file or leave a partial report.
    try:
        mask = os.umask(0)
        os.umask(mask)
        fd, partial = tempfile.mkstemp(dir=str(report_path.parent), prefix="." + report_path.name + ".", suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(json.dumps(report, indent=2) + "\n")
            os.chmod(partial, 0o666 & ~mask)
            os.replace(partial, report_path)
        except BaseException:
            with contextlib.suppress(OSError):
                os.unlink(partial)
            raise
    except Exception as exc:
        print(f"agent-guard: warn: could not write {report_path}: {exc}", file=sys.stderr)
        return
    reused = sum(item.get("reused") is True and item["status"] == "pass" for item in results)
    print(f"agent-guard: evidence status={status} scope={scope} "
          f"passed_now={summary['pass'] - reused} reused={reused} failed={summary['fail']} "
          f"errors={summary['error']} skipped={summary['skipped']}", flush=True)


def write_error_report(message):
    print(f"agent-guard: ERROR: {message}", file=sys.stderr)
    write_report("error", {"error": message})


target_paths = {}

def load_commands():
    """Return (command, declared class) pairs; the class is None for detector guesses."""
    # Never reopen the mutable contract between checking and parsing it.
    # Pin the detector fallback as well when the project declares no checks.
    bound = os.environ.get("KIT_COORDINATE_CONTRACT")
    if bound:
        import hashlib
        try:
            raw = pathlib.Path(os.environ["CONTRACT_PATH"]).read_bytes()
            frozen = raw
            if source == "detector":
                detected = json.loads(os.environ["DETECTOR_JSON"])["verification_commands"]
                frozen += b"\0" + json.dumps(detected, sort_keys=True).encode()
            if hashlib.sha256(frozen).hexdigest() != bound:
                raise ValueError()
        except (ValueError, KeyError, TypeError, OSError):
            write_error_report("Verification contract changed. Review it and restart coordinate.")
            sys.exit(2)
    if source == "contract":
        try:
            contract = json.loads(raw if bound else pathlib.Path(os.environ["CONTRACT_PATH"]).read_bytes())
        except Exception as exc:
            write_error_report(f"project tech-stack contract is invalid: {exc}")
            sys.exit(2)
        entries = contract.get("verification") if isinstance(contract, dict) else None
        if not isinstance(entries, list) or not entries:
            write_error_report("project tech-stack contract changed during verification")
            sys.exit(2)
        pairs = []
        for entry in entries:
            entry = entry if isinstance(entry, dict) else {}
            if entry.get("scope") == "targeted":
                target_paths[len(pairs)+1] = entry.get("paths")
            pairs.append((entry.get("command"), entry["scope"] if entry.get("scope") in ("full", "targeted") else "fast"))
        return pairs
    try:
        detection = json.loads(os.environ.get("DETECTOR_JSON") or "{}")
    except Exception as exc:
        write_error_report(f"detector JSON is invalid: {exc}")
        sys.exit(2)
    detected = detection.get("verification_commands") if isinstance(detection, dict) else None
    if not isinstance(detected, list):
        write_error_report("detector JSON has no verification_commands array")
        sys.exit(2)
    return [(command, None) for command in detected]


if os.environ.get("RUNNER_MODE") == "record-unverified":
    write_report("unverified")
    sys.exit(4)
commands = load_commands()
verification = None
if not os.environ.get("BASELINE_KEY"):
    import runpy
    resources = {}
    try:
        resources = runpy.run_path(os.environ["VERIFY_RESOURCES"])
        verification = resources["Verification"](root, os.environ["VERIFY_TASK"], report_path,
                                                  scope, os.environ["VERIFY_REFRESH"] == "true")
    except (ValueError, OSError) as exc:
        if isinstance(exc, resources.get("Busy", ())):
            # Strict callers still fail on exit 4; a Stop hook only warns.
            print(f"agent-guard: warn: {exc}", file=sys.stderr)
            write_report("unverified", {"error": str(exc)})
            sys.exit(4)
        write_error_report(str(exc))
        sys.exit(2)


def path_for_report(path):
    try:
        return str(path.relative_to(root))
    except ValueError:
        return str(path)


def command_class(command):
    lowered = command.lower()
    if (
        " assemble" in lowered
        or ":assemble" in lowered
        or " npm run build" in f" {lowered}"
        or lowered.endswith(" build")
        or " flutter build" in f" {lowered}"
        or "xcodebuild" in lowered
        or "./android/gradlew -p android" in lowered
        or " compile" in lowered
        or ":compile" in lowered
    ):
        return "full"
    return "fast"


for index, (command, declared_class) in enumerate(commands, 1):
    if (
        not isinstance(command, str)
        or not command
        or placeholder_token.search(command)
        or command.startswith("Add project-specific")
    ):
        summary["skipped"] += 1
        results.append({"command": command, "source": source, "status": "skipped", "reason": "placeholder_or_non_runnable"})
        print(f"agent-guard: warn: skipped verification command: {command}", file=sys.stderr)
        continue
    klass = declared_class or command_class(command)
    if discovery_flag.search(command):
        summary["skipped"] += 1
        results.append({"command": command, "source": source, "status": "skipped", "reason": "discovery", "class": klass})
        print(f"agent-guard: warn: skipped discovery command (not evidence): {command}", file=sys.stderr)
        continue
    if scope == "fast" and klass == "full":
        summary["skipped"] += 1
        results.append({"command": command, "source": source, "status": "skipped", "reason": "scope_fast", "class": klass})
        print(f"agent-guard: warn: skipped full-scope verification command: {command}", file=sys.stderr)
        continue
    if verification and scope == "fast" and klass == "targeted" and not verification.affected(target_paths[index]):
        summary["skipped"] += 1
        results.append(dict(command=command, source=source, status="skipped", reason="unaffected", **{"class": klass}))
        print(f"agent-guard: note: skipped targeted check, no changed file matches its paths: {command}", file=sys.stderr)
        continue
    if verification:
        prior = verification.lookup(command, klass)
        if prior:
            summary["pass"] += 1
            results.append(prior)
            print(f"agent-guard: reused verification {index} from {prior['log_path']}", file=sys.stderr)
            continue
    if deadline is not None:
        remaining = deadline - time.time()
        if remaining <= 0:
            summary["skipped"] += 1
            results.append({"command": command, "source": source, "status": "skipped", "reason": "budget_exhausted", "class": klass})
            print(f"agent-guard: warn: skipped verification command after total budget exhausted: {command}", file=sys.stderr)
            continue
        effective_timeout = max(1, min(timeout, int(math.ceil(remaining))))
    else:
        effective_timeout = timeout
    started = time.time()
    # The pid keeps logs of concurrent runs started in the same second apart.
    log_path = log_dir / f"verify-{int(started)}-{os.getpid()}-{index}.log"
    with log_path.open("w", encoding="utf-8") as log:
        log.write(f"$ {command}\n")
        start_error = None
        try:
            argv = shlex.split(command)
        except ValueError:
            argv = []
        if not argv:
            summary["skipped"] += 1
            results.append({"command": command, "source": source, "status": "skipped", "reason": "unparseable_command", "class": klass})
            print(f"agent-guard: warn: skipped unparseable verification command: {command}", file=sys.stderr)
            continue
        if verification:
            try:
                verification.start()
            except (ValueError, OSError) as exc:
                write_error_report(str(exc))
                sys.exit(2)
        try:
            process = subprocess.Popen(
                argv,
                cwd=root,
                shell=False,
                text=True,
                stdout=log,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        except OSError as exc:
            exit_code = 127
            timed_out = False
            start_error = str(exc)
            # A bare name that PATH does not hold: the environment lacks the
            # tool. A path that does not exist, or a command PATH does hold
            # that cannot start (a missing interpreter), is a wrong contract.
            import shutil
            not_on_path = (isinstance(exc, FileNotFoundError) and "/" not in argv[0]
                           and shutil.which(argv[0]) is None)
            log.write(f"\nFAILED TO START: {exc}\n")
        else:
            try:
                exit_code = process.wait(timeout=effective_timeout)
                timed_out = False
            except subprocess.TimeoutExpired:
                exit_code = 124
                timed_out = True
                log.write(f"\nTIMEOUT after {effective_timeout}s\n")
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    process.wait()
    duration_ms = int((time.time() - started) * 1000)
    if start_error is not None:
        summary["error"] += 1
        status = "error"
    elif exit_code == 0:
        summary["pass"] += 1
        status = "pass"
    else:
        summary["fail"] += 1
        status = "timeout" if timed_out else "fail"
    item = {
        "command": command,
        "source": source,
        "class": klass,
        "status": status,
        "exit_code": exit_code,
        "duration_ms": duration_ms,
        "log_path": path_for_report(log_path),
    }
    if start_error is not None:
        item["reason"] = "command_not_found" if not_on_path else "failed_to_start"
        item["error"] = start_error
    results.append(item)
    if status in ("fail", "error", "timeout"):
        executable = pathlib.Path(argv[0]).name
        timeout_value = "yes" if status == "timeout" else "no"
        print(
            "agent-guard: verify[{}] {} · exit {} · timeout {} · log {}".format(
                index,
                diagnostic_escape(executable),
                exit_code,
                timeout_value,
                diagnostic_escape(path_for_report(log_path)),
            ),
            file=sys.stderr,
        )

executed = summary["pass"] + summary["fail"] + summary["error"]
budget_exhausted = any(item.get("reason") == "budget_exhausted" for item in results)
if verification:
    try:
        successful = executed and not (summary["error"] or summary["fail"] or budget_exhausted)
        verification.finish("pass" if successful else "fail", results)
    except (ValueError, OSError) as exc:
        write_error_report(str(exc))
        sys.exit(2)
if summary["error"]:
    write_report("error")
    print(f"agent-guard: ERROR: verification command failed to start ({summary['error']} error, {summary['fail']} failed, {summary['pass']} passed, {summary['skipped']} skipped)", file=sys.stderr)
    sys.exit(2)
if summary["fail"]:
    write_report("fail")
    print(f"agent-guard: ERROR: verification failed ({summary['fail']} failed, {summary['pass']} passed, {summary['skipped']} skipped)", file=sys.stderr)
    sys.exit(1)
if budget_exhausted:
    write_report("fail")
    print(f"agent-guard: ERROR: verification budget exhausted ({summary['pass']} passed, {summary['skipped']} skipped)", file=sys.stderr)
    sys.exit(3)
if executed == 0:
    write_report("unverified")
    print(f"agent-guard: ERROR: unverified: no verification command ran ({summary['skipped']} skipped); fill verification[] in docs/superpowers/specs/project-tech-stack.json", file=sys.stderr)
    sys.exit(4)
write_report("pass")
PY
  if [[ "$runner_mode" == "record-unverified" ]]; then
    if [[ -f "$VERIFY_REPORT" ]]; then
      printf 'agent-guard: verify_report=%s\n' "$VERIFY_REPORT"
    fi
    no_verification_ran "$strict" "missing detector" \
      "fill verification[] in docs/superpowers/specs/project-tech-stack.json" || VERIFY_CODE=$?
    return 0
  fi
  # The runner has returned: only now is the verification recorded as run.
  RUN_VERIFY_FLAG=true
  if [[ -f "$VERIFY_REPORT" ]]; then
    printf 'agent-guard: verify_report=%s\n' "$VERIFY_REPORT"
  else
    # No report means no evidence: an error, never a pass or a plain failure.
    printf 'agent-guard: ERROR: verification report was not written (runner exit %s)\n' "$code" >&2
    code=2
  fi
  if [[ "$code" -eq 0 ]]; then
    GATE_STATUS=pass
    return 0
  fi
  if [[ "$strict" == "true" ]]; then
    GATE_STATUS=fail
    VERIFY_CODE="$code"
    return 0
  fi
  GATE_STATUS=warn
  VERIFY_ADVISORY_PROBLEM=true
  case "$code" in
    2) warn "verification could not run (error); gate_status=warn" ;;
    4) warn "no verification command ran in advisory mode (unverified); gate_status=warn" ;;
    *) warn "verification failed in advisory mode (gate_status=warn)" ;;
  esac
  return 0
}

# Pre-final's change-tier check. tier_evaluate runs `scripts/agent-tier.py
# measure` for the task (default: the one in .agents/tasks/ACTIVE) and prints
# the status, the tier block (one JSON line), the summary line, the kind
# ("size", "reviews <seats>" or empty) and, when exceeded, the reason and
# next-step lines.
# Allowed is the declared tier, or the suggestion a stored reason covers.
# exceeded, on a result that is not stale (a partial one says so): measured
# above allowed (size), or the tier was raised after coding and a review it
# needs has no passing latest attempt (reviews). It warns for none, stale and
# below_suggested. A measure that cannot run (or takes over 30 s) warns once
# ("tier check skipped") and prints status none only.
tier_evaluate() {
  TIER_PROGRAM="$TIER_PROGRAM" TIER_TASK="$1" TIER_COMMITTED="${2:-false}" PROJECT_ROOT="$PROJECT_ROOT" python3 -I -S - <<'PY'
import json
import os
import subprocess
import sys

TIERS = ("small", "medium", "large")
REVIEW_FILES = {"@gate": "gate-review.md", "@verify": "verify-review.md", "@audit": "audit-review.md"}
# The reviews a raise after coding needs (as in scripts/agent-tier.py).
RAISE_NEEDS = {"small": (), "medium": ("@verify",), "large": ("@gate", "@verify", "@audit")}
TIMEOUT = 30
for stream in (sys.stdout, sys.stderr):
    stream.reconfigure(encoding="utf-8", errors="backslashreplace")


def warn(text):
    print(f"agent-guard: warn: {text}", file=sys.stderr, flush=True)


def plural(count, word):
    return f"{count} {word}" if count == 1 else f"{count} {word}s"


def one_line(text):
    return " ".join(str(text).split())


def joined(items):
    return items[0] if len(items) == 1 else ", ".join(items[:-1]) + " and " + items[-1]


def skip(why):
    warn(f"tier check skipped: {why}")
    print("none")
    sys.exit(0)


def open_packets(m):
    """The push names the packets still open on the pushed branches and counts
    the other ones. A warning: it never changes the exit code."""
    related = [item for item in m.get("open_related") or [] if isinstance(item, dict) and isinstance(item.get("task"), str)]
    other = m.get("open_other") if isinstance(m.get("open_other"), int) else 0
    if related:
        one = len(related) == 1
        # One push can send several branches: each packet then says which.
        several = len({item.get("branch") if isinstance(item.get("branch"), str) else None for item in related}) > 1
        warn(f"{plural(len(related), 'packet')} on the pushed {'branches' if several else 'branch'} "
             f"{'is' if one else 'are'} still open:")
        for item in related:
            facts = [item["tier"] if item.get("tier") in TIERS else "no tier"]
            if isinstance(item.get("phase"), str) and item["phase"]:
                facts.append(f"phase {one_line(item['phase'])}")
            if several and isinstance(item.get("branch"), str) and item["branch"]:
                facts.append(f"branch {one_line(item['branch'])}")
            if isinstance(item.get("last"), str) and item["last"]:
                facts.append(f"last change {one_line(item['last'])}")
            print(f"  - {item['task']} ({', '.join(facts)})", file=sys.stderr)
        lead = "close it when the user says the task is done" if one else "close each one when the user says its task is done"
        print(f"  {lead}: scripts/agent-guard.sh tier close --task {related[0]['task'] if one else '<id>'}",
              file=sys.stderr, flush=True)
    if other > 0:
        print(f"agent-guard: note: {plural(other, 'other packet')} {'is' if other == 1 else 'are'} not closed; "
              f"list {'it' if other == 1 else 'them'}: scripts/agent-guard.sh tier list", file=sys.stderr, flush=True)


def valid(m):
    return (isinstance(m, dict) and m.get("tier") in TIERS and m.get("status") in ("open", "stale", "none")
            and isinstance(m.get("counted_files"), int) and isinstance(m.get("partial"), bool)
            and isinstance(m.get("base"), dict) and isinstance(m.get("reasons"), list))


argv = [sys.executable or "python3", "-I", os.environ["TIER_PROGRAM"], "measure"]
if os.environ.get("TIER_TASK"):
    argv += ["--task", os.environ["TIER_TASK"]]
if os.environ.get("TIER_COMMITTED") == "true":
    argv.append("--committed")
try:
    run = subprocess.run(argv, cwd=os.environ["PROJECT_ROOT"], stdin=subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=TIMEOUT)
except subprocess.TimeoutExpired:
    skip(f"the measure took over {TIMEOUT} s")
except OSError as exc:
    skip(f"cannot run scripts/agent-tier.py ({exc.strerror or exc})")
err = run.stderr.decode("utf-8", "replace")
if run.returncode != 0:
    lines = [line for line in err.splitlines() if line.strip()]
    why = lines[-1] if lines else "no message"
    for prefix in ("agent-guard: ERROR: ", "agent-guard: warn: "):
        if why.startswith(prefix):
            why = why[len(prefix):]
    skip(f"{one_line(why)} (exit {run.returncode})")
# Its own warnings (a bad pattern, no file locks) stay visible.
sys.stderr.write(err)
sys.stderr.flush()
try:
    m = json.loads(run.stdout.decode("utf-8", "surrogateescape"))
except ValueError:
    m = None
if isinstance(m, dict) and os.environ.get("TIER_COMMITTED") == "true":
    open_packets(m)
if isinstance(m, dict) and m.get("skipped") is True:
    # A push with no declared tier: nothing was measured.
    print("none")
    sys.exit(0)
if not valid(m):
    skip("the measure printed no valid result")

measured, partial, rank = m["tier"], m["partial"], TIERS.index
declared = m.get("declared") if m.get("declared") in TIERS else None
suggested = m.get("suggested") if m.get("suggested") in TIERS else None
reason = m.get("reason") if isinstance(m.get("reason"), str) else None
covers = m.get("reason_covers") if m.get("reason_covers") in TIERS else None
allowed, lowered = declared, False
if declared and covers and rank(declared) < rank(covers) and reason:
    # A lowering the user chose on purpose: it covers the suggestion it was
    # given against, never a later one (spec rule 1).
    allowed, lowered = covers, True
started = m.get("coding_started_tier") if m.get("coding_started_tier") in TIERS else None
raised = m.get("raised_after_coding") is True and started is not None
missing = [seat for seat in REVIEW_FILES if raised and seat in (m.get("missing_reviews") or [])]
# Every review the declared tier still needs. A build runs before its review,
# so these only end the summary: no warning and no change of status.
pending = [seat for seat in REVIEW_FILES if seat in (m.get("pending_reviews") or [])]
over = declared is not None and rank(measured) > rank(allowed)
size = plural(m["counted_files"], "file") + (", partial" if partial else "")
details, kind = [], ""
if m["status"] == "none" or declared is None:
    status, summary = "none", ""
    # What the count starts from: a base far in the past explains a large count
    # (set tier_base in project-tech-stack.json when branches start elsewhere).
    since, ref = "", m["base"].get("ref")
    if m["base"].get("kind") == "merge-base" and isinstance(ref, str) and isinstance(m.get("base_date"), str):
        for prefix in ("refs/remotes/", "refs/heads/"):
            if ref.startswith(prefix):
                ref = ref[len(prefix):]
        since = f"; since {one_line(ref)}, {one_line(m['base_date'])}"
    warn(f"no tier declared; measured: {measured} ({size}{since}); run scripts/agent-guard.sh tier suggest")
elif m["status"] == "stale":
    why = one_line(m.get("stale_reason") or "unknown")
    status, summary = "stale", f"TIER: stale ({why}; measured {measured})"
    warn(f"tier is stale ({why}); measured: {measured} ({size}); the tier is not checked")
elif over or missing:
    # Tier checks recommend, never block (spec, pre-final): the reasons and
    # the next steps are a warning.
    status = "exceeded"
    kind = "reviews " + joined(missing) if missing else "size"
    summary = (f"TIER: declared {declared}" + (f" (allowed {allowed})" if lowered else "") + f", measured {measured}"
               + (", partial" if partial else ""))
    if over:
        details = [f"- {one_line(item)}" for item in m["reasons"]]
        # A raise above the tier coding started at needs that tier's reviews.
        seats = list(RAISE_NEEDS[measured]) if started and rank(measured) > rank(started) else []
        needs = f"; the raise then needs {joined(seats)} to pass" if seats else ""
        details.append(f"Next: ask the user to raise the tier (scripts/agent-guard.sh tier set {measured} "
                       f"--task {m.get('task')}{needs}) or split the change.")
        # Only with evidence that the task did not start from the default
        # branch (tier tidy-up rule 1).
        if m.get("base_hint") is True:
            details.append(f"Next: if this branch starts from another branch, give its base: scripts/agent-guard.sh "
                           f"tier set {declared} --task {m.get('task')} --base <branch>.")
        if m.get("move_hint") is True:
            details.append("Next: if you moved files, git add them, so each move counts once.")
        if partial:
            # The count may be off: say why next to the recommendation.
            cause = one_line(m.get("partial_reason") or "unknown")
            details = [f"{line} (partial: {cause})" if line.startswith("Next:") else line for line in details]
    if missing:
        summary += f"; raised after coding: {joined(missing)} review{'s' if len(missing) > 1 else ''} still needed"
        files = joined([REVIEW_FILES[seat] for seat in missing])
        details.append(f"Next: the tier was raised after coding started ({started} -> {declared}); the latest "
                       f"attempt{'s' if len(missing) > 1 else ''} in {files} must pass, then run pre-final again.")
elif lowered:
    status = "below_suggested"
    summary = f"TIER: {declared} below suggested {covers} (reason: {one_line(reason)})"
    warn(f"tier {declared} is below the suggested {covers} (reason: {one_line(reason)})")
else:
    status, summary = "ok", f"TIER: {declared} ok (measured {measured}, {size})"
    if pending:
        summary += f"; {joined(pending)} review{'s' if len(pending) > 1 else ''} to come"
block = {
    "task": m.get("task"),
    "declared": declared,
    "suggested": suggested,
    "allowed": allowed,
    "measured": measured,
    "reasons": [str(item) for item in m["reasons"]],
    "counted_files": m["counted_files"],
    "counted_lines": m.get("counted_lines"),
    "excluded": m.get("excluded"),
    "base": m["base"],
    "status": status,
    "partial": partial,
    "reason": reason,
    "stale_reason": m.get("stale_reason"),
    "partial_reason": m.get("partial_reason") if partial else None,
    "coding_started_tier": started,
    "raised_after_coding": raised,
    "missing_reviews": missing,
    "pending_reviews": pending,
    "committed": os.environ.get("TIER_COMMITTED") == "true",
}
if status not in ("none", "stale") and partial:
    # Spec rule 4: a partial measure names its cause.
    warn(f"the tier measure is partial ({one_line(m.get('partial_reason') or 'unknown')}); "
         f"measured: {measured} ({size}); the count may be off")
if (status != "none" and status != "stale" and m.get("suggested_after_set") is True and suggested
        and rank(suggested) > rank(declared)):
    warn(f"a newer suggestion ({suggested}) came after the user chose {declared}; ask the user to confirm the tier again")
print(status)
print(json.dumps(block, separators=(",", ":")))
print(summary)
print(kind)
for line in details:
    print(line)
PY
}

# Sets TIER_STATUS, TIER_BLOCK, TIER_SUMMARY, TIER_KIND and TIER_DETAILS for pre-final
# (see tier_evaluate); $2 true counts the commits alone. Never fails: a check
# that cannot run counts as none.
tier_measure() {
  local out=""
  TIER_STATUS=none TIER_BLOCK="" TIER_SUMMARY="" TIER_KIND="" TIER_DETAILS=""
  if ! command -v python3 >/dev/null 2>&1; then
    warn "tier check skipped: python3 is missing"
    return 0
  fi
  if [[ ! -f "$TIER_PROGRAM" ]]; then
    warn "tier check skipped: scripts/agent-tier.py is missing"
    return 0
  fi
  out="$(tier_evaluate "$1" "${2:-false}")" || out=""
  {
    IFS= read -r TIER_STATUS || true
    IFS= read -r TIER_BLOCK || true
    IFS= read -r TIER_SUMMARY || true
    IFS= read -r TIER_KIND || true
    TIER_DETAILS="$(cat)"
  } <<<"$out"
  case "$TIER_STATUS" in
    ok|below_suggested|exceeded|stale|none) ;;
    *)
      warn "tier check skipped: the tier check failed"
      TIER_STATUS=none TIER_BLOCK="" TIER_SUMMARY="" TIER_KIND="" TIER_DETAILS=""
      ;;
  esac
}

# The tier lines that end pre-final; the summary is the last line, so a
# caller that shows only the last line (the Codex close-out) sees the tier
# and any verification failure. Exceeded: the reason and next-step lines,
# then the summary, on stderr. Otherwise the summary alone, on stdout when
# the exit code is 0. Nothing when no tier is declared.
tier_close_out() {
  local code="$1" summary="$TIER_SUMMARY" verification="" next
  [[ -n "$summary" ]] || return 0
  case "$code" in
    0) ;;
    1) verification="; verification fail (exit 1)" ;;
    3) verification="; verification budget (exit 3)" ;;
    4) verification="; verification unverified (exit 4)" ;;
    *) verification="; verification error (exit $code)" ;;
  esac
  if [[ "$TIER_STATUS" != "exceeded" ]]; then
    if [[ "$code" -eq 0 ]]; then
      printf '%s\n' "$summary"
    else
      printf '%s%s\n' "$summary" "$verification" >&2
    fi
    return 0
  fi
  # A recommendation, never a failure: the next step the user decides on.
  next="raise the tier or split the change"
  if [[ "$TIER_KIND" == "reviews "* ]]; then
    next="hand off to ${TIER_KIND#reviews } (or ask the user); do not write review files yourself"
  fi
  summary="$summary (recommended: $next)$verification"
  printf '%s\n' "$TIER_DETAILS" "$summary" >&2
}

pre_final() {
  local strict=true
  local run_verify=false
  local verify_scope=""
  local task="" refresh=false
  local committed=false
  # The letters are spelled out: a range like a-z can follow the locale.
  local task_char='[abcdefghijklmnopqrstuvwxyz0123456789]'
  local task_pattern="^${task_char}+(-${task_char}+)*\$"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --strict)
        strict=true
        shift
        ;;
      --advisory)
        strict=false
        shift
        ;;
      --refresh) refresh=true; shift ;;
      --run-verify)
        run_verify=true
        shift
        ;;
      --verify-scope)
        verify_scope="${2:-}"
        case "$verify_scope" in
          fast|full) ;;
          *) fail "--verify-scope must be fast or full" ;;
        esac
        shift 2
        ;;
      --task)
        task="${2:-}"
        [[ "$task" =~ $task_pattern ]] ||
          fail "pre-final --task needs a task id: lowercase letters, digits and dashes (like fix-login)"
        shift 2
        ;;
      --committed)
        # The pre-push hook: the tier counts what the push sends, not
        # uncommitted files.
        committed=true
        shift
        ;;
      -*)
        fail "unknown pre-final option: $1"
        ;;
      *)
        fail "pre-final does not accept path arguments"
        ;;
    esac
  done
  if [[ -z "$verify_scope" ]]; then
    require_verify_scope_default
    verify_scope="$VERIFY_SCOPE_DEFAULT"
  fi
  if [[ "$run_verify" == "true" ]]; then
    select_verify_report
  fi
  # RUN_VERIFY_FLAG stays false until the runner returns, so an aborted or
  # skipped run is logged as unavailable rather than reading an older report.
  EMIT_CLOSEOUT=true
  trap closeout_trap EXIT
  GATE_STATUS=pass
  load_policy
  check_context_pack_freshness
  check_detector_summary_drift "$strict"
  local pending_candidate
  pending_candidate="$(pending_bootstrap_generated_candidate || true)"
  if [[ -n "$pending_candidate" ]]; then
    warn "pending generated candidate requires review: $pending_candidate"
  fi
  local protected_changes
  protected_changes="$(changed_protected_paths || true)"
  if [[ -n "$protected_changes" ]]; then
    warn "protected-path changes detected; confirm they were intended before claiming completion"
  fi
  # Measured before any verification command runs: commands can create files.
  tier_measure "$task" "$committed"
  local vcode=0 code
  if [[ "$run_verify" == "true" ]]; then
    run_detected_verification "$strict" "$verify_scope" "$task" "$refresh"
    vcode="$VERIFY_CODE"
  fi
  # The exit code is the verification's. Tier checks recommend, never block
  # (spec, pre-final): an exceeded tier only warns.
  code="$vcode"
  if [[ "$TIER_STATUS" == "exceeded" && "$GATE_STATUS" == "pass" ]]; then
    GATE_STATUS=warn
  fi
  if [[ "$code" -eq 0 && "$committed" == "true" && "$VERIFY_ADVISORY_PROBLEM" == "true" ]]; then
    # The pre-push hook: say plainly that the push is not held back.
    printf 'agent-guard: verification did not pass; the push goes ahead (context_pack=%s)\n' "$(context_pack_display)"
  elif [[ "$code" -eq 0 && "$VERIFY_ADVISORY_PROBLEM" == "true" ]]; then
    printf 'agent-guard: verification did not pass (advisory, context_pack=%s)\n' "$(context_pack_display)"
  elif [[ "$code" -eq 0 && "$run_verify" != "true" ]]; then
    printf 'agent-guard: pre-final ok (verification=not_run, context_pack=%s)\n' "$(context_pack_display)"
  elif [[ "$code" -eq 0 ]]; then
    printf 'agent-guard: pre-final ok (context_pack=%s)\n' "$(context_pack_display)"
  fi
  tier_close_out "$code"
  [[ "$code" -eq 0 ]] || exit "$code"
}

# Prints three lines: the baseline key, the cached "<status> <commit>" (or
# "miss") and the toolchain fingerprint as JSON ("undeclared" when the contract
# declares none). Key: SHA-256 of HEAD, the contract's verification[] and the
# output of each toolchain[] command. Only a pass/fail/unverified report for a
# clean tree and the same scope is reused; a dirty tree or an error runs again.
baseline_probe() {
  REFRESH="$1" VERIFY_SCOPE="$2" TOOLCHAIN_TIMEOUT="$3" BASELINE_REPORT="$VERIFY_REPORT" \
  TREE_COMMIT="$TREE_COMMIT" TREE_DIRTY="$TREE_DIRTY" \
  CONTRACT_PATH="$PROJECT_TECH_STACK_FILE" PROJECT_ROOT="$PROJECT_ROOT" \
  python3 -I -S - <<'PY'
import hashlib
import json
import os
import pathlib
import shlex
import signal
import subprocess
import tempfile

root = pathlib.Path(os.environ["PROJECT_ROOT"])
timeout = int(os.environ["TOOLCHAIN_TIMEOUT"])
commit = os.environ["TREE_COMMIT"]
dirty = os.environ["TREE_DIRTY"] != "false"
try:
    contract = json.loads(pathlib.Path(os.environ["CONTRACT_PATH"]).read_text(encoding="utf-8"))
except Exception:
    contract = None
contract = contract if isinstance(contract, dict) else {}
verification = contract.get("verification")
toolchain = contract.get("toolchain")
toolchain = [c for c in toolchain if isinstance(c, str) and c.strip()] if isinstance(toolchain, list) else []


def probe(command):
    """Return (rc, output). Output goes to a file, not a pipe, so a daemon the
    command leaves behind (adb, gradle) cannot hold the probe open."""
    try:
        argv = shlex.split(command)
    except ValueError:
        argv = []
    if not argv:
        return 127, "unparseable command"
    with tempfile.TemporaryFile() as capture:
        try:
            process = subprocess.Popen(
                argv,
                cwd=root,
                stdin=subprocess.DEVNULL,
                stdout=capture,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        except OSError as exc:
            return 127, f"failed to start: {exc}"
        try:
            rc = process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except OSError:
                pass
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
            # Partial output is not stable, so a timeout records no output.
            return "timeout", ""
        capture.seek(0)
        return rc, capture.read(2048).decode("utf-8", errors="replace")


entries = []
for command in toolchain:
    rc, output = probe(command)
    entries.append(f"{command}\n{rc}\n{output}")
fingerprint = "".join(entry + "\n" for entry in entries)
material = commit + "\n" + json.dumps(verification, sort_keys=True) + "\n" + fingerprint
key = hashlib.sha256(material.encode("utf-8")).hexdigest()

cached = "miss"
if os.environ["REFRESH"] != "true" and not dirty:
    try:
        doc = json.loads(pathlib.Path(os.environ["BASELINE_REPORT"]).read_text(encoding="utf-8"))
    except Exception:
        doc = None
    if (
        isinstance(doc, dict)
        and doc.get("baseline_key") == key
        and doc.get("scope") == os.environ["VERIFY_SCOPE"]
        and doc.get("dirty") is False
        and doc.get("status") in ("pass", "fail", "unverified")
    ):
        cached = f"{doc['status']} {doc.get('commit') or 'none'}"
print(key)
print(cached)
print(json.dumps(entries if entries else "undeclared"))
PY
}

# Exit code for a baseline status: pass 0, fail 1, error 2, unverified 4
# (advisory: 0 with a warning). Red is never softened.
baseline_exit() {
  local status="$1" strict="$2"
  case "$status" in
    pass) return 0 ;;
    fail) return 1 ;;
    unverified)
      if [[ "$strict" == "true" ]]; then
        return 4
      fi
      warn "baseline unverified in advisory mode (no verification command ran)"
      return 0
      ;;
    *) return 2 ;;
  esac
}

# Runs the pre-final verification runner on the working tree (HEAD when it is
# clean) into baseline-report.json and reuses that report while the key
# (commit, verification[], toolchain) and the scope hold and the tree is clean
# (see baseline_probe). AGENT_GUARD_TOOLCHAIN_TIMEOUT (seconds, default 30)
# bounds each toolchain[] command.
baseline() {
  local strict=true refresh=false verify_scope=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --strict) strict=true; shift ;;
      --advisory) strict=false; shift ;;
      --refresh) refresh=true; shift ;;
      --verify-scope)
        verify_scope="${2:-}"
        case "$verify_scope" in
          fast|full) ;;
          *) fail "--verify-scope must be fast or full" ;;
        esac
        shift 2
        ;;
      -*) fail "unknown baseline option: $1" ;;
      *) fail "baseline does not accept path arguments" ;;
    esac
  done
  if [[ -z "$verify_scope" ]]; then
    require_verify_scope_default
    verify_scope="$VERIFY_SCOPE_DEFAULT"
  fi
  local toolchain_timeout="${AGENT_GUARD_TOOLCHAIN_TIMEOUT:-30}"
  [[ "$toolchain_timeout" =~ ^[1-9][0-9]{0,5}$ ]] ||
    fail "AGENT_GUARD_TOOLCHAIN_TIMEOUT must be a positive integer (got: $toolchain_timeout)"
  command -v python3 >/dev/null 2>&1 || fail "python3 is required for baseline"
  VERIFY_REPORT="$STATE_DIR/baseline-report.json"
  # One tree state for both the key and the report.
  read_tree_state
  if [[ "$TREE_DIRTY" == "true" ]]; then
    warn "baseline on a dirty tree (working tree, not HEAD)"
  fi
  local probe key cached toolchain status code=0 commit="$TREE_COMMIT" dirty="$TREE_DIRTY"
  probe="$(baseline_probe "$refresh" "$verify_scope" "$toolchain_timeout")" ||
    fail "could not compute the baseline key"
  {
    IFS= read -r key
    IFS= read -r cached
    IFS= read -r toolchain
  } <<<"$probe"
  [[ "$key" =~ ^[0-9a-f]{64}$ ]] || fail "could not compute the baseline key"
  # A tree that changed under the toolchain probes is not the tree the key
  # describes: run, and record it as dirty so the result is never reused.
  read_tree_state
  if [[ "$TREE_COMMIT" != "$commit" || "$TREE_DIRTY" != "$dirty" ]]; then
    warn "the tree changed during the toolchain probes; this baseline will not be reused"
    cached=miss
    TREE_DIRTY=true
  fi
  if [[ "$cached" != "miss" ]]; then
    # One line only, so `baseline | grep -q cached` cannot hit SIGPIPE.
    status="${cached%% *}"
    printf 'agent-guard: baseline %s (cached, %s)\n' "$status" "${cached#* }"
    baseline_exit "$status" "$strict"
    return
  fi
  BASELINE_KEY="$key"
  BASELINE_TOOLCHAIN="$toolchain"
  # Strict here so a red result keeps its exit code; advisory applies below.
  # "|| true" keeps the old baseline contract: a setup failure inside the
  # runner is reported as a baseline error, not an abort.
  run_detected_verification true "$verify_scope" || true
  code="$VERIFY_CODE"
  # A report already recorded as dirty is never reused; a clean one must
  # still describe the tree after the run.
  commit="$TREE_COMMIT" dirty="$TREE_DIRTY"
  read_tree_state
  if [[ "$dirty" == "false" ]] && [[ "$TREE_COMMIT" != "$commit" || "$TREE_DIRTY" != "$dirty" ]]; then
    warn "the tree changed during the baseline run; this baseline will not be reused"
    mark_report_dirty
  fi
  case "$code" in
    0) status=pass ;;
    1|3) status=fail ;;
    4) status=unverified ;;
    *) status=error ;;
  esac
  printf 'agent-guard: baseline %s (%s)\n' "$status" "${commit:-none}"
  baseline_exit "$status" "$strict"
}

# Rewrites VERIFY_REPORT with dirty:true (atomically) so it is never reused.
mark_report_dirty() {
  [[ -f "$VERIFY_REPORT" ]] || return 0
  VERIFY_REPORT="$VERIFY_REPORT" python3 -I -S - <<'PY' || warn "could not mark the baseline report dirty"
import json
import os
import pathlib

path = pathlib.Path(os.environ["VERIFY_REPORT"])
report = json.loads(path.read_text(encoding="utf-8"))
if isinstance(report, dict):
    report["dirty"] = True
    partial = path.with_name(path.name + ".tmp")
    partial.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    os.replace(partial, path)
PY
}

status() {
  load_policy
  printf 'policy=docs/agent-configs/context-policy.json\n'
  printf 'policy_sha256=%s\n' "$(hash_file "$POLICY_FILE")"
  if [[ -f "$CONTEXT_PACK" ]]; then
    printf 'context_pack=%s\n' "$(context_pack_display)"
    printf 'context_pack_policy_sha256=%s\n' "$(context_pack_policy_hash)"
  else
    printf 'context_pack=missing\n'
  fi
  printf 'required_context_count=%s\n' "${#REQUIRED_CONTEXT[@]}"
  printf 'protected_path_count=%s\n' "${#PROTECTED_PATTERNS[@]}"
  local candidates="" rel_candidate
  while IFS= read -r rel_candidate; do
    candidates+="${rel_candidate} "
  done < <(pending_bootstrap_generated_candidate all)
  printf 'pending_generated_candidates=%s\n' "${candidates:-none}"
  local orphans=""
  local surface
  for surface in AGENTS.md .codex/README.md docs/agent-configs/agent-mode-contracts.md; do
    if [[ -f "$PROJECT_ROOT/$surface" ]] && grep -Fq 'USER (orphaned):' "$PROJECT_ROOT/$surface" 2>/dev/null; then
      orphans="${orphans}${surface} "
    fi
  done
  printf 'parked_user_overlays=%s\n' "${orphans:-none}"
}

stats() {
  local as_json=false
  [[ "${1:-}" == "--json" ]] && as_json=true
  command -v python3 >/dev/null 2>&1 || fail "python3 is required for stats"
  SESSION_EVENTS="$SESSION_EVENTS" AS_JSON="$as_json" python3 -I -S - <<'PY'
import json
import os

path = os.environ["SESSION_EVENTS"]
gate = {"pass": 0, "warn": 0, "fail": 0}
vstat = {"pass": 0, "fail": 0, "none": 0, "skipped": 0, "error": 0, "unverified": 0}
skill_usage = {}
edit_guard = {"denied": 0, "acknowledged": 0}
skipped = {}
total = 0


def texts(event, *names):
    """True when each named field of the event is a text."""
    return all(isinstance(event.get(name), str) for name in names)


# The reasons the Stop hook gives for a close-out it skipped, as the event
# schema lists them (schemas/agent-guard-event-v2.schema.json).
SKIP_REASONS = ("no_snapshot", "seat_running", "not_rechecked", "other_worktree", "command_not_found")


def skipped_stop(event):
    """True when the event is a skipped close-out as the schema describes it.

    Only Claude Code's Stop hook writes one, so the host is claude. The
    detail may be left out; when it is there it is a text, and null is not.
    """
    reason, stamp = event.get("reason"), event.get("generated_at")
    return (isinstance(reason, str) and reason in SKIP_REASONS and isinstance(stamp, str) and bool(stamp)
            and event.get("host") == "claude" and ("detail" not in event or isinstance(event["detail"], str)))


try:
    # A damaged line is skipped and never stops the count: bytes that are
    # not UTF-8, text that is not a JSON object, or an event whose counted
    # fields are missing or of the wrong type. Every event the kit has
    # written since the first v2 one holds them.
    with open(path, "rb") as fh:
        for raw in fh:
            try:
                line = raw.decode("utf-8").strip()
            except UnicodeDecodeError:
                continue
            if not line:
                continue
            try:
                event = json.loads(line)
            except Exception:
                continue
            if not isinstance(event, dict) or event.get("schema") != "agent-guard-event/v2":
                continue
            kind = event.get("event")
            if kind == "skill_note":
                skill = event.get("skill")
                if isinstance(skill, str) and skill:
                    skill_usage[skill] = skill_usage.get(skill, 0) + 1
                continue
            if kind == "edit_guard":
                if (texts(event, "action", "path", "pattern", "generated_at") and event["action"] in edit_guard
                        and event.get("host") in ("claude", "codex", "terminal")):
                    edit_guard[event["action"]] += 1
                continue
            if kind == "closeout_skipped":
                if skipped_stop(event):
                    skipped[event["reason"]] = skipped.get(event["reason"], 0) + 1
                continue
            if kind != "pre_final":
                continue
            gate_status, verification = event.get("gate_status"), event.get("verification")
            if not isinstance(gate_status, str) or not isinstance(verification, dict):
                continue
            verification_status = verification.get("status")
            if not isinstance(verification_status, str):
                continue
            total += 1
            if gate_status in gate:
                gate[gate_status] += 1
            if verification_status in vstat:
                vstat[verification_status] += 1
except FileNotFoundError:
    pass

# Close-outs where no verification ran: not requested (none) or nothing runnable.
none_rate = ((vstat["none"] + vstat["unverified"]) / total) if total else 0.0
report = {
    "schema": "agent-guard-stats/v1",
    "total_events": total,
    "gate_status": gate,
    "verification_status": vstat,
    "verification_none_rate": round(none_rate, 3),
    "skill_usage": skill_usage,
    "edit_guard": edit_guard,
    "closeout_skipped": skipped,
}
if os.environ["AS_JSON"] == "true":
    print(json.dumps(report, indent=2))
else:
    print(f"agent-guard stats: {total} close-out (pre_final) events")
    print(f"  gate_status: pass={gate['pass']} warn={gate['warn']} fail={gate['fail']}")
    print(
        "  verification: "
        f"pass={vstat['pass']} fail={vstat['fail']} none={vstat['none']} "
        f"skipped={vstat['skipped']} error={vstat['error']} unverified={vstat['unverified']}"
    )
    print(f"  verification:none rate: {none_rate:.0%}  (close-outs where no verification ran: none or unverified)")
    if skill_usage:
        usage = " ".join(f"{skill}={count}" for skill, count in sorted(skill_usage.items()))
        print(f"  skill_usage: {usage}")
    if skipped:
        reasons = " ".join(f"{reason}={count}" for reason, count in sorted(skipped.items()))
        print(f"  close-out not checked: {sum(skipped.values())} ({reasons})")
    if edit_guard["denied"] or edit_guard["acknowledged"]:
        print(f"  edit guard: {edit_guard['denied']} denied, {edit_guard['acknowledged']} acknowledged")
PY
}

# Change tiers live in scripts/agent-tier.py (rules, records and options);
# this guard only passes the project paths. tier_synopsis prints the same
# lines as `tier --help`, for the main usage.
tier_synopsis() {
  local line
  for line in \
    "tier suggest [--task <id>] [--by @seat] [--paths <file>...] [--lines N] [--data] [--access] [--dependency] [--unclear] [--handoff]" \
    "tier set <small|medium|large> --task <id> [--reason TEXT] [--base <ref>] [--by @seat] [--recorded-by @seat] [--answer keep|switch|scope]" \
    "tier mode <standalone|orchestrator> --task <id> [--by @seat]" \
    "tier budget --task <id> --reason TEXT [--ack-unknown] [--share-with ID | --tokens N --requests N --checks N --retries N --dispatches N --seconds N]" \
    "tier usage --task <id> --host claude|codex --request ID --input N --output N [--cached N] [--created N]" \
    "tier report --task <id>" \
    "tier retry --task <id> --run <id> --reason TEXT" \
    "tier show [--task <id>] [--pr-line]" \
    "tier list" \
    "tier advance --task <id> [--to <phase>] [--reason TEXT] [--action TEXT] [--by @seat]" \
    "tier close --task <id> [--reason TEXT]" \
    "tier stats [--since YYYY-MM-DD] [--json]"; do
    printf '%sscripts/agent-guard.sh %s\n' "$1" "$line"
  done
}

tier() {
  command -v python3 >/dev/null 2>&1 || fail "python3 is required for tier"
  [[ -f "$TIER_PROGRAM" ]] || fail "missing scripts/agent-tier.py; run the harness-kit update"
  case "${1:-}" in
    --root|--root=*|--policy|--policy=*|--tech-stack|--tech-stack=*)
      fail "tier: $1 is not an option here; the project paths are fixed"
      ;;
  esac
  # -I: never import modules from the project's scripts/ folder.
  # TIER_EVENTS: the session event log `tier stats` reads (it may live
  # outside the project).
  TIER_EVENTS="$SESSION_EVENTS" python3 -I "$TIER_PROGRAM" "$@"
}

case "${1:-}" in
  preflight)
    shift || true
    preflight "$@"
    ;;
  check)
    shift || true
    check_guard "$@"
    ;;
  pre-edit)
    shift || true
    pre_edit "$@"
    ;;
  pre-final)
    shift || true
    pre_final "$@"
    ;;
  baseline)
    shift || true
    baseline "$@"
    ;;
  skill-note)
    shift || true
    skill_note "$@"
    ;;
  status)
    shift || true
    status "$@"
    ;;
  stats)
    shift || true
    stats "$@"
    ;;
  doctor)
    shift || true
    check_guard "$@"
    ;;
  tier)
    shift || true
    tier "$@"
    ;;
  -h|--help|help|"")
    usage
    ;;
  *)
    fail "unknown command: $1"
    ;;
esac
