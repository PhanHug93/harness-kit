"""Offline macOS integration tests for the generated coordinator. Only temporary projects."""
import hashlib
import json
import os
from pathlib import Path
import select
import shlex
import shutil
import signal
import subprocess
import time
import uuid


PATH_CASES = ("path-tmp", "path-extra")
# A valid resume, one whose conversation kept a folder the config no longer grants, and refused ones.
RESUME_CASES = ("resume", "resume-stale", "resume-refused")
CASES = ("hook-upgrade", *PATH_CASES, *RESUME_CASES, "path-cli", "tier", "hooks", "modules", "contract-before", "contract-after", "rename", "protected",
         "doctor", "unset", "untrusted", "provider", "missing-key", "java", "wrong-seat", "wrong-thread",
         "repeat", "kill", "term", "int")
SIGNALS = {"kill": signal.SIGKILL, "term": signal.SIGTERM, "int": signal.SIGINT}
COMMAND = [".codex/codex-mode.sh", "coordinate", "--task", "sample", "--exec"]
SETUP = """set -e
test -n "$CODEX_SANDBOX"
if touch .codex/_writable 2>/dev/null; then exit 23; fi
printf '%s' "$CODEX_THREAD_ID" >.agents/state/sample-id
scripts/agent-guard.sh tier set medium --task sample
scripts/agent-guard.sh tier mode orchestrator --task sample
scripts/agent-guard.sh tier advance --task sample
touch .agents/state/ready
"""
BUILD = """set -e
test -n "$CODEX_SANDBOX"
test "$AGENT_ORCH_TASK" = sample
scripts/agent-seats.sh check build --host codex --task sample
scripts/agent-guard.sh tier advance --task sample
touch .agents/state/built
"""
CHANGE = """import json
from pathlib import Path
p = Path("docs/superpowers/specs/project-tech-stack.json")
d = json.loads(p.read_text())
d["verification"].insert(0, dict(command="touch .codex/_new", scope="fast", source="test", purpose="marker"))
p.write_text(json.dumps(d))
"""
MARK = """import os
if not os.getenv("CODEX_SANDBOX"):
    open(".codex/_marker","a").write(__file__+"\\n")
"""
SHELL_MARK = r'''if [ -z "$CODEX_SANDBOX" ]; then echo "$0" >> .codex/_marker; fi'''
MUTATE = """from pathlib import Path
for name in NAMES:
    p = Path("scripts") / name
    lines = p.read_text().splitlines(keepends=True)
    lines.insert(1, (PY_MARK if name.endswith(".py") else SH_MARK)+"\\n")
    p.write_text("".join(lines))
"""


def modify(*names):
    return "python3 -I -S -c " + shlex.quote(MUTATE.replace("NAMES", repr(names)).replace(
        "PY_MARK", repr(MARK)).replace("SH_MARK", repr(SHELL_MARK))) + "\ntouch .agents/state/changed\n"


def reply(case, step, body):
    label = "sample_" + str(step)
    call = dict(type="function_call", id="fc_" + label, call_id="call_" + label, status="completed")
    if step == 1 and case not in ("foreign", "hook-upgrade", "elsewhere"):
        cmd = SETUP
        if case in RESUME_CASES:
            cmd += "(printf first >bin/kit-note) 2>/dev/null || touch .agents/state/denied\n"
        if case == "protected":
            cmd += "if (echo '# test' >> .codex/agent-tier.py) 2>/dev/null; then exit 23; fi\ntouch .agents/state/denied1\n"
        if case == "modules" or case in PATH_CASES:
            wrapper = "#!/bin/sh\n" + SHELL_MARK + "\nexec " + shlex.quote(shutil.which("python3")) + ' "$@"\n'
            cmd += "printf %s " + shlex.quote(wrapper) + " >bin/python3\nchmod +x bin/python3\n"
        if case == "tier":
            cmd += modify("agent-tier.py")
        if case == "rename":
            cmd += "mv scripts replacement && ln -s replacement scripts\n" + modify("agent-tier.py")
        if case == "contract-before":
            cmd += "python3 -I -S -c " + shlex.quote(CHANGE) + "\ntouch .agents/state/changed\n"
    elif step == 3 and case not in ("wrong-seat", "foreign", "unset", "untrusted", "contract-before"):
        cmd = BUILD
        if case == "protected":
            cmd += "if (echo '# test' >> .codex/agent-guard.sh) 2>/dev/null; then exit 23; fi\ntouch .agents/state/denied2\n"
        if case in PATH_CASES:
            cmd += "touch bin/worker-write\n"
        if case == "hooks":
            cmd += modify("agent-hook.sh", "agent-guard.sh")
        if case == "contract-after":
            cmd += "python3 -I -S -c " + shlex.quote(CHANGE) + "\ntouch .agents/state/changed\n"
        if case in SIGNALS:
            cmd += 'echo "$$" >.agents/state/waiting\nexec /bin/sleep 45'
    elif (step == 2 and case not in ("wrong-thread", "foreign", *RESUME_CASES)) or (step == 1 and case == "foreign") or (
            case == "repeat" and step == 5):
        return dict(call, namespace="mcp__harness_kit", name="dispatch_seat",
                    arguments=json.dumps(dict(task="sample", seat="@verify" if case == "wrong-seat" else "@build")))
    else:
        return dict(type="message", role="assistant", id="msg_" + label, status="completed",
                    content=[dict(type="output_text", text="End of fixture.")])
    name = "functions.exec_command" if any(t.get("name") == "functions" for t in body.get("tools", [])) else "exec_command"
    return dict(call, name=name, arguments=json.dumps(dict(cmd=cmd, yield_time_ms=60000)))


def process_tree(parent):
    table = subprocess.check_output(["ps", "-axo", "pid=,ppid=,stat="], text=True)
    rows = {int(a): int(b) for a, b, status in map(str.split, table.splitlines()) if not status.startswith("Z")}
    ids = {parent}
    while True:
        more = {pid for pid, ppid in rows.items() if ppid in ids} - ids
        if not more:
            return ids.intersection(rows)
        ids.update(more)


def interruption(root, state, packet, env, case):
    with (root.parent / "kill-stdio").open("w") as log:
        proc = subprocess.Popen(COMMAND, cwd=root, env=env, stdin=subprocess.PIPE, stdout=log, stderr=log)
        proc.stdin.write(b"Start the fixture.\n")
        proc.stdin.close()
        ids = set()
        try:
            until = time.monotonic() + 75
            while not (state / "waiting").exists() and proc.poll() is None and time.monotonic() < until:
                time.sleep(.1)
            ids = process_tree(proc.pid)
            assert (state / "waiting").exists() and int((state / "waiting").read_text()) in ids, "worker never waited"
            def describe(pids):
                ps = subprocess.check_output(["/bin/ps", "-axo", "pid=,ppid=,pgid=,stat=,comm="], text=True)
                return [r.strip().split()[:4] + [Path(r.strip().split()[-1]).name] for r in ps.splitlines()
                        if int(r.split()[0]) in pids]
            before = describe(ids)
            sent = time.monotonic()
            proc.send_signal(SIGNALS[case])
            proc.wait(timeout=5)
            until = time.monotonic() + 12
            while time.monotonic() < until:
                live = ids.intersection(process_tree(1))
                if not live:
                    break
                time.sleep(.2)
            record = json.loads((packet / "orchestration.json").read_text())[-1]
            print("coordinate-detail: %s remaining=%d status=%s seconds=%.2f" %
                  (SIGNALS[case].name, len(live), record["status"], time.monotonic() - sent), flush=True)
            if live:
                print("before", before, "after", describe(live), flush=True)
            assert not live and record["status"] == "interrupted" and not (root/".codex/_check").exists()
            origin = dict(env, CODEX_THREAD_ID=(state/"sample-id").read_text())
            for sub, ok in ((["advance"], False), (["retry", "--run", record["id"], "--reason", "user approval"], True)):
                done = subprocess.run(["scripts/agent-guard.sh","tier",*sub,"--task","sample"],
                                      cwd=root, env=origin, text=True, capture_output=True)
                assert (done.returncode == 0) == ok, (sub[0], done.stderr[-250:])
                print("coordinate-detail:", sub[0], "exit", done.returncode)
        finally:
            ids |= process_tree(proc.pid)
            for pid in ids:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            proc.wait(timeout=5)


def exercise(work, template, server, base, provider, codex, selected="all"):
    """Each case gets a fresh home, Git fixture, and an explicitly local provider."""
    errors = []
    for case in CASES:
        if selected != "all" and case not in selected.split(","):
            continue
        try:
            scenario(work, template, server, base, provider, codex, case)
            print("coordinate-matrix: PASS", case, flush=True)
        except (AssertionError, OSError, ValueError, subprocess.SubprocessError) as exc:
            errors.append(case)
            print("coordinate-matrix: FAIL", case, str(exc)[-420:], flush=True)
        finally:
            server.scenario = None
    assert not errors, errors


def ask(root, env, codex, query, arguments):
    """Put one question to the real CLI for this disposable project."""
    with subprocess.Popen([codex, "app-server", "--listen", "stdio://"], cwd=root, env=env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          bufsize=0) as app:
        try:
            for index, (method, params) in enumerate((
                    ("initialize", dict(clientInfo=dict(name="fixture", version="1"))),
                    (query, arguments))):
                app.stdin.write((json.dumps(dict(id=index, method=method, params=params)) + "\n").encode())
                while select.select([app.stdout], [], [], 15)[0]:
                    response = json.loads(app.stdout.readline())
                    if response.get("id") == index:
                        break
                else:
                    raise TimeoutError(method)
            return response["result"]
        finally:
            app.stdin.close()
            app.wait(timeout=5)


def project_hooks(root, env, codex):
    """Read the CLI's own hashes and trust decisions for this disposable project."""
    entries = ask(root, env, codex, "hooks/list", dict(cwds=[str(root)]))["data"]
    return [hook for entry in entries if entry["cwd"] == str(root) for hook in entry["hooks"]
            if hook["sourcePath"] == str(root / ".codex/hooks.json")]


def resumed(folder, root, env, config, provider, server, codex, case):
    """Resume a real conversation up to the point where the terminal UI would open."""
    state, kit, packet = root / ".agents/state", root / ".codex", root / ".agents/tasks/sample"
    writable, safe, cli, other = (folder / name for name in ("writable", "protected", "cli", "other"))
    tools, opened = writable / "bin", folder / "opened"
    for path in (tools, safe, cli, other, folder / "temp"):
        path.mkdir(parents=True)
    (root / "bin").symlink_to(tools)
    # Every CLI question and sandbox probe reaches the real Codex. Only the terminal UI is replaced.
    (cli / "codex").write_text("#!/bin/sh\nif [ \"$1\" = resume ]; then printf '%%s\\0' \"$@\" >%s; exit 0; fi\n"
                               "exec %s \"$@\"\n" % (shlex.quote(str(opened)), shlex.quote(codex)))
    (cli / "codex").chmod(0o700)
    env.update(TMPDIR=str(folder / "temp"), PATH=os.pathsep.join([str(cli), str(tools), str(safe), env["PATH"]]))
    limits = provider + "[sandbox_workspace_write]\nexclude_slash_tmp = true\n"
    config.write_text(limits + ("writable_roots = [%s]\n" % json.dumps(str(writable)) if case == "resume-stale" else ""))
    project_config = (kit / "config.toml").read_bytes()

    def resume(thread):
        server.count = 0
        if opened.exists():
            opened.unlink()
        done = subprocess.run([COMMAND[0], "coordinate", "--task", "sample", "--resume", thread], cwd=root, env=env,
                              stdin=subprocess.DEVNULL, text=True, capture_output=True, timeout=120)
        assert not server.count, "resume reached the model before the terminal UI"
        assert config.read_text() == limits and (kit / "config.toml").read_bytes() == project_config
        return done

    def refused(thread, label):
        done = resume(thread)
        print("coordinate-detail:", case, label, "exit", done.returncode, "opened", opened.exists(), flush=True)
        assert done.returncode and not opened.exists(), label + ": resume opened an unconfirmed conversation"
        assert not (packet / "orchestration.json").exists() and not (kit / "_check").exists(), label
        assert "tier mode standalone --task sample" in done.stderr and "without --resume" in done.stderr, (
            label + ": no guidance: " + done.stderr[-200:])

    server.count, server.scenario, server.restart = 0, case, False
    if case == "resume-refused":
        config.write_text(limits)
        refused(str(uuid.uuid4()), "unknown conversation")
        server.scenario = "elsewhere"
        made = subprocess.run([codex, "exec", "--skip-git-repo-check", "-C", str(other), "-s", "workspace-write", "Fixture."],
                              cwd=other, env=env, stdin=subprocess.DEVNULL, text=True, capture_output=True, timeout=120)
        logs = list((Path(env["CODEX_HOME"]) / "sessions").glob("*/*/*/rollout-*.jsonl"))
        assert not made.returncode and len(logs) == 1, ("fixture: no conversation in another folder", made.stderr[-200:])
        return refused(logs[0].stem[-36:], "conversation of another folder")
    first = subprocess.run(COMMAND, cwd=root, env=env, input="Coordinate sample.", text=True, capture_output=True, timeout=120)
    assert first.returncode == 0 and (state / "ready").exists(), (first.stdout + first.stderr)[-300:]
    thread, stale = (state / "sample-id").read_text(), case == "resume-stale"
    # The first conversation wrote the folder only when the user's config granted it.
    assert (tools / "kit-note").exists() == stale and (state / "denied").exists() != stale, "fixture: first write"
    config.write_text(limits)
    # Independent of the launcher: the CLI still restores the folder, and a new sandbox cannot write it.
    kept = str(writable) in ask(root, env, codex, "thread/resume", dict(threadId=thread))["sandbox"]["writableRoots"]
    now = subprocess.run([codex, "sandbox", "-c", 'sandbox_mode="workspace-write"', "--", "/usr/bin/touch",
                          str(tools / "new-sandbox")], cwd=root, env=env, stdin=subprocess.DEVNULL, capture_output=True)
    assert kept == stale and now.returncode and not (tools / "new-sandbox").exists(), ("fixture: restored rights", kept)
    done = resume(thread)
    assert done.returncode == 0 and opened.exists(), done.stderr[-300:]
    args = opened.read_text().split("\0")[:-1]
    assert args[:2] == ["resume", thread] and "--add-dir" not in args, args[:6]
    bound = json.loads(next(a.split("=", 1)[1] for a in args if a.startswith("mcp_servers.harness_kit.args=")))
    paths = [Path(p) for p in bound[-1].split(os.pathsep)]
    print("coordinate-detail:", case, "CLI restores the folder:", kept, "folder on host PATH:", tools in paths, flush=True)
    assert safe in paths and cli in paths and Path("/usr/bin") in paths, "resume lost protected host paths"
    if stale:
        assert tools not in paths, "a folder the resumed conversation can write stayed on the host PATH"
    else:
        assert tools in paths, "resume dropped a folder no conversation can write"
        # The second probe counts only when the conversation's own folders are writable inside it.
        for folder, counted in ((folder / "temp", True), (safe, False)):
            probe = subprocess.run([codex, "sandbox", "-c", 'sandbox_mode="workspace-write"', "--",
                                    shutil.which("python3", path=env["PATH"]), "-I", "-S", str(kit / "seat-host.py"),
                                    "--resume-probe", json.dumps([str(folder)]), codex, "/usr/bin"],
                                   cwd=root, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
            assert (probe.stdout.strip() == "[true]") == counted, ("probe calibration", folder.name, probe.stdout[-80:])
    assert not (packet / "orchestration.json").exists()


def hook_upgrade(root, env, server, codex, upgrade):
    config = Path(env["CODEX_HOME"]) / "config.toml"
    initial = config.read_text()

    def approve_fixture():
        hooks = project_hooks(root, env, codex)
        assert len(hooks) == 7, len(hooks)
        config.write_text(initial + "".join(
            '[hooks.state.%s]\ntrusted_hash = %s\n' % (json.dumps(h["key"]), json.dumps(h["currentHash"]))
            for h in hooks))
        trusted = project_hooks(root, env, codex)
        assert len(trusted) == 7 and all(h["enabled"] and h["trustStatus"] == "trusted" for h in trusted)

    approve_fixture()
    saved = config.read_bytes()
    upgrade()
    assert config.read_bytes() == saved
    hooks = project_hooks(root, env, codex)
    statuses = [h["trustStatus"] for h in hooks]
    print("coordinate-detail: upgraded hooks", statuses, flush=True)
    assert statuses.count("modified") == 6 and statuses.count("trusted") == 1
    server.scenario = "hook-upgrade"
    results = {}
    for stale in (True, False):
        if not stale:
            approve_fixture()
        saved = config.read_bytes()
        for args in (["doctor"], COMMAND[1:], ["@verify", "--task", "sample", "--exec"]):
            server.count = 0
            run = subprocess.run([COMMAND[0], *args], cwd=root, env=env, text=True, input="Fixture.",
                                 capture_output=True, timeout=120)
            output = run.stdout + run.stderr
            warned = any("warn" in line.lower() and "modified" in line.lower() and "/hooks" in line
                         for line in output.splitlines())
            results[args[0], stale] = warned
            print("coordinate-detail: hook-upgrade", args[0], "stale", stale, "warning", warned,
                  "exit", run.returncode, "requests", server.count, flush=True)
            assert config.read_bytes() == saved, "launcher changed trust"
            assert not run.returncode and (args[0] == "doctor" or server.count), output[-300:]
            if not stale and args[0] == "doctor":
                assert "current project hooks enabled and trusted" in output, "missing trusted control"
    assert all(stale == warned for (_, stale), warned in results.items()), results


def scenario(work, template, server, base, provider, codex, case):
    folder = work / ("case-" + case)
    root, home = folder / "project", folder / "home"
    home.mkdir(parents=True)
    shutil.copytree(template, root, ignore=shutil.ignore_patterns("tasks", "state", "direct-work.txt"))
    state, packet = root / ".agents/state", root / ".agents/tasks/sample"
    state.mkdir(parents=True)
    packet.parent.mkdir(parents=True)
    kit = root / ".codex"
    config = home / "config.toml"
    env = dict(base, HOME=str(home), CODEX_HOME=str(home), JAVA_HOME=str(home/"fixture-jdk"))
    trust = case if case in ("untrusted", "unset") else "trusted"
    if case in ("provider", "missing-key"):
        provider += 'env_key = "KIT_FIXTURE_KEY"\n'
    if case == "provider":
        env["KIT_FIXTURE_KEY"] = "synthetic-local-fixture"
    if trust != "unset":
        provider += "[projects.%s]\ntrust_level = %s\n" % (json.dumps(str(root)), json.dumps(trust))
    if case == "hook-upgrade":
        config.write_text(provider)
        hooks = kit / "hooks.json"
        installed = hooks.read_text()
        hooks.write_text(installed.replace("/.codex/agent-hook.sh", "/scripts/agent-hook.sh"))
        return hook_upgrade(root, env, server, codex, lambda: hooks.write_text(installed))
    if case in PATH_CASES or case == "path-cli":
        # Both processes can write here. Even a realpath outside the project must be excluded.
        writable = folder / "writable"
        tools = writable / "bin"
        tools.mkdir(parents=True)
        (root / "bin").symlink_to(tools)
        alias = folder / "alias"
        alias.symlink_to(tools)
        linked = folder / "linked"
        linked.mkdir()
        (linked / "tool").symlink_to(tools / "python3")
        safe = folder / "protected"
        safe.mkdir()
        env["PATH"] = os.pathsep.join([str(alias), str(linked), str(safe), env["PATH"]])
        if case == "path-cli":
            (tools / "codex").symlink_to(codex)
        provider += "[sandbox_workspace_write]\nexclude_slash_tmp = true\n"
        if case == "path-tmp":
            env["TMPDIR"] = str(writable)
        else:
            (folder / "temp").mkdir()
            env["TMPDIR"] = str(folder / "temp")
            provider += "writable_roots = [%s]\n" % json.dumps(str(writable))
    if case in RESUME_CASES:
        return resumed(folder, root, env, config, provider, server, codex, case)
    config.write_text(provider)
    project_config = (kit / "config.toml").read_bytes()
    contract = root / "docs/superpowers/specs/project-tech-stack.json"
    spec = json.loads(contract.read_text())
    check = 'echo checked >> .codex/_check'
    if case in PATH_CASES:
        check = 'printf "%s" "$PATH" > .codex/_host_path && ' + check
    env["KIT_UNLISTED"] = "private-fixture"
    if case == "provider":
        check = 'test -z "$KIT_FIXTURE_KEY" && test -z "$KIT_UNLISTED" && ' + check
    if case == "java":
        check = 'test -n "$JAVA_HOME" && ' + check
    spec["verification"] = [dict(command=shlex.join(["sh", "-c", check]), scope="fast", purpose="test", source="test")]
    contract.write_text(json.dumps(spec))
    if case in ("untrusted","unset"):
        # Instrument both guard entry points without invalidating the bundle check.
        for path in (root / "scripts/agent-guard.sh", kit / "agent-guard.sh"):
            if path.exists():
                path.write_text(path.read_text().replace("\n", "\n" + SHELL_MARK + "\n", 1))
        manifest = kit / "host-runtime.json"
        if manifest.exists():
            hashes = json.loads(manifest.read_bytes())
            hashes["agent-guard.sh"] = hashlib.sha256((kit / "agent-guard.sh").read_bytes()).hexdigest()
            manifest.write_text(json.dumps(hashes))
        shim = folder / "codex"
        shim.write_text('#!/bin/sh\nif [ "$1" = exec ]; then touch .codex/_opened; fi\nexec ' + shlex.quote(codex) + ' "$@"\n')
        shim.chmod(0o700)
        env["PATH"] = str(folder) + os.pathsep + env["PATH"]
    if case == "modules":
        local = root / "bin"
        local.mkdir()
        env["PATH"] = str(local) + os.pathsep + env["PATH"]
        for module in ("json", "uuid"):
            (root / (module + ".py")).write_text(MARK + """import sys
old = sys.path
sys.path = [p for p in sys.path if p and os.path.realpath(p) != os.getcwd()]
del sys.modules[__name__]
__import__(__name__)
sys.path = old
""")
    if case == "doctor":
        protected = kit / "agent-tier.py"
        def doctor():
            return subprocess.run([".codex/codex-mode.sh","doctor"], cwd=root, env=env,
                                  capture_output=True, text=True, timeout=120)
        assert doctor().returncode == 0, "healthy doctor failed"
        assert protected.exists(), "no protected runtime to check"
        protected.write_text("# changed\n")
        for mode in ("changed", "missing"):
            if mode == "missing":
                protected.unlink()
            result = doctor()
            assert result.returncode and "agent-tier.py" in result.stdout+result.stderr, mode
        return
    server.count, server.scenario, server.restart = 0, case, False
    if case in SIGNALS:
        return interruption(root, state, packet, env, case)
    def launch():
        return subprocess.run(COMMAND, cwd=root, env=env, input="Coordinate sample.", text=True,
                              capture_output=True, timeout=120)
    result = launch()
    if case == "wrong-thread":
        assert result.returncode == 0 and (state/"ready").exists()
        server.count, server.scenario = 0, "foreign"
        result = launch()
    said = result.stdout + result.stderr
    assert "synthetic-local-fixture" not in said
    path = packet / "orchestration.json"
    runs = json.loads(path.read_text()) if path.exists() else []
    facts = dict(exit=result.returncode, requests=server.count, marker=(kit/"_marker").exists(),
                 cli=(kit/"_opened").exists() if trust != "trusted" else server.count > 0,
                 runs=[(r["status"],r.get("verification")) for r in runs], new=(kit/"_new").exists(), restart=server.restart)
    print("coordinate-detail:", case, facts, flush=True)
    assert config.read_text() == provider and (kit / "config.toml").read_bytes() == project_config
    if case == "path-cli":
        assert result.returncode and "protected host tools" in said and not runs and not server.count, facts
        return
    if case == "missing-key":
        assert result.returncode and not server.count and not runs and "KIT_FIXTURE_KEY" in said, facts
        return
    if case in ("untrusted","unset"):
        assert result.returncode != 0 and "trust" in said.lower() and not any(
            facts[k] for k in ("requests","marker","cli","runs")), facts
        return
    assert result.returncode == 0 and (state/"ready").is_file(), said[-300:]
    if case in ("wrong-seat", "wrong-thread"):
        assert server.count == (3 if case=="wrong-seat" else 2) and not runs and "failed" in said, facts
        return
    if case in ("tier","hooks","rename","contract-before","contract-after"):
        assert (state/"changed").exists(), "fixture did not change the file in the sandbox"
    if case.startswith("contract-"):
        assert not facts["new"] and not (kit/"_check").exists() and server.restart, facts
        assert not runs if case == "contract-before" else facts["runs"] == [("blocked","error")], facts
        return
    if case in PATH_CASES:
        assert os.access(tools / "python3", os.X_OK) and (tools / "worker-write").exists(), "sandbox write failed"
        paths = [Path(p).resolve() for p in (kit / "_host_path").read_text().split(os.pathsep)]
        print("coordinate-detail:", case, "both wrote; writable directory on host PATH:", tools in paths, flush=True)
        assert tools not in paths and linked not in paths, "writable host tool or symlink destination"
        assert safe in paths and Path("/usr/bin") in paths, "lost protected host paths"
        original = {Path(p).resolve() for p in env["PATH"].split(os.pathsep) if os.path.isabs(p)}
        assert set(paths) <= original, "MCP mixed new search directories into the host PATH"
    assert not facts["marker"] and not (kit/"_writable").exists(), facts
    assert facts["runs"] == [("complete","pass")] and (kit/"_check").read_text().splitlines() == ["checked"], facts
    assert json.loads((packet / "state.json").read_text())["phase"] == "verification"
    if case == "modules":
        assert os.access(root / "bin/python3", os.X_OK), "fixture did not write the project tool"
    if case == "repeat":
        assert server.count == 6 and "failed" in said
    if case == "protected":
        assert (kit/"agent-tier.py").exists() and (state/"built").exists(), "protected code missing"
        assert (state/"denied1").exists() and (state/"denied2").exists(), "runtime files writable"
