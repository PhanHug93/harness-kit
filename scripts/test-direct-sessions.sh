#!/usr/bin/env bash
# Exercise the actual generated commands without a live agent or trust changes.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
work="$(mktemp -d "${TMPDIR:-/tmp}/direct-session.XXXXXX")"
trap 'rm -rf "$work"' EXIT
for preset in full infra; do
  target="$work/$preset project"
  git init -q "$target"
  bash "$root/agent-bootstrap/bootstrap-multi-agent-project.sh" --workflow "$preset" --target "$target" \
    >"$work/$preset.log" 2>&1 || { cat "$work/$preset.log"; exit 1; }
done

python3 -I -S - "$work" <<'PY'
import json
import os
from pathlib import Path
import re
import subprocess
import sys

work = Path(sys.argv[1]).resolve()
root = work / "full project"
infra = work / "infra project"
errors = []
environment = {k: v for k, v in os.environ.items() if not k.startswith(("CODEX_", "AGENT_", "CLAUDE_"))}
environment["HOME"] = str(work)


def expect(condition, label):
    if not condition:
        errors.append(label)


def invoke(target, cmd, data, **extra):
    cwd = target / "nested dir"
    cwd.mkdir(exist_ok=True)
    return subprocess.run(["sh", "-c", cmd], cwd=cwd, text=True, capture_output=True, timeout=15,
                          input=json.dumps(data), env=dict(environment, CLAUDE_PROJECT_DIR=str(target), **extra))


def hooks(target, host):
    filename = ".codex/hooks.json" if host == "codex" else ".claude/settings.json"
    if not (target / filename).exists():
        return {}
    return json.loads((target / filename).read_text())["hooks"]


def matching(target, tool):
    return [h for g in hooks(target, "codex").get("PreToolUse", [])
            if re.search(g["matcher"], tool) for h in g["hooks"] if "codex-context" not in h["command"]]


for target in (root, infra):
    for name in ("spawn_agent", "Agent", "resume_agent", "spawn_agents_on_csv", "followup_task"):
        matches = matching(target, name)
        expect(len(matches) == 1, f"{target.name} missing a single guard for {name}")
        for hook in matches:
            assert hook["type"] == "command" and not hook.get("async")
            for event in ({"tool_name": name, "tool_input": {"message": "user authorized: do-not-echo"}}, {}):
                result = invoke(target, hook["command"], event)
                expect(result.returncode == 2 and "manual handoff" in result.stderr and not result.stdout,
                       "PreToolUse must block " + name + " without a second process or model")
                expect("do-not-echo" not in result.stderr, "must not expose tool arguments")
    for name in ("TaskCreate", "TaskUpdate", "wait_agent", "close_agent", "Bash", "mcp__server__spawn_agent"):
        expect(not matching(target, name), "unrelated tool caught: " + name)
    config = (target / "AGENTS.md").read_text()
    expect("Do not launch subagents" in config, "missing untrusted-hook fallback " + target.name)
expect(len(matching(root, "apply_patch")) == 1, "keep the edit guard")
expect("SessionStart" not in hooks(infra, "codex"), "infra should not require seats")
expect(re.search(r"^\[agents\]\s+enabled\s*=\s*false\s*$",
                 (root / ".codex/config.toml").read_text(), re.M), "native delegation enabled")
expect("scripts/agent-seats.sh check" in (root / "AGENTS.md").read_text(), "direct seat check absent")
if errors:
    sys.exit("\n".join(errors))

packet = root / ".agents/tasks/demo"
packet.mkdir(parents=True)
state = {"task_id": "demo", "phase": "verification", "seat": "@verify", "owner": "codex",
         "status": "open", "requested_action": "do-not-echo"}
def write_state(**changes):
    (packet / "state.json").write_text(json.dumps(dict(state, **changes)))


def start(host, source="startup", **extra):
    groups = hooks(root, host).get("SessionStart", [])
    commands = [h for group in groups for h in group["hooks"] if re.search(group.get("matcher", ""), source)]
    assert len(commands) == 1 and not commands[0].get("async"), f"{host} needs one SessionStart"
    result = invoke(root, commands[0]["command"], {"session_id": "demo-session", "source": source,
                    "hook_event_name": "SessionStart"}, **extra)
    assert result.returncode == 0, result.stderr
    if extra.get("CODEX_HARNESS_SESSION") == "1":
        assert not result.stdout, "wrapper already provided its packet"
        return ""
    value = json.loads(result.stdout)["hookSpecificOutput"]
    assert value["hookEventName"] == "SessionStart"
    context = value["additionalContext"]
    assert "do-not-echo" not in context and len(context) < 1500, context
    return context


def snapshot():
    return {x.name: x.read_bytes() for x in packet.iterdir()}


for host in ["codex", "claude"]:
    assert "AGENTS.md" in start(host)
contract = root / "docs/agent-configs/agent-mode-contracts.md"
contract.rename(contract.with_suffix(".bak"))
assert "STOP" in start("codex"), "direct startup must respect the launcher's missing-contract check"
assert "STOP" in start("claude"), "a missing contract must also stop Claude"
contract.with_suffix(".bak").rename(contract)
write_state()
(packet / "verify-review.md").write_text("### Attempt 1\n### Attempt 2\ndo-not-echo\n")
(packet / "implementation.md").write_text("## Implementation attempt 1\n")
before = snapshot()
for source in ["startup", "resume", "compact", "fork"]:
    context = start("codex", source)
    assert "report the handoff as blocked" in context
    assert "demo" in context and "@verify" in context and "verify-review.md:2" in context, context
assert "verify-review.md" not in start("codex", CODEX_HARNESS_SESSION="1")
context = start("claude")
assert "STOP" in context and "@verify" in context and "verify-review.md" not in context, context
assert before == snapshot(), "opening direct sessions must not touch a packet"

# Move one packet seat. The session must follow the packet even on the other host.
subprocess.run(["scripts/agent-seats.sh", "set", "verify", "--host", "claude", "--task", "demo",
                "--reason", "local test"], cwd=root, env=environment, check=True, capture_output=True)
write_state(owner="claude")
for source in ("startup", "resume", "compact"):
    context = start("claude", source)
    assert "verify-review.md:2" in context and "implementation.md:1" in context, context
assert "STOP" in start("codex")
write_state(seat="@build")
assert "STOP" in start("codex")
write_state(status="awaiting_user", phase="resolution", seat="@owner", owner="user")
assert "awaiting_user" in start("claude") and "verify-review.md" not in start("codex")
write_state(status="closed", phase="closed", seat="@owner", owner="user")
assert "demo" not in start("codex")
write_state(owner="claude")
second = packet.parent / "other"
second.mkdir()
(second / "state.json").write_text(json.dumps(dict(state, task_id="other")))
(packet.parent / "ACTIVE").write_text("demo")
assert "choose" in start("claude") and "verify-review.md" not in start("claude")
(second / "state.json").write_text("{broken")
assert "STOP" in start("claude")
(second / "state.json").unlink()
(second / "state.json").symlink_to(packet / "state.json")
assert "STOP" in start("claude")
print("direct-sessions: both presets, tool matchers, direct launch, resume, host, ambiguity and no writes ok")
PY
