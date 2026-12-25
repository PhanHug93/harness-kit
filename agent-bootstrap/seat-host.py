"""Start one Codex coordinator and serve its single, packet-bound stdio tool."""
import argparse
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import select
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parent.parent
LAUNCHER = ROOT / ".codex/codex-mode.sh"
SEATS = ("@spec", "@gate", "@build", "@verify", "@audit")
TOOL = "dispatch_seat"
THREAD = re.compile(r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}", re.I)


KIT = LAUNCHER.parent
CONTRACT = ROOT / "docs/superpowers/specs/project-tech-stack.json"
CHANGED = "Verification contract changed. Review it and restart coordinate."
RUNTIME = {"agent-tier.py", "agent-resources.py", "agent-hook.sh", "agent-guard.sh",
           "agent-seats.sh", "agent-tech-stack-lib.sh", "detect-agent-tech-stack.sh", "seat-host.py"}
HOST_ENV = ("PATH", "HOME", "CODEX_HOME", "TMPDIR", "SHELL", "AGENT_WORKSPACE_CONTEXT",
            "AGENT_HOST_SESSION_ID", "JAVA_HOME", "ANDROID_HOME", "ANDROID_SDK_ROOT",
            "GRADLE_USER_HOME", "DEVELOPER_DIR", "SDKROOT")
TIMEOUT = 3600


class Unconfirmed(ValueError):
    """Codex could not confirm what a resumed conversation may write."""


def literal(value):
    """Encode one CLI override. TOML rejects a raw DEL character."""
    return json.dumps(value, ensure_ascii=False).replace(chr(127), r"\u007f")


def regular(path):
    info = path.lstat()
    if path.resolve() != path or info.st_nlink != 1 or not stat.S_ISREG(info.st_mode):
        raise ValueError("Expected an unlinked regular file: " + path.name)
    return path.read_bytes()


def check_runtime():
    """Copies live behind the sandbox boundary. Hashes diagnose an incomplete update."""
    expected = json.loads(regular(KIT / "host-runtime.json"))
    if not isinstance(expected, dict) or set(expected) != RUNTIME:
        raise ValueError("Invalid .codex/host-runtime.json. Refresh the kit.")
    for name in sorted(RUNTIME):
        path = KIT / name
        if (hashlib.sha256(regular(path)).hexdigest() != expected[name]
                or (name.endswith(".sh") and not os.access(path, os.X_OK))):
            raise ValueError("Protected .codex/" + name + " differs from the bundle. Refresh the kit.")
    regular(LAUNCHER)
    # Do not silently activate an older hook command during a partial upgrade.
    hooks = json.loads(regular(KIT / "hooks.json"))
    for entries in hooks["hooks"].values():
        for entry in entries:
            for hook in entry["hooks"]:
                if "scripts/agent-hook.sh" in hook.get("command", ""):
                    raise ValueError("Review the pending .codex/hooks.json update before coordinating.")


def contract_id():
    try:
        raw = regular(CONTRACT)
        stack = json.loads(raw)
        if not isinstance(stack, dict):
            raise ValueError()
        if not stack.get("verification"):
            result = subprocess.run([str(KIT / "detect-agent-tech-stack.sh"), "--json"],
                                    capture_output=True, check=True, timeout=30)
            commands = json.loads(result.stdout)["verification_commands"]
            raw += b"\0" + json.dumps(commands, sort_keys=True).encode()
        return hashlib.sha256(raw).hexdigest()
    except (ValueError, OSError):
        raise ValueError(CHANGED) from None


def cli_read(codex, query, arguments, options=()):
    """Request one local CLI decision. Never log config values or hook commands."""
    with subprocess.Popen([codex, "app-server", *options, "--listen", "stdio://"], cwd=ROOT,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as app:
        try:
            pending = b""
            deadline = time.monotonic() + 15
            for index, (method, params) in enumerate((
                    ("initialize", dict(clientInfo=dict(name="harness_kit", version="1"))),
                    (query, arguments))):
                app.stdin.write((json.dumps(dict(id=index, method=method, params=params)) + "\n").encode())
                app.stdin.flush()
                while True:
                    if b"\n" not in pending:
                        left = deadline - time.monotonic()
                        if left <= 0 or not select.select([app.stdout], [], [], left)[0]:
                            raise TimeoutError()
                        part = os.read(app.stdout.fileno(), 65536)
                        if not part or len(pending) > 8 * 1024 * 1024:
                            raise ValueError()
                        pending += part
                        continue
                    line, pending = pending.split(b"\n", 1)
                    message = json.loads(line)
                    if message.get("id") == index:
                        result = message["result"]
                        break
            return result
        finally:
            app.stdin.close()
            try:
                app.wait(timeout=2)
            except subprocess.TimeoutExpired:
                app.terminate()
                app.wait(timeout=2)


def hook_warning(codex):
    """Only the CLI can compare a saved approval with the current hook definition."""
    try:
        result = cli_read(codex, "hooks/list", dict(cwds=[str(ROOT)]))
        hooks = [hook for entry in result["data"] if entry["cwd"] == str(ROOT)
                 for hook in entry["hooks"] if hook.get("sourcePath") == str(KIT / "hooks.json")]
        changed = sum(h.get("trustStatus") == "modified" for h in hooks)
        if changed:
            return f"Codex skips modified project hooks ({changed}). Review the changes in /hooks."
        if hooks and all(h.get("enabled") is True and h.get("trustStatus") == "trusted" for h in hooks):
            return ""
        if hooks:
            return "Some Codex project hooks are disabled or untrusted. Review /hooks."
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError):
        pass
    return "Cannot verify current Codex project hooks. Check /hooks or Settings > Hooks."


def read_config(codex):
    result = cli_read(codex, "config/read", dict(includeLayers=True, cwd=str(ROOT)))
    layers = [layer for layer in result["layers"] if layer["name"].get("type") == "project"
              and layer["name"].get("dotCodexFolder") == str(KIT)]
    if len(layers) != 1 or layers[0].get("disabledReason") is not None:
        raise ValueError()
    config = result["config"]
    return config["model_providers"].get(config["model_provider"], {}).get("env_key")


def provider_key(codex):
    try:
        name = read_config(codex)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError):
        raise ValueError("Cannot confirm project trust. Open Codex at the project root, review the "
                         "project and trust it if appropriate, then restart coordinate.") from None
    if name is not None:
        if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
            raise ValueError("Invalid model provider env_key.")
        if name.startswith(("KIT_COORDINATE_", "DYLD_", "LD_", "GIT_", "BASH_FUNC_")) or name in (
                "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "NODE_OPTIONS", "PERL5OPT", "RUBYOPT"):
            raise ValueError("Provider env_key must name a credential variable.")
        if not os.environ.get(name, "").strip():
            raise ValueError("Missing provider variable " + name + ". Set it and restart coordinate.")
    return name


def restored_rights(codex, thread):
    """Ask the CLI which folders a resumed conversation keeps. Never log the answer."""
    try:
        servers = cli_read(codex, "config/read", dict(includeLayers=True, cwd=str(ROOT)))["config"].get("mcp_servers")
        # The user's MCP servers can stall this local question. It needs none of them.
        quiet = [part for name in servers or () if re.fullmatch("[A-Za-z0-9_-]+", name)
                 for part in ("-c", "mcp_servers.%s.enabled=false" % name)]
        result = cli_read(codex, "thread/resume", dict(threadId=thread), quiet)
        sandbox = result["sandbox"]
        groups = (sandbox["writableRoots"], result["runtimeWorkspaceRoots"])
        flags = (sandbox["excludeTmpdirEnvVar"], sandbox["excludeSlashTmp"])
        if (result["cwd"] != str(ROOT) or sandbox["type"] != "workspaceWrite"
                or result.get("activePermissionProfile") is not None
                or not all(isinstance(group, list) for group in groups)
                or not all(isinstance(root, str) and os.path.isabs(root) for group in groups for root in group)
                or not all(isinstance(flag, bool) for flag in flags)):
            raise ValueError()
    except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError):
        raise Unconfirmed("Codex did not confirm this conversation's project and writable folders.") from None
    return sorted({root for group in groups for root in group} - {str(ROOT)}), flags


def sandbox_probe(codex, directories, expected=()):
    """Run inside Codex. Test the OS policy, including extra writable roots."""
    marker = KIT / (".probe-" + uuid.uuid4().hex)
    try:
        with marker.open("xb"):
            pass
    except OSError as exc:
        if exc.errno not in (errno.EPERM, errno.EACCES, errno.EROFS):
            raise
    else:
        marker.unlink()
        return
    # Calibrate access() against both sides of this workspace's boundary.
    if not os.access(ROOT, os.W_OK) or os.access(KIT, os.W_OK):
        return
    # A resumed conversation's folders must be writable here, or this sandbox is not its policy.
    if not isinstance(expected, (list, tuple)) or not all(os.access(folder, os.W_OK) for folder in expected):
        return

    def exposed(path):
        # A writable parent can replace a read-only directory or a link target.
        return any(os.access(p, os.W_OK) for p in (path, *path.parents))

    def safe(directory):
        try:
            path = Path(directory)
            if not path.is_absolute() or path.resolve(strict=True) != path or exposed(path):
                return False
            with os.scandir(path) as entries:
                return not any(exposed(Path(e.path).resolve()) if e.is_symlink() else os.access(e.path, os.W_OK)
                               for e in entries)
        except (OSError, RuntimeError):
            return False

    tools = (Path(codex), Path(sys.executable))
    if any(exposed(p) or exposed(p.resolve(strict=True)) for p in tools):
        return
    print(json.dumps([safe(d) for d in directories]))


def check_sandbox(codex, restored=None):
    """Only retain terminal directories protected from every session this launch serves."""
    directories = list(dict.fromkeys(os.environ["PATH"].split(os.pathsep)))
    # New worker sessions follow the current config.
    probes = [((), ("--sandbox-probe",))]
    if restored is not None:
        # A resumed coordinator keeps the folders it was created with, whatever the config grants now.
        roots, (no_tmpdir, no_slash_tmp) = restored
        granted = [*roots, *([] if no_slash_tmp else ["/tmp"]),
                   *([] if no_tmpdir or not os.environ.get("TMPDIR") else [os.environ["TMPDIR"]])]
        options = ("-c", "sandbox_workspace_write.writable_roots=" + literal(roots),
                   "-c", "sandbox_workspace_write.exclude_tmpdir_env_var=" + literal(no_tmpdir),
                   "-c", "sandbox_workspace_write.exclude_slash_tmp=" + literal(no_slash_tmp))
        # The sandbox only narrows what this terminal can write. Each such folder proves the options applied.
        probes.append((options, ("--resume-probe", json.dumps([f for f in granted if os.access(f, os.W_OK)]))))
    kept = [True] * len(directories)
    for options, probe in probes:
        done = subprocess.run([codex, "sandbox", "-c", 'sandbox_mode="workspace-write"', *options, "--",
                               sys.executable, "-I", "-S", str(KIT / "seat-host.py"), *probe,
                               codex, *directories], cwd=ROOT, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=30)
        try:
            decisions = json.loads(done.stdout)
        except ValueError:
            decisions = None
        if (done.returncode or not isinstance(decisions, list) or len(decisions) != len(directories)
                or not all(isinstance(allowed, bool) for allowed in decisions)):
            decisions = [False] * len(directories)
        kept = [a and b for a, b in zip(kept, decisions)]
        if not any(kept):
            if options:
                raise Unconfirmed("Codex did not confirm protected host tools for the folders this "
                                  "conversation keeps.")
            raise ValueError("Codex did not confirm a read-only .codex directory and protected host tools. "
                             "Use a CLI and Python outside sandbox-writable folders. Coordination refused.")
    return os.pathsep.join(d for d, allowed in zip(directories, kept) if allowed)


def start(task, codex, mode):
    """Only the CLI probe runs before trust. Use the original terminal's workspace."""
    key = provider_key(codex)
    check_runtime()
    try:
        os.environ["PATH"] = check_sandbox(codex, None if mode in (None, "--exec") else restored_rights(codex, mode))
    except Unconfirmed as error:
        raise ValueError("%s Coordination refused. Check the thread UUID. To continue in a new conversation, "
                         "finish the running turn, run scripts/agent-guard.sh tier mode standalone --task %s, "
                         "start coordinate without --resume and select orchestrator there with the user's "
                         "approval." % (error, task)) from None
    warning = hook_warning(codex)
    if warning:
        print("WARN: " + warning, file=sys.stderr)
    digest = contract_id()
    if not any(os.environ.get(k) for k in ("AGENT_WORKSPACE_CONTEXT", "AGENT_HOST_SESSION_ID")):
        session = "launch-" + uuid.uuid4().hex
        os.environ["AGENT_HOST_SESSION_ID"] = session
        os.environ["AGENT_WORKSPACE_CONTEXT"] = json.dumps(dict(original_workspace=str(ROOT),
            target_repository=str(ROOT), target_source="user", session_id=session))
    if not all(os.environ.get(k) for k in ("AGENT_WORKSPACE_CONTEXT", "AGENT_HOST_SESSION_ID")):
        raise ValueError("Incomplete host workspace context.")
    subprocess.run([str(KIT / "agent-guard.sh"), "workspace-check"], check=True, stdout=subprocess.DEVNULL)
    names = [name for name in HOST_ENV if name != "PATH" and name in os.environ]
    if key and key not in names:
        names.append(key)
    # Codex adds shims to its child PATH. Restore the exact checked list at the MCP boundary.
    server_args = ["-I", "-S", str(KIT / "seat-host.py"), "--serve", task, "--bind",
                   str(os.getpid()), digest, codex, os.environ["PATH"]]
    options = dict(command=sys.executable, args=server_args, cwd=str(ROOT), env_vars=names,
                   enabled_tools=[TOOL], tool_timeout_sec=TIMEOUT, required=True, enabled=True)
    args = [codex]
    if mode == "--exec":
        args.append("exec")
    elif mode:
        args.extend(["resume", mode])
    args += ["-C", str(ROOT), "-s", "workspace-write", "-c", "agents.enabled=false"]
    for folder in ("tasks", "state"):
        path = ROOT / ".agents" / folder
        if path.resolve() != path:
            sys.exit("Refusing a linked packet or state directory.")
        # A resumed conversation keeps its own roots. The Codex TUI cannot
        # confirm --add-dir while restoring a session.
        if mode in (None, "--exec"):
            path.mkdir(parents=True, exist_ok=True)
            args.extend(["--add-dir", str(path)])
    overrides = {"mcp_servers.harness_kit." + key: value for key, value in options.items()}
    # A "never" session cannot prompt for MCP approvals. The user explicitly
    # enables this one tool for one task. Leave all other approval settings alone.
    overrides["mcp_servers.harness_kit.tools.dispatch_seat.approval_mode"] = "approve"
    for key in ("AGENT_WORKSPACE_CONTEXT", "AGENT_HOST_SESSION_ID"):
        overrides["shell_environment_policy.set." + key] = os.environ[key]
    for key, value in overrides.items():
        args += ["-c", key + "=" + literal(value)]
    if mode == "--exec":
        args.append("-")
    print("Enabling dispatch_seat for %s in this session. Project checks run on the host. "
          "If the verification contract changes, review it and restart coordinate."
          % task, file=sys.stderr)
    os.execvp(codex, args)


def validate_call(task, params):
    """Bind a request to the calling Codex conversation, never to a model-provided id."""
    data = params.get("arguments")
    if (params.get("name") != TOOL or not isinstance(data, dict) or set(data) != {"seat", "task"}
            or data["task"] != task or data["seat"] not in SEATS):
        raise ValueError("Expected the authorized task and one named seat only.")
    meta = params.get("_meta")
    turn = meta.get("x-codex-turn-metadata") if isinstance(meta, dict) else None
    if not isinstance(turn, dict):
        raise ValueError("Missing Codex turn metadata.")
    thread = meta.get("threadId")
    roots = turn.get("workspaces")
    if not isinstance(thread, str) or not THREAD.fullmatch(thread) or thread != turn.get("thread_id"):
        raise ValueError("Missing or mismatched Codex thread.")
    if turn.get("thread_source") != "user":
        raise ValueError("Expected a user conversation.")
    if turn.get("sandbox_mode") != "workspace-write":
        raise ValueError("Expected a workspace-write conversation.")
    if roots is None:
        raise ValueError("Codex omitted workspace metadata. Stop and request a host handoff.")
    if not isinstance(roots, dict) or set(roots) != {str(ROOT)}:
        raise ValueError("Expected only the original project workspace.")
    if not os.environ.get("KIT_COORDINATE_CONTRACT"):
        raise ValueError("Missing host binding.")
    if contract_id() != os.environ["KIT_COORDINATE_CONTRACT"]:
        raise ValueError(CHANGED)
    key = provider_key(os.environ["KIT_COORDINATE_CLI"])
    return data["seat"], thread, key


def stop_tree(proc):
    """Freeze the launcher first. CLI shells can own separate process groups."""
    def send(target, sig):
        try:
            os.kill(target, sig)
        except ProcessLookupError:
            pass

    if proc.poll() is not None:
        return
    send(-proc.pid, signal.SIGSTOP)
    known = {proc.pid}
    try:
        # Taking another snapshot after each freeze closes the fork window for
        # grandchildren in other groups. Never signal the server's own group.
        while True:
            # The CLI can terminate the server group while cleanup is in
            # progress. The snapshot and the ledger writer must survive it.
            rows = subprocess.check_output(["/bin/ps", "-axo", "pid=,ppid="], text=True, timeout=3,
                                           start_new_session=True)
            children = {int(pid) for pid, parent in map(str.split, rows.splitlines())
                        if int(parent) in known} - known
            if not children:
                break
            for pid in children:
                send(pid, signal.SIGSTOP)
            known |= children
    finally:
        for pid in known - {proc.pid}:
            send(pid, signal.SIGKILL)
        send(-proc.pid, signal.SIGKILL)
        proc.wait(timeout=5)


class Turn:
    """One cancellable launcher per MCP connection, with no shared output path."""
    def __init__(self, request, task, seat, thread, key):
        self.request, self.task = request, task
        self.env = {name: os.environ[name] for name in HOST_ENV if name in os.environ}
        self.env.update(CODEX_THREAD_ID=thread, KIT_COORDINATE_CONTRACT=os.environ["KIT_COORDINATE_CONTRACT"])
        if key and key not in HOST_ENV:
            self.env[key] = os.environ[key]
            self.env["KIT_COORDINATE_PROVIDER_KEY"] = key
        self.deadline = time.monotonic() + TIMEOUT
        self.out = tempfile.TemporaryFile()
        self.err = tempfile.TemporaryFile()
        self.proc = subprocess.Popen([str(LAUNCHER), seat, "--task", task, "--exec"],
                                     start_new_session=True, cwd=ROOT, env=self.env,
                                     stdin=subprocess.DEVNULL, stdout=self.out, stderr=self.err)

    def interrupt(self):
        try:
            stop_tree(self.proc)
        finally:
            subprocess.run([sys.executable, "-I", "-S", str(KIT / "agent-tier.py"),
                            "turn-interrupt", "--task", self.task, "--pid", str(self.proc.pid)],
                           cwd=ROOT, env=self.env, stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, check=True, timeout=15, start_new_session=True)
            self.close()

    def close(self):
        self.out.close()
        self.err.close()

    def result(self):
        try:
            self.err.seek(0)
            if contract_id() != self.env["KIT_COORDINATE_CONTRACT"] or CHANGED.encode() in self.err.read():
                raise ValueError(CHANGED)
            if self.proc.returncode:
                raise ValueError("Seat stopped (exit %d). Inspect tier report before any retry." %
                                 self.proc.returncode)
            self.out.seek(0)
            return self.out.read().decode(errors="replace").strip()[-3000:]
        finally:
            self.close()


def respond(task, method):
    """Handle MCP lifecycle messages even while a seat is active."""
    if method == "initialize":
        return dict(protocolVersion="2025-06-18", capabilities={"tools": {}},
                    serverInfo=dict(name="harness_kit", version="1"))
    if method == "ping":
        return {}
    if method == "tools/list":
        fields = dict(task=dict(type="string", enum=[task]), seat=dict(type="string", enum=list(SEATS)))
        return dict(tools=[dict(name=TOOL,
            description="Run the approved current Codex seat once for " + task + " in orchestrator mode.",
            inputSchema=dict(type="object", properties=fields, required=["task", "seat"], additionalProperties=False))])
    return None


def send(request, result):
    reply = dict(jsonrpc="2.0", id=request)
    if result is None:
        reply["error"] = dict(code=-32601, message="Unknown method")
    else:
        reply["result"] = result
    print(json.dumps(reply), flush=True)


def tool_result(text, failed=False):
    return dict(isError=failed, content=[dict(type="text", text=text)])


def serve(task, owner):
    """Monitor the stdio peer and original CLI, including Node wrapper installs."""
    parent = os.getppid()
    stopped = False
    active = None
    pending = b""

    def stop(*_):
        nonlocal stopped
        stopped = True

    def disconnected():
        if stopped or os.getppid() != parent or parent == 1:
            return True
        try:
            os.kill(owner, 0)
        except ProcessLookupError:
            return True
        return False

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, stop)
    try:
        while not disconnected():
            if active and time.monotonic() >= active.deadline:
                expired, active = active, None
                expired.interrupt()
                send(expired.request, tool_result("Seat timed out. Inspect tier report before retrying.", True))
            if b"\n" not in pending:
                if select.select([0], [], [], .1)[0]:
                    data = os.read(0, 65536)
                    if not data:
                        break
                    pending += data
                    continue
                if active and active.proc.poll() is not None:
                    finished, active = active, None
                    try:
                        result = tool_result(finished.result())
                    except (ValueError, OSError, subprocess.SubprocessError) as exc:
                        result = tool_result(str(exc), True)
                    send(finished.request, result)
                continue
            line, pending = pending.split(b"\n", 1)
            try:
                req = json.loads(line)
            except ValueError:
                req = None
            if not isinstance(req, dict) or req.get("jsonrpc") != "2.0" or not isinstance(req.get("params", {}), dict):
                print(json.dumps(dict(jsonrpc="2.0", id=None, error=dict(code=-32600, message="Invalid request"))),
                      flush=True)
                continue
            params, method = req.get("params", {}), req.get("method")
            if "id" not in req:
                if method == "notifications/cancelled" and active and params.get("requestId") == active.request:
                    cancelled, active = active, None
                    cancelled.interrupt()
                continue
            if method != "tools/call":
                send(req["id"], respond(task, method))
                continue
            try:
                if active:
                    raise ValueError("Another seat is active.")
                seat, thread, key = validate_call(task, params)
                if disconnected():
                    break
                active = Turn(req["id"], task, seat, thread, key)
            except (ValueError, OSError, subprocess.SubprocessError) as exc:
                send(req["id"], tool_result(str(exc), True))
    finally:
        if active:
            active.interrupt()


def main():
    """Accept an explicit task at the host boundary, never a nested worker launch."""
    if len(sys.argv) > 3 and sys.argv[1] == "--sandbox-probe":
        return sandbox_probe(sys.argv[2], sys.argv[3:])
    if len(sys.argv) > 4 and sys.argv[1] == "--resume-probe":
        return sandbox_probe(sys.argv[3], sys.argv[4:], json.loads(sys.argv[2]))
    if len(sys.argv) == 3 and sys.argv[1] == "--hook-status":
        print(hook_warning(sys.argv[2]))
        return
    if sys.argv[1:] == ["--check"]:
        return check_runtime()
    if sys.argv[1:] == ["--check-contract"]:
        if contract_id() != os.environ.get("KIT_COORDINATE_CONTRACT"):
            raise ValueError(CHANGED)
        return
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument("--serve", action="store_true")
    parser.add_argument("--codex")
    parser.add_argument("--bind", nargs=4)
    parser.add_argument("task")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--exec", action="store_const", const="--exec", dest="mode")
    group.add_argument("--resume", dest="mode")
    args = parser.parse_args()
    if Path.cwd().resolve() != ROOT:
        parser.error("start the coordinator at the project root")
    if args.task == "active" or not re.fullmatch("[a-z0-9]+(?:-[a-z0-9]+)*", args.task):
        parser.error("invalid packet id")
    if any(os.environ.get(k) for k in ("CODEX_HARNESS_SESSION", "AGENT_ORCH_PARENT", "AGENT_ORCH_RUN",
                                      "CODEX_SANDBOX", "CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID")):
        parser.error("start coordinate from the host terminal, outside an agent session")
    if args.serve:
        if args.codex or args.mode is not None:
            parser.error("unexpected server options")
        if args.bind:
            owner, digest, codex, host_path = args.bind
            if (not owner.isdecimal() or not 1 < int(owner) < 2**31
                    or not re.fullmatch("[a-f0-9]{64}", digest) or not os.path.isabs(codex)
                    or not all(os.path.isabs(p) for p in host_path.split(os.pathsep))):
                parser.error("invalid host binding")
            os.environ.update(KIT_COORDINATE_CONTRACT=digest, KIT_COORDINATE_CLI=codex, PATH=host_path)
        serve(args.task, int(owner) if args.bind else os.getppid())
    else:
        if args.bind or not args.codex or (args.mode not in (None, "--exec") and not THREAD.fullmatch(args.mode)):
            parser.error("expected a Codex executable and an optional thread UUID")
        start(args.task, args.codex, args.mode)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
