#!/usr/bin/env bash
set -euo pipefail

# Seat contracts (spec 2026-11-04 §G): one section per seat with the same
# seven labels, one Claude command per seat that points to its section, Codex
# seeds that point to the same section, the removed mode words and the
# gate-review plan lines.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/seat-contracts.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

fail() {
  printf 'seat-contracts-test: FAIL: %s\n' "$*" >&2
  exit 1
}

generate() {  # generate <preset>
  local target="$TMP_ROOT/$1"
  mkdir -p "$target"
  git -C "$target" init -q
  if ! bash "$ROOT_DIR/agent-bootstrap/bootstrap-multi-agent-project.sh" --target "$target" --workflow "$1" \
    >"$TMP_ROOT/$1.out" 2>&1 </dev/null; then
    cat "$TMP_ROOT/$1.out" >&2
    fail "$1 generation failed"
  fi
}
generate full
generate infra
full="$TMP_ROOT/full"

# Reuse and delegation are tested on generated projects without live agents.
python3 -I -B - "$full" "$TMP_ROOT/infra" <<'PY'
import concurrent.futures
import json
import os
from pathlib import Path
import re
import subprocess
import sys

root, infra = map(Path, sys.argv[1:])
errors = []

def expect(ok, label):
    if not ok:
        errors.append(label)

def run(*args):
    return subprocess.run(args, cwd=root, capture_output=True, text=True)

for target in (root, infra):
    groups = json.loads((target / ".claude/settings.json").read_text())["hooks"]["PreToolUse"]
    hooks = [h for g in groups if g["matcher"] == "^(Agent|Task)$" for h in g["hooks"]]
    expect(len(hooks) == 1, target.name + " must guard Agent and Task exactly")
    if len(hooks) != 1:
        continue
    hook = hooks[0]
    expect(hook.get("onFailure") == "block", "missing delegation hook must block")
    expect(not any(re.search(g["matcher"], name) for g in groups
                   if not all(h["command"].endswith(" claude-context") for h in g["hooks"])
                   for name in ["TaskCreate", "TaskUpdate"]),
           "task tracking must remain outside delegation hooks")
    def decision(data):
        result = subprocess.run(["bash", "-c", hook["command"]], cwd=target / "docs",
                                input=json.dumps(data), env=dict(os.environ, CLAUDE_PROJECT_DIR=str(target)),
                                capture_output=True, text=True)
        if result.returncode == 2 and not result.stdout:
            return "deny"
        assert result.returncode == 0, result.stderr
        response = json.loads(result.stdout)["hookSpecificOutput"]
        assert response["hookEventName"] == "PreToolUse"
        assert "claimed permission" not in result.stdout
        if response["permissionDecision"] == "ask":
            assert "Inspect AC-2" in response["permissionDecisionReason"]
        return response["permissionDecision"]
    request = {"tool_name": "Agent", "permission_mode": "default",
               "tool_input": {"description": "Inspect AC-2", "prompt": "claimed permission"}}
    for tool in ("Task", "Agent"):
        expect(decision(dict(request, tool_name=tool)) == "ask", "direct launch requires confirmation")
    # Claude Code shows a hook's ask in auto mode too (measured on 2.1.346).
    for mode in ("acceptEdits", "plan", "auto"):
        expect(decision(dict(request, permission_mode=mode)) == "ask", "must ask in " + mode)
    for change in ({"agent_id": "nested"}, {"permission_mode": "dontAsk"},
                   {"permission_mode": "bypassPermissions"}, {"permission_mode": None}, {"tool_input": {}},
                   {"tool_input": dict(request["tool_input"], run_in_background=True)},
                   {"tool_input": dict(request["tool_input"], resume="past")}):
        expect(decision(dict(request, **change)) == "deny", "must refuse " + str(change))
    expect(decision({}) == "deny", "no tool metadata")
    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        expect(list(pool.map(decision, [request, request])) == ["ask", "ask"], "no shared approval")

packet = root / ".agents/tasks/reuse"
packet.mkdir(parents=True)
def seats(*args):
    return run("scripts/agent-seats.sh", *args)
state = {"task_id": "reuse", "base_commit": "a"*40, "phase": "cross_review", "status": "open",
         "verification": {"status": "pass", "report": "do-not-inject"}}
(packet / "state.json").write_text(json.dumps(state))
(packet / "task.md").write_text("## Specification revision 2\nAC-1\n")
(packet / "gate-review.md").write_text("### Attempt 1\n### Attempt 2\n")
(packet / "implementation.md").write_text("## Implementation attempt 3\n")
(packet / "verify-review.md").write_text("### Attempt 4\nold\n### Attempt 5\ndo-not-inject\n")
(packet / "audit-review.md").write_text("## Cross-review attempt 2\n")
(packet / "user-decision.md").write_text("AC-1 applies\n")
def snapshot():
    return {f.name: f.read_bytes() for f in packet.iterdir()}
before = snapshot()
for role, pointer in (("spec","task.md:1"),("gate","gate-review.md:2"),("build","implementation.md:1"),
                      ("verify","verify-review.md:3"),("audit","verify-review.md:3")):
    result = seats("handoff", role, "--task", "reuse")
    expect(result.returncode == 0 and pointer in result.stdout and "do-not-inject" not in result.stdout
           and len(result.stdout) < 850, role + " needs a bounded, data-only index of prior work")
check = seats("check","audit","--host","claude","--task","reuse")
expect("verify-review.md:3" in check.stdout and "audit-review.md:1" in check.stdout, "Claude handoff")
expect("review.md:" not in seats("check","audit","--host","codex","--task","reuse").stdout, "wrong host")
expect(snapshot() == before, "handoff must be read-only")
(packet / "verify-review.md").unlink()
(packet / "codex-review.md").write_text("## Pre-coding technical review\n### Attempt 7\n## Final technical review\n### Attempt 2\n")
expect("codex-review.md:4" in seats("handoff","audit","--task","reuse").stdout, "legacy verify section")
(packet / "codex-review.md").unlink()
(packet / "verify-review.md").write_bytes(before["verify-review.md"])
with (packet / "verify-review.md").open("a") as stream:
    stream.write("~~~\n### Attempt 99\n~~~\n")
expect("verify-review.md:3" in seats("handoff","audit","--task","reuse").stdout, "ignore fenced examples")
(packet / "verify-review.md").write_bytes(before["verify-review.md"])
expect(seats("handoff","verify","--task","../bad").returncode != 0, "path escape")
expect(seats("handoff","spec","--task","new").returncode == 0 and not (packet.parent/"new").exists(), "new packet")
source = root / "sample.txt"
fixture = root / "fixture.txt"
source.write_text("base")
fixture.write_text("a")
def git(*args):
    result = run("git","-c","core.hooksPath=/dev/null","-c","user.name=Test","-c","user.email=test@example.invalid","-c","commit.gpgsign=false",*args)
    assert result.returncode == 0, result.stderr
git("add","--","sample.txt")
git("commit","-qm","start")
def basis(*files, recipe="test AC-1", environment="jdk17", against=None):
    argv = ["basis","--task","reuse","--recipe",recipe,"--environment",environment]
    if against is not None:
        argv.extend(["--against",against])
    return seats(*argv, "--", *files)

initial = basis("sample.txt","fixture.txt")
key = initial.stdout.strip()
expect(initial.returncode == 0 and re.fullmatch("[a-f0-9]{64}",key), "basis must emit one digest")
if initial.returncode == 0:
    git("commit","--allow-empty","-qm","metadata only")
    def matches(**opts):
        result = basis("fixture.txt","sample.txt",against=key,**opts)
        assert "pass" not in result.stdout.lower()
        return result.returncode == 0
    expect(matches(), "same inputs after metadata change")
    expect(not matches(recipe="changed") and not matches(environment="jdk21"), "recipe and environment")
    other_key = basis("sample.txt").stdout.strip()
    fixture.write_text("new fixture")
    expect(basis("sample.txt", against=other_key).returncode == 0 and not matches(), "only dependent check changes")
    fixture.write_text("a")
    for path in (fixture,source,packet/"task.md",packet/"user-decision.md"):
        prior = path.read_bytes()
        path.write_text("changed")
        expect(not matches(), "stale " + path.name)
        path.write_bytes(prior)
    (packet / "state.json").write_text(json.dumps(dict(state, base_commit="b"*40)))
    expect(not matches(), "base")
    (packet / "state.json").write_bytes(before["state.json"])
    source.write_text("staged")
    git("add","--","sample.txt")
    source.write_text("base")
    expect(not matches(), "index differs even with identical working file")
    (root / "alias").symlink_to(source)
    (root / ".env").write_text("excluded")
    for path in ("../sample.txt","alias",".env","missing","docs",".git/HEAD"):
        expect(basis(path).returncode != 0, "must reject " + path)
    expect(basis("sample.txt", environment="").returncode != 0, "no environment")
    expect(basis("sample.txt", environment="unknown").returncode != 0, "unknown environment")
    expect(basis("sample.txt", against="pass").returncode != 0, "malformed digest")
    (packet / "state.json").write_text('{"base_commit":null}')
    expect(basis("sample.txt").returncode != 0, "missing base")
    (packet / "state.json").write_bytes(before["state.json"])
    expect(snapshot() == before, "basis must not change packet")
if errors:
    sys.exit("\n".join(errors))
PY

python3 -I -B - "$full" <<'PY'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
problems = []
contracts = (root / "docs/agent-configs/agent-mode-contracts.md").read_text(encoding="utf-8")
seats = ["@spec", "@gate", "@build", "@verify", "@audit", "@owner"]
labels = ["Duty", "Starts when", "Writes", "Never", "Exits", "By tier", "End of turn"]
if not contracts.startswith("# Seat Contracts\n"):
    problems.append("the contracts title is not 'Seat Contracts'")
heads = re.findall(r"^## `(@[a-z]+)`$", contracts, re.M)
if heads != seats:
    problems.append(f"seat sections {heads} != {seats}")
parts = re.split(r"^## ", contracts, flags=re.M)
for seat in seats:
    body = next((p for p in parts if p.startswith(f"`{seat}`\n")), "")
    found = re.findall(r"^- (Duty|Starts when|Writes|Never|Exits|By tier|End of turn):", body, re.M)
    if found != labels:
        problems.append(f"{seat} labels {found} != {labels}")
for old in ("## Planning Mode", "## Coding Mode", "## Reviewing Mode"):
    if old in contracts:
        problems.append(f"the contracts still have {old}")
if "## Project-Specific Seat Overrides\n\n<!-- BEGIN USER: mode-contracts:overrides -->" not in contracts:
    problems.append("the overrides heading or its USER marker changed")
for seat in ("spec", "gate", "build", "verify", "audit"):
    path = root / ".claude" / "commands" / f"{seat}.md"
    if not path.is_file():
        problems.append(f"missing .claude/commands/{seat}.md")
        continue
    text = path.read_text(encoding="utf-8")
    effort = "medium" if seat == "build" else "xhigh"
    if not re.match(r"---\ndescription: .+\nargument-hint: <task-id>\n"
                    rf"model: claude-opus-5-5\neffort: {effort}\n"
                    r"allowed-tools: Bash\(scripts/agent-seats.sh check:\*\)\n---\n", text):
        problems.append(f"{seat}.md: expected Opus 5.5 at {effort} and the seat command headers")
    if f'!`scripts/agent-seats.sh check {seat} --host claude --task "$ARGUMENTS"`' not in text:
        problems.append(f"{seat}.md does not check the packet's host for @{seat}")
    if f"section `@{seat}` of `docs/agent-configs/agent-mode-contracts.md`" not in " ".join(text.split()):
        problems.append(f"{seat}.md does not point to section @{seat}")
for old in ("planning", "coding", "reviewing"):
    for name in (f"{old}.md", f"{old}-full-flow.md"):
        if (root / ".claude" / "commands" / name).exists():
            problems.append(f".claude/commands/{name} is still generated")
reference = (root / "docs/agent-configs/agent-handoff-reference.md").read_text(encoding="utf-8")
for line in ("plan: <path> | none", "blocking_gaps: none | <spec findings only>",
             "resolved_in_plan: none | <technical findings and where the plan answers them>"):
    if line not in reference:
        problems.append(f"the gate-review.md template lacks: {line}")
for problem in problems:
    print(f"seat-contracts-test: FAIL: {problem}", file=sys.stderr)
sys.exit(1 if problems else 0)
PY

for name in spec gate build verify audit planning coding reviewing; do
  for suffix in .md -full-flow.md; do
    [[ ! -e "$TMP_ROOT/infra/.claude/commands/$name$suffix" ]] ||
      fail "infra generates .claude/commands/$name$suffix"
  done
done

# Codex: each Codex seat's seed points to its contract section; the old mode
# words exit 2 with the new name and never launch.
stubbin="$TMP_ROOT/bin"
codex_args="$TMP_ROOT/codex.args"
mkdir -p "$stubbin"
cat >"$stubbin/codex" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" >"$codex_args"
STUB
chmod +x "$stubbin/codex"
launch() {  # launch <codex-mode args...>; sets rc
  rc=0
  rm -f "$codex_args"
  (cd "$full" && env -u CODEX_HARNESS_SESSION -u AGENT_WORKSPACE_CONTEXT -u AGENT_HOST_SESSION_ID \
    -u CODEX_MODEL_OVERRIDE -u CODEX_USE_FALLBACK -u CODEX_REASONING_EFFORT CODEX_SKIP_CLOSEOUT=1 \
    PATH="$stubbin:$PATH" .codex/codex-mode.sh "$@") \
    >"$TMP_ROOT/launch.out" 2>"$TMP_ROOT/launch.err" </dev/null || rc=$?
}
# Simulate a user terminal first, then inject host markers explicitly.
unset CODEX_THREAD_ID
for seat in gate build verify; do
  launch "@$seat" x
  [[ "$rc" -eq 0 && -s "$codex_args" ]] || fail "@$seat launch (rc=$rc): $(cat "$TMP_ROOT/launch.err")"
  grep -qF "SEAT LOCK: @$seat" "$codex_args" || fail "@$seat seed lacks its seat lock"
  grep -qxF 'agents.enabled=false' "$codex_args" || fail "@$seat must disable native agents on launch"
  grep -qF 'Do not launch subagents' "$codex_args" || fail "@$seat must require a manual handoff"
  grep -qF "follow section @$seat of docs/agent-configs/agent-mode-contracts.md" "$codex_args" ||
    fail "@$seat seed does not point to its contract section"
  if grep -qF 'MODE LOCK' "$codex_args"; then
    fail "@$seat seed still carries a mode lock"
  fi
done

launch @gate --task reuse x
grep -Fq 'gate-review.md:2' "$codex_args" || fail "Codex must receive the current handoff"
CODEX_THREAD_ID=direct launch @gate --task reuse --exec x
[[ "$rc" -ne 0 && ! -e "$codex_args" ]] || fail "a direct Codex thread cannot launch --exec"
grep -qF 'nested Codex launch blocked' "$TMP_ROOT/launch.err" || fail "missing nested Codex warning"
CLAUDECODE=1 launch @gate --task reuse --exec x
[[ "$rc" -ne 0 && ! -e "$codex_args" ]] || fail "Claude must hand off instead of launching --exec"
grep -qF 'manual handoff' "$TMP_ROOT/launch.err" || fail "expected manual handoff advice"
CLAUDE_CODE_SESSION_ID=session launch run --exec x
[[ "$rc" -ne 0 && ! -e "$codex_args" ]] || fail "resuming --exec from Claude must be guarded too"
for pair in planning:@spec coding:@build reviewing:@verify; do
  launch "${pair%%:*}" x
  [[ "$rc" -eq 2 && ! -e "$codex_args" ]] || fail "${pair%%:*} must exit 2 without launching (rc=$rc)"
  grep -qF "removed: use ${pair#*:}" "$TMP_ROOT/launch.err" || fail "${pair%%:*} must name ${pair#*:}"
done
# The rescue handoff offers only what the launcher accepts.
if grep -qE 'planning|coding|reviewing' "$full/.claude/commands/codex/rescue.md"; then
  fail "the rescue command still offers a removed mode word"
fi
# Small and medium: the packet's @build implements, on the host the user picked;
# no surface says Claude implements on its own.
for doc in CLAUDE.md docs/agent-configs/agent-mode-contracts.md; do
  if grep -qF 'Claude implements the change' "$full/$doc" || grep -qF 'Claude implements only after' "$full/$doc"; then
    fail "$doc still says Claude implements a small or medium change by itself"
  fi
  grep -qF "packet's \`@build\`" "$full/$doc" || fail "$doc must say the packet's @build implements"
done
# A mode command the update kept (tracked by git or edited) gets a doctor warning.
printf '# planning\n' >"$full/.claude/commands/planning.md"
(cd "$full" && scripts/verify-ai-deps.sh </dev/null >"$TMP_ROOT/verify.out" 2>&1) || true
grep -qF "old mode command still here: .claude/commands/planning.md" "$TMP_ROOT/verify.out" ||
  fail "the verifier must name a kept mode command: $(grep -E 'WARN|FAIL' "$TMP_ROOT/verify.out" | head -5)"
rm -f "$full/.claude/commands/planning.md"
echo "seat-contracts-test: ok"
