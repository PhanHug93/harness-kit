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
if [[ "$1" == sandbox ]]; then
  # codex sandbox [option]... -- command: one command under the policy in
  # force, with no model. The launcher asks it what a seat's shell receives.
  printf 'sandbox\n' >>"$LOG.sandbox"
  if [[ "${STUB_SANDBOX:-}" == missing ]]; then
    echo "error: unrecognized subcommand 'sandbox'" >&2
    exit 2
  fi
  shift
  exec python3 -I -S "$(dirname "$0")/seat-shell.py" --sandbox "$@"
fi
[[ "$1" == exec && "$CODEX_HARNESS_SESSION" == 1 ]]
printf '%s\n' "$*" | tr '\n' ' ' >>"$LOG"
codex_args=("$@")
# One command in the shell Codex would give this seat (seat-shell.py).
seat_shell() { SEAT_CMD="$1" python3 -I -S "$(dirname "$0")/seat-shell.py" "${codex_args[@]}"; }
printf '\n' >>"$LOG"
if [[ "${STUB_NEST:-}" == yes ]]; then
  if .codex/codex-mode.sh @build --task demo --exec; then exit 24; fi
  # Probe while this process is alive, independently of inherited worker markers.
  if env -u CODEX_HARNESS_SESSION -u AGENT_ORCH_PARENT -u STUB_NEST \
      .codex/codex-mode.sh @build --task demo --exec; then exit 25; fi
  if scripts/agent-guard.sh tier close --task demo; then exit 26; fi
  if scripts/agent-seats.sh use claude --task demo --reason conflict; then exit 27; fi
fi
if [[ -n "${STUB_ADVANCE:-}" ]]; then
  # The seat checks its seat, hands its packet on as AGENTS.md tells it to
  # and notes the phase it then sees. With STUB_OTHER it also tries to move
  # a packet it was not started for. These commands run in the shell Codex
  # would give the seat, not with the variables this stand-in inherits.
  {
    if [[ -n "${STUB_OTHER:-}" ]]; then
      # First of all: a seat without its identity must not move it even then.
      seat_shell "scripts/agent-guard.sh tier advance --task $STUB_OTHER 2>&1; echo other-first-rc=\$?"
    fi
    seat_shell 'python3 -I -S -c "import os; print(\"identity=\" + \",\".join(n for n in (\"AGENT_ORCH_PARENT\", \"AGENT_ORCH_GENERATION\", \"AGENT_ORCH_RUN\", \"AGENT_ORCH_TASK\", \"CODEX_HARNESS_SESSION\", \"KIT_PROBE_KEEP\", \"KIT_DUMMY\", \"KIT_LOCAL\") if n in os.environ))"'
    seat_shell "scripts/agent-seats.sh check build --host codex --task $STUB_ADVANCE >/dev/null 2>&1; echo check-rc=\$?"
    seat_shell "scripts/agent-guard.sh tier advance --task $STUB_ADVANCE 2>&1" || echo "advance-rc=$?"
    if [[ -n "${STUB_OTHER:-}" ]]; then
      seat_shell "scripts/agent-guard.sh tier advance --task $STUB_OTHER 2>&1; echo other-rc=\$?"
    fi
  } >"$LOG.handoff"
  python3 -I -S -c 'import json, sys; print("phase-seen=" + str(json.load(open(sys.argv[1]))["phase"]))' \
    ".agents/tasks/$STUB_ADVANCE/state.json" >>"$LOG.handoff"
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
# The shell Codex gives a seat: the launcher's variables after Codex's own
# filter. Codex 0.178.0 builds them in this order (codex-rs/protocol/src/
# shell_environment.rs, populate_env): inherit, default excludes, exclude,
# set, include_only, then CODEX_THREAD_ID. A variable the launcher exports
# does not pass inherit = "core", and one it sets does not pass an
# include_only that leaves its name out. The policy comes from the user's
# config ($CODEX_HOME/config.toml), then from the project's
# .codex/config.toml when the user's config trusts the project and only
# then, then from the -c options: a later layer replaces a list and adds to
# `set`. A file Codex reads and cannot load ends the command. In a project
# marked untrusted, `codex exec` refuses every command of the seat (its
# approval cannot be asked for); `codex sandbox` still answers.
# scripts/test-host-codex.sh checks the same cases against the installed
# Codex. Two uses:
#   seat-shell.py <codex exec arguments>            SEAT_CMD in a seat's shell
#   seat-shell.py --sandbox [option]... -- command  what `codex sandbox` runs
# STUB_SANDBOX=pinned stands for a policy the user cannot override with -c.
cat >"$work/bin/seat-shell.py" <<'SEAT'
import fnmatch
import json
import os
import re
import subprocess
import sys

CORE = ("PATH", "SHELL", "TMPDIR", "TEMP", "TMP", "HOME", "LANG", "LC_ALL", "LC_CTYPE", "LOGNAME", "USER")


class ConfigError(Exception):
    pass


def value_of(raw):
    try:
        if raw.startswith("{"):
            return {key: json.loads(item) for key, item in re.findall(r'(\w+)\s*=\s*("(?:[^"\\]|\\.)*")', raw)}
        return json.loads(re.sub(r",\s*\]", "]", re.sub(r"'([^']*)'", r'"\1"', raw)))
    except ValueError:
        raise ConfigError("TOML parse error")


def layer(path):
    """The policy keys one config file sets, and the trust it records for projects."""
    if not os.path.isfile(path):
        return {}, {}
    text = re.sub(r"(?m)^\s*#.*\n", "", open(path, encoding="utf-8").read())
    keys, trust = {}, {}
    table = re.search(r"(?ms)^\[shell_environment_policy\]\n(.*?)(?=^\[|\Z)", text)
    if table:
        body = re.sub(r"\[[^\]]*\]", lambda found: " ".join(found.group(0).split()), table.group(1))
        for key, raw in re.findall(r"(?m)^(\w+)\s*=\s*(.+?)\s*$", body):
            keys[key] = value_of(raw)
    for key in ("include_only", "exclude"):
        if key in keys and not isinstance(keys[key], list):
            raise ConfigError("%s: invalid type, expected a sequence" % path)
    for name, body in re.findall(r'(?ms)^\[projects\.("(?:[^"\\]|\\.)*")\]\n(.*?)(?=^\[|\Z)', text):
        level = re.search(r'(?m)^trust_level\s*=\s*"(\w+)"', body)
        trust[os.path.realpath(json.loads(name))] = level.group(1) if level else ""
    return keys, trust


def policy_in_force(options):
    policy = {"inherit": "all", "ignore_default_excludes": False, "exclude": [], "set": {}, "include_only": []}
    home = os.environ.get("CODEX_HOME") or os.path.join(os.environ.get("HOME", ""), ".codex")
    user, trust = layer(os.path.join(home, "config.toml"))
    layers, level = [user], trust.get(os.path.realpath(os.getcwd()), "")
    if level == "trusted":
        layers.append(layer(".codex/config.toml")[0])
    for keys in layers:
        for key, value in keys.items():
            if key == "set":
                policy["set"].update(value)
            else:
                policy[key] = value
    pinned = os.environ.get("STUB_SANDBOX") == "pinned"
    for flag, value in zip(options, options[1:]):
        key, sep, raw = value.partition("=")
        if flag == "-c" and sep and key.startswith("shell_environment_policy."):
            key = key[len("shell_environment_policy."):]
            if key.startswith("set."):
                policy["set"][key[4:]] = json.loads(raw)
            elif not (pinned and key == "include_only"):
                policy[key] = json.loads(raw)
    return policy, level


def matches(name, patterns):
    return any(fnmatch.fnmatchcase(name.upper(), pattern.upper()) for pattern in patterns)


def shell_env(policy):
    if policy["inherit"] == "all":
        env = dict(os.environ)
    elif policy["inherit"] == "core":
        env = {key: value for key, value in os.environ.items() if key.upper() in CORE}
    else:
        env = {}
    if not policy["ignore_default_excludes"]:
        env = {key: value for key, value in env.items() if not matches(key, ("*KEY*", "*SECRET*", "*TOKEN*"))}
    env = {key: value for key, value in env.items() if not matches(key, policy["exclude"])}
    env.update(policy["set"])
    if policy["include_only"]:
        env = {key: value for key, value in env.items() if matches(key, policy["include_only"])}
    return env


args = sys.argv[1:]
try:
    if args[:1] == ["--sandbox"]:
        split = args.index("--")
        env = shell_env(policy_in_force(args[1:split])[0])
        env.update(CODEX_SANDBOX="seatbelt", CODEX_SANDBOX_NETWORK_DISABLED="1")
        command = args[split + 1:]
    else:
        policy, level = policy_in_force(args)
        if level == "untrusted":
            sys.exit("exec_command failed: CreateProcess Rejected(approval request failed)")
        env = shell_env(policy)
        env["CODEX_THREAD_ID"] = "seat-thread"
        command = ["bash", "-c", os.environ["SEAT_CMD"]]
except ConfigError as error:
    sys.exit("Error: %s" % error)
sys.exit(subprocess.run(command, env=env).returncode)
SEAT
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
base.update(HOME=str(work), LOG=str(log), PATH=str(work / "bin") + ":" + base["PATH"],
            CODEX_HOME=str(work / "codex-home"))
# The user's own Codex config. It trusts this project, so Codex applies the
# project's .codex/config.toml; the trust cases further down change that.
user_config = work / "codex-home" / "config.toml"
user_config.parent.mkdir()
TRUST = "[projects.%s]\ntrust_level = %%s\n" % json.dumps(os.getcwd())
TRUSTED = TRUST % '"trusted"'
user_config.write_text(TRUSTED)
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
# A notice Claude Code sends by itself when a background command ends arrives
# as a prompt, also in the middle of a turn. It is not the user's input: it
# never pauses the conversation, and it is never held back.
notice = ("<task-notification>\n<task-id>b1x2</task-id>\n<tool-use-id>toolu_01</tool-use-id>\n"
          "<output-file>/tmp/b1x2.output</output-file>\n<status>completed</status>\n"
          "<summary>Background command \"npm test\" completed (exit code 0)</summary>\n</task-notification>")
info = {"session_id": "notice"}
assert "block" not in hook("claude", "UserPromptSubmit", dict(info, prompt="start the device test"))
assert hook("claude", "UserPromptSubmit", dict(info, prompt=notice)).strip() == ""
assert hook("claude", "UserPromptSubmit", dict(info, prompt=notice + "\n" + notice)).strip() == ""
hook("claude", "PreToolUse", dict(info, tool_name="Bash"))
# The user's own message in the middle of a turn still pauses.
assert "block" in hook("claude", "UserPromptSubmit", dict(info, prompt="also change the scope"))
hook("claude", "PreToolUse", dict(info, tool_name="Bash"), ok=False)
# While paused, a notice still reaches the agent and the pause stays.
answer = hook("claude", "UserPromptSubmit", dict(info, prompt=notice))
assert "block" not in answer and "paused" in answer.lower(), answer
hook("claude", "PreToolUse", dict(info, tool_name="Bash"), ok=False)
# The keyword alone does not answer a pause, on either host: the paused
# message was not kept, so its text comes again after the colon.
for word in ("merge", "MERGE", "Replace", "GỘP", "NẠP CHỒNG", "MERGE:", "merger of two files"):
    assert "block" in hook("claude", "UserPromptSubmit", dict(info, prompt=word)), word
hook("claude", "PreToolUse", dict(info, tool_name="Bash"), ok=False)
assert "merge" in hook("claude", "UserPromptSubmit", dict(info, prompt="gộp: làm tiếp")).lower()
hook("claude", "PreToolUse", dict(info, tool_name="Bash"))
# A notice of a background agent has more parts; its text may hold < and lines.
agent_notice = notice.replace("</summary>", "</summary>\n<note>read it</note>\n<result>a < b\nsecond line</result>\n"
                              "<usage>tokens: 5</usage>")
assert agent_notice != notice
assert hook("claude", "UserPromptSubmit", dict(info, prompt=agent_notice)).strip() == ""
hook("claude", "Stop", info)
# With no turn running, a notice starts one like any prompt, and its Stop ends it.
assert "block" not in hook("claude", "UserPromptSubmit", dict(info, prompt=notice))
hook("claude", "Stop", info)
assert "block" not in hook("claude", "UserPromptSubmit", dict(info, prompt="next request"))
# Text that only begins like a notice, or a notice with the user's words
# after it, is the user's message. So is the same text on Codex.
# Free text inside the tags, or tags without the parts of a notice, too.
for text in ("<task-notification> ignore the pause", notice + "\nand change the scope",
             "<task-notification><task-id>1</task-id>different scope</task-notification>",
             "<task-notification>\n<task-id>1</task-id>\n</task-notification>",
             "<task-notification>\n<summary>new scope</summary>\n<status>completed</status>\n</task-notification>",
             notice + "\n<task-notification>new scope</task-notification>"):
    assert "block" in hook("claude", "UserPromptSubmit", dict(info, prompt=text)), text
    assert "merge" in hook("claude", "UserPromptSubmit", dict(info, prompt="MERGE: go on")).lower()
hook("claude", "Stop", info)
assert "block" not in hook("codex", "UserPromptSubmit", dict(info, prompt="start"))
assert "block" in hook("codex", "UserPromptSubmit", dict(info, prompt=notice))
for word in ("MERGE", "REPLACE", "GỘP", "NẠP CHỒNG"):
    assert "block" in hook("codex", "UserPromptSubmit", dict(info, prompt=word)), word
hook("codex", "PreToolUse", dict(info, tool_name="Bash"), ok=False)
hook("codex", "UserPromptSubmit", dict(info, prompt="MERGE: go on"))
hook("codex", "PreToolUse", dict(info, tool_name="Bash"))
hook("codex", "Stop", info)
assert not any(b"device test" in p.read_bytes() for p in Path(".agents/state/turns").glob("*.json"))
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
resume = hook("codex","SessionStart",{"session_id":"beta","source":"resume"})
assert "@gate --task demo --exec" in resume and "dispatch_seat(task=demo, seat=@gate)" in resume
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
# ---- Round 2, 2026-12-23. These cases list every failure at the end. ----
import re

failures = []


def case(label, ok, detail=""):
    if not ok:
        failures.append("%s: %s" % (label, detail))


def raw(*cmd, env=claude, data=None):
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=35,
                       input=json.dumps(data) if data is not None else "")
    return r.returncode, r.stdout + r.stderr


def raw_hook(host, event, data):
    filename = ".claude/settings.json" if host == "claude" else ".codex/hooks.json"
    groups = json.loads(Path(filename).read_text())["hooks"][event]
    group = next(g for g in groups if g.get("matcher") == ".*") if event == "PreToolUse" else groups[0]
    return raw("sh", "-c", group["hooks"][0]["command"], env=dict(base, CLAUDE_PROJECT_DIR=os.getcwd()),
               data=dict(data, hook_event_name=event))


def turn_of(host, session):
    name = host + "-" + hashlib.sha256(session.encode()).hexdigest() + ".json"
    return json.loads((Path(".agents/state/turns") / name).read_text())


# A notice is told from the user's prompt by its shape and by its prompt id.
# Claude Code 2.1.357 gives a notice the id of a prompt of the user it has
# already sent; a message the user types has an id of its own.
ids = {"A": "80b2c97a-1dbb-4cd0-a96c-ccc5720de7ce", "B": "295ff9ad-0b3d-43e0-bc47-41131ae386ce",
       "C": "5e0b6a0e-74a5-4f43-9a0c-0c4f3a8a2b11", "D": "c1d2e3f4-0000-4000-8000-123456789abc"}
empty_notice = "<task-notification><task-id></task-id><status></status><summary></summary></task-notification>"
blank_notice = "<task-notification>\n<task-id> </task-id>\n<status>\n</status>\n<summary>\t</summary>\n</task-notification>"
id_only = "<task-notification>\n<task-id>b1x2</task-id>\n</task-notification>"
matrix = []


def payload(session, text, name=None, host="claude"):
    data = dict(session_id=session, cwd=os.getcwd(), transcript_path=str(work / (session + ".jsonl")),
                permission_mode="default", prompt=text)
    if name:
        data["turn_id" if host == "codex" else "prompt_id"] = ids[name]
    return data


def notice_row(label, host, start, incoming, kind, text, pauses):
    session = "id-%d" % len(matrix)
    rc, out = raw_hook(host, "UserPromptSubmit", payload(session, "start the device test", start, host))
    case(label + " (first prompt)", rc == 0 and '"block"' not in out, out)
    before = turn_of(host, session)
    rc, out = raw_hook(host, "UserPromptSubmit", payload(session, text, incoming, host))
    after = turn_of(host, session)
    tool_rc, _ = raw_hook(host, "PreToolUse", dict(payload(session, "", incoming, host), tool_name="Bash"))
    decision = "block" if '"block"' in out else "silent" if not out.strip() else "context"
    matrix.append((host, start or "-", incoming or "-", kind, decision, bool(after.get("paused")), tool_rc))
    if pauses:
        case(label, decision == "block" and after.get("paused") is True and tool_rc == 2, matrix[-1])
    else:
        case(label, decision == "silent" and not after.get("paused") and tool_rc == 0, matrix[-1])
        # A notice is not a prompt: the scope, the generation and the turn stay.
        case(label + " (turn unchanged)",
             all(before.get(k) == after.get(k) for k in ("scope", "generation", "token", "active")), (before, after))


notice_row("a notice with the id of this turn", "claude", "A", "A", "notice", notice, False)
notice_row("a notice with an id this conversation never sent", "claude", "A", "B", "notice", notice, True)
notice_row("tags with a task id only", "claude", "A", "A", "task-id only", id_only, True)
notice_row("a notice with empty parts", "claude", "A", "A", "empty parts", empty_notice, True)
notice_row("a notice with blank parts", "claude", "A", "A", "blank parts", blank_notice, True)
notice_row("a notice followed by the user's words", "claude", "A", "A", "notice + text",
           notice + "\nand change the scope", True)
notice_row("two notices", "claude", "A", "A", "two notices", notice + "\n" + notice, False)
notice_row("a background agent's notice", "claude", "A", "A", "agent notice", agent_notice, False)
notice_row("a plain prompt with the id of this turn", "claude", "A", "A", "plain prompt", "also change the scope", True)
notice_row("the same notice on Codex", "codex", "A", "A", "notice", notice, True)
# With an id missing on either side only the shape is left to go by.
notice_row("a notice without an id", "claude", "A", None, "notice", notice, False)
notice_row("a notice in a turn that has no id", "claude", None, "B", "notice", notice, False)
notice_row("a notice and a turn without ids", "claude", None, None, "notice", notice, False)
notice_row("empty parts without ids", "claude", None, None, "empty parts", empty_notice, True)
# A part a notice needs, given twice, is not a notice: also when one of the
# two holds text.
status_twice = notice.replace("<status>completed</status>", "<status> </status>\n<status>completed</status>")
task_twice = notice.replace("<task-id>b1x2</task-id>", "<task-id>b1x2</task-id>\n<task-id>b1x3</task-id>")
assert notice not in (status_twice, task_twice)
notice_row("a notice with a blank status and a second one", "claude", "A", "A", "status twice", status_twice, True)
notice_row("a status given twice, without ids", "claude", None, None, "status twice", status_twice, True)
notice_row("a notice with two task ids", "claude", "A", "A", "task-id twice", task_twice, True)

session = "id-paused"
send = lambda text, name=None: raw_hook("claude", "UserPromptSubmit", payload(session, text, name))
tool_rc = lambda: raw_hook("claude", "PreToolUse", dict(payload(session, ""), tool_name="Bash"))[0]
paused = lambda: turn_of("claude", session).get("paused") is True
send("start the device test", "A")
rc, out = send("also change the scope", "B")
case("the user's message during a turn pauses", '"block"' in out and paused() and tool_rc() == 2, out)
for name in ("A", "B"):
    # B is the id of the message that was held back: the host sent it too.
    rc, out = send(notice, name)
    case("a notice with the id of prompt %s during a pause does not answer it" % name,
         '"block"' not in out and "paused" in out.lower() and paused() and tool_rc() == 2, out)
rc, out = send(notice, "A")
case("a notice during a pause does not answer it",
     '"block"' not in out and "paused" in out.lower() and paused() and tool_rc() == 2, out)
for word in ("MERGE", "REPLACE", "GỘP", "NẠP CHỒNG"):
    rc, out = send(word, "C")
    case(word + " alone does not answer a pause", '"block"' in out and paused() and tool_rc() == 2, out)
before = turn_of("claude", session)
rc, out = send("MERGE: also run the lint", "C")
after = turn_of("claude", session)
case("MERGE: with text answers the pause", "merge" in out.lower() and not paused() and tool_rc() == 0
     and after.get("generation") != before.get("generation") and after.get("scope") == before.get("scope"),
     (out, before, after))
# Notices that carry the id of any prompt this conversation accepted pass.
for label, name in (("the first prompt", "A"), ("the MERGE answer", "C")):
    rc, out = send(notice, name)
    case("after MERGE, a notice with the id of " + label, not out.strip() and not paused() and tool_rc() == 0, out)
rc, out = send(notice, "D")
case("after MERGE, a notice with an unknown id pauses", '"block"' in out and paused() and tool_rc() == 2, out)
before = turn_of("claude", session)
rc, out = send("REPLACE: write the report only", "D")
after = turn_of("claude", session)
case("REPLACE: with text answers the pause and starts a scope", "replace" in out.lower() and not paused()
     and tool_rc() == 0 and after.get("scope") == after.get("generation") != before.get("generation"),
     (out, before, after))
# A background command of an earlier turn may end during a later one.
session = "id-late"
send("start the device test", "A")
raw_hook("claude", "Stop", payload(session, ""))
send("the next request", "B")
for label, name in (("the earlier turn", "A"), ("the running turn", "B")):
    rc, out = send(notice, name)
    case("a late notice with the id of " + label, not out.strip() and not paused() and tool_rc() == 0, out)
rc, out = send(notice, "D")
case("a late notice with an unknown id pauses", '"block"' in out and paused(), out)
# An old turn record without ids, as the release before wrote it.
session = "id-old-record"
send("start the device test")
record = Path(".agents/state/turns") / ("claude-" + hashlib.sha256(session.encode()).hexdigest() + ".json")
case("a turn without ids keeps none", "prompts" not in json.loads(record.read_text()), record.read_text())
rc, out = send(notice, "B")
case("a record without ids goes by the shape", not out.strip() and not paused(), out)
leaked = [str(path) for path in Path(".agents/state").rglob("*") if path.is_file() and any(
    text in path.read_bytes() for text in (b"device test", b"npm test", b"change the scope", b"report only"))]
case("no prompt text is kept on disk", not leaked, leaked)
for row in matrix:
    print("notice-matrix: host=%s starting_prompt_id=%s incoming_prompt_id=%s payload_type=%s "
          "decision=%s paused=%s pretool_exit=%s" % row)


# ---- A packet is handed on when its seat's turn ends complete, not before. ----
def tool(*args, env):
    return raw("python3", "-I", "-S", "scripts/agent-tier.py", *args, env=env)


def advance(task, env, *args):
    return raw("scripts/agent-guard.sh", "tier", "advance", "--task", task, *args, env=env)


def orch(task):
    """A medium packet in orchestrator mode at implementation, with a coordinator of its own."""
    env = dict(claude, CLAUDE_CODE_SESSION_ID=task)
    tier("set", "medium", task=task, env=env)
    tier("mode", "orchestrator", task=task, env=env)
    tier("advance", task=task, env=env)
    return env, packet.parent / task


def start(task, seat, env, pid=None):
    occupant = json.loads((packet.parent / task / "seats.json").read_text())["seats"][seat]
    rc, out = tool("turn-start", "--task", task, "--seat", seat, "--model", occupant["model"],
                   "--effort", occupant["effort"], "--pid", str(pid or os.getpid()), env=env)
    parts = out.split()
    # What the launcher gives the seat it starts.
    seat_env = dict(base, CODEX_HARNESS_SESSION="1", AGENT_WORKSPACE_CONTEXT=envelope, AGENT_HOST_SESSION_ID="alpha")
    if rc == 0:
        seat_env.update(AGENT_ORCH_PARENT=parts[1], AGENT_ORCH_GENERATION=parts[2] if len(parts) > 2 else "",
                        AGENT_ORCH_RUN=parts[0], AGENT_ORCH_TASK=task)
    return rc, (parts[0] if rc == 0 else out), seat_env


def retry(task, run_id, env, reason):
    rc, out = raw("scripts/agent-guard.sh", "tier", "retry", "--task", task, "--run", run_id, "--reason", reason, env=env)
    case("the user's retry for %s is recorded" % task, rc == 0, out)


def finish(task, run_id, env, exit=0, verification="pass", pid=None):
    if not re.fullmatch("[a-f0-9]{24}", run_id):
        return 1, "no run was started: " + run_id
    answer = packet.parent / task / "codex-exec" / (run_id + ".md")
    answer.parent.mkdir(exist_ok=True)
    answer.write_text("done\n")
    # The usage line a Codex run ends with.
    used = {"type": "turn.completed", "usage": {"input_tokens": 100, "cached_input_tokens": 90, "output_tokens": 7}}
    return raw("python3", "-I", "-S", "scripts/agent-tier.py", "turn-end", "--task", task, "--pid", str(pid or os.getpid()),
               "--run", run_id, "--exit", str(exit), "--verification", verification, env=env, data=used)


state_of = lambda folder: json.loads((folder / "state.json").read_text())
moves_of = lambda folder: [(e.get("from"), e.get("to")) for e in
                           json.loads((folder / "tier.json").read_text())["history"] if e.get("event") == "advance"]
runs_of = lambda folder: json.loads((folder / "orchestration.json").read_text())
files_of = lambda folder: ((folder / "state.json").read_text(), (folder / "tier.json").read_text())
handoffs = []


def handoff_row(mode, worker, phase, asked, rc, folder, next_seat=None, env=None, ended="-"):
    """One line of the table printed at the end: rc is the exit of tier
    advance, ended the exit of the turn-end that followed it."""
    allowed = "-"
    if next_seat:
        allowed = start(folder.name, next_seat, env)[0] == 0
    state = state_of(folder)
    handoffs.append((mode, worker, phase, asked, rc, ended, state.get("phase"), state.get("owner"), allowed))
    return allowed


env, folder = orch("handoff")
rc, run_id, seat_env = start("handoff", "build", env)
case("turn-start for @build", rc == 0, run_id)
frozen = files_of(folder)
for label, who in (("the coordinator", env), ("a terminal", base),
                   ("another conversation", dict(claude, CLAUDE_CODE_SESSION_ID="someone-else"))):
    rc, out = advance("handoff", who)
    case(label + " cannot move a packet whose seat is running",
         rc != 0 and "running" in out and frozen == files_of(folder), out)
    handoff_row("orchestrator", "running", "implementation", "verification by " + label, rc, folder)
rc, out = raw("scripts/agent-guard.sh", "tier", "mode", "standalone", "--task", "handoff", env=env)
case("no mode change while a seat runs", rc != 0 and frozen == files_of(folder), out)
rc, out = raw("scripts/agent-guard.sh", "tier", "close", "--task", "handoff", "--reason", "user: stop", env=env)
case("no close while a seat runs", rc != 0 and frozen == files_of(folder), out)
# The seat that runs hands off with the same command. Nothing moves until
# its turn has ended complete.
rc, out = advance("handoff", seat_env)
case("the running seat asks for its handoff",
     rc == 0 and "when this turn ends" in out and frozen == files_of(folder), out)
handoff_row("orchestrator", "running", "implementation", "verification by the seat", rc, folder)
rc, out = finish("handoff", run_id, env)
ended, state = rc, state_of(folder)
case("a complete turn hands the packet on",
     rc == 0 and "Phase: implementation -> verification" in out and moves_of(folder)[-1] == ("implementation", "verification")
     and (state["phase"], state["seat"], state["status"]) == ("verification", "@verify", "open"), (out, state))
entry = json.loads((folder / "tier.json").read_text())["history"][-1]
case("the move names the seat that asked for it", (entry.get("printed_by"), entry.get("host")) == ("@build", "codex"), entry)
rc, verify_id, verify_env = start("handoff", "verify", env)
case("the next seat starts after a complete handoff", rc == 0, verify_id)
handoffs.append(("orchestrator", "complete", "implementation", "verification by the seat", 0, ended,
                 state["phase"], state["owner"], rc == 0))
# The same through the launcher. The fake Codex runs the seat's commands in
# the shell Codex would give them (bin/seat-shell.py): for the seat's own
# packet, and for a packet of the same coordinator that no seat is running
# for. The project's filter is the generated one, one written before the
# kit's newer names, a user's own, a pattern, or none.
IDENTITY = "identity=AGENT_ORCH_PARENT,AGENT_ORCH_GENERATION,AGENT_ORCH_RUN,AGENT_ORCH_TASK,CODEX_HARNESS_SESSION"
OVERRIDE = "shell_environment_policy.include_only="
config_path = Path(".codex/config.toml")
generated_config = config_path.read_text()
seat_rows = []


def files_of(folder):
    return {path.name: path.read_bytes() for path in sorted(folder.iterdir()) if path.is_file()}


def with_filter(lines):
    """The generated config with other lines in place of its include_only."""
    at = generated_config.index("include_only = [")
    return generated_config[:at] + lines + generated_config[generated_config.index("\n", at) + 1:]


sandbox_log = Path(str(log) + ".sandbox")
last = {}


def launched_seat(task, config=None, seat=True, user=None, extra_env=None):
    """One @build turn through the launcher; `last` keeps what the case may check besides."""
    launcher_env, folder = orch(task)
    other = packet.parent / (task + "-other")
    for step in (("set", "medium"), ("mode", "orchestrator"), ("advance",)):
        tier(*step, task=other.name, env=launcher_env)
    before = files_of(other)
    handoff = Path(str(log) + ".handoff")
    if handoff.exists():
        handoff.unlink()
    extra = dict(STUB_ADVANCE=task, STUB_OTHER=other.name) if seat else {}
    extra.update(extra_env or {})
    wanted = generated_config if config is None else config, TRUSTED if user is None else user
    config_path.write_text(wanted[0])
    user_config.write_text(wanted[1])
    if sandbox_log.exists():
        sandbox_log.unlink()
    calls, own_before = log.read_text() if log.exists() else "", files_of(folder)
    try:
        # The seat's commands run several kit scripts: allow for a busy machine.
        done = subprocess.run([".codex/codex-mode.sh", "@build", "--task", task, "--exec"], capture_output=True,
                              text=True, timeout=150, input="", env=dict(launcher_env, STUB_WRITE="yes", **extra))
        rc, out = done.returncode, done.stdout + done.stderr
        last.update(configs_kept=(config_path.read_text(), user_config.read_text()) == wanted,
                    asked=len(sandbox_log.read_text().split()) if sandbox_log.exists() else 0,
                    started=(log.read_text() if log.exists() else "") != calls,
                    own_kept=files_of(folder) == own_before)
    finally:
        config_path.write_text(generated_config)
        user_config.write_text(TRUSTED)
    seen = handoff.read_text() if handoff.exists() else "(the seat wrote nothing)"
    return rc, out, seen, log.read_text().splitlines()[-1], folder, files_of(other) == before


def seat_cases(label, rc, out, seen, folder, untouched, identity=IDENTITY):
    lines = seen.splitlines()
    case(label + ": the seat's shell keeps the turn's identity after Codex's filter", identity in lines, seen)
    case(label + ": the seat passes its own seat check", "check-rc=0" in lines, seen)
    case(label + ": the seat's handoff waits for the end of its turn",
         "Handoff recorded" in seen and "phase-seen=implementation" in lines, seen)
    case(label + ": the seat cannot move a packet it was not started for, as its first command or its last",
         "other-first-rc=1" in lines and "other-rc=1" in lines and untouched, seen)
    case(label + ": the launcher's turn-end hands the packet on",
         rc == 0 and "Phase: implementation -> verification" in out and state_of(folder)["phase"] == "verification",
         (rc, out[-600:]))
    seat_rows.append((label, next((line for line in lines if line.startswith("identity=")), "identity=?")[9:] or "-",
                      next((line[9:] for line in lines if line.startswith("check-rc=")), "?"),
                      1 if "advance-rc=" in seen else 0,
                      next((line[9:] for line in lines if line.startswith("other-rc=")), "?"),
                      state_of(folder)["phase"], not untouched))


rc, out, seen, sent, launched, untouched = launched_seat("launched")
seat_cases("generated filter", rc, out, seen, launched, untouched)
case("the launcher gives its seat the run, the task and the seat mark",
     'shell_environment_policy.set.AGENT_ORCH_TASK="launched"' in sent
     and re.search(r'shell_environment_policy\.set\.AGENT_ORCH_RUN="[a-f0-9]{24}"', sent)
     and 'shell_environment_policy.set.CODEX_HARNESS_SESSION="1"' in sent, sent[-700:])
case("the generated filter needs no override", OVERRIDE not in sent, sent[-700:])
handoffs.append(("orchestrator (launcher)", "complete", "implementation", "verification by the seat",
                 1 if "advance-rc=" in seen else 0, rc, state_of(launched)["phase"], state_of(launched)["owner"], "-"))
OLD_FILTER = ('"PATH", "HOME", "PWD", "SHELL", "TMPDIR", "CODEX_HARNESS_SESSION", "AGENT_HOST_SESSION_ID", '
              '"AGENT_WORKSPACE_CONTEXT"')
for label, lines, overridden, kept in (
        ("filter-before-this-version", "include_only = [%s]\n" % OLD_FILTER, True, False),
        ("user-filter", 'include_only = [\n  %s,\n  # the user\'s own entry\n  \'KIT_PROBE_KEEP\',\n]\n'
                        'set = { KIT_PROBE_KEEP = "kept" }\n' % OLD_FILTER, True, True),
        ("pattern-filter", 'include_only = ["PATH", "HOME", "PWD", "SHELL", "TMPDIR", "agent_*", "CODEX_*"]\n',
         False, False),
        ("no-filter", "", False, False)):
    rc, out, seen, sent, seat_folder, untouched = launched_seat(label, with_filter(lines))
    seat_cases(label, rc, out, seen, seat_folder, untouched, IDENTITY + (",KIT_PROBE_KEEP" if kept else ""))
    case(label + ": the launcher widens the filter only when it would drop the seat's identity",
         (OVERRIDE in sent) == overridden, sent[-900:])
    if kept:
        case(label + ": the user's own entry stays in the widened filter",
             re.search(r'shell_environment_policy\.include_only=\[[^\]]*"KIT_PROBE_KEEP"', sent), sent[-900:])
# A filter the launcher cannot read: the seat is not started, and no run is
# left behind as running.
bad_env, bad = orch("unreadable-filter")
config_path.write_text(with_filter('include_only = ["PATH",\n'))
try:
    rc, out = raw(".codex/codex-mode.sh", "@build", "--task", "unreadable-filter", "--exec",
                  env=dict(bad_env, STUB_WRITE="yes"))
finally:
    config_path.write_text(generated_config)
left = json.loads((bad / "orchestration.json").read_text()) if (bad / "orchestration.json").exists() else []
case("a trusted project config that Codex cannot load stops the seat before it starts",
     rc != 0 and "the seat is not started" in out and not any(run.get("status") == "running" for run in left)
     and state_of(bad)["phase"] == "implementation", (rc, out[-500:], left))
# Which file Codex takes the policy from depends on the project's trust: the
# stand-in applies the project's config only when the user's config trusts
# the project (see bin/seat-shell.py). The launcher does not read either
# file: it asks `codex sandbox` which variables a shell receives, and adds
# the identity to exactly that. KIT_DUMMY and KIT_LOCAL are made-up
# variables that show whose filter ran: one the filter in force lets
# through must arrive, one it drops must not come back.
MINIMAL = ["PATH", "HOME", "PWD", "SHELL", "TMPDIR"]
KIT_FILTER = generated_config[generated_config.index("include_only = ["):].split("\n", 1)[0]


def user_policy(names):
    return ('[shell_environment_policy]\ninherit = "core"\ninclude_only = %s\n'
            'set = { KIT_DUMMY = "dummy", KIT_LOCAL = "local" }\n' % json.dumps(names))


for index, (label, user, config, kept, widened) in enumerate((
        ("no trust record, no user filter", "", None, "", False),
        ("no trust record, the user's short filter", user_policy(MINIMAL), None, "", True),
        ("no trust record, the two filters differ", user_policy(MINIMAL + ["KIT_DUMMY"]),
         with_filter(KIT_FILTER[:-1] + ', "KIT_LOCAL"]\n'), ",KIT_DUMMY", True),
        ("no trust record, project filter before this version", user_policy(MINIMAL + ["KIT_DUMMY"]),
         with_filter("include_only = [%s, \"KIT_LOCAL\"]\n" % OLD_FILTER), ",KIT_DUMMY", True),
        ("no trust record, the user's pattern", user_policy(MINIMAL + ["KIT_D*"]), None, ",KIT_DUMMY", True),
        ("no trust record, a project config that cannot be loaded", "", with_filter('include_only = ["PATH",\n'), "",
         False),
        ("trusted, an empty list", None, with_filter("include_only = []\n"), "", False),
        ("trusted, the user's filter differs", TRUSTED + user_policy(MINIMAL + ["KIT_DUMMY"]), None, "", False))):
    rc, out, seen, sent, seat_folder, untouched = launched_seat("trust-%d" % index, config, user=user)
    seat_cases(label, rc, out, seen, seat_folder, untouched, IDENTITY + kept)
    case(label + ": the launcher widens the filter in force only when it drops the seat's identity",
         (OVERRIDE in sent) == widened, sent[-900:])
    case(label + ": the launcher measures once, and once more after it widens the filter",
         last["asked"] == (2 if widened else 1), last)
    case(label + ": no made-up variable the filter in force drops is named in the widened filter",
         "KIT_LOCAL" not in sent.split(OVERRIDE, 1)[-1].split("]", 1)[0] if widened else True, sent[-900:])
    case(label + ": the user's and the project's Codex config are unchanged", last["configs_kept"], last)
# Marked untrusted: the launcher does its part (the user's policy is the one
# in force, so it widens that), and Codex then refuses every command of the
# seat. The turn ends blocked: nothing is handed on and no packet moves.
rc, out, seen, sent, seat_folder, untouched = launched_seat(
    "trust-untrusted", user=TRUST % '"untrusted"' + user_policy(MINIMAL + ["KIT_DUMMY"]))
left = json.loads((seat_folder / "orchestration.json").read_text())
case("marked untrusted: Codex refuses the seat's commands, the turn ends blocked and no packet moves",
     rc != 0 and "identity=" not in seen and untouched and state_of(seat_folder)["phase"] == "implementation"
     and [run["status"] for run in left] == ["blocked"], (rc, out[-500:], seen, left))
case("marked untrusted: the launcher still widens the user's filter, and leaves both config files alone",
     OVERRIDE in sent and last["asked"] == 2 and last["configs_kept"]
     and "KIT_LOCAL" not in sent.split(OVERRIDE, 1)[-1].split("]", 1)[0], (sent[-900:], last))
seat_rows.append(("marked untrusted", "- (commands refused by Codex)", "-", "-", "-",
                  state_of(seat_folder)["phase"] + " (blocked)", not untouched))
# What the launcher cannot confirm, it does not start: a policy Codex cannot
# load, a Codex that cannot say what a shell receives, and a filter that
# stays as it is whatever the launcher passes. No run is recorded and the
# packet is the same bytes as before.
for index, (label, user, config, extra_env) in enumerate((
        ("a user policy that Codex cannot load", '[shell_environment_policy]\ninclude_only = "PATH"\n', None, {}),
        ("a Codex without the sandbox command", user_policy(MINIMAL), None, {"STUB_SANDBOX": "missing"}),
        ("a filter that cannot be widened", user_policy(MINIMAL), None, {"STUB_SANDBOX": "pinned"}))):
    rc, out, seen, sent, seat_folder, untouched = launched_seat("unsure-%d" % index, config, user=user,
                                                                extra_env=extra_env)
    case(label + " stops the seat before its turn",
         rc != 0 and "the seat is not started" in out and not last["started"] and last["own_kept"] and untouched
         and last["configs_kept"], (rc, out[-500:], last))
    seat_rows.append((label, "-", "-", "-", "-", state_of(seat_folder)["phase"] + " (not started)", not untouched))
# A review that ran and says no is a handoff too: back to @build, round 1.
(folder / "verify-review.md").write_text("### Attempt 1\nverdict: changes_required\n")
asked, out = advance("handoff", verify_env, "--to", "implementation")
case("a reviewer asks to send the work back", asked == 0 and state_of(folder)["phase"] == "verification", out)
rc, out = finish("handoff", verify_id, env, verification="not_run")
state = state_of(folder)
case("a complete review with a negative verdict hands the packet back",
     rc == 0 and state["phase"] == "implementation" and state.get("revision_rounds") == 1, (out, state))
handoffs.append(("orchestrator", "complete, review negative", "verification", "implementation by the seat", asked, rc,
                 state["phase"], state["owner"], "-"))

# A turn that ends blocked hands nothing on, also when the seat asked.
env, folder = orch("failed-build")
rc, run_id, seat_env = start("failed-build", "build", env)
asked, _ = advance("failed-build", seat_env)
rc, out = finish("failed-build", run_id, env, exit=1, verification="fail")
state = state_of(folder)
case("a blocked turn does not hand the packet on",
     rc != 0 and "not applied" in out and runs_of(folder)[-1]["status"] == "blocked"
     and moves_of(folder) == [("analysis", "implementation")]
     and (state["phase"], state["seat"], state["owner"], state["status"], state.get("revision_rounds", 0))
     == ("implementation", "@build", "codex", "open", 0), (out, state))
allowed = handoff_row("orchestrator", "blocked", "implementation", "verification by the seat", asked, folder, "verify", env,
                      ended=rc)
case("no next seat after a blocked build", allowed is False, handoffs[-1])
frozen = files_of(folder)
rc, out = advance("failed-build", env)
case("the coordinator does not move on from a blocked build by itself",
     rc != 0 and "blocked" in out and frozen == files_of(folder), out)
handoff_row("orchestrator", "blocked", "implementation", "verification by the coordinator", rc, folder)
rc, out, _ = start("failed-build", "build", env)
case("a blocked build is not started again without the user", rc != 0 and "retry" in out.lower(), out)
retry("failed-build", run_id, env, "user: try once more")
rc, run_id, seat_env = start("failed-build", "build", env)
case("the user's retry starts the seat again", rc == 0, run_id)
asked, _ = advance("failed-build", seat_env)
rc, out = finish("failed-build", run_id, env)
case("the retried build hands the packet on", rc == 0 and state_of(folder)["phase"] == "verification", out)
handoff_row("orchestrator", "complete after the user's retry", "implementation", "verification by the seat", asked, folder,
            ended=rc)

# The user's words move a packet past a blocked run, and are recorded.
env, folder = orch("moved-on")
rc, run_id, seat_env = start("moved-on", "build", env)
finish("moved-on", run_id, env, exit=1, verification="fail")
rc, out = advance("moved-on", env, "--reason", "user: the failure is unrelated")
entry = json.loads((folder / "tier.json").read_text())["history"][-1]
case("the user's reason moves a packet past a blocked run",
     rc == 0 and state_of(folder)["phase"] == "verification" and entry.get("reason") == "user: the failure is unrelated", out)
handoff_row("orchestrator", "blocked", "implementation", "verification with the user's reason", rc, folder)

# A run whose launcher died holds the packet until the user decides.
env, folder = orch("interrupted")
gone = subprocess.Popen(["true"])
gone.wait()
rc, run_id, seat_env = start("interrupted", "build", env, pid=gone.pid)
frozen = files_of(folder)
rc, out = advance("interrupted", env)
case("a run whose launcher died still holds the packet", rc != 0 and "running" in out and frozen == files_of(folder), out)
retry("interrupted", run_id, env, "user: the window was closed")
case("the retry names the run interrupted", runs_of(folder)[-1]["status"] == "interrupted", runs_of(folder)[-1])
frozen = files_of(folder)
rc, out = advance("interrupted", env)
case("an interrupted run is not a handoff", rc != 0 and "interrupted" in out and frozen == files_of(folder), out)
handoff_row("orchestrator", "interrupted", "implementation", "verification by the coordinator", rc, folder)
rc, out = advance("interrupted", env, "--to", "resolution", "--reason", "user: decide what to do")
case("the user can take an interrupted packet to resolution", rc == 0 and state_of(folder)["phase"] == "resolution", out)
handoff_row("orchestrator", "interrupted", "implementation", "resolution with the user's reason", rc, folder)

# A seat that ended complete and asked for nothing: the coordinator moves the packet.
env, folder = orch("coordinator-moves")
rc, run_id, seat_env = start("coordinator-moves", "build", env)
rc, out = finish("coordinator-moves", run_id, env)
case("a complete turn without a request leaves the phase", rc == 0 and state_of(folder)["phase"] == "implementation", out)
rc, out = advance("coordinator-moves", env)
case("the coordinator moves the packet after a complete turn", rc == 0 and state_of(folder)["phase"] == "verification", out)
handoff_row("orchestrator", "complete", "implementation", "verification by the coordinator", rc, folder)

# In standalone mode the seats hand off by themselves, whatever an old run says.
env, folder = orch("standalone-after")
rc, run_id, seat_env = start("standalone-after", "build", env)
finish("standalone-after", run_id, env, exit=1, verification="fail")
rc, out = raw("scripts/agent-guard.sh", "tier", "mode", "standalone", "--task", "standalone-after", env=env)
case("a packet with a blocked run can go back to standalone", rc == 0, out)
rc, out = advance("standalone-after", base)
case("a standalone packet moves whatever its old runs say", rc == 0 and state_of(folder)["phase"] == "verification", out)
handoff_row("standalone", "blocked (old run)", "implementation", "verification by a terminal", rc, folder)

# turn-start and advance at the same moment: one of them wins, never both.
for n in range(4):
    task = "race-%d" % n
    env, folder = orch(task)
    occupant = json.loads((folder / "seats.json").read_text())["seats"]["build"]
    pair = [subprocess.Popen(cmd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            for cmd in (["python3", "-I", "-S", "scripts/agent-tier.py", "turn-start", "--task", task, "--seat", "build",
                         "--model", occupant["model"], "--effort", occupant["effort"], "--pid", str(os.getpid())],
                        ["scripts/agent-guard.sh", "tier", "advance", "--task", task])]
    for proc in pair:
        proc.wait(timeout=35)
    running = (folder / "orchestration.json").exists() and any(r["status"] == "running" for r in runs_of(folder))
    case("turn-start and advance never both win", not (running and state_of(folder)["phase"] != "implementation"),
         (task, running, state_of(folder)["phase"]))
# A new attempt the reviewer left without a verdict is no review. An older
# verdict does not stand in for it: the turn ends blocked, the packet stays,
# and no revision round is used.
template = "\n### Attempt 2\nverdict: pass | changes_required | blocked\n"
for task, earlier, added, complete in (
        ("unfilled-after-negative", "changes_required", template, False),
        ("unfilled-after-pass", "pass", template, False),
        ("second-negative", "changes_required", "\n### Attempt 2\nverdict: changes_required\n", True)):
    env, folder = orch(task)
    advance(task, env)
    (folder / "verify-review.md").write_text("### Attempt 1\nverdict: %s\n" % earlier)
    rc, run_id, seat_env = start(task, "verify", env)
    case("%s: @verify starts" % task, rc == 0, run_id)
    with (folder / "verify-review.md").open("a") as handle:
        handle.write(added)
    asked, _ = advance(task, seat_env, "--to", "implementation")
    rc, out = finish(task, run_id, env, verification="not_run")
    state, ended_run = state_of(folder), runs_of(folder)[-1]
    seen = (rc, ended_run["status"], ended_run.get("review"), state["phase"], state.get("revision_rounds", 0))
    if complete:
        case("a new negative attempt hands the packet back", seen == (0, "complete", "negative", "implementation", 1),
             (seen, out))
        allowed = "-"
    else:
        case("%s: a new attempt without a verdict ends the turn blocked" % task,
             rc != 0 and seen[1:] == ("blocked", "pending", "verification", 0) and "not applied" in out, (seen, out))
        allowed = start(task, "build", env)[0] == 0
        case("%s: no @build after a review without a verdict" % task, allowed is False, runs_of(folder)[-1])
    handoffs.append(("orchestrator", "%s, review %s" % (ended_run["status"], ended_run.get("review")), "verification",
                     "implementation by the seat", asked, rc, state["phase"], state["owner"], allowed))

# Only the seat of the run that is running hands off. A worker of an earlier
# run, or of another packet, holds the same coordinator key and generation.
env, folder = orch("late-worker")
gone = subprocess.Popen(["true"])
gone.wait()
rc, old_id, old_env = start("late-worker", "build", env, pid=gone.pid)
retry("late-worker", old_id, env, "user: the window was closed")
rc, new_id, new_env = start("late-worker", "build", env)
case("the retried seat starts as a run of its own", rc == 0 and new_id != old_id, new_id)
same = all(old_env[k] == new_env[k] for k in ("AGENT_ORCH_PARENT", "AGENT_ORCH_GENERATION"))
case("both workers hold the same coordinator key and generation", same, (old_env, new_env))
asked, out = advance("late-worker", new_env, "--to", "analysis")
case("the retried seat asks to go back to analysis",
     asked == 0 and (runs_of(folder)[-1].get("handoff") or {}).get("to") == "analysis", out)
frozen = (files_of(folder), runs_of(folder))
rc, out = advance("late-worker", old_env)
case("a worker of an earlier run cannot replace the handoff",
     rc != 0 and frozen == (files_of(folder), runs_of(folder)), (rc, out, runs_of(folder)[-1].get("handoff")))
handoff_row("orchestrator", "running (retry)", "implementation", "verification by the earlier run's worker", rc, folder)
other_env, other = orch("other-packet")
frozen = files_of(other)
rc, out = advance("other-packet", new_env)
case("a worker cannot move another packet", rc != 0 and frozen == files_of(other), (rc, out))
handoff_row("orchestrator", "none (worker of another packet)", "implementation", "verification by that worker", rc, other)
rc, out = finish("late-worker", new_id, env)
case("the running seat's own handoff is the one applied", rc == 0 and state_of(folder)["phase"] == "analysis", out)
handoff_row("orchestrator", "complete (retry)", "implementation", "analysis by the seat", asked, folder, ended=rc)
# After its turn has ended a worker moves nothing; the coordinator does.
env, folder = orch("ended-worker")
rc, run_id, seat_env = start("ended-worker", "build", env)
finish("ended-worker", run_id, env)
frozen = files_of(folder)
rc, out = advance("ended-worker", seat_env)
case("a worker whose turn has ended cannot move the packet", rc != 0 and frozen == files_of(folder), (rc, out))
handoff_row("orchestrator", "complete (worker asks late)", "implementation", "verification by the ended worker", rc, folder)
rc, out = advance("ended-worker", env)
case("the coordinator moves the packet after that", rc == 0 and state_of(folder)["phase"] == "verification", out)
# A seat started by hand in a standalone packet carries no run: it moves its packet.
tier("set", "medium", task="solo-seat", env=base)
tier("mode", "standalone", task="solo-seat", env=base)
solo = dict(base, CODEX_HARNESS_SESSION="1", AGENT_WORKSPACE_CONTEXT=envelope, AGENT_HOST_SESSION_ID="alpha")
rc, out = advance("solo-seat", solo)
case("a seat started by hand still moves its standalone packet",
     rc == 0 and state_of(packet.parent / "solo-seat")["phase"] == "implementation", out)
handoff_row("standalone", "none (seat started by hand)", "analysis", "implementation by the seat", rc,
            packet.parent / "solo-seat")

for row in seat_rows:
    print("seat-matrix: filter=%s identity=%s check_own=%s advance_own=%s advance_other=%s own_after=%s "
          "other_changed=%s" % row)
for row in handoffs:
    print("handoff-matrix: mode=%s worker_status=%s current_phase=%s requested=%s advance_exit=%s turn_end_exit=%s "
          "resulting_phase=%s resulting_owner=%s next_dispatch_allowed=%s" % row)
assert not failures, "\n".join(["%d round 2 failure(s):" % len(failures)] + failures)
print("orchestration: ok")
PY
