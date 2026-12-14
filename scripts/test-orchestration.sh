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
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys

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


def hook(host, event, data, ok=True):
    filename = ".claude/settings.json" if host == "claude" else ".codex/hooks.json"
    groups = json.loads(Path(filename).read_text())["hooks"][event]
    group = next(g for g in groups if g.get("matcher") == ".*") if event == "PreToolUse" else groups[0]
    cmd = group["hooks"][0]["command"]
    env = dict(base, CLAUDE_PROJECT_DIR=os.getcwd())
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
print("orchestration: ok")
PY
