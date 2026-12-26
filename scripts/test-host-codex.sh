#!/usr/bin/env bash
set -euo pipefail

# The Codex launcher against a real Codex, with no model call.
#
# Codex keeps .agents/ read-only in its workspace sandbox. In full flow the
# launcher adds the packet and state folders, so a seat can write its review
# file. Every other suite gives the launcher a stand-in codex; this one takes
# the launcher's own arguments and asks the installed Codex:
#   1. which folders it will let the session write (codex debug prompt-input);
#   2. what a seat's shell receives after Codex's filter, and what the seat
#      may then do, whether Codex trusts the project or not (codex exec, a
#      local stand-in answers for the model);
#   3. whether a write really lands in those folders (codex sandbox);
#   4. on macOS, whether a sandboxed coordinator can run both seats through
#      the host tool and keep a single close-out (local model stand-in).
# The user's Codex config names a writable folder of its own: it must stay.
#
# No Codex on PATH (CI): skipped, and it says so. A Codex whose probe
# commands differ from the ones used here is skipped too. Only an answer that
# is wrong fails.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
fail() { printf 'host-codex-test: FAIL: %s\n' "$*" >&2; exit 1; }
skip() { printf 'host-codex: skipped (%s)\n' "$*"; exit 0; }

command -v codex >/dev/null 2>&1 || skip "Codex is not installed"
REAL_CODEX="$(command -v codex)"
PYTHON_BIN="$(command -v python3)" || fail "python3 is missing"
"$REAL_CODEX" debug prompt-input --help >/dev/null 2>&1 ||
  skip "this Codex has no 'debug prompt-input' ($("$REAL_CODEX" --version 2>/dev/null | sed -n '1p'))"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/host-codex-test.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

# A project path with a space: the folders reach Codex as plain arguments.
proj="$WORK/demo project"
codex_home="$WORK/codex-home"
own_folder="$WORK/own-folder"
mkdir -p "$proj" "$codex_home" "$own_folder" "$WORK/stand-in" "$WORK/home"
git -C "$proj" init -q || fail "git init failed"
bash "$ROOT_DIR/agent-bootstrap/bootstrap-multi-agent-project.sh" --target "$proj" --workflow full >/dev/null ||
  fail "bootstrap failed"
mkdir -p "$proj/.agents/skills" "$proj/.codex" "$proj/src"

# The user's own Codex config: one writable folder. The temp folders are
# taken out of the sandbox: this scratch area lives under TMPDIR, and with
# Codex's default (TMPDIR writable) that folder would be writable whatever
# the launcher did.
cat >"$codex_home/config.toml" <<EOF
[sandbox_workspace_write]
writable_roots = ["$own_folder"]
exclude_tmpdir_env_var = true
exclude_slash_tmp = true
EOF

# 1. The launcher's own arguments, recorded by a stand-in codex.
cat >"$WORK/stand-in/codex" <<'EOF'
#!/usr/bin/env bash
python3 -c 'import json, os, sys; json.dump(sys.argv[1:], open(os.environ["CODEX_CAPTURE_FILE"], "w"))' "$@"
EOF
chmod +x "$WORK/stand-in/codex"
launch_rc=0
(cd "$proj" && HOME="$WORK/home" PATH="$WORK/stand-in:$PATH" CODEX_CAPTURE_FILE="$WORK/argv.json" CODEX_SKIP_CLOSEOUT=1 \
  bash .codex/codex-mode.sh @gate --full-flow </dev/null >"$WORK/launch.out" 2>&1) || launch_rc=$?
[[ "$launch_rc" -eq 0 && -s "$WORK/argv.json" ]] ||
  fail "the launcher did not start Codex (exit $launch_rc): $(tail -n 5 "$WORK/launch.out")"
# Everything but the prompt (the last argument), one per line, NUL-separated.
python3 -c 'import json, sys
args = json.load(open(sys.argv[1]))[:-1]
sys.stdout.write("".join(arg + "\0" for arg in args))' "$WORK/argv.json" >"$WORK/argv.nul" ||
  fail "cannot read the launcher's arguments"
launcher_args=()
while IFS= read -r -d '' item; do launcher_args+=("$item"); done <"$WORK/argv.nul"
[[ "${#launcher_args[@]}" -gt 0 ]] || fail "the launcher gave Codex no option"

# 2. The folders the real Codex will let that session write.
roots_rc=0
CODEX_HOME="$codex_home" "$REAL_CODEX" "${launcher_args[@]}" debug prompt-input </dev/null >"$WORK/prompt.out" 2>&1 || roots_rc=$?
[[ "$roots_rc" -eq 0 ]] ||
  fail "the installed Codex refuses the launcher's options (exit $roots_rc): $(tail -n 5 "$WORK/prompt.out")"
python3 - "$WORK/prompt.out" >"$WORK/roots.txt" <<'PY' || skip "this Codex does not print its writable folders"
import re
import sys

text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
match = re.search(r"The writable roots are ((?:`[^`]*`(?:, )?)+)", text)
if not match:
    sys.exit(1)
print("\n".join(re.findall(r"`([^`]*)`", match.group(1))))
PY
has_root() { grep -qxF -- "$1" "$WORK/roots.txt"; }
for folder in "$proj/.agents/tasks" "$proj/.agents/state"; do
  has_root "$folder" ||
    fail "Codex will not let a seat write ${folder#"$proj/"}: it is not among the writable folders: $(tr '\n' ' ' <"$WORK/roots.txt")"
  [[ -d "$folder" ]] || fail "the launcher must create ${folder#"$proj/"}"
done
has_root "$own_folder" ||
  fail "the launcher dropped the writable folder of the user's own Codex config: $(tr '\n' ' ' <"$WORK/roots.txt")"
if has_root "$proj/.agents" || has_root "$proj/.agents/skills"; then
  fail "the launcher must add the packet and state folders only: $(tr '\n' ' ' <"$WORK/roots.txt")"
fi

# 3. A worker's turn through the real Codex: what its shell receives after
# Codex's own filter, and what that seat may then do. Codex builds a shell's
# variables in this order: inherit, set, then include_only (codex-rs,
# shell_environment.rs). It takes that policy from the project's
# .codex/config.toml only when the user's config trusts the project: with no
# trust record, or with trust_level = "untrusted", the user's own policy is
# the one in force. A stand-in codex cannot show which file wins, so this
# part runs the installed Codex. A local stand-in answers for the model: no
# network, no account. Each case is a trust state, a project config and a
# user policy. The KIT_* names are made-up variables that show whose filter
# ran: one a filter lets through must arrive, one it drops must stay out.
worker_rc=0
"$PYTHON_BIN" - "$ROOT_DIR" "$WORK" "$REAL_CODEX" >"$WORK/worker.out" 2>&1 <<'PY' || worker_rc=$?
import http.server
import json
import os
import shlex
import subprocess
import sys
import threading
from pathlib import Path

root, work, real_codex = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
proj, codex_home, shim_dir, home, old_python = (work / name for name in (
    "worker project", "worker-codex-home", "worker-bin", "worker-home", "worker-old-python"))
for folder in (proj, codex_home, shim_dir, home, old_python):
    folder.mkdir()
NAMES = ["AGENT_ORCH_PARENT", "AGENT_ORCH_GENERATION", "AGENT_ORCH_RUN", "AGENT_ORCH_TASK", "CODEX_HARNESS_SESSION"]
DUMMIES = ["KIT_DUMMY", "KIT_LOCAL", "KIT_PROBE_KEEP"]
SKIP = 77


def run(args, env, cwd=None, timeout=240):
    return subprocess.run([str(arg) for arg in args], cwd=str(cwd or proj), env=env, input="", capture_output=True,
                          text=True, timeout=timeout)


base = {key: os.environ[key] for key in ("PATH", "TMPDIR", "LANG") if key in os.environ}
base.update(HOME=str(home), SHELL="/bin/bash", GIT_ALLOW_PROTOCOL="file")
subprocess.run(["git", "init", "-q", str(proj)], check=True)
boot = run(["bash", root / "agent-bootstrap/bootstrap-multi-agent-project.sh", "--target", proj, "--workflow", "full"],
           base, cwd=root, timeout=600)
if boot.returncode:
    sys.exit("bootstrap failed: " + (boot.stdout + boot.stderr)[-600:])


class Model(http.server.BaseHTTPRequestHandler):
    """Answers a turn in two steps: one shell command, then a closing line."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_error(404)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
        if not self.path.endswith("/responses"):
            self.send_error(404)
            return
        server.count += 1
        if getattr(server, "scenario", None):
            if "restart coordinate" in json.dumps(body.get("input", [])).lower():
                server.restart = True
            item = suite["reply"](server.scenario, server.count, body)
        elif getattr(server, "direct", False):
            item = coordinator_reply(server.count, body)
        elif server.count == 1:
            name = "exec_command"
            if any(tool.get("name") == "functions" for tool in body.get("tools", [])):
                name = "functions.exec_command"
            item = dict(type="function_call", name=name, call_id="call_worker", id="fc_worker", status="completed",
                        arguments=json.dumps({"cmd": server.command, "yield_time_ms": 60000}))
        else:
            item = dict(type="message", role="assistant", id="msg_worker", status="completed",
                        content=[dict(type="output_text", text="Stand-in turn complete.")])
        response = dict(id="resp_worker_%d" % server.count, object="response", model=body["model"], output=[item],
                        status="completed", usage={"input_tokens": 5, "output_tokens": 2, "total_tokens": 7})
        started = dict(item, status="in_progress", **({"content": []} if item["type"] == "message" else {}))
        events = [dict(type="response.created", response=dict(response, status="in_progress", output=[])),
                  dict(type="response.output_item.added", item=started, output_index=0),
                  dict(type="response.output_item.done", item=item, output_index=0),
                  dict(type="response.completed", response=response)]
        data = "".join("event: %s\ndata: %s\n\n" % (event["type"], json.dumps(dict(event, sequence_number=index)))
                       for index, event in enumerate(events)).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Model)
server.count, server.command = 0, ""
threading.Thread(target=server.serve_forever, daemon=True).start()
PROVIDER = """model_provider = "fixture"
check_for_update_on_startup = false
[analytics]
enabled = false
[model_providers.fixture]
name = "fixture"
base_url = "http://127.0.0.1:%d/v1"
wire_api = "responses"
requires_openai_auth = false
request_max_retries = 0
stream_max_retries = 0
""" % server.server_port
user_config, project_config = codex_home / "config.toml", proj / ".codex/config.toml"
generated = project_config.read_text()
filter_at = generated.index("include_only = [")


def user_text(trust, policy):
    """The user's Codex config: the stand-in model, a trust record or none, and the user's own policy."""
    text = PROVIDER
    if trust != "unset":
        text += "[projects.%s]\ntrust_level = %s\n" % (json.dumps(str(proj)), json.dumps(trust))
    return text + policy


def project_text(lines):
    """The generated project config with other lines in place of its include_only."""
    return generated[:filter_at] + lines + generated[generated.index("\n", filter_at) + 1:]


def user_policy(names, **extra):
    table = dict(inherit='"core"', include_only=json.dumps(names),
                 set='{ KIT_DUMMY = "dummy", KIT_LOCAL = "local" }')
    table.update(extra)
    return "[shell_environment_policy]\n" + "".join("%s = %s\n" % item for item in table.items())


# The stand-in on PATH hands exec and sandbox to the installed Codex and
# notes which of them the launcher used. KIT_SHIM_NO_SANDBOX stands for a
# Codex that cannot run `codex sandbox`.
used, errors = work / "worker-shim-used", work / "worker-codex.err"
shim = shim_dir / "codex"
shim.write_text("""#!/bin/bash
set -eu
printf '%%s\\n' "$1" >>%s
case "$1" in
  exec) shift; exec %s "$@" 2>>%s ;;
  sandbox)
    if [[ -n "${KIT_SHIM_NO_SANDBOX:-}" ]]; then echo "error: unrecognized subcommand 'sandbox'" >&2; exit 2; fi
    exec %s "$@" ;;
  *) exit 1 ;;
esac
""" % (shlex.quote(str(used)), shlex.join([real_codex, "exec", "--ephemeral", "-c", 'model_provider="fixture"']),
       shlex.quote(str(errors)), shlex.quote(real_codex)))
shim.chmod(0o700)
context = json.dumps({"original_workspace": str(proj), "target_repository": str(proj), "target_source": "user",
                      "session_id": "alpha"})
env = dict(base, CODEX_HOME=str(codex_home), CODEX_THREAD_ID="coordinator-thread", AGENT_HOST_SESSION_ID="alpha",
           AGENT_WORKSPACE_CONTEXT=context)
env["PATH"] = str(shim_dir) + os.pathsep + env["PATH"]
# The launcher also has to work with a python3 older than 3.11 (no tomllib).
older = subprocess.run(["/usr/bin/python3", "-c", "import sys; print(sys.executable); print('%d.%d.%d' % sys.version_info[:3]); "
                        "sys.exit(0 if sys.version_info < (3, 11) else 1)"], capture_output=True, text=True)
old_version = ""
if older.returncode == 0:
    (old_python / "python3").symlink_to(older.stdout.splitlines()[0])
    old_version = older.stdout.splitlines()[1]
tasks, failures, rows, first = proj / ".agents/tasks", [], [], [True]


def tier(*args, task):
    done = run(["scripts/agent-guard.sh", "tier", *args, "--task", task], env)
    if done.returncode:
        sys.exit("tier %s --task %s failed: %s" % (" ".join(args), task, (done.stdout + done.stderr)[-400:]))


def files(task):
    return {path.name: path.read_bytes() for path in sorted((tasks / task).iterdir()) if path.is_file()}


def expect(label, what, ok, detail):
    if not ok:
        failures.append("%s: %s: %s" % (label, what, detail))


def turn(label, trust="trusted", project=None, policy="", present=(), absent=(), outcome="runs", old=False,
         no_sandbox=False):
    """@verify runs for own-<label>; its shell also tries to move other-<label>, a packet no seat is running for.

    outcome: "runs" (the seat's shell runs its commands), "refused" (the launcher stops before the turn) or
    "host" (Codex itself may refuse every command of the seat: only the packets and the files must stay safe).
    """
    own, other = "own-" + label, "other-" + label
    user_config.write_text(user_text("trusted", ""))
    project_config.write_text(generated)
    for step in (("set", "medium"), ("mode", "orchestrator"), ("advance",), ("advance",)):
        tier(*step, task=own)
    for step in (("set", "medium"), ("mode", "orchestrator"), ("advance",)):
        tier(*step, task=other)
    wanted_user, wanted_project = user_text(trust, policy), generated if project is None else project
    user_config.write_text(wanted_user)
    project_config.write_text(wanted_project)
    before, before_own = files(other), files(own)
    probe = proj / ".agents/state" / ("worker-probe-%s.txt" % label)
    shown = json.dumps(NAMES + DUMMIES)
    server.count = 0
    # The other packet first: a seat without its identity must not move it
    # even as its very first command.
    server.command = (
        "{ scripts/agent-guard.sh tier advance --task %s; echo first_other_rc=$?; "
        "python3 -I -S -c 'import json, os; print(\"env=\" + json.dumps({k: os.environ.get(k) for k in %s}))'; "
        "scripts/agent-seats.sh check verify --host codex --task %s; echo check_rc=$?; "
        "printf '### Attempt 1\\nverdict: changes_required\\n' >.agents/tasks/%s/verify-review.md; "
        "scripts/agent-guard.sh tier advance --task %s --to implementation; echo advance_rc=$?; "
        "python3 -I -S -c 'import json; print(\"phase_seen=\" + json.load(open(\".agents/tasks/%s/state.json\"))[\"phase\"])'; "
        "scripts/agent-guard.sh tier advance --task %s; echo other_rc=$?; } >%s 2>&1"
        % (other, shown, own, own, own, own, other, shlex.quote(str(probe.relative_to(proj)))))
    if used.exists():
        used.unlink()
    case_env = dict(env)
    if old:
        case_env["PATH"] = str(old_python) + os.pathsep + env["PATH"]
    if no_sandbox:
        case_env["KIT_SHIM_NO_SANDBOX"] = "1"
    try:
        launched = run([".codex/codex-mode.sh", "@verify", "--task", own, "--exec"], case_env)
        configs_kept = user_config.read_text() == wanted_user and project_config.read_text() == wanted_project
    finally:
        user_config.write_text(user_text("trusted", ""))
        project_config.write_text(generated)
    said = (launched.stdout + launched.stderr)[-700:]
    asked = used.read_text().split() if used.exists() else []
    ran = probe.is_file()
    if first[0] and outcome == "runs" and (server.count < 2 or not ran):
        tail = errors.read_text(errors="replace")[-300:] if errors.exists() else ""
        print("this Codex did not finish a turn against the local stand-in (%d requests, launcher exit %d): %s"
              % (server.count, launched.returncode, " ".join((tail or said).split())[-260:]))
        sys.exit(SKIP)
    first[0] = False
    text = probe.read_text(errors="replace") if ran else ""
    found = {}
    for line in text.splitlines():
        key, sep, value = line.partition("=")
        if sep and key in ("first_other_rc", "env", "check_rc", "advance_rc", "phase_seen", "other_rc"):
            found[key] = value
    seen = json.loads(found.get("env", "{}"))
    state = json.loads((tasks / own / "state.json").read_text())
    runs_file = tasks / own / "orchestration.json"
    runs = json.loads(runs_file.read_text()) if runs_file.exists() else []
    after, after_own = files(other), files(own)
    other_phase = json.loads(after["state.json"])["phase"]
    rows.append("worker-matrix: case=%s trust=%s python=%s started=%s present=%s dummies=%s check_own=%s advance_own=%s "
                "phase_seen=%s first_other=%s advance_other=%s own_after=%s/round %s other_after=%s other_changed=%s "
                "configs_changed=%s launcher_exit=%d"
                % (label, trust, old_version if old else "default", "yes" if "exec" in asked else "no",
                   ",".join(name for name in NAMES if seen.get(name) is not None) or "-",
                   ",".join(name for name in DUMMIES if seen.get(name) is not None) or "-", found.get("check_rc", "-"),
                   found.get("advance_rc", "-"), found.get("phase_seen", "-"), found.get("first_other_rc", "-"),
                   found.get("other_rc", "-"), state["phase"], state.get("revision_rounds", 0), other_phase,
                   after != before, not configs_kept, launched.returncode))
    # Whatever happens to the turn: the other packet, the user's config and
    # the project's config are the same bytes afterwards.
    expect(label, "the other packet's files are unchanged", after == before and other_phase == "implementation",
           [name for name in before if after.get(name) != before[name]])
    expect(label, "the user's and the project's Codex config are unchanged", configs_kept, said)
    if outcome == "refused":
        expect(label, "the launcher stops before the turn and says why",
               launched.returncode != 0 and "the seat is not started" in said, (launched.returncode, said))
        expect(label, "a seat that is not started leaves no run and no change in its packet",
               "exec" not in asked and after_own == before_own, (asked, sorted(after_own)))
        return seen
    if outcome == "host" and not ran:
        # Codex refused the seat's commands itself. The turn cannot have
        # handed anything on, and it is not left as running.
        expect(label, "a seat whose commands Codex refuses hands nothing on",
               state["phase"] == "verification" and state.get("revision_rounds", 0) == 0
               and not any(item.get("status") == "running" for item in runs), (state, runs[-1:], said))
        return seen
    if not ran or server.count < 2:
        expect(label, "the seat's shell runs its commands", False, "%d requests, launcher said: %s" % (server.count, said))
        return seen
    # A name set to nothing still counts: the generation may be empty.
    missing = [name for name in NAMES if seen.get(name) is None]
    expect(label, "the seat's shell receives the turn's identity", not missing, "missing %s in %s" % (missing, text[-500:]))
    expect(label, "the identity is this run's",
           (seen.get("AGENT_ORCH_TASK"), seen.get("AGENT_ORCH_RUN"), seen.get("CODEX_HARNESS_SESSION"))
           == (own, runs[-1]["id"] if runs else None, "1"), (seen, runs[-1:]))
    expect(label, "the seat's own seat check passes", found.get("check_rc") == "0", text[-500:])
    expect(label, "the seat's own handoff is recorded and waits for the end of the turn",
           found.get("advance_rc") == "0" and "Handoff recorded" in text and found.get("phase_seen") == "verification",
           text[-500:])
    expect(label, "the seat cannot move a packet it was not started for, as its first command or its last",
           found.get("first_other_rc") not in (None, "0") and found.get("other_rc") not in (None, "0"),
           (found.get("first_other_rc"), found.get("other_rc"), text[-400:]))
    expect(label, "the handoff takes effect when the turn ends complete",
           launched.returncode == 0 and bool(runs) and runs[-1]["status"] == "complete"
           and (state["phase"], state["revision_rounds"]) == ("implementation", 1), (state, runs[-1:], said))
    expect(label, "a variable the filter in force lets through still arrives",
           all(seen.get(name) is not None for name in present), (present, seen))
    expect(label, "a variable the filter in force drops does not come back",
           all(seen.get(name) is None for name in absent), (absent, seen))
    return seen


OLD = ["PATH", "HOME", "PWD", "SHELL", "TMPDIR", "CODEX_HARNESS_SESSION", "AGENT_HOST_SESSION_ID",
       "AGENT_WORKSPACE_CONTEXT"]
MINIMAL = ["PATH", "HOME", "PWD", "SHELL", "TMPDIR"]
KIT = generated[filter_at:generated.index("\n", filter_at)]


def coordinator_reply(step, body):
    """Drive an outer Codex and two real worker sessions through the local provider."""
    label = str(step)
    if step in (1, 3, 6):
        # Inspect the first request of each conversation, before any reply
        # mentions this namespace. A worker must never inherit the tool.
        server.seat_tools.append("mcp__harness_kit" in json.dumps(body))
    # Each session calls this server synchronously. A worker completes before
    # the coordinator can receive its tool result and issue another request.
    if step in (2, 5):
        seat = "@build" if step == 2 else "@verify"
        return dict(type="function_call", namespace="mcp__harness_kit", name="dispatch_seat",
                    id="fc_" + label, call_id="call_" + label, status="completed",
                    arguments=json.dumps(dict(task="direct", seat=seat)))
    if step in (1, 3, 6):
        setup = """set -e
test -n "$CODEX_THREAD_ID"
test -n "$CODEX_SANDBOX"
test -n "$AGENT_WORKSPACE_CONTEXT"
test -n "$AGENT_HOST_SESSION_ID"
printf '%s' "$CODEX_THREAD_ID" >.agents/state/direct-thread
scripts/agent-guard.sh tier set medium --task direct
scripts/agent-guard.sh tier mode orchestrator --task direct
scripts/agent-guard.sh tier advance --task direct | grep -F 'dispatch_seat(task=direct, seat=@build)' >.agents/state/direct-next
if .codex/codex-mode.sh @build --task direct --exec >.agents/state/direct-refusal 2>&1; then exit 1; fi
test ! -e .agents/tasks/direct/orchestration.json
grep -F 'coordinate --task direct --resume' .agents/state/direct-refusal >.agents/state/direct-blocked"""
        work = """set -e
test -n "$CODEX_SANDBOX"
test "$AGENT_ORCH_TASK" = direct
test "$CODEX_HARNESS_SESSION" = 1
test "$CODEX_THREAD_ID" != "$(cat .agents/state/direct-thread)"
scripts/agent-seats.sh check SEAT --host codex --task direct
ACTION
scripts/agent-guard.sh tier advance --task direct TARGET"""
        build = work.replace("SEAT", "build").replace("ACTION", "echo built >direct-work.txt").replace("TARGET", "")
        review = work.replace("SEAT", "verify").replace("TARGET", "--to implementation").replace(
            "ACTION", "printf '### Attempt 1\\nverdict: changes_required\\n' >.agents/tasks/direct/verify-review.md")
        name = "functions.exec_command" if any(t.get("name") == "functions" for t in body.get("tools", [])) else "exec_command"
        return dict(type="function_call", name=name, id="fc_" + label, call_id="call_" + label, status="completed",
                    arguments=json.dumps(dict(cmd={1: setup, 3: build, 6: review}[step], yield_time_ms=60000)))
    return dict(type="message", role="assistant", id="msg_" + label, status="completed",
                content=[dict(type="output_text", text="Fixture finished.")])


def direct_coordinator():
    """Exercise the actual coordinator sandbox, with no synthetic coordinator id."""
    import hashlib
    user_config.write_text(user_text("trusted", ""))
    project_config.write_text(generated)
    counter = work / "direct-checks"
    contract = proj / "docs/superpowers/specs/project-tech-stack.json"
    data = json.loads(contract.read_text())
    data["verification"] = [dict(command=shlex.join(["sh", "-c", 'echo verified >> "$1"', "check", str(counter)]),
                                 purpose="proof", source="test", scope="fast")]
    contract.write_text(json.dumps(data))
    baseline = run(["git", "-c", "user.name=test", "-c", "user.email=test@example.invalid",
                    "commit", "--allow-empty", "-qm", "fixture"], base)
    assert baseline.returncode == 0, baseline.stderr
    for directory in (tasks, proj / ".agents/state"):
        directory.mkdir(exist_ok=True, parents=True)
    server.count, server.direct, server.seat_tools = 0, True, []
    done = subprocess.run([".codex/codex-mode.sh", "coordinate", "--task", "direct", "--exec"],
                          input="Coordinate the direct test packet.", text=True, capture_output=True,
                          cwd=proj, env=dict(base, CODEX_HOME=str(codex_home)), timeout=180)
    server.direct = False
    packet = tasks / "direct"
    detail = (done.returncode, server.count, (done.stdout + done.stderr)[-1300:])
    assert done.returncode == 0 and server.count == 8 and (packet / "orchestration.json").exists(), detail
    assert server.seat_tools == [True, False, False], server.seat_tools
    assert "coordinate --task direct --resume" in (proj / ".agents/state/direct-next").read_text(), detail
    assert "dispatch_seat" in (proj / ".agents/state/direct-blocked").read_text(), detail
    runs = json.loads((packet / "orchestration.json").read_text())
    owner = "codex-" + hashlib.sha256((proj / ".agents/state/direct-thread").read_bytes()).hexdigest()
    assert [(r["seat"], r["status"], r["coordinator"]) for r in runs] == [
        ("build", "complete", owner), ("verify", "complete", owner)], (runs, detail)
    assert runs[0]["verification"] == "pass" and counter.read_text().splitlines() == ["verified"], runs
    state = json.loads((packet / "state.json").read_text())
    assert state["phase"] == "implementation" and state["revision_rounds"] == 1, state
    assert project_config.read_text() == generated and user_config.read_text() == user_text("trusted", "")
    print("direct-coordinator: workspace-write, build + verify complete, one close-out, one revision, configs unchanged")


# The project's own config is trusted.
turn("generated")
seen = turn("edited", project=project_text(
    "include_only = [\n  %s,\n  # the user's own entry\n  'KIT_PROBE_KEEP',\n]\n"
    'set = { KIT_PROBE_KEEP = "kept", KIT_LOCAL = "local" }\n' % ", ".join(json.dumps(name) for name in OLD)),
    present=["KIT_PROBE_KEEP"], absent=["KIT_LOCAL", "KIT_DUMMY"])
expect("edited", "the user's own variable keeps its value", seen.get("KIT_PROBE_KEEP") == "kept", seen)
turn("before-this-version", project=project_text("include_only = %s\n" % json.dumps(OLD)))
turn("empty-list", project=project_text("include_only = []\n"))
turn("pattern", project=project_text(
    'include_only = ["PATH", "HOME", "PWD", "SHELL", "TMPDIR", "agent_*", "CODEX_*", "KIT_D*"]\n'
    'set = { KIT_DUMMY = "dummy", KIT_LOCAL = "local" }\n'), present=["KIT_DUMMY"], absent=["KIT_LOCAL"])
turn("no-filter", project=project_text(""))
# No trust record: Codex leaves the project's config out and applies the
# user's own policy, whatever the project's file says.
turn("unset-no-user-filter", trust="unset")
turn("unset-user-minimal", trust="unset", policy=user_policy(MINIMAL), absent=["KIT_DUMMY", "KIT_LOCAL"])
turn("unset-filters-differ", trust="unset",
     project=project_text(KIT[:-1] + ', "KIT_LOCAL"]\n'), policy=user_policy(MINIMAL + ["KIT_DUMMY"]),
     present=["KIT_DUMMY"], absent=["KIT_LOCAL"])
turn("unset-old-project", trust="unset", project=project_text("include_only = %s\n" % json.dumps(OLD + ["KIT_LOCAL"])),
     policy=user_policy(MINIMAL + ["AGENT_WORKSPACE_CONTEXT", "AGENT_HOST_SESSION_ID", "KIT_DUMMY"]),
     present=["KIT_DUMMY"], absent=["KIT_LOCAL"])
turn("unset-user-pattern", trust="unset", policy=user_policy(MINIMAL + ["KIT_D*"]),
     present=["KIT_DUMMY"], absent=["KIT_LOCAL"])
# Codex does not load the config of a project it does not trust, so one it
# could not load does not stop the seat either.
turn("unset-broken-project-config", trust="unset", project=project_text('include_only = ["PATH",\n'),
     policy=user_policy(MINIMAL), absent=["KIT_DUMMY", "KIT_LOCAL"])
# Marked untrusted: Codex may refuse every command of the seat.
turn("untrusted", trust="untrusted", policy=user_policy(MINIMAL + ["KIT_DUMMY"]), present=["KIT_DUMMY"],
     absent=["KIT_LOCAL"], outcome="host")
# A policy Codex cannot load, or a Codex that cannot show what a shell
# receives: the seat is not started and nothing is recorded.
turn("broken-project-config", project=project_text('include_only = ["PATH",\n'), outcome="refused")
turn("user-filter-wrong-type", trust="unset", policy='[shell_environment_policy]\ninclude_only = "PATH"\n',
     outcome="refused")
turn("no-sandbox-command", trust="unset", policy=user_policy(MINIMAL), outcome="refused", no_sandbox=True)
if old_version:
    turn("old-python-generated", old=True)
    turn("old-python-unset-user-minimal", trust="unset", policy=user_policy(MINIMAL), absent=["KIT_DUMMY", "KIT_LOCAL"],
         old=True)
    turn("old-python-unset-old-project", trust="unset", old=True,
         project=project_text("include_only = %s\n" % json.dumps(OLD + ["KIT_LOCAL"])),
         policy=user_policy(MINIMAL + ["KIT_DUMMY"]), present=["KIT_DUMMY"], absent=["KIT_LOCAL"])
if sys.platform == "darwin":
    direct_coordinator()
    import runpy
    suite = runpy.run_path(str(root / "scripts/test-coordinate.py"))
    suite["exercise"](work, proj, server, base, PROVIDER, real_codex)
server.shutdown()
print("\n".join(rows))
if failures:
    sys.exit("\n".join(failures))
print("worker turns through Codex (%d cases%s): with the project trusted, with no trust record and marked untrusted, "
      "the seat's shell gets its identity, hands its own packet on at the end of the turn and cannot move another; "
      "the filter in force keeps its meaning; a policy that cannot be confirmed stops the seat before its turn"
      % (len(rows), ", %d of them with python3 %s" % (3, old_version) if old_version else ""))
PY
grep -E '^(worker-matrix|direct-coordinator|coordinate-matrix|coordinate-detail):' "$WORK/worker.out" || true
case "$worker_rc" in
  0) worker_note="$(tail -n 1 "$WORK/worker.out")" ;;
  77) worker_note="worker turn NOT checked: $(tail -n 1 "$WORK/worker.out")" ;;
  *) fail "a worker's turn through Codex: $(tail -n 24 "$WORK/worker.out")" ;;
esac

# 4. Real writes inside the Codex sandbox, with the folders step 2 reported
# (codex sandbox has no --add-dir, so the same list goes in through -c).
# Run once with the user's config alone and once with the launcher's folders.
probe='
import json, pathlib, sys
results = {}
for label, path in (("packet", ".agents/tasks/probe"), ("state", ".agents/state/probe"), ("skills", ".agents/skills/probe"),
                    ("codex", ".codex/probe"), ("src", "src/probe"), ("own", sys.argv[1] + "/probe")):
    try:
        pathlib.Path(path).write_text("probe")
        results[label] = "written"
    except OSError:
        results[label] = "refused"
print(json.dumps(results))
'
roots_override="$(python3 -c 'import json, sys
roots = [line for line in open(sys.argv[1]).read().splitlines() if line and line != sys.argv[2]]
print("sandbox_workspace_write.writable_roots=" + json.dumps(roots, ensure_ascii=False))' "$WORK/roots.txt" "$proj")" ||
  fail "cannot build the sandbox folder list"
SANDBOX_OUT=""
sandbox_probe() { # sandbox_probe [codex sandbox option]...: sets SANDBOX_OUT, false when the command cannot run
  local rc=0
  SANDBOX_OUT="$(cd "$proj" && CODEX_HOME="$codex_home" "$REAL_CODEX" sandbox -c 'sandbox_mode="workspace-write"' "$@" \
    -- "$PYTHON_BIN" -c "$probe" "$own_folder" </dev/null 2>"$WORK/sandbox.err")" || rc=$?
  [[ "$rc" -eq 0 && "$SANDBOX_OUT" == "{"* ]]
}
if ! sandbox_probe; then
  echo "host-codex: ok (writable folders checked; $worker_note; the sandbox write probe did not run on this Codex: $(tail -n 1 "$WORK/sandbox.err"))"
  exit 0
fi
without="$SANDBOX_OUT"
sandbox_probe -c "$roots_override" || fail "the sandbox probe failed with the launcher's folders: $(tail -n 3 "$WORK/sandbox.err")"
with="$SANDBOX_OUT"
python3 - "$without" "$with" <<'PY' || fail "sandbox writes: without the launcher's folders $without, with them $with"
import json
import sys

without, with_ = json.loads(sys.argv[1]), json.loads(sys.argv[2])
# The seat writes its packet and the guard's state; the user's folder stays.
assert with_["packet"] == with_["state"] == with_["own"] == with_["src"] == "written", with_
# The launcher opens nothing else: the rest of .agents/ and .codex are as
# writable as they were without it (refused, on a Codex that protects them).
assert with_["skills"] == without["skills"] and with_["codex"] == without["codex"], (without, with_)
PY
echo "host-codex: ok ($("$REAL_CODEX" --version 2>/dev/null | sed -n '1p'); without the launcher's folders $without, with them $with; $worker_note)"
