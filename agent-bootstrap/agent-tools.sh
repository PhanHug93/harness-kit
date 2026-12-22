#!/usr/bin/env bash
# Harness Kit tool helper: checks, installs or upgrades agentmemory and
# CodeGraph to the versions this kit was tested with (AGENTMEMORY_TESTED and
# CODEGRAPH_TESTED in verify-ai-deps.sh). Kit home and kit release copies
# only; never emitted into projects. Started by agent-memory-update,
# agent-codegraph-update, `scripts/harness-kit.sh --tool NAME`, and the offers
# at the end of a kit install or update.
# Exit codes: 0 nothing to do or done, 3 work pending or done with warnings,
# 1 refused or failed, 2 usage error.
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
VERIFY="$KIT_DIR/verify-ai-deps.sh"
STAMP="$(date +%Y%m%d-%H%M%S)"
MCP_TOOLS="explore,search,node,callers,callees,impact,status,files"

TOOL=""
MODE=default
JSON=false
MIGRATE_GRAPH=false
NO_BACKUP=false
PREFIX_ARG=""
PROJECTS=()
WARNINGS=()
NEEDS=()
OPTIONAL=()
RESULT=checked
INSTALLED=""
PREFIX=""
ACTION=""
PIN=""
PKG=""
CMD=""
LOG=""
AM_URL="${AGENTMEMORY_URL:-http://localhost:3111}"
AM_UP=false
AM_DATA=""
AM_HOSTS=()
AM_COUNTS=""
AM_STOPPED=false
CG_PIDS=()
INDEXED=()
OFFERING=false

usage() {
  cat <<'USAGE'
Usage: agent-tools.sh agentmemory|codegraph [--check | --yes | --offer] [--json]
                      [--migrate-graph] [--no-backup] [--prefix DIR] [--project DIR]...

Installs or upgrades agentmemory or CodeGraph to the version this kit was
tested with. It never downgrades and never runs `codegraph install` or
`codegraph upgrade`.

  (no mode)        show the status and the plan; in a terminal, ask, then act
  --check          show the status and the plan only; never asks or changes anything
  --yes            act without asking (agents: only after the user agreed)
  --offer          quiet at or above the tested version; in a terminal one question,
                   otherwise one note line; always exits 0
  --json           print one JSON object (schema agent-tools-v1) instead of text
  --migrate-graph  agentmemory: also run the one-way graph migration
                   (agentmemory graph-index migrate --allow-legacy-scan)
  --no-backup      agentmemory: skip the data backup before the upgrade
  --prefix DIR     the npm prefix of the install to use when several exist
  --project DIR    codegraph: a project whose .codegraph/ index is rebuilt (repeatable;
                   default: the current Git root when it has one)

JSON keys: schema, tool, installed (null when missing), pin, action (none, install,
upgrade, newer-than-pin), needs_consent (stop-server, stop-processes),
optional_steps (migrate-graph), result (checked, done, done-with-warnings, failed),
warnings, log.
Environment: AGENTMEMORY_URL (default http://localhost:3111), AGENTMEMORY_DATA_DIR,
AGENTMEMORY_START_CMD (command that starts the server; default: agentmemory).
Exit codes: 0 nothing to do or done, 3 work pending or done with warnings,
1 refused or failed, 2 usage error.
USAGE
}

usage_error() {
  printf 'agent-tools: %s\n' "$1" >&2
  usage >&2
  exit 2
}

# One python program for the parts bash does badly: package.json, versions,
# JSON, HTTP, sqlite and process lists. Secrets never reach its output.
PY_HELPER='
import json, os, re, sqlite3, subprocess, sys, urllib.error, urllib.parse, urllib.request


def parse(text):
    core, _, pre = str(text).split("+")[0].partition("-")
    try:
        numbers = [int(part) for part in core.split(".")]
    except ValueError:
        return None
    numbers += [0] * (3 - len(numbers))
    return tuple(numbers) + ((0,) if pre else (1,))


def manifest(pkgdir):
    try:
        with open(os.path.join(pkgdir, "package.json"), encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def installs(pkg, prefix_arg, *paths):
    found = {}

    def add_prefix(prefix):
        pkgdir = os.path.join(prefix, "lib", "node_modules", pkg)
        data = manifest(pkgdir)
        if data and data.get("name") == pkg:
            found.setdefault(os.path.realpath(pkgdir), (os.path.realpath(prefix), str(data.get("version", ""))))
            return True
        return False

    if prefix_arg:
        sys.exit(0 if add_prefix(prefix_arg) and not print_found(found) else 4)
    for path in paths:
        real = os.path.realpath(path)
        current, hit = os.path.dirname(real), False
        while True:
            data = manifest(current)
            if data and data.get("name") == pkg:
                prefix = current
                for _ in range(len(pkg.split("/")) + 2):
                    prefix = os.path.dirname(prefix)
                if os.path.realpath(os.path.join(prefix, "lib", "node_modules", pkg)) == os.path.realpath(current):
                    add_prefix(prefix)
                else:
                    found.setdefault(os.path.realpath(current), ("", str(data.get("version", ""))))
                hit = True
                break
            parent = os.path.dirname(current)
            if parent == current:
                break
            current = parent
        if hit:
            continue
        # A wrapper script: look for absolute .../bin directories it names.
        try:
            if os.path.getsize(real) > 65536:
                continue
            with open(real, encoding="utf-8", errors="replace") as handle:
                text = handle.read()
        except OSError:
            continue
        for match in re.finditer(r"(/[^\s\"\x27$`;:]+?)/bin(?=[\"\x27/\s]|$)", text):
            add_prefix(match.group(1))
    print_found(found)


def print_found(found):
    for pkgdir, (prefix, version) in sorted(found.items()):
        print(f"{prefix}\t{version}\t{pkgdir}")


def compare(have, want):
    a, b = parse(have), parse(want)
    if a is None or b is None:
        print("x")
    else:
        print((a > b) - (a < b))


def urlup(url):
    try:
        urllib.request.urlopen(url.rstrip("/") + "/agentmemory/health", timeout=3)
    except urllib.error.HTTPError:
        pass
    except Exception:
        sys.exit(1)


def secret():
    value = os.environ.get("AGENTMEMORY_SECRET", "")
    if not value:
        try:
            with open(os.path.expanduser("~/.agentmemory/secret"), encoding="utf-8") as handle:
                value = handle.read().strip()
        except OSError:
            value = ""
    return value


def amcounts(url):
    token, out = secret(), {}
    if not token:
        print("{}")
        return

    def get(path):
        request = urllib.request.Request(url.rstrip("/") + "/agentmemory/" + path,
                                         headers={"Authorization": "Bearer " + token})
        with urllib.request.urlopen(request, timeout=60) as response:
            return json.load(response)

    def count(name):
        # The total the API reports, else every page through nextCursor.
        # Lessons come back as one slice of at most "limit" with no paging
        # data: a slice that fills the limit may be cut, so it is no count.
        limit = 100000
        seen, cursor = 0, None
        for _ in range(10000):
            query = [] if name == "actions" else [f"limit={limit}"]
            if cursor:
                query.append("cursor=" + urllib.parse.quote(str(cursor)))
            data = get(name + ("?" + "&".join(query) if query else ""))
            total = data.get("total")
            if isinstance(total, int) and not isinstance(total, bool):
                return total
            items = data.get(name, [])
            seen += len(items)
            cursor = data.get("nextCursor")
            if not cursor:
                if name != "actions" and len(items) >= limit:
                    raise RuntimeError("the list may be cut at the limit")
                return seen
        raise RuntimeError("too many pages")

    for name in ("memories", "lessons", "actions"):
        try:
            out[name] = count(name)
        except Exception:
            pass
    print(json.dumps(out, sort_keys=True))


def amdatadir(port):
    pattern = re.compile(r"--namespace agentmemory-" + re.escape(port) + r"\b.*--file (.+?)/compose/worker-compose\.yaml")
    lines = sys.stdin.read().splitlines()  # read everything: no SIGPIPE upstream
    for line in lines:
        match = pattern.search(line)
        if match:
            print(match.group(1))
            return


def hooked(host):
    home = os.path.expanduser("~")
    if host == "claude-code":
        try:
            with open(os.path.join(home, ".claude", "settings.json"), encoding="utf-8") as handle:
                data = json.load(handle)
        except (OSError, ValueError):
            sys.exit(1)
        sys.exit(0 if isinstance(data, dict) and "agentmemory" in json.dumps(data.get("hooks", {})) else 1)
    for name in ("hooks.json", "config.toml"):
        try:
            with open(os.path.join(home, ".codex", name), encoding="utf-8") as handle:
                if "agentmemory" in handle.read():
                    sys.exit(0)
        except OSError:
            pass
    sys.exit(1)


def mcphas(host, project=""):
    home = os.path.expanduser("~")
    if host == "claude":
        try:
            with open(os.path.join(home, ".claude.json"), encoding="utf-8") as handle:
                data = json.load(handle)
        except (OSError, ValueError):
            sys.exit(1)
        if not isinstance(data, dict):
            sys.exit(1)
        # User scope, and the local scope of this project only: another
        # project entry does not serve this one.
        scopes = [data.get("mcpServers") or {}]
        projects = data.get("projects") or {}
        if project and isinstance(projects, dict) and isinstance(projects.get(project), dict):
            scopes.append(projects[project].get("mcpServers") or {})
        sys.exit(0 if any(isinstance(s, dict) and "codegraph" in s for s in scopes) else 1)
    try:
        with open(os.path.join(home, ".codex", "config.toml"), encoding="utf-8") as handle:
            text = handle.read()
    except OSError:
        sys.exit(1)
    sys.exit(0 if re.search(r"^\s*\[mcp_servers\.\"?codegraph\"?\]", text, re.M) else 1)


def cgcounts(db, root):
    keep = None
    try:
        listed = subprocess.run(["git", "-C", root, "ls-files", "-co", "--exclude-standard", "-z"],
                                capture_output=True, check=True).stdout.decode("utf-8", "replace")
        keep = set(filter(None, listed.split("\0")))
    except Exception:
        keep = None
    counts = {}
    try:
        # Read only through query_only: a mode=ro connection cannot open a WAL
        # database whose -shm file is gone. The busy timeout waits for the
        # CodeGraph writer.
        if not os.path.isfile(db):
            raise OSError("no index database")
        conn = sqlite3.connect(db, timeout=60)
        conn.execute("pragma query_only = on")
        for path, language in conn.execute("select path, language from files"):
            rel = os.path.relpath(path, root) if os.path.isabs(path) else path
            if keep is not None and rel not in keep:
                continue
            counts[language or "unknown"] = counts.get(language or "unknown", 0) + 1
    except Exception as error:
        print(f"could not read {db}: {error}", file=sys.stderr)
        sys.exit(1)
    print(json.dumps(counts, sort_keys=True))


def countdiff(before, after, *exempt):
    # --skip-missing: a key absent after is unknown (a count that failed),
    # not zero. Without it (index languages), an absent language is zero.
    try:
        old, new = json.loads(before or "{}"), json.loads(after or "{}")
    except ValueError:
        return
    skip_missing = "--skip-missing" in exempt
    for key in sorted(old):
        if key in exempt or (skip_missing and key not in new):
            continue
        if new.get(key, 0) < old[key]:
            print(f"{key}: {old[key]} before, {new.get(key, 0)} after")


def pids(*needles):
    # A process of the install: its executable lives under a needle, or it is
    # node running a script under a needle. A mention elsewhere (an editor
    # with a file open, a shell) does not count.
    # A needle ending in / is a directory the executable lives under; any
    # other needle must equal the executable (bin/codegraph, not
    # bin/codegraph-worker).
    me = str(os.getpid())

    def match(path):
        return any(path.startswith(n) if n.endswith("/") else path == n for n in needles)

    for line in sys.stdin.read().splitlines():
        pid, _, command = line.strip().partition(" ")
        argv = command.split()
        if pid == me or not argv:
            continue
        hit = match(argv[0])
        if not hit and os.path.basename(argv[0]) == "node" and len(argv) > 1:
            hit = match(argv[1])
        if hit:
            print(pid)


def redact(path):
    # Replace the bearer value and KEY=value pairs that look like secrets.
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError:
        return
    token = secret()
    if token:
        text = text.replace(token, "***")
    text = re.sub(r"(?i)\b([A-Z0-9_]*(?:SECRET|TOKEN|PASSWORD|API_KEY)[A-Z0-9_]*)=\S+", r"\1=***", text)
    text = re.sub(r"(?i)(authorization:\s*bearer\s+)\S+", r"\1***", text)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


def usesdir(path):
    # exit 0 when another process names PATH in its command line; reads all
    # input first, so the writer never gets SIGPIPE.
    me = str(os.getpid())
    lines = sys.stdin.read().splitlines()
    for line in lines:
        pid, _, command = line.strip().partition(" ")
        if pid != me and path in command and "agent-tools.sh" not in command:
            sys.exit(0)
    sys.exit(1)


def report():
    env = os.environ

    def items(name):
        return [item for item in env.get(name, "").split("\n") if item]

    print(json.dumps({
        "schema": "agent-tools-v1",
        "tool": env["AT_TOOL"],
        "installed": env.get("AT_INSTALLED") or None,
        "pin": env["AT_PIN"],
        "action": env["AT_ACTION"],
        "needs_consent": items("AT_NEEDS"),
        "optional_steps": items("AT_OPTIONAL"),
        "result": env["AT_RESULT"],
        "warnings": items("AT_WARNINGS"),
        "log": env.get("AT_LOG") or None,
    }))


commands = {"installs": installs, "compare": compare, "urlup": urlup, "amcounts": amcounts,
            "amdatadir": amdatadir, "hooked": hooked, "mcphas": mcphas, "cgcounts": cgcounts,
            "countdiff": countdiff, "pids": pids, "redact": redact, "usesdir": usesdir, "report": report}
commands[sys.argv[1]](*sys.argv[2:])
'
py() { python3 -I -B -c "$PY_HELPER" "$@"; }

log_line() { [ -z "$LOG" ] || printf '%s\n' "$*" >>"$LOG"; }
say() {
  log_line "$*"
  [ "$JSON" = true ] || printf '%s\n' "$*"
}
warn() {
  WARNINGS+=("$*")
  say "WARN: $*"
}
join_lines() { [ "$#" -eq 0 ] || printf '%s\n' "$@"; }

# finish CODE: print the JSON report when asked, then exit.
finish() {
  [ -z "$LOG" ] || [ ! -f "$LOG" ] || py redact "$LOG" || true
  if [ "$JSON" = true ]; then
    AT_TOOL="$TOOL" AT_INSTALLED="$INSTALLED" AT_PIN="$PIN" AT_ACTION="$ACTION" AT_RESULT="$RESULT" AT_LOG="$LOG" \
      AT_NEEDS="$(join_lines ${NEEDS[@]+"${NEEDS[@]}"})" \
      AT_OPTIONAL="$(join_lines ${OPTIONAL[@]+"${OPTIONAL[@]}"})" \
      AT_WARNINGS="$(join_lines ${WARNINGS[@]+"${WARNINGS[@]}"})" \
      py report
  fi
  # An accepted offer never changes the caller's result.
  [ "$OFFERING" = false ] || exit 0
  exit "$1"
}

fail() {
  RESULT=failed
  say "ERROR: $*"
  [ -z "$LOG" ] || say "log: $LOG"
  finish 1
}

has_tty() {
  [ "${AGENT_TOOLS_ASSUME_TTY:-}" = 1 ] && return 0
  [ "$JSON" = false ] && [ -t 1 ] || return 1
  { : </dev/tty; } 2>/dev/null
}

# ask PROMPT: 0 for yes. Reads the terminal, never the caller's stdin (an
# install piped into bash keeps its script there).
ask() {
  local answer=""
  if [ "${AGENT_TOOLS_ASSUME_TTY:-}" = 1 ]; then
    printf '%s [y/N] ' "$1"
    IFS= read -r answer || true
    printf '\n'
  else
    printf '%s [y/N] ' "$1" >/dev/tty
    IFS= read -r answer </dev/tty || true
  fi
  log_line "asked: $1 -> ${answer:-no answer}"
  case "$answer" in y | Y | yes | Yes | YES) return 0 ;; esac
  return 1
}

run_logged() {
  log_line "\$ $*"
  "$@" </dev/null >>"$LOG" 2>&1
}

parse_args() {
  [ "$#" -gt 0 ] || usage_error "name a tool: agentmemory or codegraph"
  case "$1" in
    agentmemory | codegraph) TOOL="$1"; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage_error "unknown tool: $1 (agentmemory or codegraph)" ;;
  esac
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --check) MODE=check; shift ;;
      --yes) MODE=yes; shift ;;
      --offer) MODE=offer; shift ;;
      --json) JSON=true; shift ;;
      --migrate-graph) MIGRATE_GRAPH=true; shift ;;
      --no-backup) NO_BACKUP=true; shift ;;
      --prefix)
        [ "$#" -ge 2 ] || usage_error "--prefix needs a directory"
        [ -d "$2" ] || usage_error "--prefix is not a directory: $2"
        PREFIX_ARG="$(cd "$2" && pwd -P)"
        shift 2
        ;;
      --project)
        [ "$#" -ge 2 ] || usage_error "--project needs a directory"
        [ -d "$2" ] || usage_error "--project is not a directory: $2"
        PROJECTS+=("$(cd "$2" && pwd -P)")
        shift 2
        ;;
      -h | --help) usage; exit 0 ;;
      *) usage_error "unknown option: $1" ;;
    esac
  done
  if [ "$MODE" = offer ] && [ "$JSON" = true ]; then
    usage_error "--offer prints text only; drop --json"
  fi
}

open_log() {
  local dir
  if [ -n "${AGENT_BOOTSTRAP_HOME:-}" ] && [ -d "$AGENT_BOOTSTRAP_HOME" ]; then
    dir="$AGENT_BOOTSTRAP_HOME/logs"
  else
    dir="${XDG_STATE_HOME:-$HOME/.local/state}/harness-kit/logs"
  fi
  if ! { mkdir -p "$dir" && chmod 700 "$dir" && [ -w "$dir" ]; } 2>/dev/null; then
    dir="${TMPDIR:-/tmp}"
  fi
  LOG="$dir/agent-tools-$TOOL-$STAMP.log"
  (umask 077 && : >"$LOG") 2>/dev/null || LOG="$(mktemp "${TMPDIR:-/tmp}/agent-tools.XXXXXX")"
  log_line "agent-tools $TOOL ($MODE) kit $(sed -n '1p' "$KIT_DIR/VERSION" 2>/dev/null || true) at $STAMP"
}

setup_tool() {
  local var
  case "$TOOL" in
    agentmemory) CMD=agentmemory; PKG=@agentmemory/agentmemory; var=AGENTMEMORY_TESTED ;;
    codegraph) CMD=codegraph; PKG=@colbymchenry/codegraph; var=CODEGRAPH_TESTED ;;
  esac
  PIN="$(sed -n "s/^$var=\"\\(.*\\)\"\$/\\1/p" "$VERIFY" 2>/dev/null | head -n 1)"
  [ -n "$PIN" ] || { printf 'agent-tools: no %s in %s\n' "$var" "$VERIFY" >&2; exit 1; }
}

# detect: INSTALLED and PREFIX of the one install, from --prefix or PATH.
detect() {
  local found count paths=() path
  INSTALLED=""
  PREFIX=""
  if [ -n "$PREFIX_ARG" ]; then
    found="$(py installs "$PKG" "$PREFIX_ARG")" || fail "no $PKG under --prefix $PREFIX_ARG"
  else
    while IFS= read -r path; do
      [ -n "$path" ] && paths+=("$path")
    done < <(type -ap "$CMD" 2>/dev/null || true)
    [ "${#paths[@]}" -gt 0 ] || return 0
    found="$(py installs "$PKG" "" "${paths[@]}")"
  fi
  [ -n "$found" ] || {
    INSTALLED="unknown"
    return 0
  }
  count="$(printf '%s\n' "$found" | wc -l | tr -d ' ')"
  if [ "$count" -gt 1 ]; then
    say "$TOOL: found $count installs:"
    printf '%s\n' "$found" | while IFS="$(printf '\t')" read -r p v _; do say "  ${p:-?} ($v)"; done
    fail "more than one $TOOL install; choose one with --prefix DIR"
  fi
  IFS="$(printf '\t')" read -r PREFIX INSTALLED _ <<<"$found"
  [ -n "$INSTALLED" ] || INSTALLED="unknown"
}

decide() {
  local cmp
  if [ -z "$INSTALLED" ]; then
    ACTION=install
    return
  fi
  [ "$INSTALLED" != unknown ] || fail "$CMD is on PATH but its $PKG version could not be read; pass --prefix DIR"
  [ -n "$PREFIX" ] || fail "$TOOL $INSTALLED is not under an npm global prefix; upgrade it by hand: npm install -g $PKG@$PIN"
  cmp="$(py compare "$INSTALLED" "$PIN")"
  case "$cmp" in
    -1) ACTION=upgrade ;;
    0) ACTION=none ;;
    1) ACTION=newer-than-pin ;;
    *) fail "could not compare $TOOL $INSTALLED with $PIN" ;;
  esac
}

tool_run() { PATH="$PREFIX/bin:$PATH" "$PREFIX/bin/$CMD" "$@"; }

need_node() {
  local node major
  node="$(command -v node 2>/dev/null || true)"
  [ -n "$node" ] || fail "node is not on PATH; install Node.js 20 or newer, then retry"
  major="$("$node" --version 2>/dev/null | sed -n 's/^v\([0-9]*\).*/\1/p')"
  [ -n "$major" ] && [ "$major" -ge 20 ] || fail "node ${major:-?} is too old; $PKG needs Node.js 20 or newer"
  command -v npm >/dev/null 2>&1 || fail "npm is not on PATH"
}

# npm_install: the pinned package into PREFIX (upgrade) or npm's global prefix
# (install), then re-read the version.
npm_install() {
  local npm
  if [ -n "$PREFIX" ]; then
    npm="$PREFIX/bin/npm"
    [ -x "$npm" ] || npm="$(command -v npm 2>/dev/null || true)"
    [ -n "$npm" ] || fail "npm not found for $PREFIX"
    say "installing $PKG@$PIN into $PREFIX ..."
    PATH="$PREFIX/bin:$PATH" run_logged "$npm" install -g --prefix "$PREFIX" "$PKG@$PIN" || return 1
  else
    npm="$(command -v npm)"
    say "installing $PKG@$PIN ..."
    run_logged "$npm" install -g "$PKG@$PIN" || return 1
    PREFIX="$("$npm" prefix -g 2>/dev/null | tail -n 1 || true)"
  fi
  # Read the result here, never through detect: a failure must return to the
  # caller, which restarts what it stopped.
  local found=""
  [ -z "$PREFIX" ] || found="$(py installs "$PKG" "$PREFIX" 2>/dev/null)" || found=""
  if [ -n "$found" ]; then
    IFS="$(printf '\t')" read -r PREFIX INSTALLED _ <<<"$found"
  else
    INSTALLED=""
  fi
  PREFIX_ARG="$PREFIX"
  [ "$INSTALLED" = "$PIN" ] || {
    say "after npm install, $PKG reports ${INSTALLED:-nothing} under ${PREFIX:-?}"
    return 1
  }
  say "$TOOL $PIN installed in $PREFIX"
  case ":$PATH:" in *":$PREFIX/bin:"*) ;; *)
    command -v "$CMD" >/dev/null 2>&1 || warn "$PREFIX/bin is not on PATH; add it so hosts find $CMD"
  esac
}

# --- agentmemory ----------------------------------------------------------

am_port() {
  local rest="${AM_URL#*://}"
  rest="${rest%%/*}"
  case "$rest" in *:*) printf '%s\n' "${rest##*:}" ;; *) printf '3111\n' ;; esac
}

am_wait() { # up|down SECONDS
  local i=0
  while [ "$i" -lt "$2" ]; do
    if py urlup "$AM_URL"; then
      [ "$1" = up ] && return 0
    else
      [ "$1" = down ] && return 0
    fi
    sleep 1
    i=$((i + 1))
  done
  return 1
}

am_data_dir() {
  local dir candidate
  if [ -n "${AGENTMEMORY_DATA_DIR:-}" ]; then
    printf '%s\n' "$AGENTMEMORY_DATA_DIR"
    return
  fi
  dir="$(ps -ax -ww -o command= 2>/dev/null | py amdatadir "$(am_port)" || true)"
  if [ -n "$dir" ] && [ -d "$dir" ]; then
    printf '%s\n' "$dir"
    return
  fi
  # No running engine names it: use a default location only when exactly one
  # holds a store; two are ambiguous and need AGENTMEMORY_DATA_DIR.
  dir=""
  for candidate in "$HOME/data" "$HOME/Library/Application Support/agentmemory" \
    "${XDG_DATA_HOME:-$HOME/.local/share}/agentmemory"; do
    [ -e "$candidate/state_store.db" ] || continue
    [ -z "$dir" ] || return 0
    dir="$candidate"
  done
  [ -z "$dir" ] || printf '%s\n' "$dir"
}

# am_engine_running: 0 when a process names the data dir, 1 when none does,
# 2 when the process list could not be read.
am_engine_running() {
  local procs
  [ -n "$AM_DATA" ] || return 1
  procs="$(ps -ax -ww -o pid=,command= 2>/dev/null)" || return 2
  [ -n "$procs" ] || return 2
  printf '%s\n' "$procs" | sed 's/^ *//' | py usesdir "$AM_DATA/"
}

# am_engine_gone SECONDS: no process names the data dir any more (an
# unreadable process list never counts as gone).
am_engine_gone() {
  local i=0 rc
  while :; do
    rc=0
    am_engine_running || rc=$?
    [ "$rc" -ne 1 ] || return 0
    [ "$i" -lt "$1" ] || return 1
    sleep 1
    i=$((i + 1))
  done
}

am_status() {
  local host
  if py urlup "$AM_URL"; then AM_UP=true; fi
  [ "$ACTION" = install ] && return 0
  AM_DATA="$(am_data_dir)"
  # Record counts only matter for an upgrade (compared after it).
  if [ "$AM_UP" = true ] && [ "$ACTION" = upgrade ]; then
    AM_COUNTS="$(py amcounts "$AM_URL" || true)"
  fi
  for host in claude-code codex; do
    if py hooked "$host"; then AM_HOSTS+=("$host"); fi
  done
  if [ "$ACTION" = upgrade ]; then
    # The same rule as the stop: the server answers, or its engine runs, or
    # the process list cannot tell.
    local engine=0
    am_engine_running || engine=$?
    if [ "$AM_UP" = true ] || [ "$engine" -ne 1 ]; then NEEDS+=(stop-server); fi
    OPTIONAL+=(migrate-graph)
  fi
}

am_show() {
  say "  server: $([ "$AM_UP" = true ] && printf 'answers at %s' "$AM_URL" || printf 'not answering at %s' "$AM_URL")"
  [ "$ACTION" = install ] && return 0
  say "  data: ${AM_DATA:-unknown (set AGENTMEMORY_DATA_DIR)}"
  [ -z "$AM_COUNTS" ] || [ "$AM_COUNTS" = "{}" ] || say "  records: $(printf '%s' "$AM_COUNTS" | tr -d '{}"')"
  say "  hooks: ${AM_HOSTS[*]:-none connected}"
  if [ -n "${AGENTMEMORY_START_CMD:-}" ]; then
    say "  start command: \$AGENTMEMORY_START_CMD"
  else
    say "  start command: agentmemory (set AGENTMEMORY_START_CMD if you start the server with your own script)"
  fi
}

am_plan() {
  case "$ACTION" in
    install)
      say "plan: npm install -g $PKG@$PIN, agentmemory init, start the server, connect the hosts whose CLI is here (claude-code, codex)"
      ;;
    upgrade)
      say "plan: $([ "$AM_UP" = true ] && printf 'stop the server, ')$([ "$NO_BACKUP" = true ] && printf 'no backup' || printf 'back up the data'), npm install -g $PKG@$PIN, reconnect hooks (${AM_HOSTS[*]:-none}), start, compare record counts"
      say "      graph migration afterwards is optional and one way (about 20 minutes on a 1 GB store): --migrate-graph"
      ;;
  esac
}

am_start() {
  local args=() out="${LOG%.log}-server.log"
  # The server keeps writing after this script ends: its output goes to its
  # own file (mode 600), not the run log.
  (umask 077 && : >>"$out") 2>/dev/null || out=/dev/null
  if [ -n "${AGENTMEMORY_START_CMD:-}" ]; then
    log_line "\$ (detached) \$AGENTMEMORY_START_CMD; output in $out"
    (cd "$HOME" && nohup bash -c "$AGENTMEMORY_START_CMD" </dev/null >>"$out" 2>&1 &)
  else
    [ "$(am_port)" = 3111 ] || args+=(--port "$(am_port)")
    log_line "\$ (detached) agentmemory ${args[*]:-}; output in $out"
    if [ -n "$AM_DATA" ]; then
      (cd "$HOME" && AGENTMEMORY_DATA_DIR="$AM_DATA" PATH="$PREFIX/bin:$PATH" \
        nohup "$PREFIX/bin/agentmemory" ${args[@]+"${args[@]}"} </dev/null >>"$out" 2>&1 &)
    else
      (cd "$HOME" && PATH="$PREFIX/bin:$PATH" \
        nohup "$PREFIX/bin/agentmemory" ${args[@]+"${args[@]}"} </dev/null >>"$out" 2>&1 &)
    fi
  fi
  am_wait up "${AGENT_TOOLS_START_WAIT:-180}"
}

am_rollback_hint() {
  say "to go back: stop the server, npm install -g $PKG@$1 (with $PREFIX/bin/npm), restore ${2:-the backup} into ${AM_DATA:-the data dir}, start it"
}

am_fail_after_stop() {
  say "ERROR: $1"
  if [ "$AM_STOPPED" = true ]; then
    say "starting the server again ..."
    am_start || say "the server did not answer; start it yourself"
  fi
  fail "$1"
}

am_backup() { # prints the backup dir
  local root="$HOME/.agentmemory/backups" dest
  case "$root/" in "$AM_DATA"/*) root="$HOME/agentmemory-backups" ;; esac
  dest="$root/$STAMP-$INSTALLED"
  mkdir -p "$root" && chmod 700 "$root" || return 1
  mkdir -m 700 "$dest" || return 1
  log_line "\$ cp -cRp $AM_DATA/. $dest/"
  if ! cp -cRp "$AM_DATA/." "$dest/" >>"$LOG" 2>&1; then
    log_line "\$ cp -Rp $AM_DATA/. $dest/"
    cp -Rp "$AM_DATA/." "$dest/" >>"$LOG" 2>&1 || return 1
  fi
  chmod 700 "$dest" || return 1
  # The copy holds the store, byte for byte. state_store.db can be one file
  # or a directory of per-key files (seen with agentmemory 0.9.33).
  if [ -d "$AM_DATA/state_store.db" ]; then
    [ -d "$dest/state_store.db" ] &&
      diff -rq "$AM_DATA/state_store.db" "$dest/state_store.db" >>"$LOG" 2>&1
  else
    cmp -s "$AM_DATA/state_store.db" "$dest/state_store.db"
  fi || {
    log_line "backup check failed: state_store.db differs or is missing"
    return 1
  }
  printf '%s\n' "$dest"
}

am_migrate() {
  say "graph migration (one way) ... output in $LOG"
  run_logged env PATH="$PREFIX/bin:$PATH" "$PREFIX/bin/agentmemory" graph-index migrate --allow-legacy-scan ||
    { warn "graph migration failed; see $LOG (retry: agentmemory graph-index resume)"; return 0; }
  say "graph migration done"
}

am_apply_install() {
  local host
  need_node
  npm_install || fail "npm install failed; see $LOG"
  run_logged tool_run init || warn "agentmemory init failed; see $LOG"
  say "starting the server ..."
  am_start || warn "the server did not answer within ${AGENT_TOOLS_START_WAIT:-180} s; start it: agentmemory"
  for host in claude-code codex; do
    command -v "${host%-code}" >/dev/null 2>&1 || continue
    say "connecting $host ..."
    run_logged tool_run connect "$host" --with-hooks || warn "agentmemory connect $host failed; see $LOG"
  done
  case " ${AM_HOSTS[*]:-} $(command -v codex >/dev/null 2>&1 && printf codex) " in
    *codex*) say "open Codex once and trust the agentmemory hooks" ;;
  esac
}

am_apply_upgrade() {
  local old="$INSTALLED" backup="" host diff
  if [ "$NO_BACKUP" = false ] && [ -z "$AM_DATA" ]; then
    if [ "$MODE" = default ] && has_tty; then
      printf 'agentmemory data directory (holds state_store.db): ' >/dev/tty
      IFS= read -r AM_DATA </dev/tty || true
    fi
    [ -n "$AM_DATA" ] && [ -e "$AM_DATA/state_store.db" ] ||
      fail "could not find the agentmemory data directory; set AGENTMEMORY_DATA_DIR or pass --no-backup"
  fi
  # Stop when the server answers or its engine still runs (a hung server
  # answers nothing but keeps the store open). The stop names the URL's port,
  # so it never reaches another instance.
  local engine=0
  am_engine_running || engine=$?
  if [ "$AM_UP" = true ] || [ "$engine" -ne 1 ]; then
    say "stopping the server ..."
    run_logged tool_run stop --port "$(am_port)" || true
    AM_STOPPED=true
    am_wait down "${AGENT_TOOLS_STOP_WAIT:-30}" ||
      am_fail_after_stop "the server still answers at $AM_URL; stop it yourself (agentmemory stop --port $(am_port) --force, or your start script), then retry"
  fi
  if [ -n "$AM_DATA" ]; then
    am_engine_gone "${AGENT_TOOLS_STOP_WAIT:-30}" ||
      am_fail_after_stop "a process still uses $AM_DATA (or the process list could not be read); stop it yourself, then retry"
  fi
  if [ "$NO_BACKUP" = true ]; then
    warn "no backup (--no-backup)"
  else
    say "backing up $AM_DATA ..."
    backup="$(am_backup)" || am_fail_after_stop "the backup failed; nothing was installed (see $LOG)"
    say "backup: $backup"
  fi
  npm_install || {
    am_rollback_hint "$old" "$backup"
    am_fail_after_stop "npm install failed; see $LOG"
  }
  for host in ${AM_HOSTS[@]+"${AM_HOSTS[@]}"}; do
    say "reconnecting $host ..."
    run_logged tool_run connect "$host" --with-hooks || warn "agentmemory connect $host failed; see $LOG"
  done
  case " ${AM_HOSTS[*]:-} " in *" codex "*) say "open Codex once and trust the agentmemory hooks again" ;; esac
  say "starting the server ..."
  if ! am_start; then
    am_rollback_hint "$old" "$backup"
    fail "the server did not answer within ${AGENT_TOOLS_START_WAIT:-180} s; see $LOG"
  fi
  say "server answers at $AM_URL"
  if [ -n "$AM_COUNTS" ] && [ "$AM_COUNTS" != "{}" ]; then
    diff="$(py countdiff "$AM_COUNTS" "$(py amcounts "$AM_URL" || true)" --skip-missing)"
    if [ -n "$diff" ]; then
      while IFS= read -r line; do warn "fewer records after the upgrade: $line"; done <<<"$diff"
      am_rollback_hint "$old" "$backup"
    else
      say "records: same counts as before"
    fi
  fi
  if [ "$MIGRATE_GRAPH" = true ]; then
    am_migrate
  elif [ "$MODE" = default ] && has_tty &&
    ask "Run the one-way graph migration now (about 20 minutes on a 1 GB store; the server stays up)?"; then
    am_migrate
  else
    say "graph migration not run; later: agentmemory graph-index migrate --allow-legacy-scan (one way)"
  fi
}

# --- CodeGraph ------------------------------------------------------------

cg_default_projects() {
  local root
  [ "${#PROJECTS[@]}" -eq 0 ] || return 0
  root="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  [ -z "$root" ] || PROJECTS+=("$root")
}

cg_pids() {
  ps -ax -ww -o pid=,command= 2>/dev/null | sed 's/^ *//' |
    py pids "$PREFIX/bin/codegraph" "$PREFIX/lib/node_modules/$PKG/" || true
}

cg_status() {
  local dir pid
  cg_default_projects
  for dir in ${PROJECTS[@]+"${PROJECTS[@]}"}; do
    if [ -f "$dir/.codegraph/codegraph.db" ]; then INDEXED+=("$dir"); fi
  done
  if [ -n "$PREFIX" ]; then
    while IFS= read -r pid; do
      if [ -n "$pid" ]; then CG_PIDS+=("$pid"); fi
    done < <(cg_pids)
  fi
  if [ "$ACTION" = upgrade ] && [ "${#CG_PIDS[@]}" -gt 0 ]; then NEEDS+=(stop-processes); fi
}

cg_mcp_state() { # claude|codex
  command -v "$1" >/dev/null 2>&1 || { printf 'no %s CLI' "$1"; return; }
  if py mcphas "$1" "${PROJECTS[0]:-}"; then printf 'has a codegraph entry'; else printf 'no codegraph entry'; fi
}

cg_show() {
  say "  processes of this install: ${#CG_PIDS[@]}"
  say "  MCP: Claude Code $(cg_mcp_state claude); Codex $(cg_mcp_state codex) (--tool mcp tests that they start)"
  say "  indexes to rebuild: ${INDEXED[*]:-none}"
}

cg_plan() {
  case "$ACTION" in
    install | upgrade)
      say "plan: $([ "${#CG_PIDS[@]}" -gt 0 ] && printf 'stop %s CodeGraph processes (open sessions lose CodeGraph until they restart), ' "${#CG_PIDS[@]}")npm install -g $PKG@$PIN, telemetry off, add missing MCP entries$([ "${#INDEXED[@]}" -gt 0 ] && printf ', rebuild %s index(es)' "${#INDEXED[@]}")"
      ;;
  esac
}

cg_stop() {
  local pid i=0 alive
  [ "${#CG_PIDS[@]}" -gt 0 ] || return 0
  say "stopping ${#CG_PIDS[@]} CodeGraph processes ..."
  log_line "kill -TERM ${CG_PIDS[*]}"
  kill -TERM "${CG_PIDS[@]}" 2>/dev/null || true
  while [ "$i" -lt 5 ]; do
    alive=""
    for pid in "${CG_PIDS[@]}"; do
      if kill -0 "$pid" 2>/dev/null; then alive="$alive $pid"; fi
    done
    [ -n "$alive" ] || return 0
    sleep 1
    i=$((i + 1))
  done
  # SIGKILL only the pids that still belong to this install.
  alive=""
  for pid in $(cg_pids); do
    case " ${CG_PIDS[*]} " in *" $pid "*) alive="$alive $pid" ;; esac
  done
  [ -n "$alive" ] || return 0
  log_line "kill -KILL$alive"
  # shellcheck disable=SC2086 # pid list
  kill -KILL $alive 2>/dev/null || true
}

cg_mcp() {
  local cmd node path
  # The command on PATH (a wrapper, say) only when it leads to this install;
  # otherwise this install's own executable.
  cmd="$(command -v codegraph 2>/dev/null || true)"
  if [ -z "$cmd" ] || [ "$(py installs "$PKG" "" "$cmd" 2>/dev/null | cut -f1)" != "$PREFIX" ]; then
    cmd="$PREFIX/bin/codegraph"
  fi
  # A desktop app that could not read the login shell starts the entry with
  # the system PATH only, where an npm command does not find its own node.
  node="$PREFIX/bin/node"
  [ -x "$node" ] || node="$(command -v node 2>/dev/null || true)"
  path="${node:+$(dirname "$node"):}/usr/bin:/bin:/usr/sbin:/sbin"
  if command -v claude >/dev/null 2>&1; then
    if py mcphas claude "${PROJECTS[0]:-}"; then
      say "Claude Code: kept your codegraph MCP entry; the kit's entry is:"
      say "  claude mcp add --scope user codegraph -e DO_NOT_TRACK=1 -e CODEGRAPH_MCP_TOOLS=$MCP_TOOLS -e CODEGRAPH_EXPLORE_MAX_CHARS=8000 -e PATH=$path -- $cmd serve --mcp"
    elif run_logged claude mcp add --scope user codegraph -e DO_NOT_TRACK=1 -e "CODEGRAPH_MCP_TOOLS=$MCP_TOOLS" \
      -e CODEGRAPH_EXPLORE_MAX_CHARS=8000 -e "PATH=$path" -- "$cmd" serve --mcp; then
      say "Claude Code: added the codegraph MCP server (user scope)"
    else
      warn "claude mcp add failed; see $LOG"
    fi
  fi
  if command -v codex >/dev/null 2>&1; then
    if py mcphas codex; then
      say "Codex: kept your codegraph MCP entry; the kit's entry is:"
      say "  codex mcp add codegraph --env DO_NOT_TRACK=1 --env CODEGRAPH_MCP_TOOLS=$MCP_TOOLS --env CODEGRAPH_EXPLORE_MAX_CHARS=8000 --env PATH=$path -- $cmd serve --mcp"
    elif run_logged codex mcp add codegraph --env DO_NOT_TRACK=1 --env "CODEGRAPH_MCP_TOOLS=$MCP_TOOLS" \
      --env CODEGRAPH_EXPLORE_MAX_CHARS=8000 --env "PATH=$path" -- "$cmd" serve --mcp; then
      say "Codex: added the codegraph MCP server"
    else
      warn "codex mcp add failed; see $LOG"
    fi
  fi
  say "the kit's entry lists $MCP_TOOLS; context and trace are left out, so remove them from Codex approvals if you listed them"
}

cg_reindex() {
  local dir before after diff line i
  for dir in ${INDEXED[@]+"${INDEXED[@]}"}; do
    say "rebuilding the index of $dir ..."
    before="$(py cgcounts "$dir/.codegraph/codegraph.db" "$dir" 2>>"$LOG")" || before=""
    if ! (cd "$dir" && DO_NOT_TRACK=1 run_logged tool_run index "$dir"); then
      warn "codegraph index $dir failed; see $LOG"
      continue
    fi
    after=""
    for i in 1 2 3; do
      after="$(py cgcounts "$dir/.codegraph/codegraph.db" "$dir" 2>>"$LOG")" && break
      after=""
      sleep "$i"
    done
    log_line "files before: ${before:-unreadable}"
    log_line "files after:  ${after:-unreadable}"
    if [ -z "$before" ] || [ -z "$after" ]; then
      warn "$dir: could not read the index counts $([ -z "$before" ] && printf before || printf after) the rebuild; compare by hand with codegraph status"
      continue
    fi
    diff="$(py countdiff "$before" "$after" xml yaml json properties toml markdown)"
    if [ -n "$diff" ]; then
      while IFS= read -r line; do warn "$dir: fewer indexed files: $line"; done <<<"$diff"
    else
      say "  same file counts per language as before"
    fi
  done
}

cg_apply() {
  local old="$INSTALLED" root
  [ "$ACTION" = upgrade ] || need_node
  cg_stop
  npm_install || {
    [ "$ACTION" != upgrade ] || say "to go back: $PREFIX/bin/npm install -g --prefix $PREFIX $PKG@$old"
    fail "npm install failed; see $LOG"
  }
  DO_NOT_TRACK=1 run_logged tool_run telemetry off || warn "codegraph telemetry off failed; see $LOG"
  cg_mcp
  cg_reindex
  if [ "$old" = "" ]; then
    root="${PROJECTS[0]:-}"
    if [ -n "$root" ] && [ ! -d "$root/.codegraph" ]; then
      if [ "$MODE" = default ] && has_tty && ask "Index $root now (codegraph init -y)?"; then
        (cd "$root" && DO_NOT_TRACK=1 run_logged tool_run init -y "$root") || warn "codegraph init failed; see $LOG"
      else
        say "to index a project: cd <project> && codegraph init -y"
      fi
    fi
  fi
  [ "$ACTION" != upgrade ] || say "to go back: $PREFIX/bin/npm install -g --prefix $PREFIX $PKG@$old"
  say "restart open Claude Code and Codex sessions to use CodeGraph $PIN"
}

# --- main -----------------------------------------------------------------

show_status() {
  say "$TOOL: installed ${INSTALLED:-no}$([ -n "$PREFIX" ] && printf ' (%s)' "$PREFIX"), tested with this kit $PIN -> $ACTION"
  case "$TOOL" in
    agentmemory) am_show; am_plan ;;
    codegraph) cg_show; cg_plan ;;
  esac
  [ "${#NEEDS[@]}" -eq 0 ] || say "needs your agreement: ${NEEDS[*]}"
}

offer() {
  local line
  case "$ACTION" in
    install) line="$TOOL is not installed; this kit was tested with $PIN" ;;
    upgrade) line="$TOOL $INSTALLED is older than the version this kit was tested with ($PIN)" ;;
    *) exit 0 ;;
  esac
  if has_tty; then
    printf '%s.\n' "$line"
    [ "$TOOL" != agentmemory ] || [ "$ACTION" != upgrade ] || printf 'The upgrade stops the agentmemory server for a few minutes and backs up its data first.\n'
    [ "$TOOL" != codegraph ] || [ "${#CG_PIDS[@]}" -eq 0 ] ||
      printf 'The upgrade stops %s running CodeGraph processes; open sessions lose CodeGraph until they restart.\n' "${#CG_PIDS[@]}"
    if ask "$([ "$ACTION" = install ] && printf Install || printf Upgrade) $TOOL $PIN now?"; then
      MODE=default
      OFFERING=true
      apply
    else
      say "skipped; later: scripts/harness-kit.sh --tool $TOOL (in a project) or agent-$([ "$TOOL" = agentmemory ] && printf memory || printf codegraph)-update"
    fi
    exit 0
  fi
  printf '%s: run scripts/harness-kit.sh --tool %s (in a project) or agent-%s-update; it asks before it changes anything.\n' \
    "$line" "$TOOL" "$([ "$TOOL" = agentmemory ] && printf memory || printf codegraph)"
  exit 0
}

apply() {
  case "$TOOL:$ACTION" in
    agentmemory:install) am_apply_install ;;
    agentmemory:upgrade) am_apply_upgrade ;;
    codegraph:install | codegraph:upgrade) cg_apply ;;
  esac
  if [ "${#WARNINGS[@]}" -gt 0 ]; then
    RESULT="done-with-warnings"
    say "done with warnings; log: $LOG"
    finish 3
  fi
  RESULT="done"
  say "done; log: $LOG"
  finish 0
}

main() {
  parse_args "$@"
  setup_tool
  open_log
  detect
  decide
  case "$TOOL" in
    agentmemory) am_status ;;
    codegraph) cg_status ;;
  esac
  [ "$MODE" != offer ] || offer
  show_status
  case "$ACTION" in
    none | newer-than-pin) finish 0 ;;
  esac
  case "$MODE" in
    check) finish 3 ;;
    yes) apply ;;
    default)
      if has_tty && ask "Go ahead?"; then apply; fi
      has_tty || say "nothing changed (no terminal to ask); run again with --yes after you agree to the plan"
      finish 3
      ;;
  esac
}

main "$@"
