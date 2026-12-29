#!/usr/bin/env bash
set -euo pipefail

# Packet seats (spec 2026-11-04 §H): a packet keeps its own seat arrangement,
# copied from the project roster at its first tier set; every change is logged
# with the user's words; the Codex launcher and the Claude seat check follow it.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/packet-seats.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

fail() {
  printf 'packet-seats-test: FAIL: %s\n' "$*" >&2
  exit 1
}

target="$TMP_ROOT/project"
mkdir -p "$target"
git -C "$target" init -q
printf '# project\n' >"$target/README.md"
git -C "$target" add README.md
git -C "$target" -c user.name=test -c user.email=test@example.invalid commit -qm init
if ! bash "$ROOT_DIR/agent-bootstrap/bootstrap-multi-agent-project.sh" --target "$target" --workflow full \
  >"$TMP_ROOT/generate.out" 2>&1 </dev/null; then
  cat "$TMP_ROOT/generate.out" >&2
  fail "generation failed"
fi

run() {  # run <command...>: sets rc, out and err for one call from the project root
  rc=0
  (cd "$target" && env -u CODEX_HARNESS_SESSION -u AGENT_WORKSPACE_CONTEXT -u AGENT_HOST_SESSION_ID "$@") \
    >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" </dev/null || rc=$?
  out="$(cat "$TMP_ROOT/out")"
  err="$(cat "$TMP_ROOT/err")"
}
seats() { run scripts/agent-seats.sh "$@"; }
has() {  # has <text> <phrase> <label>
  [[ "$1" == *"$2"* ]] || fail "$3: missing [$2] in [$1]"
}
field() {  # field <json file> <python expression over d>
  python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"
}
packet="$target/.agents/tasks"
project_sum="$(shasum -a 256 <"$target/docs/agent-configs/seats.json")"

# 1 The first tier set copies the roster and prints the tier's seats; later sets add nothing.
run scripts/agent-guard.sh tier set medium --task p1 --by @spec
[[ "$rc" -eq 0 ]] || fail "tier set (rc=$rc): $err"
has "$out" "Seats for medium: @spec claude → @build codex (gpt-6.3-astra) → @verify codex (gpt-6.3-astra)" "tier set seat line"
has "$out" "@build codes on codex; the user can move it: scripts/agent-seats.sh set build --host claude --task p1 --reason" "tier set names how to move @build"
[[ "$(field "$packet/p1/seats.json" 'd["schema"], len(d["history"]), d["history"][0]["change"], d["history"][0]["by"]')" == \
  "('agent-packet-seats/v1', 1, 'snapshot', '@spec')" ]] || fail "first tier set snapshot: $(cat "$packet/p1/seats.json")"
run scripts/agent-guard.sh tier set large --task p1 --by @spec
has "$out" "Seats for large: @spec claude → @gate codex (gpt-6.3-astra)" "second tier set seat line"
run scripts/agent-guard.sh tier mode standalone --task p1
[[ "$rc" -eq 0 ]] || fail "select standalone before seat work"
[[ "$(field "$packet/p1/seats.json" 'len(d["history"])')" == 1 ]] || fail "a second tier set added a snapshot"

# 2 show groups the seats by host.
seats show --task p1
has "$out" "- Claude: @spec @audit" "show Claude seats"
has "$out" "- Codex: @gate (gpt-6.3-astra xhigh) @build (gpt-6.3-astra xhigh) @verify (gpt-6.3-astra xhigh)" "show Codex seats"
has "$out" "Seats for large:" "show tier line"
has "$out" "Changes: 0" "show change count"

# 3 A preset changes the packet only, and only once.
seats use claude --task p1 --reason "all on Claude"
[[ "$rc" -eq 0 ]] || fail "use claude (rc=$rc): $err"
[[ "$(field "$packet/p1/seats.json" 'sorted({o["host"] for s, o in d["seats"].items() if s != "owner"}), d["history"][-1]["reason"], d["history"][-1]["change"]')" == \
  "(['claude'], 'all on Claude', 'preset claude')" ]] || fail "use claude result: $(cat "$packet/p1/seats.json")"
[[ "$(shasum -a 256 <"$target/docs/agent-configs/seats.json")" == "$project_sum" ]] || fail "a packet change wrote the project seats.json"
seats use claude --task p1 --reason "again"
has "$out" "already has that arrangement" "no-op preset"
[[ "$(field "$packet/p1/seats.json" 'len(d["history"])')" == 2 ]] || fail "a no-op preset was logged"
cp "$packet/p1/seats.json" "$TMP_ROOT/before-set.json"

# 4 One seat: from and to name only that seat.
seats set build --host codex --model gpt-5.6-luna --effort xhigh --task p1 --reason "Codex builds"
[[ "$rc" -eq 0 ]] || fail "set build (rc=$rc): $err"
[[ "$(field "$packet/p1/seats.json" 'sorted(d["history"][-1]["to"]), d["history"][-1]["change"]')" == "(['build'], 'seat build')" ]] ||
  fail "set build entry: $(cat "$packet/p1/seats.json")"

# 5 codex: a seat keeps its Codex occupant, else takes its project one on Codex, else @verify's.
seats use codex --task p1 --reason "all on Codex"
[[ "$(field "$packet/p1/seats.json" 'd["seats"]["spec"]["model"], d["seats"]["build"]["model"], d["seats"]["gate"]["model"], d["seats"]["audit"]["model"]')" == \
  "('gpt-6.3-astra', 'gpt-5.6-luna', 'gpt-6.3-astra', 'gpt-6.3-astra')" ]] || fail "use codex result: $(cat "$packet/p1/seats.json")"

# 6 check: ok, or STOP with the way out.
seats check spec --host claude --task p1
[[ "$rc" -eq 1 && "$out" == STOP:* ]] || fail "check on the wrong host must STOP (rc=$rc): $out"
has "$out" ".codex/codex-mode.sh @spec --task p1" "STOP names the launcher"
seats check spec --host codex --task p1
[[ "$rc" -eq 0 && "$out" == ok:* ]] || fail "check on the right host (rc=$rc): $out"

# 7 Usage errors write nothing.
cp "$packet/p1/seats.json" "$TMP_ROOT/p1.json"
for argv in "use claude --task p1" "use claude --reason r" "use all --task p1 --reason r" \
  "set build --host claude --reason r" "use claude --task P1 --reason r" "check spec --task p1"; do
  # shellcheck disable=SC2086 # split on purpose
  seats $argv
  [[ "$rc" -ne 0 ]] || fail "'$argv' must fail"
  cmp -s "$packet/p1/seats.json" "$TMP_ROOT/p1.json" || fail "'$argv' changed the packet"
done
[[ "$(shasum -a 256 <"$target/docs/agent-configs/seats.json")" == "$project_sum" ]] || fail "a usage error wrote the project seats.json"

# 8 The log is append-only and prints oldest first.
python3 -I - "$TMP_ROOT/before-set.json" "$packet/p1/seats.json" <<'PY' || fail "history is not append-only"
import json, sys
old, new = (json.load(open(p))["history"] for p in sys.argv[1:])
assert new[:len(old)] == old and len(new) == len(old) + 2, (old, new)
PY
seats history --task p1
[[ "$(wc -l <<<"$out")" -eq 4 ]] || fail "history must print 4 lines: $out"
[[ "$(sed -n '1p' <<<"$out")" == *"snapshot: first tier set"* && "$(sed -n '4p' <<<"$out")" == *"preset codex: all on Codex"* ]] ||
  fail "history order: $out"

# 9 A project model change leaves the packet's model, effort and history intact.
cp "$target/docs/agent-configs/seats.json" "$TMP_ROOT/project-seats.json"
cp "$target/AGENTS.md" "$TMP_ROOT/agents.md"
seats set build --host codex --model gpt-6-astra --effort ultra
[[ "$rc" -eq 0 ]] || fail "change project build model: $err"
seats resolve build --task p1
[[ "$rc" -eq 0 && "$(sed -n '5p;6p' <<<"$out" | tr '\n' ' ')" == "gpt-5.6-luna xhigh " ]] ||
  fail "project defaults overrode the packet's build model or effort: $out"
cmp -s "$TMP_ROOT/p1.json" "$packet/p1/seats.json" || fail "a project model change rewrote the packet"

# 9b codex refuses when the project has no Codex reviewer to lend.
mkdir -p "$packet/p2"
seats use claude --task p2 --reason r
seats set gate --host claude
seats set verify --host claude
seats use codex --task p2 --reason r
[[ "$rc" -eq 1 ]] || fail "the codex preset without a Codex reviewer to lend must refuse (rc=$rc)"
has "$err" "set spec --host codex --model <id> --task p2" "codex refusal names set"
cp "$TMP_ROOT/project-seats.json" "$target/docs/agent-configs/seats.json"
cp "$TMP_ROOT/agents.md" "$target/AGENTS.md"

# 10 An old packet without a seats file follows the project roster.
mkdir -p "$packet/old"
printf '{"status": "open", "phase": "analysis"}\n' >"$packet/old/state.json"
seats show --task old
has "$out" "follows the project roster" "old packet show"
seats resolve gate --task old
[[ "$(sed -n '4p;5p' <<<"$out" | tr '\n' ' ')" == "codex gpt-6.3-astra " ]] || fail "old packet resolve: $out"
rm -rf "$packet/old"
# 10b A task with no packet yet (what /spec <id> starts) follows the project roster; reads create nothing.
seats check spec --host claude --task brand-new
[[ "$rc" -eq 0 && "$out" == "ok: @spec sits on claude for the project roster"* ]] ||
  fail "check on a task with no packet yet (rc=$rc): $out $err"
seats resolve gate --task brand-new
[[ "$rc" -eq 0 && "$(sed -n '4p;5p' <<<"$out" | tr '\n' ' ')" == "codex gpt-6.3-astra " ]] ||
  fail "resolve on a task with no packet yet (rc=$rc): $out $err"
[[ ! -e "$packet/brand-new" ]] || fail "a read on a new task must not create its packet"

# 11 The Codex launcher follows the packet: seed, lock, run, refusal, default packet.
stubbin="$TMP_ROOT/bin"
codex_args="$TMP_ROOT/codex.args"
mkdir -p "$stubbin"
cat >"$stubbin/codex" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" >"$codex_args"
STUB
chmod +x "$stubbin/codex"
launch() {
  rm -f "$codex_args"
  run env CODEX_SKIP_CLOSEOUT=1 PATH="$stubbin:$PATH" .codex/codex-mode.sh "$@"
}
launch @spec --task p1 x
[[ "$rc" -eq 0 && -s "$codex_args" ]] || fail "@spec on the packet's Codex seat must launch (rc=$rc): $err"
grep -qF "SEAT LOCK: @spec · phase analysis · packet p1 ·" "$codex_args" || fail "the seed must name packet p1"
grep -qx 'task=p1' "$target/.codex-mode-lock" || fail "the lock must keep task=p1"
launch run x
grep -qF "· packet p1 ·" "$codex_args" || fail "run must keep the locked packet"
seats use claude --task p1 --reason "back to Claude"
launch @build --task p1 x
[[ "$rc" -eq 2 && ! -e "$codex_args" ]] || fail "a seat the packet gives Claude must exit 2 without launching (rc=$rc)"
has "$err" "seat @build sits on claude for packet p1" "launcher refusal names the packet"
seats use project --task p1 --reason "the project roster"
rm -f "$target/.codex-mode-lock"
launch @gate x
grep -qF "· packet p1 ·" "$codex_args" || fail "the only open packet must be used without --task: $(cat "$codex_args")"
if grep -q '^task=' "$target/.codex-mode-lock"; then
  fail "a packet picked without --task must not go into the lock"
fi
launch @gate --task p1 x
run .codex/codex-mode.sh status
has "$out" "Locked packet: p1" "status names the locked packet"
seats set gate --host codex --model gpt-5.6-luna --effort xhigh --task p1 --reason "different gate"
# @build of a large packet starts on a gate review that counts.
launch @build --task p1 x
[[ "$rc" -eq 1 && ! -e "$codex_args" ]] || fail "@build of a large packet without a gate review must not launch (rc=$rc)"
has "$err" "starts on a @gate review that counts, and the latest gate review is absent" "the launcher's stop names the gate review"
printf '## Attempt 1\n\nsufficient_for_coding_model: yes\n' >"$packet/p1/gate-review.md"
launch @build --task p1 x
grep -qF "model_overlap=verify" "$codex_args" || fail "the overlap fact must come from the packet: $(cat "$codex_args")"
rm -f "$packet/p1/gate-review.md"
seats use project --task p1 --reason "the project roster"
mkdir -p "$packet/p3"
printf '{"status": "open"}\n' >"$packet/p3/state.json"
launch @gate x
has "$err" "several open packets (p1, p3)" "several open packets note"
if grep -qF "· packet p" "$codex_args"; then
  fail "with two open packets the project roster must decide"
fi
# The Claude check applies the same rule as the launcher: the project roster, with the note.
seats check gate --host codex
[[ "$rc" -eq 0 && "$out" == *"ok: @gate sits on codex for the project roster"* ]] ||
  fail "check without a task on several packets must use the project roster (rc=$rc): $out"
has "$out" "several open packets (p1, p3); pass --task <id>" "check note on several packets"
seats check gate --host claude
[[ "$rc" -eq 1 && "$out" == *"STOP: @gate sits on codex"*"for the project roster"* ]] ||
  fail "check on the wrong host for the project roster must STOP (rc=$rc): $out"
rm -rf "$packet/p3"
launch @gate --task brand-new x
if [[ "$rc" -ne 0 ]] || ! grep -qF "· packet brand-new ·" "$codex_args"; then
  fail "a task with no packet yet must launch on the project roster (rc=$rc): $err"
fi
rm -f "$target/.codex-mode-lock"

# 12a A catalog change never locks a packet: show warns, use project repairs it.
mkdir -p "$packet/p5"
seats use codex --task p5 --reason r
python3 -I - "$packet/p5/seats.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
doc["seats"]["spec"]["model"] = "gpt-retired"
json.dump(doc, open(sys.argv[1], "w"), indent=2)
PY
seats show --task p5
[[ "$rc" -eq 0 ]] || fail "show must read a packet whose model left the catalog (rc=$rc): $err"
has "$err" "use project --task p5 repairs it" "show warns about the stale model"
seats use project --task p5 --reason repair
[[ "$rc" -eq 0 && "$(field "$packet/p5/seats.json" 'd["seats"]["spec"]["host"]')" == claude ]] || fail "use project must repair the packet (rc=$rc): $err"
# 12b A packet seats file is never a link.
mkdir -p "$packet/p6"
ln -s ../../../docs/agent-configs/planted.json "$packet/p6/seats.json"
seats use claude --task p6 --reason r
[[ "$rc" -ne 0 && ! -e "$target/docs/agent-configs/planted.json" ]] || fail "a linked seats file must be refused (rc=$rc)"
seats use project --task p6 --reason r
[[ "$rc" -ne 0 && -L "$packet/p6/seats.json" ]] || fail "use project must not replace a linked seats file (rc=$rc)"
rm -rf "$packet/p6" "$packet/p5"
# 12c A broken packet seats file: show names the repair, the launcher points at the
# packet (not at the project file), and use project rewrites it, keeping the bad copy.
mkdir -p "$packet/p7"
printf '{"status": "open"}\n' >"$packet/p7/state.json"
printf '{broken\n' >"$packet/p7/seats.json"
seats show --task p7
[[ "$rc" -ne 0 ]] || fail "show must refuse a broken packet seats file"
has "$err" "use project --task p7" "show names the repair"
launch @gate --task p7 x
[[ "$rc" -ne 0 && ! -e "$codex_args" ]] || fail "the launcher must refuse a broken packet (rc=$rc)"
has "$err" "use project --task p7" "launcher names the packet repair"
[[ "$err" != *"validate or reset"* ]] || fail "a broken packet must not point at the project reset: $err"
seats use project --task p7 --reason "the file broke"
[[ "$rc" -eq 0 ]] || fail "use project must repair a broken packet seats file (rc=$rc): $err"
[[ "$(field "$packet/p7/seats.json" '[(e["change"], e["reason"]) for e in d["history"]]')" == "[('repair', 'the file broke')]" ]] ||
  fail "the repair must start a new trail: $(cat "$packet/p7/seats.json")"
compgen -G "$packet/p7/seats.json.broken-*" >/dev/null || fail "the broken file must be kept beside the packet"
seats use claude --task p7 --reason r
[[ "$rc" -eq 0 ]] || fail "after the repair the packet takes changes (rc=$rc): $err"
# 12d A history entry with the right keys but wrong values is refused, never a traceback.
python3 -I - "$packet/p7/seats.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
doc["history"][-1]["to"] = None
doc["history"][-1]["from"] = {}
json.dump(doc, open(sys.argv[1], "w"), indent=2)
PY
seats history --task p7
[[ "$rc" -ne 0 && "$err" != *Traceback* ]] || fail "a malformed history entry must be refused cleanly (rc=$rc): $err"
has "$err" "history" "the refusal names the history"
rm -rf "$packet/p7"

# 12 The first state's owner follows the packet's @spec.
mkdir -p "$packet/p4"
seats use codex --task p4 --reason "Codex leads"
run scripts/agent-guard.sh tier set small --task p4
has "$out" "Seats for small: @spec codex (gpt-6.3-astra) → @build codex (gpt-6.3-astra), which plans, builds and verifies" "small seat line"
[[ "$(field "$packet/p4/state.json" 'd["owner"]')" == codex ]] || fail "the state owner must follow the packet's @spec"

# 13 tier close prints the final arrangement; a closed packet's seats no longer change.
# p1 is large with no review passed, so the close carries the user's reason.
run scripts/agent-guard.sh tier close --task p1
[[ "$rc" -ne 0 ]] || fail "a large packet with no review passed must not close without a reason"
run scripts/agent-guard.sh tier close --task p1 --reason "the user says it is done"
[[ "$rc" -eq 0 ]] || fail "tier close with a reason (rc=$rc): $err"
has "$out" "Seats at close: Claude: @spec @audit · Codex:" "close line"
has "$out" "(7 changes)" "close line count"
seats use claude --task p1 --reason late
[[ "$rc" -ne 0 ]] || fail "a closed packet must refuse a change"
has "$err" "is closed" "closed packet refusal"

# 14 The @build close-out checks the packet it was launched for.
mkdir -p "$packet/p10"
printf '{"status": "open"}\n' >"$packet/p10/state.json"
rm -f "$codex_args"
run env PATH="$stubbin:$PATH" .codex/codex-mode.sh @build --task p10 x
has "$err" "@build close-out: scripts/agent-guard.sh pre-final --run-verify --task p10" "close-out names the packet"

# 15 --exec runs the seat with codex exec: no -a, no stdin, the last message in the packet.
execbin="$TMP_ROOT/execbin"
mkdir -p "$execbin"
cat >"$execbin/codex" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" >"$codex_args"
cat >"$TMP_ROOT/codex.stdin"
answer=""
while [[ "\$#" -gt 0 ]]; do
  [[ "\$1" != -o ]] || answer="\$2"
  shift
done
[[ -z "\$answer" ]] || printf 'verdict: pass\n' >"\$answer"
exit "\${STUB_RC:-0}"
STUB
chmod +x "$execbin/codex"
printf 'text from the caller\n' >"$TMP_ROOT/stdin.txt"
exec_launch() {  # exec_launch <launcher args...>: stdin is a file with text
  rm -f "$codex_args" "$TMP_ROOT/codex.stdin"
  rc=0
  (cd "$target" && env -u CODEX_HARNESS_SESSION -u CODEX_THREAD_ID -u AGENT_WORKSPACE_CONTEXT -u AGENT_HOST_SESSION_ID \
    STUB_RC="${STUB_RC:-0}" PATH="$execbin:$PATH" .codex/codex-mode.sh "$@") \
    >"$TMP_ROOT/out" 2>"$TMP_ROOT/err" <"$TMP_ROOT/stdin.txt" || rc=$?
  out="$(cat "$TMP_ROOT/out")"
  err="$(cat "$TMP_ROOT/err")"
}
exec_answer() { grep -x -A1 -- -o "$codex_args" | tail -n 1; }
exec_launch @gate --task p10 --exec "review the plan"
[[ "$rc" -eq 0 && -s "$codex_args" ]] || fail "--exec must launch (rc=$rc): $err"
[[ "$(head -n 1 "$codex_args")" == exec ]] || fail "--exec must run codex exec: $(head -n 3 "$codex_args")"
! grep -qx -- -a "$codex_args" || fail "codex exec takes no -a: $(cat "$codex_args")"
grep -qx workspace-write "$codex_args" || fail "--exec keeps the full-flow sandbox"
grep -qx "review the plan" "$codex_args" || fail "--exec must pass the prompt"
grep -qF "SEAT LOCK: @gate · phase technical_review · packet p10 ·" "$codex_args" || fail "--exec keeps the seat seed: $(cat "$codex_args")"
[[ "$(exec_answer)" == *"/.agents/tasks/p10/codex-exec/"*"-gate.md" ]] || fail "the answer must go to the packet: $(exec_answer)"
[[ "$(cat "$(exec_answer)")" == "verdict: pass" ]] || fail "the answer file must hold Codex's last message"
has "$err" "Codex answer: .agents/tasks/p10/codex-exec/" "the launcher names the answer file"
has "$err" "approval=never" "the summary shows that codex exec never asks"
[[ -e "$TMP_ROOT/codex.stdin" && ! -s "$TMP_ROOT/codex.stdin" ]] || fail "codex exec must not read the caller's stdin"
# Codex's exit code comes back; a missing answer is named.
STUB_RC=3 exec_launch @gate --task p10 --exec --read-only x
[[ "$rc" -eq 3 ]] || fail "--exec must return Codex's exit code (rc=$rc)"
grep -qx read-only "$codex_args" || fail "--exec keeps the read-only sandbox"
! grep -qx -- -a "$codex_args" || fail "a read-only exec takes no -a"
# A task with no packet yet: the answer goes to .agents/state, no packet folder appears.
exec_launch @gate --task brand-x --exec x
[[ "$rc" -eq 0 && "$(exec_answer)" == *"/.agents/state/codex-exec/"*"-brand-x-gate.md" ]] ||
  fail "a task with no packet must answer into .agents/state (rc=$rc): $(exec_answer)"
[[ ! -e "$packet/brand-x" ]] || fail "--exec must not create a packet folder"
# @build still runs its close-out after codex exec.
exec_launch @build --task p10 --exec x
has "$err" "Codex answer: .agents/tasks/p10/codex-exec/" "@build --exec names the answer"
has "$err" "@build close-out: scripts/agent-guard.sh pre-final --run-verify --task p10" "@build --exec runs the close-out"

echo "packet-seats-test: ok"
