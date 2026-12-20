#!/usr/bin/env bash
# Generated bundle with one fake Codex process per admitted seat. No API calls.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
work="$(mktemp -d "${TMPDIR:-/tmp}/kit-orchestration.XXXXXX")"
trap 'rm -rf "$work"' EXIT
target="$work/demo project"
git init -q "$target"
bash "$root/agent-bootstrap/bootstrap-multi-agent-project.sh" --workflow full --target "$target" >"$work/log" 2>&1 ||
  { tail -20 "$work/log"; exit 1; }
cd "$target"
mkdir "$work/bin"
cat >"$work/bin/codex" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ "$1" == exec && "$CODEX_HARNESS_SESSION" == 1 ]]
printf '%s\n' "$*" | tr '\n' ' ' >>"$LOG"
printf '\n' >>"$LOG"
if [[ "${STUB_NEST:-}" == yes ]]; then
  if .codex/codex-mode.sh @build --task demo --exec; then exit 24; fi
  # Probe while this process is alive, independently of inherited worker markers.
  if env -u CODEX_HARNESS_SESSION -u AGENT_ORCH_PARENT -u STUB_NEST \
      .codex/codex-mode.sh @build --task demo --exec; then exit 25; fi
  if scripts/agent-guard.sh tier close --task demo; then exit 26; fi
  if scripts/agent-seats.sh use claude --task demo --reason conflict; then exit 27; fi
fi
while [[ "$1" != -o ]]; do shift; done
printf 'private details\n' >"$2"
if [[ -n "${STUB_STEER:-}" ]]; then
  # A steering event arrives while the worker owns the packet. Check both
  # the pause and the old worker's next tool after the user decides.
  parent="scripts/agent-hook.sh"
  reply="$("$parent" "$STUB_HOST-context" <<<"$STUB_STEER")"
  [[ "$reply" == *'"block"'* ]]
  worker_tool='{"hook_event_name":"PreToolUse","session_id":"worker","tool_name":"Bash"}'
  if "$parent" codex-context <<<"$worker_tool"; then exit 28; else [[ $? == 2 ]]; fi
  reply="$("$parent" "$STUB_HOST-context" <<<"$STUB_CHOICE")"
  [[ "$reply" == *additionalContext* ]]
  if "$parent" codex-context <<<"$worker_tool"; then exit 29; else [[ $? == 2 ]]; fi
fi
if [[ "${STUB_RC:-0}" == 0 && "${STUB_OMIT:-}" != yes ]]; then
  case "$*" in
    *"SEAT LOCK: @gate"*) printf '### Attempt 1\nsufficient_for_coding_model: yes\n' >.agents/tasks/demo/gate-review.md ;;
    *"SEAT LOCK: @verify"*) printf '### Attempt 2\nverdict: pass\n' >>.agents/tasks/demo/verify-review.md ;;
  esac
fi
echo 'verbose codex transcript'
if [[ "${STUB_RC:-0}" == 0 ]]; then
  echo '{"type":"item.completed","usage":{"input_tokens":1000}}'
  echo '{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":90,"output_tokens":7}}'
fi
if [[ "${STUB_WRITE:-}" == yes ]]; then echo edit >>work.txt; fi
exit "${STUB_RC:-0}"
STUB
chmod +x "$work/bin/codex"
python3 -I -S - "$work" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import time

work = Path(sys.argv[1]).resolve()
log = work / "calls"
base = {k: v for k, v in os.environ.items() if not k.startswith(("AGENT_", "CODEX_", "CLAUDE"))}
base.update(HOME=str(work), LOG=str(log), PATH=str(work / "bin") + ":" + base["PATH"])
envelope = json.dumps(dict(original_workspace=os.getcwd(), target_repository=os.getcwd(),
                           target_source="user", session_id="alpha"))
claude = dict(base, CLAUDECODE="1", AGENT_HOST_SESSION_ID="alpha", AGENT_WORKSPACE_CONTEXT=envelope)
codex = dict(base, CODEX_THREAD_ID="beta")
packet = Path(".agents/tasks/demo")


def run(*cmd, env=claude, ok=True, data=None):
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=35,
                       input=json.dumps(data) if data is not None else "")
    assert (r.returncode == 0) == ok, (cmd, r.returncode, r.stdout[-500:], r.stderr[-500:])
    return r.stdout + r.stderr


def tier(*args, task="demo", **kw):
    return run("scripts/agent-guard.sh", "tier", *args, "--task", task, **kw)


def launch(seat="build", task="demo", **kw):
    return run(".codex/codex-mode.sh", "@"+seat, "--task", task, "--exec", **kw)


def phase(name, seat, folder=packet, **changes):
    p = folder / "state.json"
    state = json.loads(p.read_text())
    state.update(dict(phase=name, seat="@"+seat, owner="codex", status="open"), **changes)
    p.write_text(json.dumps(state))


def hook(host, event, data, ok=True, env=None):
    filename = ".claude/settings.json" if host == "claude" else ".codex/hooks.json"
    groups = json.loads(Path(filename).read_text())["hooks"][event]
    group = next(g for g in groups if g.get("matcher") == ".*") if event == "PreToolUse" else groups[0]
    cmd = group["hooks"][0]["command"]
    env = dict(env or base, CLAUDE_PROJECT_DIR=os.getcwd())
    return run("sh", "-c", cmd, env=env, data=dict(data, hook_event_name=event), ok=ok)


def calls():
    return len(log.read_text().splitlines()) if log.exists() else 0


run("git", "add", "-A", env=base)
run("git", "-c", "user.name=test", "-c", "user.email=t@example.invalid",
    "commit", "--allow-empty", "-qm", "base", env=base)
tier("set", "small", task="tiny")
tier("mode", "orchestrator", task="tiny", ok=False)
assert "mode: standalone" in tier("show", task="tiny")
tier("close", task="tiny")
assert "standalone" in tier("set", "medium") and "orchestrator" in tier("show")
phase("implementation", "build")
launch(ok=False)
launch(env=base, ok=False)
tier("mode", "standalone")
launch(ok=False)
tier("mode", "orchestrator")
tier("set", "medium")
assert "mode: orchestrator" in tier("show")
assert "@build --task demo --exec" in run("scripts/agent-seats.sh", "session", "--host", "claude")
launch(env=base, ok=False)
launch("verify", ok=False)
launch("gate", ok=False)
launch(env=codex, ok=False)
launch(env=dict(claude, AGENT_HOST_SESSION_ID="other"), ok=False)
launch(env=dict(claude, CODEX_HARNESS_SESSION="1"), ok=False)
launch(env=dict(claude, CODEX_MODEL_OVERRIDE="gpt-5.6-terra"), ok=False)
run(".codex/codex-mode.sh", "@build", "--exec", ok=False)
run(".codex/codex-mode.sh", "@build", "--task", "demo", "--exec", "unbounded", ok=False)
run("scripts/agent-hook.sh", "claude-delegate", data={"tool_name":"Agent","tool_input":{"description":"more"},
    "permission_mode":"default","session_id":"alpha"}, ok=False)
assert calls() == 0
for host, sid in (("claude","alpha"), ("codex","beta")):
    info = {"session_id": sid, "turn_id":"t1"}
    prompt = dict(info, prompt="private text")
    assert "block" not in hook(host, "UserPromptSubmit", prompt)
    hook(host,"PreToolUse",dict(info,tool_name="TaskCreate"))
    blocked = hook(host, "UserPromptSubmit", dict(info, prompt="secret new idea"))
    assert "block" in blocked and "MERGE" in blocked and "REPLACE" in blocked and "secret new idea" not in blocked
    hook(host,"PreToolUse",dict(info,tool_name="Bash"),ok=False)
    hook(host,"PreToolUse",dict(info,session_id=sid+"-other",tool_name="Bash"))
    if host == "claude":
        launch(ok=False)
    hook(host, "Stop", info)
    hook(host,"PreToolUse",dict(info,tool_name="Bash"),ok=False)
    assert "block" in hook(host, "UserPromptSubmit", prompt)
    assert "merge" in hook(host, "UserPromptSubmit", dict(info, prompt="MERGE: first addition")).lower()
    hook(host,"PreToolUse",dict(info,tool_name="TaskUpdate"))
    assert "block" in hook(host, "UserPromptSubmit", prompt)
    assert "replace" in hook(host, "UserPromptSubmit", dict(info, prompt="REPLACE: other goal")).lower()
    hook(host, "Stop", info)
    assert "block" not in hook(host, "UserPromptSubmit", dict(info, turn_id="t2",prompt="fresh"))
    hook(host, "Stop", dict(info, turn_id="t2"))
assert not any(b"secret new idea" in p.read_bytes() for p in Path(".agents/state").rglob("*") if p.is_file())
for host in ("codex", "claude"):
    long_input = dict(session_id="long-"+host, prompt="private payload " * 600)
    hook(host,"UserPromptSubmit",long_input)
    hook(host,"Stop",dict(session_id="long-"+host))
    assert "duplicate" in hook(host,"UserPromptSubmit",long_input).lower()
assert not any(b"private payload" in p.read_bytes() for p in Path(".agents/state/turns").glob("*.json"))
assert calls()==0
# Reconfirm the scope after replacement.
launch(ok=False)
tier("mode", "orchestrator")
counter = work / "counts"
contract = Path("docs/superpowers/specs/project-tech-stack.json")
d = json.loads(contract.read_text())
d["verification"] = [{"command": shlex.join(["sh", "-c", 'echo verify >> "$1"', "verify", str(counter)]), "purpose":"proof",
                      "source":"test","scope":"fast"}]
contract.write_text(json.dumps(d))
hook("claude","SessionStart",{"session_id":"alpha","source":"startup"})
session_path = Path(".agents/state/sessions/alpha.snapshot")
initial_snapshot = session_path.read_bytes()
# A standalone skip preference cannot disable a managed worker check.
output = launch(env=dict(claude, STUB_WRITE="yes", STUB_NEST="yes", CODEX_SKIP_CLOSEOUT="1"))
assert calls() == 1 and "verbose codex transcript" not in output, output
assert "tokens=107" in tier("report") and "dispatches=1" in tier("report")
assert "agents.enabled=false" in log.read_text()
assert counter.read_text().splitlines() == ["verify"]
hook("claude","Stop",{"session_id":"alpha"})
assert counter.read_text().splitlines() == ["verify"], "double verification"
# Replay Stop from the same initial session, now after an ignored packet decision changed.
session_path.write_bytes(initial_snapshot)
(packet/"user-decision.md").write_text("AC-2 changed")
hook("claude","Stop",{"session_id":"alpha"})
assert len(counter.read_text().splitlines()) == 2, "owner decisions must invalidate worker evidence"
Path("work.txt").write_text("new edit")
hook("claude","Stop",{"session_id":"alpha"})
assert len(counter.read_text().splitlines()) == 3, "new edits must verify"
launch(ok=False)
assert calls()==1
tier("budget","--dispatches","1","--reason","only one worker")
phase("verification","verify")
assert "budget paused" in launch("verify",ok=False)
assert calls()==1
tier("budget","--dispatches","12","--reason","approve more")
launch("verify",env=dict(claude, STUB_RC="7"),ok=False)
launch("verify",ok=False)
assert calls()==2
report = tier("report")
assert "@build" in report and "@verify" in report and "exit=7" in report and "private details" not in report, report
assert "verification=pass" in report and "codex-exec/" in report, report
assert "scope=fast passed_now=1 reused=0 failed=0 errors=0 skipped=0" in report, report
history = packet / "orchestration.json"
original = history.read_bytes()
legacy = json.loads(original)
next(r for r in legacy if r["seat"] == "build").pop("coverage")
history.write_text(json.dumps(legacy))
assert "verification=pass coverage=unknown" in tier("report")
history.write_bytes(original)
assert "--json" in log.read_text() and "reported_tokens=107" in report and "cached=90" in report
assert "usage=unknown" in report and "private details" not in (packet / "orchestration.json").read_text()
tier("budget","--tokens","20000","--reason","guard against gaps")
assert "paused" in tier("report")
tier("budget","--ack-unknown","--reason","owner accepts the single gap")
assert "Budget demo open" in tier("report") and "unknown=1" in tier("report")
run_id = json.loads((packet / "orchestration.json").read_text())[-1]["id"]
# A launcher that still runs, or whose age cannot be read, blocks a retry.
saved = (packet / "orchestration.json").read_text()
runs = json.loads(saved)
runs[-1].update(status="running", pid=os.getpid(), start_time=time.time())
(packet / "orchestration.json").write_text(json.dumps(runs))
assert "still running" in tier("retry", "--run", run_id, "--reason", "too early", ok=False)
fake_ps = work / "bin" / "ps"
fake_ps.write_text("#!/bin/sh\necho garbled\n")
fake_ps.chmod(0o755)
runs[-1].update(start_time=time.time() - 30 * 86400)
(packet / "orchestration.json").write_text(json.dumps(runs))
assert "still running" in tier("retry", "--run", run_id, "--reason", "age unknown", ok=False)
# A ps that fails says nothing about the age, even with output.
fake_ps.write_text("#!/bin/sh\necho 00:20\nexit 1\n")
assert "still running" in tier("retry", "--run", run_id, "--reason", "ps failed", ok=False)
fake_ps.unlink()
(packet / "orchestration.json").write_text(saved)
tier("retry", "--run", run_id, "--reason", "user requested one retry")
(packet / "verify-review.md").write_text("### Attempt 1\nverdict: pass\n")
launch("verify",env=dict(claude, STUB_OMIT="yes"),ok=False)
assert "review=stale" in tier("report")
run_id = json.loads((packet / "orchestration.json").read_text())[-1]["id"]
tier("retry", "--run", run_id, "--reason", "user asked to recover missing review")
launch("verify")
launch("verify",ok=False)
assert calls()==4 and "review=passed" in tier("report")
tier("set","large")
assert "mode: pending" in tier("show")
tier("mode","orchestrator",env=codex)
phase("implementation","build")
launch(env=codex,ok=False)
phase("technical_review","gate")
assert "@gate --task demo --exec" in hook("codex","SessionStart",{"session_id":"beta","source":"resume"})
launch("gate",env=codex)
launch("gate",env=codex,ok=False)
assert calls()==5
assert "block" not in hook("codex","UserPromptSubmit",{"session_id":"beta","turn_id":"third","prompt":"old"})
hook("codex","Interrupt",{"session_id":"beta","turn_id":"third"})
assert "block" not in hook("codex","UserPromptSubmit",{"session_id":"beta","turn_id":"fourth","prompt":"new"})
hook("codex","Stop",{"session_id":"beta","turn_id":"third"})
assert "block" in hook("codex","UserPromptSubmit",{"session_id":"beta","turn_id":"fourth","prompt":"late"})
# Esc in Claude Code sends Interrupt, not Stop; exit sends SessionEnd.
for event in ("Interrupt", "SessionEnd"):
    sid = "esc-" + event
    assert "block" not in hook("claude","UserPromptSubmit",{"session_id":sid,"prompt":"old"})
    hook("claude",event,{"session_id":sid})
    assert "block" not in hook("claude","UserPromptSubmit",{"session_id":sid,"prompt":"new"})
    hook("claude","Stop",{"session_id":sid})
# A conversation killed inside a turn: compaction keeps the turn, a resume ends it.
def turn_marker(host, sid):
    name = host + "-" + hashlib.sha256(sid.encode()).hexdigest() + ".json"
    return Path(".agents/state/turns") / name

def turn_active(host, sid):
    return json.loads(turn_marker(host, sid).read_text()).get("active")
for host in ("claude", "codex"):
    sid = "killed-" + host
    assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"old"})
    hook(host,"SessionStart",{"session_id":sid,"source":"compact"})
    assert turn_active(host, sid)
    hook(host,"SessionStart",{"session_id":sid,"source":"resume"})
    assert not turn_active(host, sid)
    assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"next"})
    hook(host,"Stop",{"session_id":sid})
# Another window of the same conversation still runs its turn: a resume here
# keeps that turn, so the next prompt asks for MERGE or REPLACE. Once that
# window's process has ended (or its pid is reused), a resume ends the turn.
def owner_state(host, sid, owner):
    path = turn_marker(host, sid)
    state = json.loads(path.read_text())
    state["owner"] = owner
    path.write_text(json.dumps(state))
other = subprocess.Popen(["sleep", "60"])
try:
    for host in ("claude", "codex"):
        sid = "two-windows-" + host
        assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"old"})
        owner = {"pid": other.pid, "start": round(time.time())}
        owner_state(host, sid, owner)
        hook(host,"SessionStart",{"session_id":sid,"source":"resume"})
        assert turn_active(host, sid), "a turn another window runs must stay open"
        assert "MERGE" in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"new"})
        for event in ("Interrupt", "SessionEnd", "Stop") if host == "claude" else ("Interrupt", "Stop"):
            hook(host,event,{"session_id":sid})
            assert turn_active(host, sid), event + " in the second window must not end the other window's turn"
        assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"MERGE: new"})
        owner_state(host, sid, dict(owner, start=owner["start"] - 86400))
        hook(host,"SessionStart",{"session_id":sid,"source":"resume"})
        assert not turn_active(host, sid), "a reused pid does not hold the turn"
        assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"next"})
        owner_state(host, sid, owner)
        other.kill()
        other.wait()
        hook(host,"SessionStart",{"session_id":sid,"source":"resume"})
        assert not turn_active(host, sid), "an ended window does not hold the turn"
        hook(host,"Stop",{"session_id":sid})
        other = subprocess.Popen(["sleep", "60"])
finally:
    other.kill()
    other.wait()
# A window killed but not yet reaped (a zombie) no longer runs its turn.
zombie = subprocess.Popen(["sleep", "60"])
try:
    for host in ("claude", "codex"):
        sid = "zombie-window-" + host
        assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"old"})
        owner_state(host, sid, {"pid": zombie.pid, "start": round(time.time())})
        if zombie.returncode is None and host == "claude":
            zombie.kill()
            time.sleep(0.5)
        hook(host,"SessionStart",{"session_id":sid,"source":"resume"})
        assert not turn_active(host, sid), "a killed window that is not reaped yet does not hold the turn"
finally:
    zombie.kill()
    zombie.wait()
# The host is the nearest ancestor of the hook that is not a shell, Python or
# a launcher wrapper (a Claude binary named by its version below a Codex
# terminal is the Claude window); no full chain, no host.
import importlib.util
from argparse import Namespace
from unittest.mock import patch
spec = importlib.util.spec_from_file_location("tier_unit", "scripts/agent-tier.py")
tier_unit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tier_unit)
tier_unit.configure(os.getcwd())
real_getppid = os.getppid
try:
    os.getppid = lambda: 10
    rows = {10: (11, 0, "python3.12", False), 11: (12, 0, "fish", False), 12: (13, 0, "bash", False),
            13: (14, 500, "2.1.347", False), 14: (15, 900, "codex", False), 15: (0, 9000, "launchd", False)}
    assert tier_unit.host_process(rows)["pid"] == 13, tier_unit.host_process(rows)
    del rows[12]
    assert tier_unit.host_process(rows) is None
    assert tier_unit.host_process(None) is None
finally:
    os.getppid = real_getppid
# Control the schedule. Run the generated evaluator in
# separate interpreters. Park a waiter on a pipe after a real failed flock.
# Once the holder releases, let only the later waiter take the lock. A
# second poll proves that it yielded before the older hook is allowed on.
import fcntl
import select
from contextlib import ExitStack
turns = Path(".agents/state/turns")
driver = r"""
import fcntl, os, runpy, stat, sys, time
ready, go = map(int, sys.argv[1:3])
mode, host = sys.argv[3:]
flock = fcntl.flock
polls = 0
def wait():
    os.write(ready, b"W")
    if os.read(go, 1) != b"G":
        raise RuntimeError("controller ended")
def at_entry(frame, event, arg):
    if event == "call" and frame.f_code.co_name == "terminal_event":
        sys.setprofile(None)
        wait()
if mode in ("entry", "entry-lookup"):
    sys.setprofile(at_entry)
def controlled(fd, flags):
    global polls
    if stat.S_ISDIR(os.fstat(fd).st_mode):
        polls += 1
        if mode in ("lookup", "entry-lookup") and polls == 2:
            wait()
        try:
            return flock(fd, flags)
        except BlockingIOError:
            if mode == "hold" and polls == 1:
                wait()
            raise
    return flock(fd, flags)
fcntl.flock = controlled
sleep = time.sleep
def poll(seconds):
    # subprocess also sleeps while reaping ps. Only schedule tier retries.
    if not sys._getframe(1).f_code.co_filename.endswith("agent-tier.py"):
        return sleep(seconds)
    if mode == "yield" and polls:
        wait()
    elif mode == "no-wait" and polls:
        raise AssertionError("waited for a crashed or unrelated hook")
    else:
        sleep(seconds)
time.sleep = poll
sys.argv = ["scripts/agent-tier.py", "context", host]
runpy.run_path(sys.argv[0], run_name="__main__")
"""


def parked(stack, host, event, sid, mode, **fields):
    ready, child_ready = os.pipe()
    child_go, go = os.pipe()
    stack.callback(os.close, ready)
    stack.callback(os.close, go)
    p = subprocess.Popen([sys.executable, "-I", "-S", "-c", driver, str(child_ready), str(child_go), mode, host],
                         pass_fds=(child_ready, child_go), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, env=base, text=True)
    os.close(child_ready)
    os.close(child_go)
    def cleanup():
        if p.poll() is None:
            p.kill()
        p.wait(timeout=3)
    stack.callback(cleanup)
    p.stdin.write(json.dumps(dict(hook_event_name=event, session_id=sid, **fields)))
    p.stdin.close()
    p.stdin = None

    def waiting():
        assert select.select([ready], [], [], 3)[0], (host, sid, event, "no barrier")
        assert os.read(ready, 1) == b"W", (host, sid, event, "overtook or exited", p.communicate(timeout=2))

    def release():
        os.write(go, b"G")

    def result(expected=0):
        out, err = p.communicate(timeout=3)
        assert p.returncode == expected, (event, p.returncode, out, err)
        return out, err
    if mode != "no-wait":
        waiting()
    return p, waiting, release, result


def pause_at_admission(host, event, before_read):
    sid = f"admission-{host}-{event}-{before_read}"
    marker = turn_marker(host, sid)
    marker.write_text(json.dumps(dict(active=True, paused=True, token="old")))
    read = tier_unit.turn_state

    def delayed_read(key):
        # Replace the turn during a pause longer than a ticket lifetime.
        # Subsequent reads see the replacement under the decision lock.
        state.side_effect = read
        if not before_read:
            original = read(key)
        clock.return_value += tier_unit.TURN_WAIT_NS + 1
        marker.write_text(json.dumps(dict(active=True, paused=False, token="new")))
        if before_read:
            return read(key)
        (marker.parent / tier_unit.QUEUE).mkdir()  # force unordered fallback
        return original

    with patch.object(tier_unit, "turn_clock", return_value=tier_unit.turn_clock()) as clock, \
            patch.object(tier_unit, "turn_state", side_effect=delayed_read) as state, \
            patch.object(tier_unit, "warn") as warning:
        tier_unit.context_event(Namespace(host=host), dict(session_id=sid), event)
        # A late arrival gets an ordered decision. An unordered stop
        # that already saw the old token must leave the replacement alone.
        assert warning.called == (not before_read), (sid, warning.call_args)
        assert turn_active(host, sid) == (not before_read), sid


def locked_pair(host, first, tool=False):
    sid = "contended-" + host + first + ("-tool" if tool else "")
    assert "block" not in hook(host, "UserPromptSubmit", {"session_id":sid, "prompt":"old", "turn_id":"t1"})
    # An incomplete append from an earlier crash must neither wedge the
    # whole project nor cause the reader to skip the next live ticket.
    with (turns / ".turn-queue").open("ab") as queue:
        os.fchmod(queue.fileno(), 0o600)
        queue.write(b"\n+123 45")
    events = [("UserPromptSubmit", dict(prompt="second", turn_id="t2")),
              ("Stop", dict(turn_id="t1") if host == "codex" else {})]
    if tool:
        events[1] = ("PreToolUse", dict(tool_name="Read"))
    elif first == "Stop":
        events.reverse()
    with ExitStack() as stack:
        fd = os.open(turns, os.O_RDONLY)
        stack.callback(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX)
        _, _, run_first, first_done = parked(stack, host, first, sid, "hold", **events[0][1])
        _, yielded, run_second, second_done = parked(stack, host, events[1][0], sid, "yield", **events[1][1])
        fcntl.flock(fd, fcntl.LOCK_UN)
        run_second()
        yielded()
        run_first()
        a, err = first_done()
        assert not err, err
        run_second()
        if tool:
            _, err = second_done(expected=1)
            assert "MERGE" in a and "paused for the user" in err, (sid, a, err)
            return
        b, err = second_done()
        assert not err, err
    prompt, stop = (a, b) if first == "UserPromptSubmit" else (b, a)
    paused = first == "UserPromptSubmit"
    assert ("MERGE" in prompt) == paused, (sid, prompt)
    assert (stop.strip() == "paused") == (paused and host == "claude"), (sid, stop)
    assert turn_active(host, sid) != paused, sid
    hook(host, "PreToolUse", {"session_id":sid, "tool_name":"Bash"}, ok=not paused)


for host in ("claude", "codex"):
    locked_pair(host, "UserPromptSubmit", tool=True)
    for first in ("UserPromptSubmit", "Stop"):
        locked_pair(host, first)
    # Hold an idless owning Stop between lookup and commit. Let another
    # session finish (rotating the queue), then try an ordinary prompt
    # and a replacement in the original session, each behind its own Stop.
    for replace in (False, True):
        sid = "during-stop-" + host + str(replace)
        hook(host, "UserPromptSubmit", {"session_id":sid, "prompt":"old"})
        if replace:
            assert "MERGE" in hook(host, "UserPromptSubmit", {"session_id":sid, "prompt":"mid"})
        owner_state(host, sid, {"pid":os.getpid(), "start":round(time.time())})
        fake_ps.write_text("#!/bin/sh\necho '%d 1 00:00 S host'\n" % os.getpid())
        fake_ps.chmod(0o755)
        with ExitStack() as stack:
            stack.callback(fake_ps.unlink)
            _, _, finish_stop, stopped = parked(stack, host, "Stop", sid, "lookup")
            _, _, _, unrelated = parked(stack, host, "UserPromptSubmit", sid+"-other", "no-wait", prompt="go")
            assert unrelated() == ("", "")
            _, _, _, another = parked(stack, host, "UserPromptSubmit", sid+"-third", "no-wait", prompt="go")
            assert another() == ("", "")
            _, _, finish_prompt, prompted = parked(stack, host, "UserPromptSubmit", sid, "yield",
                                                  prompt="REPLACE: new" if replace else "new")
            finish_stop()
            out, err = stopped()
            assert not err and (out.strip() == "paused") == (replace and host == "claude"), (out, err)
            assert not turn_active(host, sid), "an owning Stop must decide before the next prompt"
            finish_prompt()
            out, err = prompted()
            assert not err and "block" not in out and ("additionalContext" in out) == replace, (out, err)
            assert turn_active(host, sid), "a delayed Stop ended the newer turn"
    sid = "crashed-waiter-" + host
    with ExitStack() as stack:
        fd = os.open(turns, os.O_RDONLY)
        stack.callback(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX)
        dead, _, _, _ = parked(stack, host, "UserPromptSubmit", sid, "hold", prompt="never accepted")
        dead.kill()
        dead.wait(timeout=3)
        fcntl.flock(fd, fcntl.LOCK_UN)
        _, _, _, after = parked(stack, host, "UserPromptSubmit", sid, "no-wait", prompt="after crash")
        assert after() == ("", "") and turn_active(host, sid)
        assert not list(turns.glob(".turn-queue*")), "a dead ticket survived the next event"
    # B-2. Park in the lock poll after the original snapshot. Let the
    # ticket expire, replace the paused turn, then let that hook resume.
    assert "block" in hook(host, "UserPromptSubmit", {"session_id":sid, "prompt":"another"})
    with ExitStack() as stack:
        fd = os.open(turns, os.O_RDONLY)
        stack.callback(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX)
        # Park in the poll, after the failed-attempt deadline check. The
        # next successful acquisition must check eligibility again.
        _, _, resume, done = parked(stack, host, "Stop", sid, "yield")
        fcntl.flock(fd, fcntl.LOCK_UN)
        assert "additionalContext" in hook(host, "UserPromptSubmit", {"session_id":sid, "prompt":"REPLACE: new"})
        resume()
        out, err = done()
        assert "without turn ordering" in err and "expired" in err, (sid, err)
        assert (out.strip() == "paused") == (host == "claude"), (sid, out)
        assert turn_active(host, sid), "expired Stop ended REPLACE"
        expired_reply = out.strip()
        assert "block" in hook(host, "UserPromptSubmit", {"session_id":sid, "prompt":"still active"})

    # The same poll, but the queue breaks and neither read finds a token.
    marker = turn_marker(host, sid)
    marker.write_text(json.dumps(dict(active=True, paused=False)))
    with ExitStack() as stack:
        fd = os.open(turns, os.O_RDONLY)
        stack.callback(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX)
        _, _, resume, done = parked(stack, host, "Stop", sid, "yield")
        (turns / ".turn-queue").write_bytes(b"torn")
        fcntl.flock(fd, fcntl.LOCK_UN)
        resume()
        out, err = done()
        assert "without turn ordering" in err and turn_active(host, sid), ("B-2", host, out, err)

    # B-1. Suspend at terminal entry, after registration but before the
    # decision snapshot. Drive both events directly through the evaluator.
    for event in ("Stop", "StopFailure"):
        pause_at_admission(host, event, before_read=True)
        pause_at_admission(host, event, before_read=False)
        sid = "expired-entry-" + host + event
        marker = turn_marker(host, sid)
        assert "block" not in hook(host, "UserPromptSubmit", dict(session_id=sid, prompt="old"))
        assert "block" in hook(host, "UserPromptSubmit", dict(session_id=sid, prompt="more"))
        old = json.loads(marker.read_text())
        with ExitStack() as stack:
            _, _, resume, done = parked(stack, host, event, sid, "entry")
            assert marker.stem in (turns / ".turn-queue").read_text()
            assert "additionalContext" in hook(host, "UserPromptSubmit", dict(session_id=sid, prompt="REPLACE: new"))
            replacement = json.loads(marker.read_text())
            assert replacement["active"] and replacement["token"] != old["token"]
            resume()
            out, err = done()
            assert "without turn ordering" in err and "expired" in err, (sid, err)
            assert out.strip() == (expired_reply if event == "Stop" else ""), (sid, out)
            assert json.loads(marker.read_text()) == replacement, ("B-1", sid, out, err)
            assert "block" in hook(host, "UserPromptSubmit", dict(session_id=sid, prompt="next"))

    # An earlier prompt may publish after Stop joins. Let Stop see the new
    # token at both decision locks. Only an ordered Stop may end that turn.
    for broken in (False, True):
        sid = "earlier-prompt-" + host + str(broken)
        marker = turn_marker(host, sid)
        marker.write_text(json.dumps(dict(active=True, paused=True, token="old")))
        with ExitStack() as stack:
            fd = os.open(turns, os.O_RDONLY)
            stack.callback(os.close, fd)
            fcntl.flock(fd, fcntl.LOCK_EX)
            _, _, accept, prompted = parked(stack, host, "UserPromptSubmit", sid, "hold", prompt="REPLACE: new")
            _, lookup, resume, done = parked(stack, host, "Stop", sid, "entry-lookup")
            fcntl.flock(fd, fcntl.LOCK_UN)
            accept()
            out, err = prompted()
            assert "additionalContext" in out and not err and json.loads(marker.read_text())["token"] != "old"
            owner_state(host, sid, dict(pid=os.getpid(), start=time.time()))
            fake_ps.write_text("#!/bin/sh\necho '%d 1 00:00 S host'\n" % os.getpid())
            fake_ps.chmod(0o755)
            stack.callback(fake_ps.unlink)
            resume()
            lookup()
            if broken:
                for batch in turns.glob(".turn-queue*"):
                    batch.write_bytes(b"torn")
            resume()
            out, err = done()
            assert ("without turn ordering" in err) == broken and turn_active(host, sid) == broken, (sid, out, err)

    # Simulate a writer from an earlier kit that does not join the queue.
    # A lookup that started with a legacy token must not end its successor.
    sid = "legacy-stop-" + host
    name = turns / (host + "-" + hashlib.sha256(sid.encode()).hexdigest() + ".json")
    state = dict(active=True, paused=True, owner={"pid":os.getpid(), "start":round(time.time())})
    name.write_text(json.dumps(state))
    with ExitStack() as stack:
        fake_ps.write_text("#!/bin/sh\necho '%d 1 00:00 S host'\n" % os.getpid())
        fake_ps.chmod(0o755)
        stack.callback(fake_ps.unlink)
        _, _, resume, done = parked(stack, host, "Stop", sid, "lookup")
        state.update(paused=False, token="replacement")
        name.write_text(json.dumps(state))
        resume()
        out, err = done()
        assert not err and (out.strip() == "paused") == (host == "claude"), (out, err)
        assert turn_active(host, sid), "old Stop overwrote a changed token"

    # Even the fallback must fit inside Codex's three-second Interrupt.
    if host != "codex":
        continue
    with ExitStack() as stack:
        fd = os.open(turns, os.O_RDONLY)
        stack.callback(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX)
        _, _, resume, done = parked(stack, host, "Interrupt", sid, "hold")
        resume()
        out, err = done()
        assert not out and "turn state not recorded" in err, err
        assert turn_active(host, sid)

# A broken queue is never an admission rule. Replant before the tool, so
# both hooks have to recover independently through the generated adapters.
import threading
from concurrent.futures import ThreadPoolExecutor

hook("claude", "StopFailure", dict(session_id="drain-prior-batch"))
queue = turns / ".turn-queue"
sentinel = work / "outside-turns"
sentinel.write_bytes(b"keep")
sentinel.chmod(0o600)
fake_ps.write_text("#!/bin/sh\nexit 1\n")
fake_ps.chmod(0o755)
for name in (".turn-queue", ".turn-queue.old"):
    for shape in ("dir", "symlink", "hardlink", "fifo", "0400"):
        bad = turns / name
        sid = name + shape
        for event in ("UserPromptSubmit", "PreToolUse"):
            if shape == "dir":
                bad.mkdir()
                (bad / "keep").write_text(sid + event)
            elif shape == "symlink":
                bad.symlink_to(sentinel)
            elif shape == "hardlink":
                os.link(sentinel, bad)
            elif shape == "fifo":
                os.mkfifo(bad)
            else:
                bad.touch(mode=0o400)
            out = hook("claude", event, dict(session_id=sid, prompt="task", tool_name="Read"))
            assert "block" not in out and turn_active("claude", sid), (sid, event, out)
            assert not os.path.lexists(bad), (sid, event, "queue not healed")
            assert sentinel.read_bytes() == b"keep" and sentinel.stat().st_nlink == 1
            if shape == "dir":
                assert any(p.read_text() == sid + event for p in turns.glob("*/keep")), "lost directory contents"
        # Fresh registration must work on the next event.
        assert not hook("claude", "PreToolUse", dict(session_id=sid, tool_name="Read"))
        assert not hook("claude", "StopFailure", dict(session_id=sid))

# A real write limit on an active turn. The original read checks the
# parent generation and the pause marker even when it cannot register.
limited = """
import resource, runpy, sys
resource.setrlimit(resource.RLIMIT_FSIZE, (int(sys.argv[1]), resource.getrlimit(resource.RLIMIT_FSIZE)[1]))
sys.argv = ["scripts/agent-tier.py", "context", "claude"]
runpy.run_path(sys.argv[0], run_name="__main__")
"""
sid = "limited-tools"
hook("claude", "UserPromptSubmit", dict(session_id=sid, prompt="task"))
tool = dict(hook_event_name="PreToolUse", session_id=sid, tool_name="Read")
cmd = (sys.executable, "-I", "-S", "-c", limited, "0")
assert "without turn ordering" in run(*cmd, env=base, data=tool)
parent = "claude-" + hashlib.sha256(sid.encode()).hexdigest()
changed = dict(base, AGENT_ORCH_PARENT=parent, AGENT_ORCH_GENERATION="changed")
assert "context changed" in run(*cmd, env=changed, data=tool, ok=False)
assert "MERGE" in hook("claude", "UserPromptSubmit", dict(session_id=sid, prompt="mid"))
assert "paused for the user" in run(*cmd, env=base, data=tool, ok=False)
# A short append and only enough space for the original marker.
small = dict(hook_event_name="UserPromptSubmit", session_id="small-marker", prompt="task")
assert "without window tracking" in run(*cmd[:-1], "64", env=base, data=small)
assert turn_active("claude", "small-marker")

# Hold the directory until all three tickets have expired. The tool can
# read while it stays locked. The other two must still get their decisions.
hook("claude", "UserPromptSubmit", dict(session_id="busy-stop", prompt="task"))
with ExitStack() as stack:
    fd = os.open(turns, os.O_RDONLY)
    stack.callback(os.close, fd)
    fcntl.flock(fd, fcntl.LOCK_EX)
    stop, _, release_stop, stopped = parked(stack, "claude", "Stop", "busy-stop", "hold")
    prompt, _, release_prompt, prompted = parked(stack, "claude", "UserPromptSubmit", "busy-prompt", "hold", prompt="go")
    _, _, release_tool, checked = parked(stack, "claude", "PreToolUse", "busy-stop", "hold", tool_name="Read")
    release_stop()
    release_prompt()
    release_tool()
    out, err = checked()
    assert not out and "without turn ordering" in err, (out, err)
    assert stop.poll() is None and prompt.poll() is None, "lock contention lost an event"
    fcntl.flock(fd, fcntl.LOCK_UN)
    out, err = prompted()
    assert not out and "without turn ordering" in err and turn_active("claude", "busy-prompt"), (out, err)
    out, err = stopped()
    assert not out and "without turn ordering" in err and not turn_active("claude", "busy-stop"), (out, err)

# On fallback, Claude Esc and exit keep a turn another live window owns
# (f95b87b had no hook for them), and still end one whose window is gone.
for event in ("Interrupt", "SessionEnd"):
    for alive in (True, False):
        sid = "fallback-%s-%s" % (event, alive)
        hook("claude", "UserPromptSubmit", dict(session_id=sid, prompt="task"))
        name = turns / ("claude-" + hashlib.sha256(sid.encode()).hexdigest() + ".json")
        window1 = subprocess.Popen(["sleep", "30"])
        try:
            if not alive:
                window1.kill()
                window1.wait()
            state = json.loads(name.read_text())
            state["owner"] = dict(pid=window1.pid, start=time.time())
            name.write_text(json.dumps(state))
            for old in (queue, turns / ".turn-queue.old"):
                if os.path.lexists(old):
                    old.unlink()
            queue.mkdir()
            out = hook("claude", event, dict(session_id=sid))
            assert not os.path.isdir(queue), "queue not healed"
            assert turn_active("claude", sid) == alive, (event, alive, out)
        finally:
            window1.kill()
            window1.wait()

# Failure between the two locks must still end the original turn, unless a
# new token appeared while the earlier Stop was looking up its window.
for replaced in (False, True):
    sid = "broken-lookup-" + str(replaced)
    name = turns / ("claude-" + hashlib.sha256(sid.encode()).hexdigest() + ".json")
    state = dict(active=True, paused=False, token="first", owner=dict(pid=os.getpid(), start=time.time()))
    name.write_text(json.dumps(state))
    with ExitStack() as stack:
        _, _, resume, done = parked(stack, "claude", "Stop", sid, "lookup")
        queue.write_bytes(b"torn")
        if replaced:
            name.write_text(json.dumps(dict(state, token="second")))
        resume()
        out, err = done()
        assert "without turn ordering" in err and (out.strip() == "paused") == replaced, (out, err)
        assert turn_active("claude", sid) == replaced

# A live PID is insufficient. Reject even one nanosecond beyond the
# allowed lifetime, without waiting for wall time or PID reuse.
now = tier_unit.turn_clock()
with queue.open("w+b") as f, patch.object(tier_unit, "turn_clock", return_value=now):
    os.fchmod(f.fileno(), 0o600)
    for extra in (1, 0):
        f.write(b"\n+%d %d %s\n" % (os.getpid(), now + tier_unit.TURN_WAIT_NS + extra, parent.encode()))
    f.flush()
    assert list(tier_unit.pending_turns(f.fileno(), f.tell())) == [parent.encode()], "invalid ticket deadline"
queue.unlink()

# Short tool batches reuse an inode. A damaged slot or fd must fall back
# even after successful registration, and a subsequent Stop drains the file.
args = Namespace(host="claude")
tool.update(session_id="busy-prompt")
def check_read():
    tier_unit.context_event(args, tool, "PreToolUse")
check_read()
before = queue.stat()
check_read()
assert os.path.samestat(before, queue.stat()) and queue.stat().st_size > before.st_size
for fault in (dict(return_value=b"damaged"), dict(side_effect=OSError("bad fd"))):
    with patch.object(os, "pread", **fault), patch.object(tier_unit, "warn") as warning:
        check_read()
        assert warning.called, "damaged ticket trusted"
tier_unit.context_event(args, tool, "Stop")
assert not queue.exists() and not turn_active("claude", "busy-prompt")

# B-3. Another live window owns the turn. On fallback only Stop and
# StopFailure with proof of identity skip the window check.
for broken in (False, True):
    for event in ("Interrupt", "SessionEnd", "Stop", "StopFailure"):
        sid = "window-" + event + str(broken)
        marker = turn_marker(args.host, sid)
        marker.write_text(json.dumps(dict(active=True, paused=False, token="original",
                                          owner=dict(pid=os.getpid(), start=time.time()))))
        if broken:
            queue.mkdir()
        rows = {os.getpid(): (1, 0, "window", False), os.getppid(): (1, 0, "other", False)}
        with patch.object(tier_unit, "process_table", return_value=rows), patch.object(tier_unit, "warn") as warning:
            tier_unit.context_event(args, dict(session_id=sid), event)
            assert warning.called == broken, (sid, warning.call_args)
        kept = not broken or event in ("Interrupt", "SessionEnd")
        assert turn_active(args.host, sid) == kept, sid
        assert ("block" in hook(args.host, "UserPromptSubmit", dict(session_id=sid, prompt="next"))) == kept

for event in ("Stop", "StopFailure"):
    sid = "fallback-proof-" + event
    marker = turn_marker(args.host, sid)
    for token, turn in ((None, ""), ("", ""), (42, ""), (None, "same")):
        marker.write_text(json.dumps(dict(active=True, paused=False, token=token, turn="same")))
        queue.mkdir()
        with patch.object(tier_unit, "warn") as warning:
            tier_unit.context_event(args, dict(session_id=sid, turn_id=turn), event)
            assert "without turn ordering" in warning.call_args[0][0]
        assert turn_active(args.host, sid) == (not turn), ("B-3", event, token, turn)

    # An unreadable preliminary marker must not break an ordered decision.
    for broken in (False, True):
        state = dict(active=True, paused=False, token="current")
        marker.write_text(json.dumps(state))
        if broken:
            queue.mkdir()
        reads = [OSError("unavailable"), state, state]
        with patch.object(tier_unit, "turn_state", side_effect=reads), patch.object(tier_unit, "warn") as warning:
            tier_unit.context_event(args, dict(session_id=sid), event)
            assert warning.called == broken, (event, warning.call_args)
        assert turn_active(args.host, sid) == broken, (event, broken)

# Rendezvous after all 100 appends. Use the generated evaluator in threads
# to avoid starting 100 interpreters or relying on their startup timings.
hook("claude", "UserPromptSubmit", dict(session_id="wide", prompt="task"))
tool.update(session_id="wide")
barrier = threading.Barrier(100, timeout=5)
write = os.write
registered = set()
def simultaneous(fd, data):
    n = write(fd, data)
    # A provisional append can race rotation and retry. Rendezvous once.
    if data.startswith(b"\n+") and threading.get_ident() not in registered:
        registered.add(threading.get_ident())
        barrier.wait()
    return n
with patch.object(os, "write", simultaneous), ThreadPoolExecutor(max_workers=100) as pool:
    futures = [pool.submit(check_read) for _ in range(100)]
    for call in futures:
        call.result(timeout=5)
assert len(registered) == 100 and turn_active("claude", "wide")

# A hung ps must be killed and reaped. Also simulate a child still stuck
# after SIGKILL to detect an unbounded wait (including Popen.__exit__).
pidfile = work / "hung-pid"
fake_ps.write_text('#!/bin/sh\necho $$ > "$PIDFILE"\nexec sleep 12\n')
fake_ps.chmod(0o755)
try:
    with patch.dict(os.environ, PATH=base["PATH"], PIDFILE=str(pidfile)):
        start = time.monotonic()
        assert tier_unit.process_table() is None
        elapsed = time.monotonic() - start
        assert elapsed < 1.5, ("ps exceeded cap", elapsed)
        try:
            os.kill(int(pidfile.read_text()), 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError("hung ps survived")
finally:
    fake_ps.unlink()
with patch.object(subprocess, "Popen") as popen:
    child = popen.return_value
    child.returncode = None
    child.communicate.side_effect = subprocess.TimeoutExpired("ps", 1)
    child.wait.side_effect = subprocess.TimeoutExpired("ps", 0.1)
    assert tier_unit.process_table() is None
    child.kill.assert_called_once_with()
    child.wait.assert_called_once_with(timeout=0.1)

# A launcher that ended but is not reaped yet (a zombie) is not running, so
# Stop runs its checks.
zombie_launcher = subprocess.Popen(["sleep", "60"])
started = time.time() - 1
try:
    time.sleep(1)
    assert tier_unit.launcher_alive({"pid": zombie_launcher.pid, "start_time": started}) is True
    zombie_launcher.kill()
    time.sleep(0.5)
    assert tier_unit.launcher_alive({"pid": zombie_launcher.pid, "start_time": started}) is False, \
        "a launcher that ended but is not reaped is not running"
finally:
    zombie_launcher.wait()
# A Stop that looked up processes before a REPLACE or MERGE was accepted
# belongs to the turn before it: the new turn keeps running.
import shutil
real_ps = shutil.which("ps", path=os.environ["PATH"])
fake_ps.write_text("#!/bin/sh\n[ -z \"$SLOW_PS\" ] || sleep 1.5\nexec '%s' \"$@\"\n" % real_ps)
fake_ps.chmod(0o755)
try:
    for host in ("claude", "codex"):
        for word in ("REPLACE", "MERGE"):
            sid = "stale-stop-%s-%s" % (host, word)
            assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"old"})
            assert "MERGE" in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"new"})
            stop = threading.Thread(target=hook, args=(host, "Stop", {"session_id": sid}),
                                    kwargs={"env": dict(base, SLOW_PS="1")})
            stop.start()
            time.sleep(0.5)
            assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":word + ": new scope"})
            stop.join()
            assert turn_active(host, sid), "a Stop older than the accepted " + word + " must not end the new turn"
            hook(host,"Stop",{"session_id":sid})
            assert not turn_active(host, sid), "the new turn's own Stop ends it"
        # A prompt that arrives during a turn asks MERGE or REPLACE even when
        # the turn's Stop comes while the prompt still looks up processes.
        sid = "slow-prompt-" + host
        assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"first"})
        answers = {}
        prompt = threading.Thread(target=lambda: answers.update(out=hook(
            host, "UserPromptSubmit", {"session_id": sid, "prompt": "second"}, env=dict(base, SLOW_PS="1"))))
        prompt.start()
        time.sleep(0.5)
        hook(host,"Stop",{"session_id":sid})
        prompt.join()
        assert "MERGE" in answers["out"], "a prompt sent during a turn must ask MERGE or REPLACE: " + answers["out"]
        assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"MERGE: second"})
        hook(host,"Stop",{"session_id":sid})
        # A resume elsewhere looks up processes slowly; a prompt sent during the
        # turn, then the turn's Stop: the prompt is decided as it arrives, so
        # it asks whatever order the lookups finish in.
        for trial in range(2):
            sid = "three-events-%s-%d" % (host, trial)
            assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"first"})
            answers = {}
            resume = threading.Thread(target=hook, args=(host, "SessionStart", {"session_id": sid, "source": "resume"}),
                                      kwargs={"env": dict(base, SLOW_PS="1")})
            resume.start()
            time.sleep(0.3)
            prompt = threading.Thread(target=lambda: answers.update(out=hook(
                host, "UserPromptSubmit", {"session_id": sid, "prompt": "second"})))
            prompt.start()
            time.sleep(0.05)
            hook(host,"Stop",{"session_id":sid})
            prompt.join()
            resume.join()
            assert "MERGE" in answers["out"], "a prompt sent during a turn must ask, whatever the lookups do: " + answers["out"]
finally:
    fake_ps.unlink()
# The prompt that starts a turn records the window (host process) running it.
for host in ("claude", "codex"):
    sid = "owner-recorded-" + host
    assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"old"})
    name = host + "-" + hashlib.sha256(sid.encode()).hexdigest() + ".json"
    owner = json.loads((Path(".agents/state/turns") / name).read_text()).get("owner")
    assert isinstance(owner, dict) and type(owner.get("pid")) is int and type(owner.get("start")) is int, owner
    hook(host,"Stop",{"session_id":sid})
    assert not turn_active(host, sid), "the window's own Stop ends its turn"
# When ps fails or prints bytes that are not text, no prompt is blocked by the
# lookup, a resume keeps the turn (the next prompt asks, as before windows
# were recorded) and Stop still ends it.
other = subprocess.Popen(["sleep", "60"])
try:
    for script in (b"#!/bin/sh\nexit 1\n", b"#!/bin/sh\nprintf '1 0 01:00 \\377\\376\\n'\n"):
        fake_ps.write_bytes(script)
        fake_ps.chmod(0o755)
        for host in ("claude", "codex"):
            for live_other in (False, True):
                sid = "ps-unknown-%s-%s-%d" % (host, live_other, len(script))
                assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"old"})
                if live_other:
                    owner_state(host, sid, {"pid": other.pid, "start": round(time.time())})
                hook(host,"SessionStart",{"session_id":sid,"source":"resume"})
                assert turn_active(host, sid), "an unknown window keeps the turn on resume"
                for event in ("Interrupt", "SessionEnd") if host == "claude" else ("Interrupt",):
                    hook(host,event,{"session_id":sid})
                    assert turn_active(host, sid), event + " keeps a turn whose window is unknown"
                assert "MERGE" in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"new"})
                assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"MERGE: new"})
                hook(host,"Stop",{"session_id":sid})
                assert not turn_active(host, sid), "Stop ends the turn when ps cannot tell"
finally:
    fake_ps.unlink()
    other.kill()
    other.wait()
# An owner record of the wrong types (a boolean start, a float pid equal to
# this window's) is an unknown owner: a resume keeps the turn.
other = subprocess.Popen(["sleep", "60"])
try:
    me = tier_unit.host_process(tier_unit.process_table())
    assert me, "the test's own host process"
    for host in ("claude", "codex"):
        for owner in ({"pid": other.pid, "start": True}, {"pid": float(me["pid"])},
                      {"pid": me["pid"], "start": float("nan")}):
            sid = "bad-owner-%s-%s" % (host, hashlib.sha256(repr(owner).encode()).hexdigest()[:8])
            assert "block" not in hook(host,"UserPromptSubmit",{"session_id":sid,"prompt":"old"})
            owner_state(host, sid, owner)
            hook(host,"SessionStart",{"session_id":sid,"source":"resume"})
            assert turn_active(host, sid), "a malformed owner is unknown: the resume keeps the turn " + repr(owner)
            hook(host,"Stop",{"session_id":sid})
        sid = "huge-owner-" + host
        hook(host, "UserPromptSubmit", {"session_id":sid, "prompt":"old"})
        owner_state(host, sid, {"pid": other.pid, "start": 10**309})
        assert "turn state not recorded" not in hook(host, "Stop", {"session_id":sid})
        assert not turn_active(host, sid), "a huge owner timestamp must not break Stop"
        damaged = Path(".agents/state/turns") / (host + "-" + hashlib.sha256(sid.encode()).hexdigest() + ".json")
        damaged.write_text(json.dumps(dict(recent={"bad":True}, owner=[None], token={})))
        assert "block" not in hook(host, "UserPromptSubmit", {"session_id":sid, "prompt":"x"*4096})
        assert turn_active(host, sid)
    # A Codex event with the turn's id comes from the window running it: it
    # ends the turn without a process lookup (here ps fails); another turn's
    # id leaves it alone.
    ps_log = work / "ps-calls"
    fake_ps.write_bytes(b'#!/bin/sh\necho ps >> "$PS_LOG"\nexit 1\n')
    ps_env = dict(base, PS_LOG=str(ps_log))
    fake_ps.chmod(0o755)
    for event in ("Interrupt", "Stop"):
        sid = "codex-own-turn-" + event
        assert "block" not in hook("codex","UserPromptSubmit",{"session_id":sid,"prompt":"old","turn_id":"t1"}, env=ps_env)
        assert ps_log.read_text() == "ps\n", "the prompt must reach the process probe"
        ps_log.write_text("")
        owner_state("codex", sid, {"pid": other.pid, "start": round(time.time())})
        hook("codex",event,{"session_id":sid,"turn_id":"t0"}, env=ps_env)
        assert turn_active("codex", sid), event + " of another turn leaves this one alone"
        assert not ps_log.read_text(), event + " with a stale turn id called ps"
        hook("codex",event,{"session_id":sid,"turn_id":"t1"}, env=ps_env)
        assert not ps_log.read_text(), event + " with a matching turn id called ps"
        assert not turn_active("codex", sid), event + " with the turn's id ends it, even when ps fails"
finally:
    if fake_ps.exists():
        fake_ps.unlink()
    other.kill()
    other.wait()
# Codex may export CODEX_THREAD_ID to its hooks: the resume still ends the turn.
assert "block" not in hook("codex","UserPromptSubmit",{"session_id":"killed-env","prompt":"old"})
hook("codex","SessionStart",{"session_id":"killed-env","source":"resume"}, env=dict(base, CODEX_THREAD_ID="killed-env"))
assert not turn_active("codex", "killed-env")
hook("codex","Stop",{"session_id":"killed-env"})
# A damaged turn record never blocks Stop, Interrupt, SessionEnd, StopFailure or
# SessionStart (a blocked Stop repeats), and each says so; prompts and tool
# calls still wait until the record is fixed.
for host in ("claude", "codex"):
    damaged = Path(".agents/state/turns") / (host + "-" + hashlib.sha256(b"damaged").hexdigest() + ".json")
    damaged.write_text("{")
    for event in ("Stop", "Interrupt") + (("SessionEnd", "StopFailure") if host == "claude" else ()):
        assert "turn state not recorded" in hook(host, event, {"session_id": "damaged"})
    assert "turn state not recorded" in hook(host, "SessionStart", {"session_id": "damaged", "source": "resume"})
    hook(host, "PreToolUse", {"session_id": "damaged", "tool_name": "Bash"}, ok=False)
    hook(host, "UserPromptSubmit", {"session_id": "damaged", "prompt": "go"}, ok=False)
    damaged.unlink()
phase("cross_review","audit",owner="claude")
launch("audit",env=codex,ok=False)
phase("verification","verify",status="awaiting_user")
launch("verify",env=codex,ok=False)
assert calls()==5
# Exercise a real launcher boundary for each coordinator. The old worker
# can return a successful answer, but must not trigger verification or retry.
for host, env, decision in (("codex", codex, "GỘP"), ("claude", claude, "NẠP CHỒNG")):
    task = "steer-" + host
    folder = packet.parent / task
    marker = "CODEX_THREAD_ID" if host == "codex" else "CLAUDE_CODE_SESSION_ID"
    current = dict(env, **{marker:task})
    info = dict(hook_event_name="UserPromptSubmit", session_id=task)
    hook(host, "UserPromptSubmit", dict(info, prompt="old request"))
    tier("set", "medium", task=task, env=current)
    phase("implementation", "build", folder=folder)
    tier("mode", "orchestrator", task=task, env=current)
    before = calls()
    checks_before = counter.read_bytes()
    steering = dict(current, STUB_HOST=host, STUB_STEER=json.dumps(dict(info, prompt="more")),
                    STUB_CHOICE=json.dumps(dict(info, prompt=decision+": updated request")))
    launch(task=task, env=steering, ok=False)
    result, = json.loads((folder / "orchestration.json").read_text())
    assert result["status"] == "blocked" and result["exit"] == 0, result
    assert "context=changed" in tier("report", task=task, env=current)
    assert counter.read_bytes() == checks_before
    launch(task=task, env=current, ok=False)
    assert calls() == before+1
# Stop evidence from a worker. Each case runs a fresh packet and session.
flag = work / "failing"
d["verification"] = [{"command": shlex.join(["sh", "-c", 'echo verify >> "$1"; test ! -e "$2"', "verify",
                                             str(counter), str(flag)]), "purpose": "proof", "source": "test", "scope": "fast"}]
contract.write_text(json.dumps(d))
real_state = work / "state-real"
real_state.mkdir()
(work / "state-link").symlink_to(real_state)
def worker(task, **extra):
    current = dict(claude, CLAUDE_CODE_SESSION_ID=task, **extra)
    stop_env = dict(base, **extra)
    hook("claude", "SessionStart", {"session_id": task, "source": "startup"}, env=stop_env)
    tier("set", "medium", task=task, env=current)
    phase("implementation", "build", folder=packet.parent / task)
    tier("mode", "orchestrator", task=task, env=current)
    count = len(counter.read_text().splitlines())
    subprocess.run([".codex/codex-mode.sh", "@build", "--task", task, "--exec"], input="", capture_output=True,
                   text=True, timeout=35, env=dict(current, STUB_WRITE="yes"))
    assert len(counter.read_text().splitlines()) == count + 1, "the worker verifies its change"
    return stop_env, count + 1
# A failed worker check is not reused: the next Stop checks the tree again,
# also from a mark the previous release wrote for a failed report.
flag.touch()
stop_env, count = worker("failed-check", AGENT_STATE_DIR=str(real_state))
flag.unlink()
run_id = json.loads((packet.parent / "failed-check" / "orchestration.json").read_text())[-1]
digest = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
report = real_state / ("seat-%s-verify.json" % run_id["id"])
assert json.loads(report.read_text())["status"] == "fail"
assert not (real_state / "sessions" / "failed-check.snapshot.worker").exists(), "a failed check leaves no reuse mark"
(real_state / "sessions" / "failed-check.snapshot.worker").write_text(" ".join([
    run_id["id"], digest(report), digest(real_state / "sessions" / ("run-%s.snapshot" % run_id["id"])),
    run_id["coordinator"], "failed-check", run_id.get("generation", "")]) + "\n")
hook("claude", "Stop", {"session_id": "failed-check"}, env=stop_env)
assert len(counter.read_text().splitlines()) == count + 1, "a failed worker check must be checked again"
# The guard prints a physical report path; a linked state dir still matches it.
stop_env, count = worker("linked-state", AGENT_STATE_DIR=str(work / "state-link"))
hook("claude", "Stop", {"session_id": "linked-state"}, env=stop_env)
assert len(counter.read_text().splitlines()) == count, "a passing worker check under a linked state dir is reused"
# While this conversation's seat runs, Stop does not verify a tree in motion.
history = packet.parent / "linked-state" / "orchestration.json"
done = history.read_text()
runs = json.loads(done)
runs.append(dict(runs[-1], id="f" * 24, status="running", pid=os.getpid()))
history.write_text(json.dumps(runs))
Path("work.txt").write_text("edit in flight")
assert "still running" in hook("claude", "Stop", {"session_id": "linked-state"}, env=stop_env)
assert len(counter.read_text().splitlines()) == count
history.write_text(done)
hook("claude", "Stop", {"session_id": "linked-state"}, env=stop_env)
assert len(counter.read_text().splitlines()) == count + 1, "after the seat ends, Stop checks the tree"
# A live pid that started after the run record is a reused pid: Stop verifies.
history.write_text(json.dumps(runs[:-1] + [dict(runs[-1], start_time=time.time() - 30 * 86400)]))
Path("work.txt").write_text("edit beside a stale run")
out = hook("claude", "Stop", {"session_id": "linked-state"}, env=stop_env)
assert "still running" not in out and len(counter.read_text().splitlines()) == count + 2, out
history.write_text(done)
print("orchestration: ok")
PY
