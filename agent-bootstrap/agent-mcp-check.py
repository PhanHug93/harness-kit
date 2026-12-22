#!/usr/bin/env python3
"""Harness Kit MCP check: why do CodeGraph or agentmemory tools not show up?

Starts the CodeGraph and agentmemory MCP entries of Codex and Claude Code the
way the hosts do and says why one does not work. Read-only: it prints the
change to make and never writes a host setting. Needs only Python 3.9, so an
agent can run it inside the very session that lost the tools. Kit home and kit
release copies only; never emitted into projects. Started by agent-mcp-check
and `scripts/harness-kit.sh --tool mcp`.
Exit codes: 0 every entry starts, 3 something to do or not testable here,
1 failed, 2 usage error.
"""
import argparse
import concurrent.futures
import errno
import json
import os
import pwd
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import urlsplit

try:
    import tomllib
except ImportError:  # macOS ships Python 3.9
    tomllib = None

# What a desktop app gets from macOS when it cannot read the login shell.
SHORT_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"
SERVERS = ("codegraph", "agentmemory")
HOST_NAMES = {"codex": "Codex", "claude": "Claude Code"}
# Codex passes only these to a local MCP server; a pass here holds for both.
PASSED_ENV = ("HOME", "LOGNAME", "USER", "SHELL", "LANG", "LC_ALL", "TERM", "TMPDIR", "TZ")
# Commands agents often need; reported when the terminal has them and this shell does not.
SHELL_COMMANDS = ("node", "npm", "npx", "codegraph", "agentmemory", "gh", "adb", "java", "pod", "docker")
# Without the server the shim serves a few local tools; this one needs the server.
SERVER_TOOL = "memory_lesson_save"
SHELL_WAIT = 15
HOME = os.path.expanduser("~")
LIVE = set()
LIVE_LOCK = threading.Lock()


def tilde(path):
    return "~" + path[len(HOME):] if path == HOME or path.startswith(HOME + "/") else path


# --- host settings ----------------------------------------------------------

class Unreadable(Exception):
    pass


def toml_value(text, at):
    """One TOML value (string, array, inline table or bare word) and its end."""
    def skip(at):
        while True:
            match = re.compile(r"(?:[ \t\r\n]|#[^\n]*)*").match(text, at)
            return match.end()

    if text.startswith(('"""', "'''"), at):
        raise Unreadable("a multi-line string in an MCP entry")
    if text[at:at + 1] == '"':
        match = re.compile(r'"(?:[^"\\\n]|\\.)*"').match(text, at)
        if not match:
            raise Unreadable("a string that does not end")
        try:
            return json.loads(match.group()), match.end()
        except ValueError:
            raise Unreadable("a string escape")
    if text[at:at + 1] == "'":
        end = text.find("'", at + 1)
        if end < 0:
            raise Unreadable("a string that does not end")
        return text[at + 1:end], end + 1
    if text[at:at + 1] == "[":
        items, at = [], skip(at + 1)
        while text[at:at + 1] != "]":
            item, at = toml_value(text, at)
            items.append(item)
            at = skip(at)
            if text[at:at + 1] == ",":
                at = skip(at + 1)
            elif text[at:at + 1] != "]":
                raise Unreadable("an array")
        return items, at + 1
    if text[at:at + 1] == "{":
        table, at = {}, skip(at + 1)
        while text[at:at + 1] != "}":
            key, at = toml_key(text, at)
            if len(key) != 1:
                raise Unreadable("a dotted key in an inline table")
            table[key[0]], at = toml_value(text, at)
            at = skip(at)
            if text[at:at + 1] == ",":
                at = skip(at + 1)
            elif text[at:at + 1] != "}":
                raise Unreadable("an inline table")
        return table, at + 1
    match = re.compile(r"[A-Za-z0-9_+.:-]+").match(text, at)
    if not match:
        raise Unreadable("a value")
    return {"true": True, "false": False}.get(match.group(), match.group()), match.end()


KEY_PART = r"""(?:[A-Za-z0-9_-]+|"[^"\\\n]*"|'[^'\n]*')"""
KEY = re.compile(r"[ \t]*(%s(?:[ \t]*\.[ \t]*%s)*)[ \t]*=[ \t]*" % (KEY_PART, KEY_PART))
# [table] and [[array of tables]]; the second kind only ends the table before it.
TABLE = re.compile(r"^[ \t]*\[(\[)?[ \t]*(%s(?:[ \t]*\.[ \t]*%s)*)[ \t]*\]\]?[ \t]*(?:#[^\n]*)?$"
                   % (KEY_PART, KEY_PART), re.M)


def toml_names(dotted):
    return tuple(part.strip("\"'") for part in re.findall(KEY_PART, dotted))


def toml_key(text, at):
    match = KEY.match(text, at)
    if not match:
        raise Unreadable("a key")
    return toml_names(match.group(1)), match.end()


def toml_servers(text):
    """The [mcp_servers.<name>] tables of SERVERS, for a Python without tomllib."""
    found = {}
    tables = list(TABLE.finditer(text))
    if re.search(r"^[ \t]*mcp_servers[ \t]*[.=]", text[:tables[0].start()] if tables else text, re.M):
        raise Unreadable("mcp_servers outside its own table")
    for index, table in enumerate(tables):
        name = () if table.group(1) else toml_names(table.group(2))
        body = text[table.end():tables[index + 1].start() if index + 1 < len(tables) else len(text)]
        if name == ("mcp_servers",) and any(re.search(r"^[ \t]*[\"']?%s\b" % s, body, re.M) for s in SERVERS):
            raise Unreadable("an MCP entry outside its own table")
        if name[:1] != ("mcp_servers",) or len(name) < 2 or name[1] not in SERVERS:
            continue
        target = found.setdefault(name[1], {})
        if len(name) > 2:
            if name[2:] != ("env",):
                continue
            target = target.setdefault("env", {})
        at = 0
        while True:
            at = re.compile(r"(?:[ \t\r\n]|#[^\n]*)*").match(body, at).end()
            if at >= len(body):
                break
            key, at = toml_key(body, at)
            value, at = toml_value(body, at)
            if len(key) == 1:
                target[key[0]] = value
            elif key[0] == "env" and len(key) == 2 and target is found[name[1]]:
                target.setdefault("env", {})[key[1]] = value
            # Other dotted keys (tool approvals) do not decide how it starts.
    return found


def codex_settings(_project):
    path = os.path.join(os.environ.get("CODEX_HOME") or os.path.join(HOME, ".codex"), "config.toml")
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except FileNotFoundError:
        return path, None
    except (OSError, UnicodeDecodeError) as error:
        raise Unreadable(type(error).__name__)
    if tomllib:
        try:
            servers = tomllib.loads(text).get("mcp_servers")
        except tomllib.TOMLDecodeError:
            raise Unreadable("not valid TOML")
    else:
        servers = toml_servers(text)
    return path, servers if isinstance(servers, dict) else {}


def claude_settings(project):
    config_dir = os.environ.get("CLAUDE_CONFIG_DIR")
    path = os.path.join(config_dir or HOME, ".claude.json")
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return path, None
    except (OSError, ValueError) as error:
        raise Unreadable(type(error).__name__)
    data = data if isinstance(data, dict) else {}
    own = (data.get("projects") or {}).get(project) or {}
    # User scope, then the local scope of this project, which wins. A
    # repository's .mcp.json is left out: its commands need the user's trust.
    servers = dict(data.get("mcpServers") or {})
    servers.update(own.get("mcpServers") or {})
    for name in own.get("disabledMcpServers") or []:
        if isinstance(servers.get(name), dict):
            servers[name] = dict(servers[name], enabled=False)
    return path, servers


def normal(raw):
    """(entry, note): a startable entry, or None and why it is not started."""
    if not isinstance(raw, dict):
        raise Unreadable("the entry is not a table")
    if raw.get("enabled") is False:
        return None, "disabled"
    if raw.get("url"):
        return None, "remote"
    command, args, env = raw.get("command"), raw.get("args") or [], raw.get("env") or {}
    if (not isinstance(command, str) or not command or not isinstance(args, list)
            or not all(isinstance(a, str) for a in args) or not isinstance(env, dict)):
        raise Unreadable("no usable command, args or env")
    env = {str(key): str(value) for key, value in env.items()}
    for name in raw.get("env_vars") or []:
        if isinstance(name, str) and name in os.environ:
            env.setdefault(name, os.environ[name])
    return {"command": os.path.expanduser(command), "args": args, "env": env}, None


# --- starting an entry ------------------------------------------------------

def base_env(path):
    env = {name: os.environ[name] for name in PASSED_ENV if name in os.environ}
    env.update(PATH=path, DO_NOT_TRACK="1")
    return env


def stop(child):
    try:
        child.stdin.close()
    except OSError:
        pass
    # Its own process group, so npx's child goes too and nothing else does.
    for sent in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(child.pid, sent)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            child.wait(3)
            break
        except subprocess.TimeoutExpired:
            continue
    with LIVE_LOCK:
        LIVE.discard(child.pid)


def clean(text, env, missing=False):
    """The line that tells the error, without the values of the entry's settings."""
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    # `env` may print a hint after the line that names the missing program.
    named = [line for line in lines if missing and re.search(r"(?i)no such file|not found", line)]
    line = (named or lines or [""])[-1]
    for name, value in env.items():
        if name != "PATH" and len(value) >= 6:
            line = line.replace(value, "***")
    line = re.sub(r"(?i)((?:secret|token|key|password|bearer)[\"' ]*[=: ][\"' ]*)\S+", r"\1***", line)
    return "".join(c for c in line if c.isprintable())[:200]


def converse(child, deadline):
    """The MCP handshake: (server version, tool names), or a failure word."""
    buffered = b""

    def send(message):
        child.stdin.write(json.dumps(dict(message, jsonrpc="2.0")).encode() + b"\n")
        child.stdin.flush()

    def answer(wanted):
        nonlocal buffered
        while True:
            while b"\n" in buffered:
                line, buffered = buffered.split(b"\n", 1)
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if isinstance(message, dict) and message.get("id") == wanted and "method" not in message:
                    result = message.get("result")
                    if not isinstance(result, dict):
                        raise ConnectionError("refused")
                    return result
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError
            if select.select([child.stdout], [], [], min(left, 1))[0]:
                data = os.read(child.stdout.fileno(), 65536)
                if not data:
                    raise ConnectionError("closed")
                buffered += data

    send({"id": 1, "method": "initialize", "params": {
        "protocolVersion": "2025-06-18", "capabilities": {},
        "clientInfo": {"name": "harness-kit-mcp-check", "version": "1"}}})
    info = answer(1).get("serverInfo") or {}
    send({"method": "notifications/initialized"})
    tools, cursor, number = set(), None, 2
    while True:
        send({"id": number, "method": "tools/list", "params": {"cursor": cursor} if cursor else {}})
        page = answer(number)
        tools.update(t["name"] for t in page.get("tools") or [] if isinstance(t, dict) and "name" in t)
        cursor, number = page.get("nextCursor"), number + 1
        if not cursor:
            return str(info.get("version") or ""), tools


def start(entry, path, timeout):
    """Start one entry with PATH and list its tools: {ok, tools, version, kind, reason}."""
    command, env = entry["command"], dict(base_env(path), **entry["env"])
    failed = {"ok": False, "tools": set(), "version": ""}
    # An empty folder: CodeGraph starts no daemon and nothing lands in the project.
    try:
        folder = tempfile.mkdtemp(prefix="agent-mcp-check.")
    except OSError:
        return dict(failed, kind="blocked", reason="this shell may not write a temporary folder")
    try:
        with open(os.path.join(folder, "stderr"), "w+b") as errors:
            try:
                child = subprocess.Popen([command] + entry["args"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                         stderr=errors, env=env, cwd=folder, start_new_session=True)
            except FileNotFoundError:
                return dict(failed, kind="not-found", reason="%s: command not found" % tilde(command))
            except OSError as error:
                return dict(failed, kind="exit", reason="%s: %s" % (tilde(command), error.strerror))
            with LIVE_LOCK:
                LIVE.add(child.pid)
            kind = None
            try:
                version, tools = converse(child, time.monotonic() + timeout)
                return {"ok": True, "tools": tools, "version": version, "kind": "ok", "reason": ""}
            except TimeoutError:
                kind = "timeout"
            except (ConnectionError, OSError):
                kind = "exit"
                try:
                    child.wait(2)
                except subprocess.TimeoutExpired:
                    pass
            finally:
                code = child.poll()
                stop(child)
            errors.seek(0)
            missing = code in (126, 127)  # a wrapper or `env node` did not find its program
            said = clean(errors.read(65536).decode("utf-8", "replace"), entry["env"], missing)
            if kind == "timeout":
                return dict(failed, kind=kind, reason="no answer in %d s%s" % (timeout, said and " (%s)" % said))
            if missing:
                kind = "not-found"
            return dict(failed, kind=kind, reason=said or "it stopped (exit %s)" % code)
    finally:
        shutil.rmtree(folder, ignore_errors=True)


# --- judging ----------------------------------------------------------------

def login_path():
    """(PATH of a new terminal or None, seconds it took)."""
    shell = os.environ.get("SHELL") or pwd.getpwuid(os.getuid()).pw_shell or "/bin/sh"
    mark, began = "agent-mcp-check-path=", time.monotonic()
    try:
        child = subprocess.Popen([shell, "-lic", 'printf "\\n%s%s\\n" "' + mark + '" "$PATH"'],
                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                 env=base_env(SHORT_PATH), cwd="/", start_new_session=True)
    except OSError:
        return None, 0.0
    with LIVE_LOCK:
        LIVE.add(child.pid)
    try:
        output = child.communicate(timeout=SHELL_WAIT)[0].decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        os.killpg(child.pid, signal.SIGKILL)
        child.wait()
        output = ""
    finally:
        with LIVE_LOCK:
            LIVE.discard(child.pid)
    paths = [line[len(mark):] for line in output.splitlines() if line.startswith(mark)]
    return (paths[-1] if paths and paths[-1] else None), time.monotonic() - began


def find_change(entry, search, begin):
    """The smallest change that was seen to work with the short PATH, or None."""
    command = entry["command"]
    if "/" in command:
        found = command if os.access(command, os.X_OK) else shutil.which(os.path.basename(command), path=search)
    else:
        found = shutil.which(command, path=search)
    if not found:
        return None
    found = os.path.abspath(found)
    beside = os.path.join(os.path.dirname(found), "node")
    node = beside if os.access(beside, os.X_OK) else shutil.which("node", path=search)
    choices = [None]
    if node:
        choices.append(os.path.dirname(os.path.abspath(node)) + ":" + SHORT_PATH)
    for path in choices:
        env = dict(entry["env"], **({"PATH": path} if path else {}))
        if found == command and env == entry["env"]:
            continue
        if begin(dict(entry, command=found, env=env), SHORT_PATH)["ok"]:
            return {"command": found if found != command else None, "path": path}
    return None


def memory_server(entry):
    """(status, reason) when the shim runs but shows only its local tools."""
    parts = urlsplit(entry["env"].get("AGENTMEMORY_URL") or "http://localhost:3111")
    place = "%s:%s" % (parts.hostname or "localhost", parts.port or (443 if parts.scheme == "https" else 80))
    try:
        socket.create_connection((parts.hostname or "localhost", int(place.rsplit(":", 1)[1])), 3).close()
    except OSError as error:
        if error.errno in (errno.EPERM, errno.EACCES):
            return "untested", "this sandbox blocks the connection to %s" % place
        return "no-server", "it starts, but no agentmemory server answers at %s" % place
    return "no-server", "it starts, but the agentmemory server at %s refused it (older server or another secret)" % place


def judge(name, entry, begin, search, sandboxed):
    here = begin(entry, os.environ.get("PATH") or SHORT_PATH)
    # An entry that hangs hangs twice; one wait is enough.
    short = here if here["kind"] == "timeout" else begin(entry, SHORT_PATH)
    best = here if here["ok"] else short
    row = {"tools": len(best["tools"]) if best["ok"] else None, "version": best["version"] or None,
           "reason": None, "change": None}
    if here["ok"] and short["ok"]:
        if name == "agentmemory" and SERVER_TOOL not in here["tools"]:
            row["status"], row["reason"] = memory_server(entry)
        else:
            row["status"] = "ok"
        return row
    bad = short if here["ok"] else here
    row["reason"] = bad["reason"]
    if bad["kind"] == "blocked" or (bad["kind"] != "not-found" and sandboxed):
        row["status"] = "untested"
        return row
    row["status"] = "short-path" if here["ok"] else "broken"
    if bad["kind"] == "not-found" or here["ok"]:
        row["change"] = find_change(entry, search, begin)
    return row


def guidance(host, project, name):
    if host == "codex":
        root = os.environ.get("CODEX_HOME") or os.path.join(HOME, ".codex")
        files = [os.path.join(root, f) for f in ("AGENTS.override.md", "AGENTS.md")]
        files += [os.path.join(project, f) for f in ("AGENTS.override.md", "AGENTS.md")]
    else:
        root = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(HOME, ".claude")
        files = [os.path.join(root, "CLAUDE.md")] + [os.path.join(project, f) for f in ("CLAUDE.md", "AGENTS.md")]
    for path in files:
        try:
            with open(path, encoding="utf-8", errors="replace") as handle:
                if name in handle.read().lower():
                    return tilde(path)
        except OSError:
            continue
    return None


def check(project, timeout):
    rows, jobs = [], {name: [] for name in SERVERS}
    sandboxed = bool(os.environ.get("CODEX_SANDBOX") or os.environ.get("CODEX_SANDBOX_NETWORK_DISABLED"))
    terminal, seconds = login_path()
    here = os.environ.get("PATH") or SHORT_PATH
    search = (terminal + ":" if terminal else "") + here
    for host, read in (("codex", codex_settings), ("claude", claude_settings)):
        try:
            path, servers = read(project)
            problem = None
        except Unreadable as error:
            path, servers, problem = None, {}, "its settings could not be read: %s" % error
        for name in SERVERS:
            row = {"host": host, "server": name, "status": None, "tools": None, "version": None, "reason": problem,
                   "change": None, "settings": tilde(path) if path else None,
                   "guidance": guidance(host, project, name)}
            rows.append(row)
            if problem:
                row["status"] = "unreadable"
            elif servers is None:
                row["status"] = "no-host"
            elif name not in servers:
                row["status"] = "no-entry"
            else:
                try:
                    entry, note = normal(servers[name])
                except Unreadable as error:
                    row.update(status="unreadable", reason="its entry could not be read: %s" % error)
                    continue
                if entry:
                    jobs[name].append((row, entry))
                else:
                    row["status"] = note

    def work(name):
        # Equal starts run once, and one server's starts follow each other:
        # two cold `npx -y` runs would fight over the same download.
        done = {}

        def begin(entry, path):
            key = json.dumps([entry["command"], entry["args"], sorted(entry["env"].items()),
                              entry["env"].get("PATH") or path])
            if key not in done:
                done[key] = start(entry, path, timeout)
            return done[key]

        for row, entry in jobs[name]:
            row.update(judge(name, entry, begin, search, sandboxed))

    with concurrent.futures.ThreadPoolExecutor(len(SERVERS)) as pool:
        for job in [pool.submit(work, name) for name in SERVERS]:
            job.result()
    missing = [c for c in SHELL_COMMANDS
               if terminal and shutil.which(c, path=terminal) and not shutil.which(c, path=here)]
    # A sandbox slows the shell down, so its time says nothing about the terminal.
    return rows, {"missing": missing, "terminal_path_read": terminal is not None,
                  "seconds": None if sandboxed else round(seconds, 1)}


# --- report -----------------------------------------------------------------

def next_steps(rows, shell):
    steps = []
    hosts = {row["host"] for row in rows if row["change"]}
    if "codex" in hosts:
        steps.append("Codex: after the user agrees, change only the keys shown above (`codex mcp add` would drop the "
                     "entry's tool approvals), then open a new Codex session.")
    if "claude" in hosts:
        steps.append("Claude Code: after the user agrees, remove and re-add the entry in its own scope with the values "
                     "shown above and its other settings unchanged (`claude mcp remove`, `claude mcp add-json`), then "
                     "open a new session.")
    for name in SERVERS:
        if any(r["server"] == name and r["status"] in ("broken", "short-path") and not r["change"] for r in rows):
            steps.append("%s: no change was found that starts it; check the reason above, and the install with "
                         "`scripts/harness-kit.sh --tool %s --check`." % (name, name))
    if any(r["status"] == "no-server" for r in rows):
        steps.append("agentmemory: start or update the server (`scripts/harness-kit.sh --tool agentmemory --check` "
                     "shows both), then open a new session, or use /mcp in Claude Code.")
    if any(r["status"] == "unreadable" for r in rows):
        steps.append("Correct the settings that could not be read, then run this check again.")
    if any(r["status"] == "untested" for r in rows):
        steps.append("Run this check in a terminal outside the sandbox.")
    if shell["missing"]:
        steps.append("This shell lacks commands your terminal has (%s): quit and reopen the app it runs in, then open "
                     "a new session." % ", ".join(shell["missing"]))
    if not steps:
        steps.append("Every entry starts. A session that still lacks the tools began before they worked: open a new one.")
    return steps


def text_report(rows, shell, result, steps):
    words = {"no-host": "not set up on this machine", "no-entry": "no MCP entry", "disabled": "turned off in the settings",
             "remote": "a remote server; not tested", "short-path": "FAILS when the app starts with a short PATH",
             "broken": "DOES NOT START", "no-server": "NO SERVER", "unreadable": "UNREADABLE", "untested": "not testable here"}
    print("MCP check: each entry was started with this shell's PATH and with the short PATH a desktop app\n"
          "gets when it cannot read your shell.")
    for row in rows:
        detail = words.get(row["status"], "ok")
        if row["status"] == "ok":
            detail += ": %d tools%s" % (row["tools"], " (%s)" % row["version"] if row["version"] else "")
        elif row["reason"]:
            detail += ": " + row["reason"]
        print("  %-12s %-12s %s" % (HOST_NAMES[row["host"]], row["server"], detail))
        change = row["change"]
        if change:
            keys = (["command = %s" % json.dumps(change["command"])] if change["command"] else [])
            keys += ["env PATH = %s" % json.dumps(change["path"])] if change["path"] else []
            print("    tested change in %s, entry %s:" % (row["settings"], row["server"]))
            for key in keys:
                print("      " + key)
    lacking = ["%s for %s" % (r["server"], HOST_NAMES[r["host"]]) for r in rows
               if r["status"] not in ("no-host", "no-entry", "disabled") and not r["guidance"]]
    if lacking:
        print("note: no instruction file names " + ", ".join(lacking))
    if not shell["terminal_path_read"]:
        print("note: your login shell did not print its PATH in %d s, so its commands were not compared" % SHELL_WAIT)
    elif (shell["seconds"] or 0) >= 4:
        print("note: your login shell needs %s s to start; Codex Desktop stops waiting after 5 s and then runs with "
              "the short PATH" % shell["seconds"])
    print("next:")
    for number, step in enumerate(steps, 1):
        print("  %d. %s" % (number, step))
    print("result: " + result.replace("-", " "))


def main():
    parser = argparse.ArgumentParser(
        prog="agent-mcp-check.py", allow_abbrev=False,
        description="Start the CodeGraph and agentmemory MCP entries of Codex and Claude Code, twice each, and say why "
                    "one does not work. Prints the change to make; never writes a setting.",
        epilog="Exit codes: 0 every entry starts, 3 something to do or not testable here, 1 failed, 2 usage error.")
    parser.add_argument("--json", action="store_true", help="print one JSON object (schema agent-mcp-check-v1)")
    parser.add_argument("--check", action="store_true", help="accepted for symmetry; this tool only checks")
    parser.add_argument("--project", metavar="DIR", default=".", help="the project whose settings and instructions count")
    parser.add_argument("--timeout", metavar="SECONDS", type=int, default=30, help="wait for each start (default 30)")
    args = parser.parse_args()
    if not 1 <= args.timeout <= 300:
        parser.error("--timeout must be 1 to 300")
    project = os.path.realpath(args.project)
    if not os.path.isdir(project):
        parser.error("--project is not a folder: " + args.project)
    rows, shell = check(project, args.timeout)
    states = {row["status"] for row in rows}
    if states & {"broken", "short-path", "no-server", "unreadable"}:
        result = "action-needed"
    elif "untested" in states:
        result = "not-tested"
    else:
        result = "ok"
    steps = next_steps(rows, shell)
    if args.json:
        print(json.dumps({"schema": "agent-mcp-check-v1", "result": result, "entries": rows, "shell": shell,
                          "next": steps}, indent=2, sort_keys=True))
    else:
        text_report(rows, shell, result, steps)
    return 0 if result == "ok" else 3


def interrupted(*_):
    with LIVE_LOCK:
        for pid in LIVE:
            try:
                os.killpg(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
    os._exit(130)


if __name__ == "__main__":
    signal.signal(signal.SIGINT, interrupted)
    signal.signal(signal.SIGTERM, interrupted)
    sys.exit(main())
