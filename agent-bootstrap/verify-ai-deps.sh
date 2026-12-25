#!/usr/bin/env bash
# AGENT_BOOTSTRAP_GENERATED
set -euo pipefail

WORKFLOW_PRESET="full"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
PASS=0
FAIL=0
WARN=0
OUTPUT_JSON=false
BUDGET_ONLY=false
AGENTMEMORY_ONLY=false
CODEGRAPH_ONLY=false
CHECKS=()
CONTEXT_BUDGET_JSON=""
# The agentmemory and CodeGraph versions this kit was tested with
# (CONTRIBUTING.md, "Tool version pins"); agent-tools.sh installs them.
AGENTMEMORY_TESTED="0.9.34"
CODEGRAPH_TESTED="1.6.7"

usage() {
  printf '%s\n' "Usage: scripts/verify-ai-deps.sh [--json] [--context-budget | --agentmemory | --codegraph]" \
    "  --context-budget  run only the context budget check (core startup and on-demand)" \
    "  --agentmemory     print one line when the local agentmemory is older than the tested version" \
    "  --codegraph       print one line when the local CodeGraph is older than the tested version"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --json)
      OUTPUT_JSON=true
      shift
      ;;
    --context-budget)
      BUDGET_ONLY=true
      shift
      ;;
    --agentmemory)
      AGENTMEMORY_ONLY=true
      shift
      ;;
    --codegraph)
      CODEGRAPH_ONLY=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# Reads package.json and never runs the tool: before 0.9.24,
# `agentmemory --version` is not a version flag and may start the server.
# tool_note COMMAND PACKAGE TESTED STEPS
tool_note() {
  local bin
  bin="$(command -v "$1" 2>/dev/null)" || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 -I -B - "$bin" "$1" "$2" "$3" "$4" <<'PY'
import json, os, re, sys

binary, label, package, tested, steps = sys.argv[1:6]


def parse(text):
    core, _, pre = text.split("+")[0].partition("-")
    try:
        numbers = [int(part) for part in core.split(".")]
    except ValueError:
        return None
    numbers += [0] * (3 - len(numbers))
    # A prerelease sorts before its release.
    return tuple(numbers) + ((0,) if pre else (1,))


def package_version(command):
    path = os.path.dirname(os.path.realpath(command))
    while True:
        manifest = os.path.join(path, "package.json")
        if os.path.isfile(manifest):
            try:
                with open(manifest, encoding="utf-8") as handle:
                    data = json.load(handle)
            except (OSError, ValueError):
                data = None
            if isinstance(data, dict) and data.get("name") == package:
                return str(data.get("version", ""))
        parent = os.path.dirname(path)
        if parent == path:
            return None
        path = parent


found = package_version(binary)
if found is None:
    # A wrapper script (an nvm shim in ~/.local/bin) names the real command or
    # its folder. Read it as shell words (quotes kept, comments dropped);
    # never run it.
    import shlex
    try:
        with open(binary, "rb") as handle:
            head = handle.read(8192).decode("utf-8", "replace")
    except OSError:
        head = ""
    words = []
    names = {}
    assign = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", re.S)
    expand = lambda text: re.sub(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", lambda m: names.get(m.group(1), ""), text)
    if head.startswith("#!"):
        for line in head.splitlines()[1:]:
            try:
                parts = shlex.split(line, comments=True)
            except ValueError:
                continue
            # Only the command that runs counts (after exec), with the
            # variables it uses; not its arguments (a message) or unused ones.
            at = 0
            while at < len(parts) and parts[at] in ("export", "readonly"):
                at += 1
            while at < len(parts) and assign.match(parts[at]):
                name, value = assign.match(parts[at]).groups()
                names[name] = expand(value)
                at += 1
            if at < len(parts) and parts[at] == "exec":
                at += 1
            if at < len(parts):
                words.append(expand(parts[at]))
    for value in words:
        if not value.startswith("/"):
            continue
        for path in (value, os.path.join(value, label)):
            if (os.path.basename(path) == label and os.path.isfile(path)
                    and os.path.realpath(path) != os.path.realpath(binary)):
                found = package_version(path)
                if found is not None:
                    break
        if found is not None:
            break
have = parse(found) if found else None
if have is None:
    print(f"{label}: could not read its version; this kit was tested with {tested}: {steps}")
elif have < parse(tested):
    print(f"{label} {found} is older than the version this kit was tested with ({tested}): {steps}")
PY
}

agentmemory_note() {
  tool_note agentmemory @agentmemory/agentmemory "$AGENTMEMORY_TESTED" \
    "run scripts/harness-kit.sh --tool agentmemory (or agent-memory-update); it stops the server, backs up its data, installs @agentmemory/agentmemory@$AGENTMEMORY_TESTED and reconnects the hooks."
}

codegraph_note() {
  tool_note codegraph @colbymchenry/codegraph "$CODEGRAPH_TESTED" \
    "run scripts/harness-kit.sh --tool codegraph (or agent-codegraph-update); it stops CodeGraph, installs @colbymchenry/codegraph@$CODEGRAPH_TESTED and re-indexes."
}

if [[ "$AGENTMEMORY_ONLY" == "true" ]]; then
  agentmemory_note || true
  exit 0
fi
if [[ "$CODEGRAPH_ONLY" == "true" ]]; then
  codegraph_note || true
  exit 0
fi

json_escape() {
  if command -v python3 >/dev/null 2>&1; then
    JSON_ESCAPE_VALUE="$1" python3 -I -S - <<'PY'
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

record_check() {
  local status="$1"
  local label="$2"
  CHECKS+=("$status"$'\t'"$label")
  if [[ "$OUTPUT_JSON" != "true" ]]; then
    case "$status" in
      pass) printf '  ok    %s\n' "$label" ;;
      fail) printf '  FAIL  %s\n' "$label" ;;
      warn) printf '  warn  %s\n' "$label" ;;
    esac
  fi
}

ok() { PASS=$((PASS + 1)); record_check pass "$1"; }
bad() { FAIL=$((FAIL + 1)); record_check fail "$1"; }
warn() { WARN=$((WARN + 1)); record_check warn "$1"; }

emit_json_report() {
  local first=true
  local check status label
  printf '{"schema":"agent-bootstrap-verify-report/v1","workflow_preset":"%s","summary":{"pass":%s,"warn":%s,"fail":%s},"checks":[' \
    "$(json_escape "$WORKFLOW_PRESET")" "$PASS" "$WARN" "$FAIL"
  for check in "${CHECKS[@]}"; do
    status="${check%%$'\t'*}"
    label="${check#*$'\t'}"
    if [[ "$first" == "true" ]]; then
      first=false
    else
      printf ','
    fi
    printf '{"status":"%s","label":"%s"}' "$(json_escape "$status")" "$(json_escape "$label")"
  done
  printf ']'
  if [[ -n "$CONTEXT_BUDGET_JSON" ]]; then
    printf ',"context_budget":%s' "$CONTEXT_BUDGET_JSON"
  fi
  printf '}\n'
}

need_file() {
  if [[ -f "$ROOT_DIR/$1" ]]; then
    ok "file exists: $1"
  else
    bad "missing file: $1"
  fi
}

need_executable() {
  if [[ -x "$ROOT_DIR/$1" ]]; then
    ok "executable: $1"
  else
    bad "not executable: $1"
  fi
}

need_bash_syntax() {
  if bash -n "$ROOT_DIR/$1"; then
    ok "bash syntax: $1"
  else
    bad "bash syntax failed: $1"
  fi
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
  local root="$ROOT_DIR" dir physical candidate rel key seen=$'\n'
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
  command -v python3 >/dev/null 2>&1 || return 0
  python3 -I -S - "$ROOT_DIR/docs/agent-configs/agent-bootstrap.lock.json" "$key" <<'PY' 2>/dev/null || true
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

token_estimate() {  # <words> <bytes>: the larger of bytes/4 and words*1.3
  awk -v words="$1" -v chars="$2" 'BEGIN {
    by_chars = chars / 4
    by_words = words * 1.3
    printf "%d", (by_chars > by_words ? by_chars : by_words)
  }'
}

estimate_tokens_for_file() {
  local path="$1"
  local words="0"
  local chars="0"
  if [[ ! -f "$path" ]]; then
    printf '0'
    return 0
  fi
  read -r words chars < <(LC_ALL=C wc -w -c < "$path")
  token_estimate "$words" "$chars"
}

# Project content is the user's: the user-owned files below, and in any other
# counted file the body of each <!-- BEGIN USER: ... --> region and of each
# detector-filled managed block (stacks, modules, verification commands,
# warnings). The rest, marker lines included, is kit text.
BUDGET_USER_OWNED_FILES=" docs/agent-configs/project-brief.md docs/agent-configs/project-agent-context.md "

# Prints "<kit> <project>" token estimates for one counted file.
split_file_estimate() {
  local relpath="$1"
  local path="$ROOT_DIR/$1"
  if [[ ! -f "$path" ]]; then
    printf '0 0\n'
    return 0
  fi
  if [[ "$BUDGET_USER_OWNED_FILES" == *" $relpath "* ]]; then
    printf '0 %s\n' "$(estimate_tokens_for_file "$path")"
    return 0
  fi
  LC_ALL=C awk '
    function est(b, w) { b = b / 4; w = w * 1.3; return int(b > w ? b : w) }
    /<!-- BEGIN (USER:|MANAGED: multi-agent-bootstrap:(detected-stack|detected-modules|verification-candidates|detection-warnings) )/ { kb += length($0) + 1; kw += NF; user = 1; next }
    /<!-- END (USER:|MANAGED: multi-agent-bootstrap:(detected-stack|detected-modules|verification-candidates|detection-warnings) )/ { kb += length($0) + 1; kw += NF; user = 0; next }
    user { pb += length($0) + 1; pw += NF; next }
    { kb += length($0) + 1; kw += NF }
    END { printf "%d %d\n", est(kb, kw), est(pb, pw) }
  ' "$path"
}

# Prints "<kit><TAB><project><TAB><heading text>" for each ## or ### section of a
# Markdown file; a section runs to the next such heading outside a code fence.
markdown_section_estimates() {
  [[ -f "$1" ]] || return 0
  LC_ALL=C awk '
    function est(b, w) { b = b / 4; w = w * 1.3; return int(b > w ? b : w) }
    function flush() { if (name != "") printf "%d\t%d\t%s\n", est(kb, kw), est(pb, pw), name }
    /^```/ { fence = !fence }
    !fence && /^###? / { flush(); name = $0; sub(/^#+ /, "", name); kb = 0; kw = 0; pb = 0; pw = 0 }
    name == "" { next }
    /<!-- BEGIN (USER:|MANAGED: multi-agent-bootstrap:(detected-stack|detected-modules|verification-candidates|detection-warnings) )/ { kb += length($0) + 1; kw += NF; user = 1; next }
    /<!-- END (USER:|MANAGED: multi-agent-bootstrap:(detected-stack|detected-modules|verification-candidates|detection-warnings) )/ { kb += length($0) + 1; kw += NF; user = 0; next }
    user { pb += length($0) + 1; pw += NF; next }
    { kb += length($0) + 1; kw += NF }
    END { flush() }
  ' "$1"
}

budget_status() {  # <estimate> <amber> <gate>
  if [[ "$1" -gt "$3" ]]; then
    printf 'over'
  elif [[ "$1" -gt "$2" ]]; then
    printf 'amber'
  else
    printf 'ok'
  fi
}

# Prints the largest project parts as "path N, path N" (at most three).
largest_project_parts() {
  [[ $# -gt 0 ]] || return 0
  printf '%s\n' "$@" | sort -t "$(printf '\t')" -k1,1nr |
    awk -F '\t' 'NR <= 3 { printf "%s%s %s", (NR > 1 ? ", " : ""), $2, $1 }'
}

# The total (kit + project) only warns: project content is the user's to shorten.
# Kit text above a gate is an error.
report_budget() {  # <label> <total> <kit> <amber> <gate> <status> <kit status> [project part...]
  local label="$1" total="$2" kit="$3" amber="$4" gate="$5" status="$6" kit_status="$7" parts
  shift 7
  case "$status" in
    over)
      parts="$(largest_project_parts "$@")"
      warn "$label: $total tokens exceeds gate $gate${parts:+; project content is yours to shorten: $parts}"
      ;;
    amber) warn "$label: $total tokens (gate $gate, amber above $amber); measure after any edit to a counted file" ;;
    *) ok "$label: $total tokens (gate $gate, amber above $amber)" ;;
  esac
  case "$kit_status" in
    over) bad "kit $label: $kit tokens exceeds gate $gate" ;;
    amber) warn "kit $label: $kit tokens (gate $gate, amber above $amber); measure after any edit to a counted file" ;;
    *) ok "kit $label: $kit tokens (gate $gate, amber above $amber)" ;;
  esac
}

budget_json() {  # <total> <kit> <project> <amber> <gate> <status> <kit status>
  printf '"estimate":%s,"kit":%s,"project":%s,"amber":%s,"gate":%s,"status":"%s","kit_status":"%s"' "$@"
}

# Core startup: what every seat reads first. On demand: core plus the workflow
# docs and, from the handoff reference, its State values section and the largest
# other section (a seat reads those two, not the whole reference).
check_context_budget() {
  local reference="$ROOT_DIR/docs/agent-configs/agent-handoff-reference.md"
  local relpath kit project label tab
  local core_kit=0 core_project=0 od_kit=0 od_project=0
  local state_kit=0 state_project=0 largest_kit=0 largest_project=0 largest_name=""
  local section_kit section_project section_name sections_json=""
  local core_total od_total core_status core_kit_status od_status od_kit_status
  local core_parts=() od_parts=()
  tab="$(printf '\t')"
  for relpath in \
    AGENTS.md \
    docs/agent-configs/project-agent-context.md \
    docs/agent-configs/project-brief.md \
    docs/agent-configs/agent-mode-contracts.md \
    docs/agent-configs/agent-handoff-schema.md \
    docs/agent-configs/karpathy-llm-coding-agent-config.md \
    docs/agent-configs/llm-council-agent-workflow.md; do
    read -r kit project < <(split_file_estimate "$relpath")
    label="$relpath"
    if [[ "$BUDGET_USER_OWNED_FILES" != *" $relpath "* ]]; then
      label="$relpath (USER and detected blocks)"
    fi
    case "$relpath" in
      AGENTS.md|docs/agent-configs/project-agent-context.md|docs/agent-configs/project-brief.md)
        core_kit=$((core_kit + kit))
        core_project=$((core_project + project))
        if [[ "$project" -gt 0 ]]; then
          core_parts+=("$project$tab$label")
        fi
        ;;
    esac
    od_kit=$((od_kit + kit))
    od_project=$((od_project + project))
    if [[ "$project" -gt 0 ]]; then
      od_parts+=("$project$tab$label")
    fi
  done
  while IFS="$tab" read -r section_kit section_project section_name; do
    if [[ "$section_name" == "State values" ]]; then
      state_kit="$section_kit"
      state_project="$section_project"
    elif [[ $((section_kit + section_project)) -gt $((largest_kit + largest_project)) ]]; then
      largest_kit="$section_kit"
      largest_project="$section_project"
      largest_name="$section_name"
    fi
  done < <(markdown_section_estimates "$reference")
  od_kit=$((od_kit + state_kit + largest_kit))
  od_project=$((od_project + state_project + largest_project))
  if [[ $((state_project + largest_project)) -gt 0 ]]; then
    od_parts+=("$((state_project + largest_project))${tab}docs/agent-configs/agent-handoff-reference.md (USER and detected blocks)")
  fi
  core_total=$((core_kit + core_project))
  od_total=$((od_kit + od_project))
  core_status="$(budget_status "$core_total" 3800 4000)"
  core_kit_status="$(budget_status "$core_kit" 3800 4000)"
  od_status="$(budget_status "$od_total" 5900 6200)"
  od_kit_status="$(budget_status "$od_kit" 5900 6200)"

  report_budget "core startup context estimate" "$core_total" "$core_kit" 3800 4000 \
    "$core_status" "$core_kit_status" ${core_parts[@]+"${core_parts[@]}"}
  report_budget "on-demand full workflow context estimate" "$od_total" "$od_kit" 5900 6200 \
    "$od_status" "$od_kit_status" ${od_parts[@]+"${od_parts[@]}"}

  if [[ $((state_kit + state_project)) -gt 0 ]]; then
    sections_json='"State values"'
  fi
  if [[ -n "$largest_name" ]]; then
    sections_json="${sections_json:+$sections_json,}\"$(json_escape "$largest_name")\""
  fi
  # Tiers: small reads the core files, medium adds tier-medium.md (reported
  # only, no gate), large reads what on-demand counts (never tier-medium.md).
  local med_kit med_project med_total
  read -r med_kit med_project < <(split_file_estimate docs/agent-configs/tier-medium.md)
  med_kit=$((core_kit + med_kit))
  med_project=$((core_project + med_project))
  med_total=$((med_kit + med_project))
  ok "context tiers: small $core_total, medium $med_total (reported only), large $od_total tokens"
  CONTEXT_BUDGET_JSON="{\"core\":{$(budget_json "$core_total" "$core_kit" "$core_project" 3800 4000 "$core_status" "$core_kit_status")},\"on_demand\":{$(budget_json "$od_total" "$od_kit" "$od_project" 5900 6200 "$od_status" "$od_kit_status"),\"reference_sections\":[$sections_json]},\"tiers\":{\"small\":{$(budget_json "$core_total" "$core_kit" "$core_project" 3800 4000 "$core_status" "$core_kit_status")},\"medium\":{\"estimate\":$med_total,\"kit\":$med_kit,\"project\":$med_project},\"large\":{$(budget_json "$od_total" "$od_kit" "$od_project" 5900 6200 "$od_status" "$od_kit_status")}}}"
}

finish_report() {
  if [[ "$OUTPUT_JSON" == "true" ]]; then
    emit_json_report
  else
    printf '\nPass: %s  Warn: %s  Fail: %s\n' "$PASS" "$WARN" "$FAIL"
  fi
  if [[ "$FAIL" -gt 0 ]]; then
    exit 1
  fi
  exit 0
}

validate_json_contracts() {
  python3 -I -S - "$ROOT_DIR" <<'PY'
import json
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
errors = []


def load_json(relpath):
    path = root / relpath
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:
        errors.append(f"{relpath}: {exc}")
        return None


def require(condition, message):
    if not condition:
        errors.append(message)


def require_exact_keys(value, expected, name):
    if not isinstance(value, dict):
        errors.append(f"{name} must be an object")
        return
    actual = set(value.keys())
    expected_set = set(expected)
    extra = sorted(actual - expected_set)
    missing = sorted(expected_set - actual)
    if extra:
        errors.append(f"{name} has unexpected keys: {', '.join(extra)}")
    if missing:
        errors.append(f"{name} is missing keys: {', '.join(missing)}")


def non_empty_string(value):
    return isinstance(value, str) and value != ""


def safe_relative_path(value):
    if not non_empty_string(value):
        return False
    if value.startswith("./") or value.endswith("/") or "//" in value:
        return False
    path = pathlib.PurePosixPath(value)
    if path.is_absolute():
        return False
    if any(part in ("", ".", "..") for part in path.parts):
        return False
    if any(ord(ch) < 32 for ch in value):
        return False
    return True


lock = load_json("docs/agent-configs/agent-bootstrap.lock.json") or {}
context_policy = load_json("docs/agent-configs/context-policy.json") or {}

if isinstance(lock, dict):
    require(lock.get("schema") == "agent-bootstrap-lock/v1", "lock.schema must be agent-bootstrap-lock/v1")
    for key in ("version", "channel", "project_name", "generated_at", "detector_summary_sha256", "detector_summary"):
        require(non_empty_string(lock.get(key)), f"lock.{key} must be a non-empty string")
    templates = lock.get("templates")
    require(isinstance(templates, dict), "lock.templates must be an object")
    if isinstance(templates, dict):
        require(non_empty_string(templates.get("base")), "lock.templates.base must be a non-empty string")
        require(templates.get("workflow_preset") in ("infra", "full"), "lock.templates.workflow_preset must be infra or full")
        overlays = templates.get("overlays")
        require(isinstance(overlays, list) and all(non_empty_string(item) for item in overlays), "lock.templates.overlays must be a non-empty string array")
else:
    require(False, "lock must be a JSON object")

if isinstance(context_policy, dict):
    require_exact_keys(
        context_policy,
        (
            "schema",
            "version",
            "mode",
            "purpose",
            "required_context",
            "recommended_context",
            "protected_paths",
            "change_protocol",
            "agent_instructions",
        ) + tuple(
            key
            for key in ("tier_rules", "risk_tokens", "risk_paths", "dependency_manifests", "dependency_locks", "test_patterns",
                        "binary_asset_extensions")
            if key in context_policy
        ),
        "context policy",
    )
    def string_list(value):
        return isinstance(value, list) and all(non_empty_string(entry) for entry in value)
    if "tier_rules" in context_policy:
        tier_rules = context_policy.get("tier_rules")
        require(isinstance(tier_rules, dict) and set(tier_rules) == {"small", "medium"}, "context policy tier_rules must be an object with small and medium")
        if isinstance(tier_rules, dict):
            for tier_name in ("small", "medium"):
                limits = tier_rules.get(tier_name)
                require(
                    isinstance(limits, dict)
                    and set(limits) == {"max_files", "max_lines"}
                    and all(isinstance(limits[key], int) and not isinstance(limits[key], bool) and limits[key] >= 0 for key in limits),
                    f"context policy tier_rules.{tier_name} must have integer max_files and max_lines",
                )
    for list_key in ("risk_tokens", "risk_paths", "dependency_manifests", "dependency_locks", "binary_asset_extensions"):
        if list_key in context_policy:
            require(string_list(context_policy.get(list_key)), f"context policy {list_key} must be an array of non-empty strings")
    if string_list(context_policy.get("binary_asset_extensions")):
        require(all(re.fullmatch(r"\.?[A-Za-z0-9][A-Za-z0-9_+-]*", entry) for entry in context_policy["binary_asset_extensions"]),
                "context policy binary_asset_extensions must hold extensions like png")
    if "test_patterns" in context_policy:
        test_patterns = context_policy.get("test_patterns")
        require(
            isinstance(test_patterns, dict) and set(test_patterns) == {"dirs", "names"} and all(string_list(value) for value in test_patterns.values()),
            "context policy test_patterns must have dirs and names arrays of non-empty strings",
        )
    require(context_policy.get("schema") == "agent-context-policy/v1", "context policy schema must be agent-context-policy/v1")
    require(non_empty_string(context_policy.get("version")), "context policy version must be a non-empty string")
    require(context_policy.get("mode") == "lite", "context policy mode must be lite")
    required_context = context_policy.get("required_context")
    require(isinstance(required_context, list) and all(non_empty_string(item) for item in required_context), "context policy required_context must be a non-empty string array")
    if isinstance(required_context, list):
        for index, item in enumerate(required_context):
            require(safe_relative_path(item), f"context policy required_context[{index}] must be a safe project-relative path")
    recommended_context = context_policy.get("recommended_context")
    require(isinstance(recommended_context, list) and all(non_empty_string(item) for item in recommended_context), "context policy recommended_context must be a string array")
    if isinstance(recommended_context, list):
        for index, item in enumerate(recommended_context):
            require(safe_relative_path(item), f"context policy recommended_context[{index}] must be a safe project-relative path")
    protected_paths = context_policy.get("protected_paths")
    require(isinstance(protected_paths, list) and bool(protected_paths), "context policy protected_paths must be a non-empty array")
    if isinstance(protected_paths, list):
        for index, item in enumerate(protected_paths):
            require(isinstance(item, dict), f"context policy protected_paths[{index}] must be an object")
            if isinstance(item, dict):
                require_exact_keys(item, ("pattern", "reason"), f"context policy protected_paths[{index}]")
                require(non_empty_string(item.get("pattern")), f"context policy protected_paths[{index}].pattern must be a non-empty string")
                require(safe_relative_path(item.get("pattern")), f"context policy protected_paths[{index}].pattern must be a safe project-relative path")
                require(non_empty_string(item.get("reason")), f"context policy protected_paths[{index}].reason must be a non-empty string")
    change_protocol = context_policy.get("change_protocol")
    require(isinstance(change_protocol, dict), "context policy change_protocol must be an object")
    if isinstance(change_protocol, dict):
        require_exact_keys(change_protocol, ("preflight", "pre_edit", "pre_final", "rollback"), "context policy change_protocol")
        for key in ("preflight", "pre_edit", "pre_final", "rollback"):
            require(non_empty_string(change_protocol.get(key)), f"context policy change_protocol.{key} must be a non-empty string")
    agent_instructions = context_policy.get("agent_instructions")
    require(isinstance(agent_instructions, list) and all(non_empty_string(item) for item in agent_instructions), "context policy agent_instructions must be a non-empty string array")
else:
    require(False, "context policy must be a JSON object")

schema_dir = "docs/agent-configs/bootstrap-multi-agent-project/schemas"
expected_schema_ids = {
    "agent-context-policy-v1.schema.json": "https://agent-bootstrap.local/schemas/agent-context-policy-v1.schema.json",
    "agent-model-profiles-v1.schema.json": "https://agent-bootstrap.local/schemas/agent-model-profiles-v1.schema.json",
    "agent-seats-v1.schema.json": "https://agent-bootstrap.local/schemas/agent-seats-v1.schema.json",
    "agent-project-tech-stack-v1.schema.json": "https://agent-bootstrap.local/schemas/agent-project-tech-stack-v1.schema.json",
    "agent-bootstrap-lock-v1.schema.json": "https://agent-bootstrap.local/schemas/agent-bootstrap-lock-v1.schema.json",
    "agent-bootstrap-status-v1.schema.json": "https://agent-bootstrap.local/schemas/agent-bootstrap-status-v1.schema.json",
    "agent-bootstrap-verify-report-v1.schema.json": "https://agent-bootstrap.local/schemas/agent-bootstrap-verify-report-v1.schema.json",
    "agent-guard-event-v2.schema.json": "https://agent-bootstrap.local/schemas/agent-guard-event-v2.schema.json",
    "agent-guard-verification-v2.schema.json": "https://agent-bootstrap.local/schemas/agent-guard-verification-v2.schema.json",
    "harness-project-knowledge-v1.schema.json": "https://agent-bootstrap.local/schemas/harness-project-knowledge-v1.schema.json",
    "harness-kit-run-report-v1.schema.json": "https://agent-bootstrap.local/schemas/harness-kit-run-report-v1.schema.json",
    "harness-tier-v1.schema.json": "https://agent-bootstrap.local/schemas/harness-tier-v1.schema.json",
}
for filename, schema_id in expected_schema_ids.items():
    schema = load_json(f"{schema_dir}/{filename}") or {}
    require(isinstance(schema, dict), f"{filename} must be a JSON object")
    if isinstance(schema, dict):
        require(schema.get("$id") == schema_id, f"{filename} has unexpected $id")
        require(schema.get("type") == "object", f"{filename} must describe an object")

if errors:
    for error in errors:
        print(error, file=sys.stderr)
    sys.exit(1)
PY
}

validate_project_tech_stack_contract() {
  python3 -I -S - "$ROOT_DIR" <<'PY'
import json
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
path = root / "docs/superpowers/specs/project-tech-stack.json"
errors = []


def require(condition, message):
    if not condition:
        errors.append(message)


def non_empty_string(value):
    return isinstance(value, str) and value != ""


def safe_relative_path(value):
    if not non_empty_string(value):
        return False
    if value.startswith("./") or value.endswith("/") or "//" in value:
        return False
    path = pathlib.PurePosixPath(value)
    if path.is_absolute():
        return False
    if any(part in ("", ".", "..") for part in path.parts):
        return False
    if any(ord(ch) < 32 for ch in value):
        return False
    return True


def require_exact_keys(value, expected, name):
    if not isinstance(value, dict):
        errors.append(f"{name} must be an object")
        return
    actual = set(value.keys())
    expected_set = set(expected)
    extra = sorted(actual - expected_set)
    missing = sorted(expected_set - actual)
    if extra:
        errors.append(f"{name} has unexpected keys: {', '.join(extra)}")
    if missing:
        errors.append(f"{name} is missing keys: {', '.join(missing)}")


try:
    doc = json.loads(path.read_text(encoding="utf-8"))
except Exception as exc:
    print(f"project-tech-stack.json: {exc}", file=sys.stderr)
    sys.exit(1)

require(isinstance(doc, dict), "project tech-stack contract must be an object")
if isinstance(doc, dict):
    require_exact_keys(
        doc,
        (
            "schema",
            "status",
            "last_verified",
            "stacks",
            "modules",
            "architecture_boundaries",
            "generated_files",
            "protected_paths",
            "verification",
            "conventions",
            "source_evidence",
            "open_questions",
        ) + tuple(key for key in ("toolchain", "risk_paths", "binary_asset_extensions", "tier_base") if key in doc),
        "project tech-stack contract",
    )
    require(doc.get("schema") == "agent-project-tech-stack/v1", "project tech-stack schema must be agent-project-tech-stack/v1")
    require(doc.get("status") in ("unfilled", "partial", "filled"), "project tech-stack status must be unfilled, partial, or filled")
    last_verified = doc.get("last_verified")
    require(isinstance(last_verified, dict), "project tech-stack last_verified must be an object")
    if isinstance(last_verified, dict):
        require_exact_keys(last_verified, ("commit", "date"), "project tech-stack last_verified")
        require(isinstance(last_verified.get("commit"), str), "project tech-stack last_verified.commit must be a string")
        require(isinstance(last_verified.get("date"), str), "project tech-stack last_verified.date must be a string")
    for key in (
        "stacks",
        "modules",
        "architecture_boundaries",
        "generated_files",
        "protected_paths",
        "conventions",
        "open_questions",
    ):
        require(isinstance(doc.get(key), list) and all(isinstance(item, str) for item in doc.get(key, [])), f"project tech-stack {key} must be a string array")
    for key in ("generated_files", "protected_paths"):
        values = doc.get(key)
        if isinstance(values, list):
            for index, item in enumerate(values):
                require(safe_relative_path(item), f"project tech-stack {key}[{index}] must be a safe project-relative path")
    verification = doc.get("verification")
    require(isinstance(verification, list), "project tech-stack verification must be an array")
    if isinstance(verification, list):
        for index, item in enumerate(verification):
            require(isinstance(item, dict), f"project tech-stack verification[{index}] must be an object")
            if isinstance(item, dict):
                require_exact_keys(item, ("command", "purpose", "source") + tuple(k for k in ("scope", "paths") if k in item), f"project tech-stack verification[{index}]")
                if "scope" in item:
                    require(item.get("scope") in ("fast", "targeted", "full"), f"project tech-stack verification[{index}].scope must be fast, targeted or full")
                if "paths" in item or item.get("scope") == "targeted":
                    paths = item.get("paths")
                    require(item.get("scope") == "targeted" and isinstance(paths, list) and paths and
                            all(isinstance(p, str) and p.strip() and not p.startswith("/") and ".." not in p.split("/")
                                for p in paths), f"verification[{index}] needs targeted paths")
                for key in ("command", "purpose", "source"):
                    require(non_empty_string(item.get(key)), f"project tech-stack verification[{index}].{key} must be a non-empty string")
    if "toolchain" in doc:
        toolchain = doc.get("toolchain")
        require(isinstance(toolchain, list) and all(non_empty_string(entry) for entry in toolchain), "project tech-stack toolchain must be an array of non-empty strings")
    if "risk_paths" in doc:
        risk_paths = doc.get("risk_paths")
        require(isinstance(risk_paths, list) and all(non_empty_string(entry) for entry in risk_paths), "project tech-stack risk_paths must be an array of non-empty strings")
    if "tier_base" in doc:
        require(non_empty_string(doc.get("tier_base")), "project tech-stack tier_base must be a non-empty string (a branch like origin/develop)")
    if "binary_asset_extensions" in doc:
        assets = doc.get("binary_asset_extensions")
        require(isinstance(assets, list) and all(non_empty_string(entry) for entry in assets), "project tech-stack binary_asset_extensions must be an array of non-empty strings")
        if isinstance(assets, list) and all(non_empty_string(entry) for entry in assets):
            require(all(re.fullmatch(r"\.?[A-Za-z0-9][A-Za-z0-9_+-]*", entry) for entry in assets),
                    "project tech-stack binary_asset_extensions must hold extensions like png")
    evidence = doc.get("source_evidence")
    require(isinstance(evidence, list), "project tech-stack source_evidence must be an array")
    if isinstance(evidence, list):
        for index, item in enumerate(evidence):
            require(isinstance(item, dict), f"project tech-stack source_evidence[{index}] must be an object")
            if isinstance(item, dict):
                require_exact_keys(item, ("path", "claim"), f"project tech-stack source_evidence[{index}]")
                evidence_path = item.get("path")
                require(non_empty_string(evidence_path), f"project tech-stack source_evidence[{index}].path must be a non-empty string")
                if non_empty_string(evidence_path):
                    require(safe_relative_path(evidence_path), f"project tech-stack source_evidence[{index}].path must be a safe project-relative path")
                    if safe_relative_path(evidence_path):
                        require((root / evidence_path).is_file(), f"project tech-stack source_evidence[{index}].path must reference an existing file")
                require(non_empty_string(item.get("claim")), f"project tech-stack source_evidence[{index}].claim must be a non-empty string")
    if doc.get("status") == "filled":
        require(non_empty_string(last_verified.get("commit") if isinstance(last_verified, dict) else None), "filled project tech-stack requires last_verified.commit")
        require(non_empty_string(last_verified.get("date") if isinstance(last_verified, dict) else None), "filled project tech-stack requires last_verified.date")
        require(bool(doc.get("source_evidence")), "filled project tech-stack requires source_evidence")
        require(bool(doc.get("verification")), "filled project tech-stack requires verification")

if errors:
    for error in errors:
        print(error, file=sys.stderr)
    sys.exit(1)
PY
}

if [[ "$BUDGET_ONLY" == "true" ]]; then
  if [[ "$WORKFLOW_PRESET" != "infra" && "$WORKFLOW_PRESET" != "none" ]]; then
    check_context_budget
  else
    ok "workflow preset is infra-only; no context budget applies"
  fi
  finish_report
fi

if [[ "$OUTPUT_JSON" != "true" ]]; then
  echo "Verifying generated agent infrastructure..."
fi

for path in \
  AGENTS.md \
  CLAUDE.md \
  docs/agent-configs/agent-bootstrap.lock.json \
  docs/agent-configs/project-agent-context.md \
  docs/agent-configs/context-policy.json \
  docs/agent-configs/bootstrap-multi-agent-project/templates/base/README.md \
  docs/agent-configs/bootstrap-multi-agent-project/templates/overlays/android_kotlin.md \
  docs/agent-configs/bootstrap-multi-agent-project/templates/overlays/python.md \
  docs/agent-configs/bootstrap-multi-agent-project/templates/overlays/ios_swift.md \
  docs/agent-configs/bootstrap-multi-agent-project/templates/overlays/node_js.md \
  docs/agent-configs/bootstrap-multi-agent-project/templates/overlays/generic.md \
  docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-context-policy-v1.schema.json \
  docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-model-profiles-v1.schema.json \
  docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-seats-v1.schema.json \
  docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-project-tech-stack-v1.schema.json \
  docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-bootstrap-lock-v1.schema.json \
  docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-bootstrap-status-v1.schema.json \
  docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-bootstrap-verify-report-v1.schema.json \
  .claude/settings.json \
  .claude/README.md \
  .agents/skills/harness-verification/SKILL.md \
  .agents/skills/agentmemory-mcp/SKILL.md \
  .agents/skills/agentmemory-mcp/agents/openai.yaml; do
  need_file "$path"
done

lock_schema="$(lock_value schema)"
if [[ "$lock_schema" == "agent-bootstrap-lock/v1" ]]; then
  ok "bootstrap lock schema is agent-bootstrap-lock/v1"
else
  bad "bootstrap lock schema is not agent-bootstrap-lock/v1"
fi

lock_workflow="$(lock_value workflow_preset)"
case "$lock_workflow" in
  infra|full) ok "bootstrap lock workflow preset is valid: $lock_workflow" ;;
  *) bad "bootstrap lock workflow preset is invalid: ${lock_workflow:-missing}" ;;
esac

if [[ "$WORKFLOW_PRESET" != "infra" && "$WORKFLOW_PRESET" != "none" ]]; then
  if [[ -e "$ROOT_DIR/docs/agent-configs/seats.json" ]]; then
    if [[ -x "$ROOT_DIR/scripts/agent-seats.sh" ]] && "$ROOT_DIR/scripts/agent-seats.sh" validate >/dev/null 2>&1; then
      ok "seats.json is valid"
    else
      bad "seats.json is invalid"
    fi
  else
    warn "seats.json is missing; run scripts/agent-seats.sh init"
  fi

  if [[ -e "$ROOT_DIR/docs/agent-configs/model-profiles.json" ]]; then
    warn "inactive legacy model-profiles.json is present; seats.json is authoritative"
    if python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/model-profiles.json" >/dev/null 2>&1; then
      ok "inactive legacy model profile JSON parses"
    else
      warn "inactive legacy model profile JSON is malformed; seats.json is authoritative"
    fi
  fi
fi

if grep -Eq '"schema"[[:space:]]*:[[:space:]]*"agent-context-policy/v1"' "$ROOT_DIR/docs/agent-configs/context-policy.json"; then
  ok "agent context policy schema is agent-context-policy/v1"
else
  bad "agent context policy schema is not agent-context-policy/v1"
fi

if command -v python3 >/dev/null 2>&1; then
  if python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/context-policy.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-context-policy-v1.schema.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-model-profiles-v1.schema.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-seats-v1.schema.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-project-tech-stack-v1.schema.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-bootstrap-lock-v1.schema.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-bootstrap-status-v1.schema.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-bootstrap-verify-report-v1.schema.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-guard-event-v2.schema.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/agent-guard-verification-v2.schema.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/harness-project-knowledge-v1.schema.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/harness-kit-run-report-v1.schema.json" >/dev/null 2>&1 &&
    python3 -I -S -m json.tool "$ROOT_DIR/docs/agent-configs/bootstrap-multi-agent-project/schemas/harness-tier-v1.schema.json" >/dev/null 2>&1; then
    ok "schema JSON parses"
  else
    bad "schema JSON is invalid"
  fi
  if validate_json_contracts >/dev/null; then
    ok "bootstrap JSON contracts validate"
  else
    bad "bootstrap JSON contracts failed validation"
  fi
else
  warn "python3 not found; skipped schema/model JSON validation"
  warn "python3 not found; skipped bootstrap JSON contract validation"
fi

if [[ "$WORKFLOW_PRESET" != "infra" && "$WORKFLOW_PRESET" != "none" ]]; then
  for path in \
  docs/agent-configs/agent-mode-contracts.md \
  docs/agent-configs/agent-handoff-schema.md \
  docs/agent-configs/tier-medium.md \
  docs/agent-configs/karpathy-llm-coding-agent-config.md \
  docs/agent-configs/llm-council-agent-workflow.md \
  docs/agent-configs/task-journal.md \
  docs/agent-configs/bootstrap-multi-agent-project/templates/workflows/karpathy/README.md \
  docs/agent-configs/bootstrap-multi-agent-project/templates/workflows/council/README.md \
  docs/agent-configs/bootstrap-multi-agent-project/templates/workflows/three-mode/README.md \
  docs/agent-configs/first-10-minutes.md \
  docs/agent-configs/project-onboarding.md \
  docs/agent-configs/project-brief.md \
  .codex/config.toml \
  .codex/hooks.json \
  .codex/codex-mode.sh \
  .codex/seat-host.py \
  .codex/README.md \
  .agents/skills/doubt-driven/SKILL.md \
  .claude/commands/spec.md \
  .claude/commands/gate.md \
  .claude/commands/build.md \
  .claude/commands/verify.md \
  .claude/commands/audit.md \
  .claude/commands/project-onboarding.md \
  .claude/commands/codex/setup.md \
  .claude/commands/codex/rescue.md \
  .claude/commands/codex/status.md \
  .claude/commands/doctor.md \
  docs/superpowers/specs/README.md \
  docs/superpowers/specs/project-tech-stack.md \
  docs/superpowers/specs/project-tech-stack.json \
  docs/superpowers/plans/README.md; do
    need_file "$path"
  done
  # The update keeps a mode command that is tracked by git or edited; name it here.
  for path in planning coding reviewing planning-full-flow coding-full-flow reviewing-full-flow; do
    if [[ -e "$ROOT_DIR/.claude/commands/$path.md" || -L "$ROOT_DIR/.claude/commands/$path.md" ]]; then
      warn "old mode command still here: .claude/commands/$path.md (the seat commands /spec /gate /build /verify /audit replace it); delete it, with git rm if tracked, unless you keep it on purpose"
    fi
  done
  if command -v python3 >/dev/null 2>&1; then
    if validate_project_tech_stack_contract >/dev/null; then
      ok "project tech-stack contract validates"
    else
      bad "project tech-stack contract failed validation"
    fi
  else
    warn "python3 not found; skipped project tech-stack contract validation"
  fi
  if [[ -f "$ROOT_DIR/docs/agent-configs/project-brief.md" ]] &&
    grep -Fq '<!-- UNFILLED -->' "$ROOT_DIR/docs/agent-configs/project-brief.md"; then
    warn "project brief is unfilled; run project onboarding before substantive work"
  else
    ok "project brief is filled or not required"
  fi
  if [[ -x "$ROOT_DIR/scripts/agent-onboarding.sh" ]]; then
    onboarding_status_json="$("$ROOT_DIR/scripts/agent-onboarding.sh" status --json 2>/dev/null || true)"
    if printf '%s' "$onboarding_status_json" | python3 -I -S -m json.tool >/dev/null 2>&1; then
      onboarding_status="$(
        printf '%s' "$onboarding_status_json" |
          python3 -I -S -c 'import json,sys; print(json.load(sys.stdin).get("status","invalid"))'
      )"
      case "$onboarding_status" in
        filled) ok "onboarding contract is filled" ;;
        partial) warn "onboarding contract is partial; run scripts/agent-onboarding.sh next" ;;
        unfilled) warn "onboarding contract is unfilled; run scripts/agent-onboarding.sh next" ;;
        *) bad "onboarding contract status is invalid: $onboarding_status" ;;
      esac
    else
      bad "onboarding contract status JSON is invalid"
    fi
  else
    bad "missing executable onboarding helper: scripts/agent-onboarding.sh"
  fi
  check_context_budget
else
  ok "workflow preset is infra-only; workflow philosophy files are opt-in"
fi

need_file scripts/agent-tech-stack-lib.sh
need_executable scripts/agent-tech-stack-lib.sh
need_executable scripts/agent-hook.sh
need_executable scripts/agent-guard.sh
need_file scripts/agent-resources.py
need_executable scripts/agent-tier.py
need_executable scripts/agent-local-only-check.sh
need_executable scripts/harness-kit.sh
need_executable scripts/detect-agent-tech-stack.sh
need_executable scripts/verify-ai-deps.sh

need_bash_syntax scripts/agent-tech-stack-lib.sh
need_bash_syntax scripts/agent-hook.sh
need_bash_syntax scripts/agent-guard.sh
need_bash_syntax scripts/agent-local-only-check.sh
need_bash_syntax scripts/harness-kit.sh
need_bash_syntax scripts/detect-agent-tech-stack.sh
need_bash_syntax scripts/verify-ai-deps.sh
if [[ "$WORKFLOW_PRESET" != "infra" && "$WORKFLOW_PRESET" != "none" ]]; then
  need_executable scripts/agent-seats.sh
  need_bash_syntax scripts/agent-seats.sh
  need_executable scripts/agent-onboarding.sh
  need_bash_syntax scripts/agent-onboarding.sh
  need_bash_syntax .codex/codex-mode.sh
fi

if command -v python3 >/dev/null 2>&1; then
  if python3 -I -S -m json.tool "$ROOT_DIR/.claude/settings.json" >/dev/null 2>&1; then
    ok "Claude settings JSON is valid"
  else
    bad "Claude settings JSON is invalid"
  fi
else
  warn "python3 not found; skipped Claude settings JSON validation"
fi

# With a CLAUDE.md, Claude Code reads AGENTS.md only through this import.
if [[ -f "$ROOT_DIR/CLAUDE.md" ]] && ! grep -Eq '^[[:space:]]*@AGENTS\.md[[:space:]]*$' "$ROOT_DIR/CLAUDE.md"; then
  warn "CLAUDE.md does not import AGENTS.md, so Claude Code skips the kit rules. Add the line @AGENTS.md"
fi

# Local settings may survive a three-way upgrade unchanged. Inspect the active
# files only. A configured hook still needs the host's trust and permission.
host_checks="$(python3 -I -S - "$ROOT_DIR" <<'PY' 2>/dev/null || true
import json
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])

def at_git_root(path):
    import subprocess
    try:
        top = subprocess.run(["git", "-C", str(path), "rev-parse", "--show-toplevel"], capture_output=True,
                             text=True, timeout=10).stdout.strip()
        return bool(top) and Path(top).resolve() == Path(path).resolve()
    except (OSError, subprocess.SubprocessError):
        return False


def codex_hook(sub, missing, root):
    """Accepted commands, byte for byte (Codex trusts a hook by its hash). Below the
    Git root only the command that finds the kit from the session directory works."""
    walk = ("sh -c 'd=$PWD; until [ -f \"$d/docs/agent-configs/agent-bootstrap.lock.json\" ] || "
            "{ [ -e \"$d/.git\" ] && [ -f \"$d/.codex/agent-hook.sh\" ]; }; do "
            "[ \"$d\" != / ] || { echo \"agent-hook: no kit hooks above $PWD\" >&2; exit %d; }; "
            "d=$(dirname \"$d\"); done; [ -f \"$d/.codex/agent-hook.sh\" ] && [ -x \"$d/.codex/agent-hook.sh\" ] || "
            "{ echo \"agent-hook: $d/.codex/agent-hook.sh is missing or not executable\" >&2; exit %d; }; "
            "exec \"$d/.codex/agent-hook.sh\" %s'") % (missing, missing, sub)
    if not at_git_root(root):
        return (walk,)
    if sub == "codex-pretool":
        return (walk, "sh -c 'exec \"$(git rev-parse --show-toplevel)/.codex/agent-hook.sh\" codex-pretool'")
    return (walk, "sh -c 'root=$(git rev-parse --show-toplevel) && exec \"$root/.codex/agent-hook.sh\" %s'" % sub)


def hooks(name):
    try:
        settings = json.loads((root / name).read_text(encoding="utf-8"))
        if not settings.get("disableAllHooks") and isinstance(settings.get("hooks"), dict):
            return settings["hooks"]
    except (OSError, ValueError, AttributeError):
        pass
    return {}


def entries(items):
    if isinstance(items, list):
        yield from (item for item in items if isinstance(item, dict))


def check(label, config, command, matcher=None, block=False, event=None):
    event = event or ("PreToolUse" if matcher else "SessionStart")
    commands = command if isinstance(command, tuple) else (command,)
    for group in entries(config.get(event)):
        if group.get("matcher") != matcher or group.get("if"):
            continue
        for hook in entries(group.get("hooks")):
            if (hook.get("type") == "command" and hook.get("command") in commands
                    and not hook.get("async") and not hook.get("if")
                    and (not block or hook.get("onFailure") == "block")):
                print(label)
                return


claude = hooks(".claude/settings.json")
codex = hooks(".codex/hooks.json")
check("claude-delegate", claude, '"$CLAUDE_PROJECT_DIR"/scripts/agent-hook.sh claude-delegate',
      "^(Agent|Task)$", block=True)
check("claude-start", claude, '"$CLAUDE_PROJECT_DIR"/scripts/agent-hook.sh claude-session-start')
check("codex-delegate", codex,
      """sh -c 'echo "Codex subagents disabled. Use a manual handoff. Do not retry." >&2; exit 2'""",
      "^(spawn_agent|Agent|resume_agent|spawn_agents_on_csv|followup_task)$")
check("codex-start", codex, codex_hook("codex-session-start", 1, root))
for host, config, guard in (
        ("claude", claude, '"$CLAUDE_PROJECT_DIR"/scripts/agent-hook.sh claude-context'),
        ("codex", codex, None)):
    events = ("PreToolUse", "UserPromptSubmit", "Stop", "Interrupt") + (("StopFailure", "SessionEnd") if host == "claude" else ())
    for event in events:
        close = host == "claude" and event == "Stop"
        if host == "codex":
            command = codex_hook("codex-context", 2 if event in ("PreToolUse", "UserPromptSubmit") else 1, root)
        else:
            command = guard.replace("claude-context", "close-out") if close else guard
        check(host + "-" + event, config, command,
              ".*" if event == "PreToolUse" else None,
              block=(host == "claude" and event in ("PreToolUse", "UserPromptSubmit", "StopFailure")), event=event)
# Hooks that are switched off: none of the checks above then means anything.
# The project file, the local file and the file in the home folder all count.
import os

home = Path(os.path.expanduser("~"))


def claude_hooks_off(path):
    try:
        return json.loads(path.read_text(encoding="utf-8")).get("disableAllHooks") is True
    except (OSError, ValueError, AttributeError):
        return False


class Unread(Exception):
    """This reader cannot follow the file."""


BARE_KEY = re.compile(r"[A-Za-z0-9_-]+")
PLAIN_VALUE = re.compile(r"[0-9A-Za-z_+.:-]+(?: [0-9][0-9:.+Zz-]*)?")


def read_toml(text):
    """What the Python without tomllib needs to answer one question: the
    tables and keys of a TOML 1.0 file, with strings, arrays and inline
    tables followed to their end and every other value kept as text. It
    raises Unread for what it cannot follow. It is not a validator: it
    accepts some files that TOML rejects (a table opened twice, a wrong
    number or date)."""
    size, doc = len(text), {}
    state = {"at": 0}

    def here():
        return text[state["at"]] if state["at"] < size else ""

    def skip(lines):
        while state["at"] < size:
            ch = text[state["at"]]
            if ch in " \t" or (lines and ch in "\r\n"):
                state["at"] += 1
            elif ch == "#":
                while state["at"] < size and text[state["at"]] != "\n":
                    state["at"] += 1
            else:
                break

    def string():
        at, quote = state["at"], here()
        if text.startswith(quote * 3, at):
            end = at + 3
            while end < size and not text.startswith(quote * 3, end):
                end += 2 if quote == '"' and text[end] == "\\" else 1
            if end >= size:
                raise Unread()
            while text.startswith(quote * 3, end + 1):
                end += 1  # up to two quotes before the end belong to the text
            state["at"] = end + 3
            return text[at + 3:end]
        end = at + 1
        while end < size and text[end] not in (quote, "\n"):
            end += 2 if quote == '"' and text[end] == "\\" else 1
        if end >= size or text[end] != quote:
            raise Unread()
        state["at"] = end + 1
        return text[at + 1:end]

    def key():
        parts = []
        while True:
            skip(False)
            quote = here()
            if quote and quote in "\"'":
                if text.startswith(quote * 3, state["at"]):
                    raise Unread()
                part = string()
                if quote == '"' and "\\" in part:
                    raise Unread()  # an escaped key is not worth guessing
            else:
                found = BARE_KEY.match(text, state["at"])
                if not found:
                    raise Unread()
                part, state["at"] = found.group(0), found.end()
            parts.append(part)
            skip(False)
            if here() != ".":
                return parts
            state["at"] += 1

    def put(table, parts, item):
        for part in parts[:-1]:
            table = table.setdefault(part, {})
            if not isinstance(table, dict):
                raise Unread()
        if parts[-1] in table:
            raise Unread()
        table[parts[-1]] = item

    def pair(table):
        parts = key()
        if here() != "=":
            raise Unread()
        state["at"] += 1
        put(table, parts, value())

    def value():
        skip(False)
        ch = here()
        if ch and ch in "\"'":
            return string()
        if ch == "[":
            state["at"] += 1
            while True:
                skip(True)
                if here() != "]":
                    value()
                    skip(True)
                    if here() == ",":
                        state["at"] += 1
                        continue
                if here() != "]":
                    raise Unread()
                state["at"] += 1
                return []
        if ch == "{":
            state["at"] += 1
            inner = {}
            skip(False)
            while here() != "}":
                pair(inner)
                skip(False)
                if here() == ",":
                    state["at"] += 1
                    skip(False)
                    if here() == "}":
                        raise Unread()
                elif here() != "}":
                    raise Unread()
            state["at"] += 1
            return inner
        found = PLAIN_VALUE.match(text, state["at"])
        if not found:
            raise Unread()
        word = found.group(0)
        if word[0].isalpha() and word not in ("true", "false", "inf", "nan"):
            raise Unread()  # not a TOML value: False, yes, a bare word
        state["at"] = found.end()
        return {"true": True, "false": False}.get(word, word)

    table = doc
    while True:
        skip(True)
        if state["at"] >= size:
            return doc
        if here() == "[":
            many = text.startswith("[[", state["at"])
            state["at"] += 2 if many else 1
            parts = key()
            if not text.startswith("]]" if many else "]", state["at"]):
                raise Unread()
            state["at"] += 2 if many else 1
            table = doc
            for part in parts[:-1]:
                table = table.setdefault(part, {})
                if isinstance(table, list) and table:
                    table = table[-1]
                if not isinstance(table, dict):
                    raise Unread()
            if many:
                rows = table.setdefault(parts[-1], [])
                if not isinstance(rows, list):
                    raise Unread()
                table = {}
                rows.append(table)
            else:
                table = table.setdefault(parts[-1], {})
                if not isinstance(table, dict):
                    raise Unread()
        else:
            pair(table)
        skip(False)
        if here() and here() not in "\r\n":
            raise Unread()


def codex_hooks_off(path):
    """True: the file turns Codex hooks off. False: it does not, or there is
    no file. None: the file is there and cannot be read as TOML, so nothing
    is known about the hooks."""
    if not path.is_file():
        return False
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, ValueError):
        return None
    try:
        import tomllib
    except ImportError:
        # Older system Python: the reader above, the same answers for the
        # same file.
        try:
            features = read_toml(text).get("features")
        except (Unread, RecursionError):
            return None
    else:
        try:
            features = tomllib.loads(text).get("features")
        except (ValueError, RecursionError):
            return None
    return isinstance(features, dict) and features.get("hooks") is False


for label, path in ((".claude/settings.json", root / ".claude/settings.json"),
                    (".claude/settings.local.json", root / ".claude/settings.local.json"),
                    ("~/.claude/settings.json", home / ".claude/settings.json")):
    if claude_hooks_off(path):
        print("hooks-off\t%s\tclaude" % label)
for label, path in ((".codex/config.toml", root / ".codex/config.toml"),
                    ("~/.codex/config.toml", home / ".codex/config.toml")):
    off = codex_hooks_off(path)
    if off is not False:
        print("%s\t%s\tcodex" % ("hooks-off" if off else "hooks-unread", label))
config = root / ".codex/config.toml"
if config.is_file():
    content = config.read_text(encoding="utf-8")
    try:
        import tomllib
    except ImportError:
        # Older system Python can only recognize the generated stanza.
        disabled = re.search(r"^\[agents\]\s+enabled\s*=\s*false\s*$", content, re.M)
    else:
        disabled = tomllib.loads(content).get("agents", {}).get("enabled") is False
    if disabled:
        print("codex-disabled")
PY
)"
while IFS=$'\t' read -r hook_kind hook_where hook_host; do
  if [[ "$hook_kind" == hooks-unread ]]; then
    warn "$hook_where cannot be read as TOML, so Codex hooks were not checked (features.hooks is unknown). Repair the file, then run this again"
    continue
  fi
  [[ "$hook_kind" == hooks-off ]] || continue
  if [[ "$hook_host" == codex ]]; then
    bad "Codex hooks are turned off (features.hooks = false in $hook_where): the edit guard and the turn checks do not run"
  else
    bad "Claude hooks are turned off (disableAllHooks in $hook_where): the edit guard, the turn checks and close-out do not run"
  fi
done <<<"$host_checks"

# Hook self-test: three canned payloads must each be blocked with exit 2. It
# proves that the scripts answer; only a real session proves that the host
# calls them. Stored acknowledgements do not count and no event is written.
hook_selftest() {
  local label sub payload rc guard_rc=0 failed="" ran=0 state
  if ! command -v python3 >/dev/null 2>&1; then
    warn "python3 not found; skipped the hook self-test"
    return 0
  fi
  [[ -x "$ROOT_DIR/scripts/agent-hook.sh" && -x "$ROOT_DIR/scripts/agent-guard.sh" ]] || return 0
  # The probes get a state folder of their own: they must not refresh the
  # context pack, or change any other state, of the project they check.
  if ! state="$(mktemp -d "${TMPDIR:-/tmp}/agent-doctor-selftest.XXXXXX" 2>/dev/null)" || [[ -z "$state" ]]; then
    warn "hook self-test skipped: no temporary folder for its state"
    return 0
  fi
  # The guard itself says whether the kit file is protected in this project.
  (cd "$ROOT_DIR" && env -u AGENT_GUARD_EDIT_ACK AGENT_STATE_DIR="$state" AGENT_GUARD_SELFTEST=1 AGENT_GUARD_ACK_TTL_SECONDS=0 \
    scripts/agent-guard.sh pre-edit --strict --use-ack-log -- scripts/agent-guard.sh >/dev/null 2>&1) || guard_rc=$?
  for label in claude-edit claude-agent codex-patch; do
    case "$label" in
      claude-edit) sub=claude-pretool ;;
      claude-agent) sub=claude-delegate ;;
      *) sub=codex-pretool ;;
    esac
    if [[ "$label" != claude-agent && "$guard_rc" -ne 3 ]]; then
      continue
    fi
    payload="$(python3 -I -S - "$label" "$ROOT_DIR" <<'PY'
import json
import sys

label, root = sys.argv[1:3]
if label == "claude-edit":
    doc = {"session_id": "doctor-selftest", "hook_event_name": "PreToolUse", "tool_name": "Edit",
           "tool_input": {"file_path": root + "/scripts/agent-guard.sh"}}
elif label == "claude-agent":
    doc = {"session_id": "doctor-selftest", "hook_event_name": "PreToolUse", "tool_name": "Agent",
           "permission_mode": "default", "tool_input": {"description": "self-test", "run_in_background": True}}
else:
    doc = {"session_id": "doctor-selftest", "hook_event_name": "PreToolUse", "tool_name": "apply_patch", "cwd": root,
           "tool_input": {"command": "*** Begin Patch\n*** Update File: scripts/agent-guard.sh\n@@\n-a\n+b\n*** End Patch\n"}}
print(json.dumps(doc))
PY
)"
    rc=0
    printf '%s' "$payload" | (cd "$ROOT_DIR" && env -u AGENT_GUARD_EDIT_ACK AGENT_STATE_DIR="$state" \
      AGENT_GUARD_SELFTEST=1 AGENT_GUARD_ACK_TTL_SECONDS=0 scripts/agent-hook.sh "$sub" >/dev/null 2>&1) || rc=$?
    ran=$((ran + 1))
    [[ "$rc" -eq 2 ]] || failed="${failed}${failed:+, }$label exited $rc"
  done
  rm -rf "$state"
  if [[ -n "$failed" ]]; then
    bad "hook self-test: a call that must be blocked was let through ($failed; expected exit 2)"
  elif [[ "$ran" -eq 3 ]]; then
    ok "hook self-test: 3 canned calls are blocked (a protected edit, a background agent)"
  else
    warn "hook self-test: the edit guard was not tested, because the protected paths of this project do not cover scripts/agent-guard.sh; the background agent call is blocked"
  fi
}
hook_selftest

if [[ "$host_checks" == *claude-delegate* ]]; then
  ok "Claude settings include the kit's Agent/Task confirmation hook"
else
  warn "Claude delegation guard unconfirmed: review the Agent/Task hook in .claude/settings.json"
fi
if [[ "$host_checks" == *claude-start* ]]; then
  ok "Claude SessionStart configured"
else
  warn "Claude SessionStart missing or changed in .claude/settings.json"
fi
if [[ "$host_checks" == *codex-delegate* ]]; then
  ok "Codex PreToolUse delegation guard configured"
else
  warn "Codex PreToolUse delegation guard missing or changed in .codex/hooks.json"
fi

# The hook path may also start at "$CLAUDE_PROJECT_DIR", which keeps it working
# after the agent changes directory.
if grep -Eq '(\./|[$][{]?CLAUDE_PROJECT_DIR[}]?(\\")?/)scripts/agent-hook\.sh(\\")? claude-pretool' "$ROOT_DIR/.claude/settings.json"; then
  ok "Claude PreToolUse uses shared agent hook"
else
  bad "Claude PreToolUse does not use shared agent hook"
fi
# Claude Code runs a hook command in the session's current directory, so a
# relative path stops working once the agent changes directory. A
# settings.json kept from an older kit may still have it.
if grep -Eq '"command": *"\./scripts/agent-hook\.sh ' "$ROOT_DIR/.claude/settings.json"; then
  warn "Claude hooks use a relative path and stop after the agent changes directory: start each command with \"\$CLAUDE_PROJECT_DIR\"/scripts/agent-hook.sh (see the settings.json candidate)"
fi

if grep -Fq '"matcher": "Edit|Write|MultiEdit|NotebookEdit"' "$ROOT_DIR/.claude/settings.json"; then
  ok "Claude PreToolUse guards edit/write tools"
elif grep -Fq '"matcher": "Edit|Write|MultiEdit"' "$ROOT_DIR/.claude/settings.json"; then
  # An update keeps an edited settings.json; its candidate has the new matcher.
  bad "Claude PreToolUse does not guard NotebookEdit: use matcher Edit|Write|MultiEdit|NotebookEdit (see the settings.json candidate)"
else
  bad "Claude PreToolUse does not guard edit/write tools"
fi

if [[ "$WORKFLOW_PRESET" != "infra" && "$WORKFLOW_PRESET" != "none" ]]; then
  if [[ "$host_checks" == *codex-disabled* ]]; then
    ok "Codex native subagents disabled in .codex/config.toml"
  else
    warn "Codex native subagents may be enabled. Review agents.enabled in .codex/config.toml"
  fi
  for entry in claude-PreToolUse claude-UserPromptSubmit claude-Stop claude-StopFailure claude-Interrupt \
               claude-SessionEnd codex-PreToolUse codex-UserPromptSubmit codex-Stop codex-Interrupt; do
    if ! grep -Fxq "$entry" <<<"$host_checks"; then
      warn "Context pause hook missing or changed ($entry). Review active settings and upgrade candidates."
    fi
  done
  if [[ "$host_checks" == *codex-start* ]]; then
    ok "Codex SessionStart configured"
  else
    warn "Codex SessionStart missing or changed in .codex/hooks.json"
  fi
  if grep -Fq 'codex-preflight' "$ROOT_DIR/.codex/codex-mode.sh"; then
    ok "Codex helper calls shared hook preflight"
  else
    bad "Codex helper does not call shared hook preflight"
  fi
  if python3 -I -S - "$ROOT_DIR/.codex/hooks.json" "$ROOT_DIR" >/dev/null 2>&1 <<'PY'; then
import json
import re
import sys

# A PreToolUse group whose matcher takes apply_patch runs the kit hook.
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        groups = json.load(handle)["hooks"]["PreToolUse"]
except Exception:
    sys.exit(1)


def takes_patch(matcher):
    if matcher in (None, "", "*"):
        return True
    try:
        return re.search(matcher, "apply_patch") is not None
    except (re.error, TypeError):
        return False


# The kit entry, byte for byte: Codex trusts a hook by its hash, and a
# command that only names the guard (echo, a comment) must not pass.
def at_git_root(path):
    import subprocess
    try:
        top = subprocess.run(["git", "-C", str(path), "rev-parse", "--show-toplevel"], capture_output=True,
                             text=True, timeout=10).stdout.strip()
        return bool(top) and Path(top).resolve() == Path(path).resolve()
    except (OSError, subprocess.SubprocessError):
        return False


def codex_hook(sub, missing, root):
    """Accepted commands, byte for byte (Codex trusts a hook by its hash). Below the
    Git root only the command that finds the kit from the session directory works."""
    walk = ("sh -c 'd=$PWD; until [ -f \"$d/docs/agent-configs/agent-bootstrap.lock.json\" ] || "
            "{ [ -e \"$d/.git\" ] && [ -f \"$d/.codex/agent-hook.sh\" ]; }; do "
            "[ \"$d\" != / ] || { echo \"agent-hook: no kit hooks above $PWD\" >&2; exit %d; }; "
            "d=$(dirname \"$d\"); done; [ -f \"$d/.codex/agent-hook.sh\" ] && [ -x \"$d/.codex/agent-hook.sh\" ] || "
            "{ echo \"agent-hook: $d/.codex/agent-hook.sh is missing or not executable\" >&2; exit %d; }; "
            "exec \"$d/.codex/agent-hook.sh\" %s'") % (missing, missing, sub)
    if not at_git_root(root):
        return (walk,)
    if sub == "codex-pretool":
        return (walk, "sh -c 'exec \"$(git rev-parse --show-toplevel)/.codex/agent-hook.sh\" codex-pretool'")
    return (walk, "sh -c 'root=$(git rev-parse --show-toplevel) && exec \"$root/.codex/agent-hook.sh\" %s'" % sub)


from pathlib import Path
GUARD = codex_hook("codex-pretool", 2, Path(sys.argv[2]))


def runs_guard(group):
    # Codex does not wait for an async hook, so it cannot block.
    return any(isinstance(h, dict) and h.get("type") == "command" and h.get("command") in GUARD
               and not h.get("async") for h in group.get("hooks") or [])


sys.exit(0 if any(isinstance(g, dict) and takes_patch(g.get("matcher")) and runs_guard(g)
                  for g in groups if isinstance(groups, list)) else 1)
PY
    ok "Codex PreToolUse guards apply_patch"
  else
    bad "Codex PreToolUse does not guard apply_patch (.codex/hooks.json)"
  fi
else
  ok "Codex mode helper not installed for infra-only workflow"
fi

if "$ROOT_DIR/scripts/detect-agent-tech-stack.sh" --summary >/dev/null 2>&1; then
  ok "runtime detector runs"
else
  bad "runtime detector failed"
fi

detector_summary="$("$ROOT_DIR/scripts/detect-agent-tech-stack.sh" --summary 2>/dev/null || true)"
if [[ "$detector_summary" == *"modules="* ]]; then
  ok "runtime detector reports modules"
else
  bad "runtime detector summary does not report modules"
fi

expected_detector_hash="$(lock_value detector_summary_sha256)"
actual_detector_hash="$(printf '%s' "$detector_summary" | hash_text)"
if [[ -n "$expected_detector_hash" && "$expected_detector_hash" == "$actual_detector_hash" ]]; then
  ok "runtime detector summary matches bootstrap lock"
else
  bad "runtime detector summary drifted from bootstrap lock"
fi

if "$ROOT_DIR/scripts/agent-hook.sh" guard-local-state >/dev/null 2>&1; then
  ok "local-only agent state is not tracked"
else
  bad "local-only agent state guard failed"
fi

no_scan_paths="$("$ROOT_DIR/scripts/agent-hook.sh" no-scan-paths 2>/dev/null || true)"
# Here-strings, not `printf | grep -q`: under pipefail, grep exiting on the first
# match can SIGPIPE printf and turn a hit into a miss on a busy machine.
no_scan_complete=true
for no_scan_needle in '.claude/worktrees/' '.tools/' '.gemini/' '.windsurf/' '.openclaude/' \
  'AGENTS.local.md' 'local.properties' '*.jks'; do
  grep -Fq -- "$no_scan_needle" <<<"$no_scan_paths" || no_scan_complete=false
done
if [[ "$no_scan_complete" == "true" ]]; then
  ok "no-scan guard exposes local/sensitive paths"
else
  bad "no-scan guard paths are incomplete"
fi

if "$ROOT_DIR/scripts/agent-hook.sh" codex-preflight --check-only planning standard >/dev/null 2>&1; then
  ok "shared agent hook codex preflight passes"
else
  bad "shared agent hook codex preflight failed"
fi

if "$ROOT_DIR/scripts/agent-guard.sh" check >/dev/null 2>&1; then
  ok "agent guard check passes"
else
  bad "agent guard check failed"
fi

pending_found=false
while IFS= read -r pending_candidate; do
  pending_found=true
  warn "pending generated candidate requires review: $pending_candidate"
done < <(pending_bootstrap_generated_candidate all)
if [[ "$pending_found" == false ]]; then
  ok "no pending generated candidates"
fi

lock_version="$(sed -n 's/.*"version": "\([^"]*\)".*/\1/p' "$ROOT_DIR/docs/agent-configs/agent-bootstrap.lock.json" 2>/dev/null | head -1)"
if [[ -n "$lock_version" ]]; then
  stale_version_refs=""
  for version_file in README.md docs/superpowers/specs/project-tech-stack.json docs/agent-configs/project-brief.md; do
    [[ -f "$ROOT_DIR/$version_file" ]] || continue
    while IFS= read -r found_version; do
      [[ -n "$found_version" && "$found_version" != "$lock_version" ]] &&
        stale_version_refs="$stale_version_refs $version_file:$found_version"
    done < <(grep -oE '20[0-9]{2}\.[0-9]{2}\.[0-9]{2}\.[0-9]+' "$ROOT_DIR/$version_file" 2>/dev/null | sort -u)
  done
  if [[ -n "$stale_version_refs" ]]; then
    warn "stale harness version references (lock is $lock_version):$stale_version_refs"
  else
    ok "harness version references match lock ($lock_version)"
  fi
fi

if [[ "$WORKFLOW_PRESET" != "infra" && "$WORKFLOW_PRESET" != "none" ]]; then
  if codex_doctor_out="$("$ROOT_DIR/.codex/codex-mode.sh" doctor 2>&1)"; then
    ok "Codex helper doctor passes"
  else
    codex_candidate="$(find "$ROOT_DIR/.codex" -name '*.generated.*' -print 2>/dev/null | head -1)"
    if [[ -n "$codex_candidate" && ! -w "$ROOT_DIR/.codex" ]]; then
      warn "Codex helper doctor skipped: read-only .codex candidate unapplied (${codex_candidate#"$ROOT_DIR"/}); promote with write access"
    else
      # Name the doctor's first failure so the reader need not rerun it.
      codex_doctor_reason=""
      while IFS= read -r codex_doctor_line; do
        if [[ "$codex_doctor_line" == "  FAIL  "* ]]; then
          codex_doctor_reason="${codex_doctor_line#"  FAIL  "}"
          break
        fi
      done <<<"$codex_doctor_out"
      bad "Codex helper doctor failed${codex_doctor_reason:+: $codex_doctor_reason}"
    fi
  fi
else
  ok "Codex helper doctor skipped for infra-only workflow"
fi

if [[ -x "$ROOT_DIR/scripts/test-bootstrap-multi-agent-project.sh" ]]; then
  if [[ "${AGENT_BOOTSTRAP_SKIP_SMOKE:-}" == "1" ]]; then
    warn "portable bootstrap integration smoke test skipped to avoid recursion"
  elif [[ ! -t 0 ]]; then
    warn "portable bootstrap integration smoke test skipped in non-interactive shell"
  elif ! command -v timeout >/dev/null 2>&1; then
    warn "portable bootstrap integration smoke test skipped because timeout is unavailable"
  elif AGENT_BOOTSTRAP_SKIP_SMOKE=1 timeout 120 "$ROOT_DIR/scripts/test-bootstrap-multi-agent-project.sh" </dev/null >/dev/null 2>&1; then
    ok "portable bootstrap integration smoke test passes"
  else
    bad "portable bootstrap integration smoke test failed"
  fi
fi

finish_report
