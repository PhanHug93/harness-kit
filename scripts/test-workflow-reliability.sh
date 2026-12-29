#!/usr/bin/env bash
set -euo pipefail

# tier advance, the tier's pending reviews, the host on tier records, edit
# guard events and the doctor's hooks-off checks
# (docs/superpowers/specs/2026-12-23-workflow-improvement-design.md).
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TMP_ROOT="$(mktemp -d)"
trap 'chflags -R nouchg "$TMP_ROOT" 2>/dev/null || true; chmod -R u+w "$TMP_ROOT" 2>/dev/null || true; rm -rf "$TMP_ROOT"' EXIT
# TEST_KEEP_GOING=1 lists every failure instead of stopping at the first.
fail() {
  printf 'workflow-reliability-test: FAIL: %s\n' "$*" >&2
  [[ "${TEST_KEEP_GOING:-}" == 1 ]] || exit 1
  echo x >>"$TMP_ROOT/failures"
}

target="$(mktemp -d "$TMP_ROOT/target.XXXXXX")"
git -C "$target" init -q -b main || fail "git init failed"
git -C "$target" config user.name "Test" || fail "git config user.name failed"
git -C "$target" config user.email "test@example.invalid" || fail "git config user.email failed"
mkdir -p "$target/src"
printf 'export const a = 1;\n' >"$target/src/app.ts"
git -C "$target" add src/app.ts || fail "git add failed"
git -C "$target" commit -q -m init || fail "git commit failed"
bash "$ROOT_DIR/agent-bootstrap/bootstrap-multi-agent-project.sh" \
  --target "$target" --workflow full --project-name flow-fixture >/dev/null || fail "bootstrap failed"

# No host variables: the commands below run as a plain terminal.
plain=(env -u CLAUDECODE -u CLAUDE_CODE_SESSION_ID -u CODEX_THREAD_ID -u CODEX_HARNESS_SESSION
  -u AGENT_HOST_SESSION_ID -u AGENT_ORCH_PARENT)
tier() { (cd "$target" && "${plain[@]}" scripts/agent-guard.sh tier "$@"); }
guard() { (cd "$target" && "${plain[@]}" scripts/agent-guard.sh "$@"); }

# field <task> <file> <dotted.path>: one value of a packet file (-1 = last item).
field() {
  python3 - "$target/.agents/tasks/$1/$2" "$3" <<'PY'
import json, sys
value = json.load(open(sys.argv[1], encoding="utf-8"))
for part in sys.argv[2].split("."):
    value = value[int(part)] if isinstance(value, list) else value.get(part)
print(json.dumps(value) if isinstance(value, (dict, list)) or value is None else value)
PY
}
is() { [[ "$1" == "$2" ]] || fail "$3: expected '$2', got '$1'"; }
# at <task> <phase> <seat> <owner> <status>
at() {
  is "$(field "$1" state.json phase)" "$2" "$1 phase"
  is "$(field "$1" state.json seat)" "$3" "$1 seat"
  is "$(field "$1" state.json owner)" "$4" "$1 owner"
  is "$(field "$1" state.json status)" "$5" "$1 status"
}
# refused <label> <text the message holds> <tier arguments...>
refused() {
  local label="$1" needle="$2" rc=0 out
  shift 2
  out="$(tier "$@" 2>&1)" || rc=$?
  [[ "$rc" -eq 1 && "$out" == *"$needle"* ]] || fail "$label: expected a refusal holding '$needle' (got $rc): $out"
}
# review <task> <file> <key> <value> [attempt]
# audit-review.md names its attempts "Cross-review attempt".
review() {
  local head="Attempt"
  [[ "$2" != audit-review.md ]] || head="Cross-review attempt"
  printf '## %s %s\n\n%s: %s\n' "$head" "${5:-1}" "$3" "$4" >"$target/.agents/tasks/$1/$2"
}
# verifying <task>: a medium packet in standalone mode, at verification.
verifying() {
  tier set medium --task "$1" >/dev/null || fail "tier set medium $1"
  tier mode standalone --task "$1" >/dev/null || fail "tier mode standalone $1"
  { tier advance --task "$1" >/dev/null && tier advance --task "$1" >/dev/null; } || fail "$1 to verification"
}

# ---- tier advance: small ----
tier set small --task s1 >/dev/null || fail "tier set small"
at s1 analysis @spec claude open
out="$(tier advance --task s1)" || fail "small: analysis -> implementation"
[[ "$out" == *"Phase: analysis -> implementation (task s1)"* ]] || fail "advance must print the move: $out"
[[ "$out" == *"Next: @build"* ]] || fail "advance must name the next seat: $out"
at s1 implementation @build codex open
is "$(field s1 tier.json history.-1.event)" advance "history event"
is "$(field s1 tier.json history.-1.from)" analysis "history from"
is "$(field s1 tier.json history.-1.to)" implementation "history to"
is "$(field s1 tier.json history.-1.host)" terminal "history host"
is "$(field s1 tier.json history.-1.printed_by)" @spec "the seat that leaves the phase moves it"
out="$(tier advance --task s1)" || fail "small: implementation -> resolution"
at s1 resolution @owner user awaiting_user
[[ "$out" == *"tier close --task s1"* ]] || fail "resolution must name tier close: $out"
refused "nothing follows resolution" "tier close" advance --task s1
refused "leaving resolution needs the user's words" "--reason" advance --task s1 --to implementation
tier advance --task s1 --to implementation --reason "user: one more pass" >/dev/null || fail "resolution -> implementation"
at s1 implementation @build codex open
is "$(field s1 state.json revision_rounds)" 0 "rounds after the user's decision"
is "$(field s1 state.json escalation_reason)" null "escalation reason after leaving resolution"
refused "a phase off the small path" "small" advance --task s1 --to verification --reason x
tier advance --task s1 --action "ship the fix" >/dev/null || fail "small: back to resolution"
is "$(field s1 state.json requested_action)" "ship the fix" "--action"

# ---- tier advance: medium, revision rounds, reviews ----
tier set medium --task m1 >/dev/null || fail "tier set medium"
tier advance --task m1 >/dev/null || fail "medium: analysis -> implementation"
tier advance --task m1 >/dev/null || fail "medium: implementation -> verification"
at m1 verification @verify codex open
refused "forward without a passing review" "verify-review.md" advance --task m1
[[ "$(tier advance --task m1 2>&1 || true)" == *"--reason"* ]] || fail "the refusal must name --reason"
at m1 verification @verify codex open
review m1 verify-review.md verdict changes_required
out="$(tier advance --task m1 --to implementation)" || fail "verification -> implementation"
[[ "$out" == *"revision round 1 of 2"* ]] || fail "a return must print the round: $out"
is "$(field m1 state.json revision_rounds)" 1 "round 1"
tier advance --task m1 >/dev/null || fail "round 1: back to verification"
tier advance --task m1 --to implementation >/dev/null || fail "second return"
is "$(field m1 state.json revision_rounds)" 2 "round 2"
tier advance --task m1 >/dev/null || fail "round 2: back to verification"
refused "a third return" "--to resolution" advance --task m1 --to implementation
at m1 verification @verify codex open
review m1 verify-review.md verdict pass 2
tier advance --task m1 >/dev/null || fail "medium: verification -> resolution"
at m1 resolution @owner user awaiting_user
is "$(field m1 tier.json history.-1.overrode)" null "a passing review is not overridden"

tier set medium --task m2 >/dev/null || fail "tier set medium m2"
{ tier advance --task m2 >/dev/null && tier advance --task m2 >/dev/null; } || fail "m2 to verification"
err="$(tier advance --task m2 --reason "user: reviewed in the PR" 2>&1 >/dev/null)" || fail "forward with a reason"
[[ "$err" == *"@verify"* ]] || fail "going past a review must warn: $err"
at m2 resolution @owner user awaiting_user
is "$(field m2 tier.json history.-1.overrode)" '["@verify"]' "the review that was passed over"
is "$(field m2 tier.json history.-1.reason)" "user: reviewed in the PR" "the reason of the move"

# escalation needs a reason and keeps it
tier set medium --task m3 >/dev/null || fail "tier set medium m3"
tier advance --task m3 >/dev/null || fail "m3 to implementation"
refused "escalation without a reason" "--reason" advance --task m3 --to resolution
tier advance --task m3 --to resolution --reason "blocked: the API key is missing" >/dev/null || fail "escalate"
at m3 resolution @owner user awaiting_user
is "$(field m3 state.json escalation_reason)" "blocked: the API key is missing" "escalation reason"

# ---- tier advance: large ----
tier set large --task l1 >/dev/null || fail "tier set large"
refused "large skips no gate" "technical_review" advance --task l1 --to implementation
tier advance --task l1 >/dev/null || fail "large: analysis -> technical_review"
at l1 technical_review @gate codex open
refused "build without a gate approval" "gate-review.md" advance --task l1
review l1 gate-review.md sufficient_for_coding_model yes
tier advance --task l1 >/dev/null || fail "large: technical_review -> implementation"
at l1 implementation @build codex open
tier advance --task l1 --to technical_review >/dev/null || fail "plan gap goes back to @gate"
is "$(field l1 state.json revision_rounds)" 0 "a plan gap is not a revision round"
# The move back recorded the gate attempt it found: only a new one counts.
refused "an old gate approval after a plan gap" "outdated" advance --task l1
printf '\n## Attempt 2\n\nsufficient_for_coding_model: yes\n' >>"$target/.agents/tasks/l1/gate-review.md"
tier advance --task l1 >/dev/null || fail "gate -> build again"
tier advance --task l1 >/dev/null || fail "large: implementation -> verification"
review l1 verify-review.md verdict pass
tier advance --task l1 >/dev/null || fail "large: verification -> cross_review"
at l1 cross_review @audit claude open
refused "resolution before any audit" "audit-review.md has no passing latest attempt (absent)" advance --task l1
review l1 audit-review.md verdict changes_required
refused "resolution past a negative audit" "audit-review.md has no passing latest attempt (negative)" advance --task l1
tier advance --task l1 --to implementation >/dev/null || fail "audit -> implementation"
is "$(field l1 state.json revision_rounds)" 1 "an audit return is a revision round"

# ---- tier advance: the printed move names two phases, never a verdict ----
verifying p3
review p3 verify-review.md verdict pass
is "$(tier advance --task p3 | sed -n 1p)" "Phase: verification -> resolution (task p3)" "the move past a passed review"
verifying p4
review p4 verify-review.md verdict changes_required
is "$(tier advance --task p4 --reason "user: accepted as it is" 2>/dev/null | sed -n 1p)" \
  "Phase: verification -> resolution (task p4)" "the move past a negative review"
tier set large --task p5 >/dev/null || fail "tier set large p5"
tier advance --task p5 >/dev/null || fail "p5 to technical_review"
review p5 gate-review.md sufficient_for_coding_model yes
is "$(tier advance --task p5 | sed -n 1p)" "Phase: technical_review -> implementation (task p5)" "the move past the gate"
tier advance --task p5 >/dev/null || fail "p5 to verification"
review p5 verify-review.md verdict pass
is "$(tier advance --task p5 | sed -n 1p)" "Phase: verification -> cross_review (task p5)" "the move to the audit"
review p5 audit-review.md verdict pass
is "$(tier advance --task p5 | sed -n 1p)" "Phase: cross_review -> resolution (task p5)" "the move past the audit"
python3 - "$target/.agents/tasks/p5/state.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["phase"] = []; json.dump(d, open(p, "w"), indent=2)
PY
is "$(tier advance --task p5 --to analysis --reason "repair: damaged phase" 2>/dev/null | sed -n 1p)" \
  "Phase: [] -> analysis (task p5)" "a repair prints what state.json held"

# ---- tier advance: repair, missing files, hosts ----
python3 - "$target/.agents/tasks/l1/state.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["phase"] = "released"; d["status"] = "in_progress"
d["note"] = "kept"; json.dump(d, open(p, "w"), indent=2)
PY
refused "an unknown phase" "--to" advance --task l1
refused "a repair needs a reason" "--reason" advance --task l1 --to resolution
tier advance --task l1 --to resolution --reason "repair: the phase was set by hand" >/dev/null || fail "repair"
at l1 resolution @owner user awaiting_user
is "$(field l1 state.json note)" kept "other state fields are kept"
refused "no tier record" "tier set" advance --task nothing-here
tier set small --task s2 >/dev/null || fail "tier set small s2"
rm "$target/.agents/tasks/s2/state.json"
tier advance --task s2 >/dev/null || fail "a missing state.json is written first"
at s2 implementation @build codex open
(cd "$target" && "${plain[@]}" CLAUDECODE=1 scripts/agent-guard.sh tier advance --task s2 >/dev/null) || fail "advance on Claude"
is "$(field s2 tier.json history.-1.host)" claude "host claude"
(cd "$target" && "${plain[@]}" CODEX_THREAD_ID=thread-1 scripts/agent-guard.sh tier close --task s2 >/dev/null) || fail "close on Codex"
is "$(field s2 tier.json history.-1.host)" codex "host codex"
is "$(field s2 tier.json history.0.host)" terminal "tier set records the host too"
is "$(field s2 state.json closed_by)" user "closed_by stays the user's decision"
refused "a closed packet" "closed" advance --task s2
out="$(guard tier 2>&1 || true)"
[[ "$out" == *"tier advance --task <id>"* ]] || fail "usage must list tier advance: $out"

# ---- tier advance: interrupted writes, damaged state, roster, mode ----
# moves <task>: the advance entries of the history, as from>to words.
moves() {
  python3 - "$target/.agents/tasks/$1/tier.json" <<'PY'
import json, sys
print(" ".join("%s>%s" % (e.get("from"), e.get("to"))
               for e in json.load(open(sys.argv[1], encoding="utf-8"))["history"] if e.get("event") == "advance"))
PY
}
# edit <task> <file> <python statement on d>
edit() {
  python3 - "$target/.agents/tasks/$1/$2" "$3" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p, encoding="utf-8")); exec(sys.argv[2])
json.dump(d, open(p, "w", encoding="utf-8"), indent=2)
PY
}
# The history is written first. A move recorded there whose state.json write
# failed is finished by the same command: one move, one entry.
# On disk that is the entry with "applied": false.
torn='e = dict(d["history"][-1], event="advance", applied=False, printed_by="@spec", recorded_by="@spec", reason=None, answer=None); e["from"], e["to"] = "analysis", "implementation"; d["history"].append(e)'
tier set medium --task h1 >/dev/null || fail "tier set medium h1"
edit h1 tier.json "$torn"
out="$(tier advance --task h1 2>&1)" || fail "finishing a recorded move: $out"
[[ "$out" == *"finishing the move"* ]] || fail "finishing a recorded move must say so: $out"
at h1 implementation @build codex open
is "$(moves h1)" "analysis>implementation" "a finished move is not recorded twice"
is "$(field h1 tier.json history.-1.applied)" null "a finished move loses its mark"
tier advance --task h1 >/dev/null || fail "the move after a finished one"
is "$(moves h1)" "analysis>implementation implementation>verification" "the next move is a new entry"
# Another target than the recorded one is a new move.
tier set medium --task h2 >/dev/null || fail "tier set medium h2"
edit h2 tier.json "$torn"
tier advance --task h2 --to resolution --reason "user: stop here" >/dev/null 2>&1 || fail "another move after a recorded one"
at h2 resolution @owner user awaiting_user
is "$(moves h2)" "analysis>implementation analysis>resolution" "both moves stay in the history"
is "$(field h2 tier.json history.-2.applied)" False "the move state.json never got stays marked"
is "$(field h2 tier.json history.-1.applied)" null "the move state.json got carries no mark"
# The same with a write that really fails (macOS: an immutable file).
if command -v chflags >/dev/null 2>&1; then
  for locked in tier.json state.json; do
    task="w-${locked%.json}"
    tier set medium --task "$task" >/dev/null || fail "tier set medium $task"
    chflags uchg "$target/.agents/tasks/$task/$locked"
    rc=0
    tier advance --task "$task" >/dev/null 2>&1 || rc=$?
    chflags nouchg "$target/.agents/tasks/$task/$locked"
    [[ "$rc" -ne 0 ]] || fail "a failed write of $locked must fail the move"
    tier advance --task "$task" >/dev/null 2>&1 || fail "the move after a failed write of $locked"
    at "$task" implementation @build codex open
    is "$(moves "$task")" "analysis>implementation" "one move after a failed write of $locked"
  done
fi
# stall <task> <advance arguments...>: the move reaches the history and not
# state.json. With chflags (macOS) the write really fails; elsewhere the two
# files are put in the state such a failure leaves.
stall() {
  local task="$1" rc=0 state="$target/.agents/tasks/$1/state.json"
  shift
  if command -v chflags >/dev/null 2>&1; then
    chflags uchg "$state"
    tier advance --task "$task" "$@" >/dev/null 2>&1 || rc=$?
    chflags nouchg "$state"
    [[ "$rc" -ne 0 ]] || fail "$task: a failed write of state.json must fail the move"
  else
    cp "$state" "$TMP_ROOT/state.before"
    tier advance --task "$task" "$@" >/dev/null 2>&1 || fail "$task: the move to stall"
    cp "$TMP_ROOT/state.before" "$state"
    edit "$task" tier.json 'd["history"][-1]["applied"] = False'
  fi
}
# The review turned negative between the failed write and the retry. The
# retry is refused without a reason; with one it is a move of its own, with
# the reason and the review it went past.
verifying ra
review ra verify-review.md verdict pass
stall ra
at ra verification @verify codex open
# The record with the mark is one the tier schema describes.
python3 - "$target/.agents/tasks/ra/tier.json" "$ROOT_DIR/agent-bootstrap/schemas/harness-tier-v1.schema.json" <<'PY' || fail "the tier schema must describe a move marked as not applied"
import json, sys
record, schema = (json.load(open(path, encoding="utf-8")) for path in sys.argv[1:3])
entry = schema["properties"]["history"]["items"]
unknown = sorted({key for item in record["history"] for key in item} - set(entry["properties"]))
assert entry["additionalProperties"] is False and not unknown, "keys the schema does not have: %s" % unknown
assert record["history"][-1].get("applied") is False, record["history"][-1]
assert entry["properties"]["applied"].get("const") is False, entry["properties"]["applied"]
PY
printf '\n## Attempt 2\n\nverdict: changes_required\n' >>"$target/.agents/tasks/ra/verify-review.md"
refused "a retry after the review turned negative" "verify-review.md" advance --task ra
# The tier, or the host, changed between the failed write and the retry: the
# retry is a move of its own, recorded with the tier and the host that made
# it. The move state.json never got keeps its mark.
# last_moves <task>: from>to@tier/host/mark of the last two advance entries.
last_moves() {
  python3 - "$target/.agents/tasks/$1/tier.json" <<'PY'
import json, sys
moves = [e for e in json.load(open(sys.argv[1], encoding="utf-8"))["history"] if e.get("event") == "advance"]
print(" ".join("%s>%s@%s/%s/%s" % (e.get("from"), e.get("to"), e.get("tier"), e.get("host"),
                                   "stalled" if e.get("applied") is False else "done") for e in moves[-2:]))
PY
}
tier set medium --task rt >/dev/null || fail "tier set medium rt"
tier mode standalone --task rt >/dev/null || fail "tier mode standalone rt"
tier advance --task rt >/dev/null || fail "rt to implementation"
stall rt
tier set large --task rt --reason "user: wider than planned" >/dev/null 2>&1 || fail "rt: raising the tier after a stalled move"
tier advance --task rt >/dev/null 2>&1 || fail "rt: the retry at the new tier"
is "$(field rt state.json phase)" verification "rt phase after the retry"
is "$(last_moves rt)" "implementation>verification@medium/terminal/stalled implementation>verification@large/terminal/done" \
  "a retry at another tier is recorded at that tier"
tier set medium --task rh >/dev/null || fail "tier set medium rh"
edit rh tier.json "$torn"
edit rh tier.json 'd["history"][-1]["host"] = "codex"'
tier advance --task rh >/dev/null 2>&1 || fail "rh: the retry from another host"
at rh implementation @build codex open
is "$(last_moves rh)" "analysis>implementation@medium/codex/stalled analysis>implementation@medium/terminal/done" \
  "a retry from another host is recorded with that host"
tier advance --task ra --reason "user accepted exception" >/dev/null 2>&1 || fail "ra: the retry with the user's reason"
at ra resolution @owner user awaiting_user
is "$(field ra tier.json history.-1.reason)" "user accepted exception" "the retry keeps its reason"
is "$(field ra tier.json history.-1.overrode)" '["@verify"]' "the retry names the review it went past"
is "$(field ra tier.json history.-1.applied)" null "the move state.json got carries no mark"
is "$(field ra tier.json history.-2.to)" resolution "the attempt before it stays in the history"
is "$(field ra tier.json history.-2.applied)" False "the attempt state.json never got stays marked"
# Another event after the failed write does not hide the move: the retry
# finishes it once, as round 2, and a third return is still refused.
verifying rb
review rb verify-review.md verdict changes_required
{ tier advance --task rb --to implementation >/dev/null && tier advance --task rb >/dev/null; } || fail "rb round 1"
stall rb --to implementation
at rb verification @verify codex open
is "$(field rb state.json revision_rounds)" 1 "a return state.json never got is not a round yet"
tier mode standalone --task rb >/dev/null || fail "rb: a mode event after the stalled move"
out="$(tier advance --task rb --to implementation 2>&1)" || fail "rb: the retry after another event: $out"
at rb implementation @build codex open
is "$(field rb state.json revision_rounds)" 2 "the finished return is round 2"
is "$(moves rb)" "analysis>implementation implementation>verification verification>implementation implementation>verification verification>implementation" \
  "the finished return is one entry"
tier advance --task rb >/dev/null || fail "rb back to verification"
refused "a third return after a finished one" "--to resolution" advance --task rb --to implementation
# A repair whose state.json write failed is finished by the same command.
tier set medium --task rc >/dev/null || fail "tier set medium rc"
edit rc state.json 'd["phase"] = []'
stall rc --to analysis --reason "fix array"
tier advance --task rc --to analysis --reason "fix array" >/dev/null 2>&1 || fail "rc: the repair again"
at rc analysis @spec claude open
is "$(moves rc)" "None>analysis" "a repair that is retried is one entry"
# The text of --action is not part of the request: the retry finishes the
# same move, and its text is the one state.json gets.
tier set medium --task rf >/dev/null || fail "tier set medium rf"
stall rf --action "first wording"
tier advance --task rf --action "second wording" >/dev/null 2>&1 || fail "rf: the retry with another action text"
at rf implementation @build codex open
is "$(moves rf)" "analysis>implementation" "a retry with another action text is one entry"
is "$(field rf state.json requested_action)" "second wording" "the retry's action text is kept"
# A move state.json got is not taken for an unfinished one. After the
# documented reset (a deleted state.json starts at analysis again) the same
# step is a new move with its own entry.
tier set medium --task rd >/dev/null || fail "tier set medium rd"
tier advance --task rd >/dev/null || fail "rd to implementation"
rm "$target/.agents/tasks/rd/state.json"
out="$(tier advance --task rd 2>&1)" || fail "rd: the move after a reset: $out"
[[ "$out" != *"finishing the move"* ]] || fail "a move state.json got is not finished again: $out"
is "$(moves rd)" "analysis>implementation analysis>implementation" "the move after a reset is its own entry"
# Only the note that state.json got the move was lost: the next command
# clears the mark, and the move still counts as a revision round.
verifying re
review re verify-review.md verdict changes_required
tier advance --task re --to implementation >/dev/null || fail "re round 1"
edit re tier.json 'd["history"][-1]["applied"] = False'
tier advance --task re >/dev/null || fail "re back to verification"
is "$(field re tier.json history.-2.applied)" null "a move state.json has is confirmed by the next command"
{ tier advance --task re --to implementation >/dev/null && tier advance --task re >/dev/null; } || fail "re round 2"
refused "a third return when only the mark was lost" "--to resolution" advance --task re --to implementation
# Damaged state is refused or repaired, never guessed.
tier set medium --task d1 >/dev/null || fail "tier set medium d1"
printf 'null\n' >"$target/.agents/tasks/d1/state.json"
refused "a state.json that holds null" "not a JSON object" advance --task d1
is "$(cat "$target/.agents/tasks/d1/state.json")" null "a refused move leaves state.json alone"
rm "$target/.agents/tasks/d1/state.json"
tier advance --task d1 >/dev/null || fail "a deleted state.json is written again"
edit d1 state.json 'd["phase"] = []'
refused "a phase that is not a word" "--to <phase> --reason" advance --task d1
tier advance --task d1 --to analysis --reason "repair: damaged phase" >/dev/null || fail "repairing a phase that is not a word"
at d1 analysis @spec claude open
edit d1 state.json 'd["task_id"] = "other"'
refused "a state.json of another task" "other" advance --task d1
edit d1 state.json 'd["task_id"] = "d1"'
# The round count never falls below what the history shows.
{ tier advance --task d1 >/dev/null && tier advance --task d1 >/dev/null; } || fail "d1 to verification"
for _ in 1 2; do
  { tier advance --task d1 --to implementation >/dev/null && tier advance --task d1 >/dev/null; } || fail "d1 round"
done
for damaged in '"2"' 0 None; do
  edit d1 state.json "d['revision_rounds'] = $damaged"
  refused "a third return with revision_rounds = $damaged" "--to resolution" advance --task d1 --to implementation
done
tier advance --task d1 --to resolution --reason "user decides" >/dev/null 2>&1 || fail "d1 to resolution"
tier advance --task d1 --to implementation --reason "user: one more pass" >/dev/null 2>&1 || fail "d1 leaves resolution"
is "$(field d1 state.json revision_rounds)" 0 "the user's decision starts the count again"
tier advance --task d1 >/dev/null || fail "d1 back to verification"
out="$(tier advance --task d1 --to implementation)" || fail "a return after the user's decision"
[[ "$out" == *"revision round 1 of 2"* ]] || fail "the count restarts after the decision: $out"
# A packet roster without the seat is refused, not given to Claude.
tier set medium --task r1 >/dev/null || fail "tier set medium r1"
edit r1 seats.json 'del d["seats"]["build"]'
refused "a roster without the seat" "seats.json" advance --task r1
at r1 analysis @spec claude open
# A packet that waits for its mode says so before the seat's command.
tier set medium --task md1 >/dev/null || fail "tier set medium md1"
out="$(tier advance --task md1)" || fail "md1 to implementation"
[[ "$out" == *"tier mode <choice> --task md1"* ]] || fail "a packet without a mode must ask for it first: $out"
tier mode standalone --task md1 >/dev/null || fail "tier mode standalone"
out="$(tier advance --task md1)" || fail "md1 to verification"
[[ "$out" != *"tier mode"* && "$out" == "Phase: implementation -> verification (task md1)"$'\n'"Next: @verify"* ]] \
  || fail "a chosen mode needs no reminder: $out"

# ---- pending reviews: measure, pre-final, the PR line, close ----
tier set medium --task p1 >/dev/null || fail "tier set medium p1"
out="$(tier measure --task p1)" || fail "tier measure"
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["pending_reviews"] == ["@verify"], d' "$out" ||
  fail "measure must list the pending reviews"
guard preflight >/dev/null 2>&1 || fail "preflight"
out="$(guard pre-final --task p1 2>&1)" || fail "pre-final with a pending review must pass: $out"
[[ "$out" == *"@verify review to come"* ]] || fail "pre-final must name the review to come: $out"
python3 - "$target/.agents/state/session-events.jsonl" <<'PY' || fail "the pre-final event must carry pending_reviews"
import json, sys
event = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()][-1]
assert event["event"] == "pre_final" and event["gate_status"] == "pass", event
assert event["tier"]["pending_reviews"] == ["@verify"] and event["tier"]["status"] == "ok", event["tier"]
PY
out="$(tier show --task p1 --pr-line)" || fail "pr line"
[[ "$out" == *"@verify review not passed yet"* ]] || fail "the PR line must name the pending review: $out"
refused "close with a pending review" "@verify" close --task p1
[[ "$(tier close --task p1 2>&1 || true)" == *"--reason"* ]] || fail "the close refusal must name --reason"
is "$(field p1 tier.json status)" open "a refused close leaves the tier open"
err="$(tier close --task p1 --reason "user: I reviewed it myself" 2>&1 >/dev/null)" || fail "close with a reason"
[[ "$err" == *"@verify"* ]] || fail "a close past a review must warn: $err"
is "$(field p1 tier.json status)" closed "closed with a reason"
is "$(field p1 tier.json history.-1.overrode)" '["@verify"]' "the close records the review"
is "$(field p1 tier.json history.-1.reason)" "user: I reviewed it myself" "the close records the reason"
out="$(tier show --task p1 --pr-line)" || fail "pr line after close"
[[ "$out" == *"closed without @verify review"* ]] || fail "the PR line must say what the close went past: $out"
tier set medium --task p2 >/dev/null || fail "tier set medium p2"
review p2 verify-review.md verdict pass
out="$(tier show --task p2 --pr-line)" || fail "pr line p2"
[[ "$out" != *"review not passed"* ]] || fail "a passed review is not pending: $out"
tier close --task p2 >/dev/null || fail "a reviewed medium packet closes without a reason"
{ tier set small --task p3 >/dev/null && tier close --task p3 >/dev/null; } || fail "a small packet closes as before"
tier set large --task p4 >/dev/null || fail "tier set large p4"
out="$(tier close --task p4 2>&1 || true)"
[[ "$out" == *"@gate, @verify and @audit"* ]] || fail "a large close must name its three reviews: $out"

# ---- edit guard events ----
events="$target/.agents/state/session-events.jsonl"
rc=0; guard pre-edit --strict -- scripts/agent-guard.sh >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 3 ]] || fail "a protected edit must be denied with 3 (got $rc)"
(cd "$target" && "${plain[@]}" CLAUDECODE=1 scripts/agent-guard.sh pre-edit --ack "user asked" -- scripts/agent-guard.sh >/dev/null) ||
  fail "an acknowledged edit must pass"
python3 - "$events" <<'PY' || fail "denials and acknowledgements must be logged"
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
rows = [row for row in rows if row["event"] == "edit_guard"]
assert [(row["action"], row["path"], row["host"]) for row in rows] == [
    ("denied", "scripts/agent-guard.sh", "terminal"), ("acknowledged", "scripts/agent-guard.sh", "claude")], rows
assert all(row["schema"] == "agent-guard-event/v2" and row["pattern"] for row in rows), rows
PY
out="$(guard stats 2>&1)" || fail "stats"
[[ "$out" == *"edit guard: 1 denied, 1 acknowledged"* ]] || fail "stats must count the edit guard events: $out"
# A path that is not UTF-8 and a damaged line break neither the log nor the count.
odd="$(printf 'scripts/agent-\377.sh')"
if (cd "$target" && LC_ALL=C "${plain[@]}" scripts/agent-guard.sh pre-edit --strict -- "$odd" >/dev/null 2>&1); then
  fail "a protected path with an odd byte must still be refused"
fi
python3 - "$events" <<'PY' || fail "the event log must stay valid UTF-8 JSON lines"
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert rows[-1]["event"] == "edit_guard" and rows[-1]["path"] == "scripts/agent-?.sh", rows[-1]
PY
printf '%s\n' '{"schema":"agent-guard-event/v2","event":"edit_guard","action":[]}' '[]' "$(printf 'not \377 utf-8')" >>"$events"
out="$(guard stats 2>&1)" || fail "stats must skip damaged lines: $out"
[[ "$out" == *"edit guard: 2 denied, 1 acknowledged"* ]] || fail "stats must count past damaged lines: $out"
# An event with a field of the wrong type, or with bytes that are not UTF-8
# inside a text, is a damaged line too: it is skipped, never counted, and
# never stops the count.
counted="$out"
{
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"edit_guard","generated_at":"2026-12-24T00:00:00Z","action":"denied","path":[],"pattern":"scripts/**","host":"terminal"}'
  printf '{"schema":"agent-guard-event/v2","event":"edit_guard","generated_at":"2026-12-24T00:00:00Z","action":"denied","path":"scripts/agent-\377.sh","pattern":"scripts/**","host":"terminal"}\n'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"edit_guard","generated_at":"2026-12-24T00:00:00Z","action":"denied","path":"a","pattern":"b","host":"elsewhere"}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"closeout_skipped","generated_at":"2026-12-24T00:00:00Z","reason":"no_snapshot","detail":[],"host":"claude"}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"pre_final","gate_status":[]}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"pre_final","gate_status":"pass","verification":"none"}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"pre_final","gate_status":"pass","verification":{"status":[]}}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"skill_note","skill":{}}'
  # A counted field that is null or left out is the wrong type as well.
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"pre_final","gate_status":null,"verification":{"status":"pass"}}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"pre_final","verification":{"status":"pass"}}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"pre_final","gate_status":"pass","verification":null}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"pre_final","gate_status":"pass","verification":{}}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"closeout_skipped","generated_at":"2026-12-24T00:00:00Z","reason":"no_snapshot","host":[]}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"closeout_skipped","generated_at":"2026-12-24T00:00:00Z","reason":"no_snapshot"}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"closeout_skipped","generated_at":"2026-12-24T00:00:00Z","reason":"no_snapshot","host":"elsewhere"}'
} >>"$events"
rc=0; out="$(guard stats 2>&1)" || rc=$?
[[ "$rc" -eq 0 ]] || fail "stats must not stop at an event with a field of the wrong type (got $rc): $out"
is "$out" "$counted" "stats must not count an event with a field of the wrong type"
# Events as earlier versions wrote them still count: the first close-out
# events held only the time, the gate status and the verification.
stats_counts() {
  guard stats --json | python3 -c 'import json, sys
doc = json.load(sys.stdin)
print(doc["total_events"], doc["gate_status"]["warn"], doc["verification_status"]["none"], doc["closeout_skipped"].get("seat_running", 0))'
}
read -r had_total had_warn had_none had_seat <<<"$(stats_counts)"
{
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"pre_final","generated_at":"2026-06-24T00:00:00Z","gate_status":"warn","verification":{"ran":false,"available":false,"status":"none"}}'
  printf '%s\n' '{"schema":"agent-guard-event/v2","event":"closeout_skipped","generated_at":"2026-12-24T00:00:00Z","reason":"seat_running","host":"claude"}'
} >>"$events"
is "$(stats_counts)" "$((had_total + 1)) $((had_warn + 1)) $((had_none + 1)) $((had_seat + 1))" \
  "stats must count a well-formed event of an earlier version"
# A skipped Stop is counted only when it is the event the schema describes
# (schemas/agent-guard-event-v2.schema.json): a time, one of the listed
# reasons, host claude (only Claude Code's Stop hook writes it), and a
# detail that is a text when it is there. A detail that is left out is fine;
# a detail of null is not a text. Lines that are not such an event sit
# between the ones that are, and the count is exact.
skip_counts() {
  guard stats --json | python3 -c 'import json, sys
doc = json.load(sys.stdin)
print(json.dumps(doc["closeout_skipped"], sort_keys=True), doc["total_events"], doc["edit_guard"]["denied"])'
}
skip_event() { printf '{"schema":"agent-guard-event/v2","event":"closeout_skipped",%s}\n' "$1" >>"$events"; }
at='"generated_at":"2026-12-24T00:00:00Z"'
before_skips="$(skip_counts)"
schema_reasons="$(python3 -c 'import json, sys
kinds = json.load(open(sys.argv[1]))["oneOf"]
skip = [kind for kind in kinds if kind["properties"]["event"].get("const") == "closeout_skipped"]
assert len(skip) == 1 and skip[0]["properties"]["host"] == {"const": "claude"}, skip
assert "detail" not in skip[0]["required"] and skip[0]["properties"]["detail"]["type"] == "string", skip
print(" ".join(skip[0]["properties"]["reason"]["enum"]))' "$ROOT_DIR/agent-bootstrap/schemas/agent-guard-event-v2.schema.json")" ||
  fail "the event schema no longer describes a skipped Stop this way"
[[ -n "$schema_reasons" ]] || fail "the event schema lists no reason for a skipped Stop"
# Counted: every reason of the schema once without a detail, then two with one.
for reason in $schema_reasons; do
  skip_event "$at,\"reason\":\"$reason\",\"host\":\"claude\""
  skip_event "$at,\"reason\":\"$reason\",\"detail\":null,\"host\":\"claude\""
  printf 'not json\n' >>"$events"
done
skip_event "$at,\"reason\":\"command_not_found\",\"detail\":\"pytest\",\"host\":\"claude\""
skip_event "$at,\"reason\":\"other_worktree\",\"detail\":\"\",\"host\":\"claude\""
# Not counted: a detail that is not a text.
for detail in 'null' '[]' '["pytest"]' '{}' '{"command":"pytest"}' 'true' 'false' '7' '0.5'; do
  skip_event "$at,\"reason\":\"no_snapshot\",\"detail\":$detail,\"host\":\"claude\""
done
printf '%s\n' '{"schema":"agent-guard-event/v2","event":"edit_guard","generated_at":"2026-12-24T00:00:00Z","action":"denied","path":"scripts/a.sh","pattern":"scripts/**","host":"codex"}' >>"$events"
# Not counted: a host that is missing, of the wrong type, or not claude.
skip_event "$at,\"reason\":\"no_snapshot\""
for host in 'null' '[]' '["claude"]' '{}' 'true' '1' '"codex"' '"terminal"' '"elsewhere"' '""' '"Claude"'; do
  skip_event "$at,\"reason\":\"no_snapshot\",\"host\":$host"
done
printf 'half a line {"schema":"agent-guard-event/v2","event":"closeout_skipped"\n' >>"$events"
printf '{"schema":"agent-guard-event/v2","event":"closeout_skipped","reason":"no_snap\377shot","host":"claude"}\n' >>"$events"
# Not counted: a reason or a time that is missing, of the wrong type, or not one the schema lists.
skip_event "$at,\"host\":\"claude\""
for reason in 'null' '[]' '{}' 'true' '3' '""' '"made_up"' '"NO_SNAPSHOT"'; do
  skip_event "$at,\"reason\":$reason,\"host\":\"claude\""
done
skip_event '"reason":"no_snapshot","host":"claude"'
for stamp in 'null' '[]' '{}' 'false' '20261224' '""'; do
  skip_event "\"generated_at\":$stamp,\"reason\":\"no_snapshot\",\"host\":\"claude\""
done
printf '%s\n' '{"schema":"agent-guard-event/v2","event":"pre_final","generated_at":"2026-12-24T00:00:00Z","gate_status":"pass","verification":{"status":"pass"}}' >>"$events"
rc=0; after_skips="$(skip_counts)" || rc=$?
[[ "$rc" -eq 0 ]] || fail "stats must not stop at a skipped Stop with a field of the wrong type (got $rc)"
python3 - "$before_skips" "$after_skips" "$schema_reasons" <<'PY' || fail "stats must count a skipped Stop exactly as the schema describes it: before $before_skips, after $after_skips"
import json
import sys

before, after, reasons = sys.argv[1].rsplit(" ", 2), sys.argv[2].rsplit(" ", 2), sys.argv[3].split()
was, now = json.loads(before[0]), json.loads(after[0])
gained = {reason: now.get(reason, 0) - was.get(reason, 0) for reason in set(was) | set(now)}
wanted = {reason: 1 for reason in reasons}
wanted["command_not_found"] += 1
wanted["other_worktree"] += 1
assert gained == wanted, (gained, wanted)
# The valid events between the damaged lines are counted too: one close-out, one denial.
assert (int(after[1]) - int(before[1]), int(after[2]) - int(before[2])) == (1, 1), (before, after)
PY
# The hook names the host for the guard: a call that carries no host
# variable of its own is still recorded as claude or codex. (Paths with no
# acknowledgement in the log, so each call is a denial.)
last_edit_host() {
  python3 - "$events" <<'PY'
import json, sys
hosts = []
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    try:
        row = json.loads(line)
    except ValueError:
        continue
    if isinstance(row, dict) and row.get("event") == "edit_guard" and isinstance(row.get("action"), str):
        hosts.append(row.get("host"))
print(len(hosts), hosts[-1])
PY
}
mkdir -p "$TMP_ROOT/hosts/.claude" "$TMP_ROOT/hosts/.codex"
hook_call() {  # <hook mode> <input json>
  (cd "$target" && printf '%s' "$2" | "${plain[@]}" CLAUDE_PROJECT_DIR="$target" CLAUDE_CONFIG_DIR="$TMP_ROOT/hosts/.claude" \
    CODEX_HOME="$TMP_ROOT/hosts/.codex" scripts/agent-hook.sh "$1" >/dev/null 2>&1) || true
}
read -r seen _ <<<"$(last_edit_host)"
hook_call claude-pretool "$(python3 -I -S -c 'import json, sys; print(json.dumps({"session_id": "h1", "tool_name": "Edit", "tool_input": {"file_path": sys.argv[1]}}))' "$target/scripts/agent-hook.sh")"
[[ "$(last_edit_host)" == "$((seen + 1)) claude" ]] || fail "an edit the Claude hook guards must be recorded for claude: $(last_edit_host)"
hook_call codex-pretool "$(python3 -I -S -c 'import json, sys; print(json.dumps({"session_id": "h2", "hook_event_name": "PreToolUse", "tool_name": "apply_patch", "cwd": sys.argv[1], "tool_input": {"command": "*** Begin Patch\n*** Update File: scripts/agent-seats.sh\n@@\n-a\n+b\n*** End Patch\n"}}))' "$target")"
[[ "$(last_edit_host)" == "$((seen + 2)) codex" ]] || fail "a patch the Codex hook guards must be recorded for codex: $(last_edit_host)"

# ---- doctor: hooks turned off, and the hook self-test ----
failing_checks() {
  local out path="${2:+$2:}$PATH"
  out="$({ cd "$target" && HOME="${1:-$TMP_ROOT/home}" PATH="$path" "${plain[@]}" scripts/verify-ai-deps.sh --json 2>/dev/null; } || true)"
  printf '%s' "$out" | python3 -c '
import json, sys
for check in json.load(sys.stdin)["checks"]:
    if check.get("status") == "fail":
        print(check.get("message") or check)
'
}
mkdir -p "$TMP_ROOT/home"
before="$(wc -l <"$events")"
fails="$(failing_checks)"
[[ -z "$fails" ]] || fail "a fresh target must have no failing check: $fails"
is "$(wc -l <"$events")" "$before" "the hook self-test must write no events"
printf '{"disableAllHooks": true}\n' >"$target/.claude/settings.local.json"
fails="$(failing_checks)"
[[ "$fails" == *".claude/settings.local.json"* && "$fails" == *"turned off"* ]] || fail "local settings must fail: $fails"
rm "$target/.claude/settings.local.json"
cp "$target/.claude/settings.json" "$TMP_ROOT/settings.json"
python3 - "$target/.claude/settings.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["disableAllHooks"] = True; json.dump(d, open(p, "w"), indent=2)
PY
fails="$(failing_checks)"
[[ "$fails" == *".claude/settings.json"* && "$fails" == *"turned off"* ]] || fail "project settings must fail: $fails"
cp "$TMP_ROOT/settings.json" "$target/.claude/settings.json"
mkdir -p "$TMP_ROOT/home-off/.claude" "$TMP_ROOT/home-codex/.codex"
printf '{"disableAllHooks": true}\n' >"$TMP_ROOT/home-off/.claude/settings.json"
fails="$(failing_checks "$TMP_ROOT/home-off")"
[[ "$fails" == *"~/.claude/settings.json"* ]] || fail "user settings must fail: $fails"
printf '[features]\nhooks = false\n' >"$TMP_ROOT/home-codex/.codex/config.toml"
fails="$(failing_checks "$TMP_ROOT/home-codex")"
[[ "$fails" == *"~/.codex/config.toml"* && "$fails" == *"turned off"* ]] || fail "Codex user config must fail: $fails"
cp "$target/.codex/config.toml" "$TMP_ROOT/config.toml"
printf '\n[features]\nhooks = false\n' >>"$target/.codex/config.toml"
fails="$(failing_checks)"
[[ "$fails" == *".codex/config.toml"* && "$fails" == *"turned off"* ]] || fail "Codex project config must fail: $fails"
cp "$TMP_ROOT/config.toml" "$target/.codex/config.toml"
[[ -z "$(failing_checks)" ]] || fail "restored settings must pass again: $(failing_checks)"
# Every spelling Codex reads, also on a Python without tomllib (the macOS
# system Python) when this machine has one.
oldpy=""
for py in /usr/bin/python3 python3.10 python3.9; do
  if command -v "$py" >/dev/null 2>&1 && "$py" -c "import json" 2>/dev/null \
    && ! "$py" -c "import tomllib" 2>/dev/null; then
    oldpy="$(command -v "$py")"
    break
  fi
done
shim=""
if [[ -n "$oldpy" ]]; then
  shim="$TMP_ROOT/oldpy"
  mkdir -p "$shim"
  ln -sf "$oldpy" "$shim/python3"
fi
for spelling in '[features]\nhooks = false\n' 'features.hooks = false\n' \
  'features = { hooks = false }\n' 'features = { apps = true, hooks = false } # off\n'; do
  printf '%b' "$spelling" >"$TMP_ROOT/home-codex/.codex/config.toml"
  fails="$(failing_checks "$TMP_ROOT/home-codex")"
  [[ "$fails" == *"~/.codex/config.toml"* ]] || fail "Codex hooks off as '$spelling' must fail: $fails"
  if [[ -n "$shim" ]]; then
    fails="$(failing_checks "$TMP_ROOT/home-codex" "$shim")"
    [[ "$fails" == *"~/.codex/config.toml"* ]] || fail "Codex hooks off as '$spelling' must fail without tomllib: $fails"
  fi
done
for spelling in 'features = { hooks = true }\n' '[other]\nhooks = false\n' '# features.hooks = false\n'; do
  printf '%b' "$spelling" >"$TMP_ROOT/home-codex/.codex/config.toml"
  fails="$(failing_checks "$TMP_ROOT/home-codex")"
  [[ -z "$fails" ]] || fail "'$spelling' does not turn the hooks off: $fails"
  if [[ -n "$shim" ]]; then
    fails="$(failing_checks "$TMP_ROOT/home-codex" "$shim")"
    [[ -z "$fails" ]] || fail "'$spelling' does not turn the hooks off (no tomllib): $fails"
  fi
done
# Quoted keys and quoted table names are the same keys. A Python without
# tomllib reads them with the doctor's own reader. "Without" is a python3
# whose tomllib import fails, on any machine, and the old system Python
# ($shim) when this machine has one.
{
  printf '#!/usr/bin/env bash\nreal=%q\n' "$(command -v python3)"
  cat <<'SHIM'
# python3 without tomllib: the import fails as it does before Python 3.11.
block='import sys; sys.modules["tomllib"] = None'
args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -c) shift; exec "$real" "${args[@]}" -c "$block"$'\n'"$1" "${@:2}" ;;
    -) shift; { printf '%s\n' "$block"; cat; } | "$real" "${args[@]}" - "$@"; exit $? ;;
    -*) args+=("$1"); shift ;;
    *) exec "$real" "${args[@]}" "$@" ;;
  esac
done
exec "$real" "${args[@]}"
SHIM
} >"$TMP_ROOT/no-tomllib-python3"
mkdir -p "$TMP_ROOT/no-tomllib"
mv "$TMP_ROOT/no-tomllib-python3" "$TMP_ROOT/no-tomllib/python3"
chmod +x "$TMP_ROOT/no-tomllib/python3"
if "$TMP_ROOT/no-tomllib/python3" -c "import tomllib" 2>/dev/null; then fail "the test python must not have tomllib"; fi
if printf 'import tomllib\n' | "$TMP_ROOT/no-tomllib/python3" -I -S - 2>/dev/null; then fail "the test python must not have tomllib on stdin"; fi
# toml_matrix <python> <with|without>: what the installed doctor's own
# codex_hooks_off answers for every sample, with tomllib or with its import
# failing. True: hooks off. False: not off. None: not checked.
toml_matrix() {
  "$1" - "$target/scripts/verify-ai-deps.sh" "$TMP_ROOT/toml-sample" "$2" <<'PY'
import json, re, sys
from pathlib import Path
source = open(sys.argv[1], encoding="utf-8").read()
block = source[source.index("def claude_hooks_off(path):"):source.index('for label, path in ((".claude/settings.json"')]
if sys.argv[3] == "without":
    sys.modules["tomllib"] = None  # the import fails, as before Python 3.11
space = {"json": json, "re": re}
exec(block, space)
both = lambda verdict: {"with": verdict, "without": verdict}
# TOML 1.1 allows a comma after the last pair of an inline table and TOML 1.0
# does not. Python 3.15 reads TOML 1.1, so with tomllib that sample follows
# the reader of the Python that runs it.
try:
    import tomllib
    tomllib.loads("a = { b = 1, }")
    trailing_comma = True
except Exception:
    trailing_comma = None
samples = [
    # The spellings of round 1.
    ('[features]\nhooks = false\n', both(True)),
    ('features.hooks = false\n', both(True)),
    ('features = { hooks = false }\n', both(True)),
    ('features = { apps = true, hooks = false } # off\n', both(True)),
    # Quoted keys, quoted table names, spaces.
    ('[features]\n"hooks" = false\n', both(True)),
    ("[features]\n'hooks' = false\n", both(True)),
    ('features = { "hooks" = false }\n', both(True)),
    ('"features"."hooks" = false\n', both(True)),
    ("['features']\nhooks = false\n", both(True)),
    ('[ features ]\nhooks=false# off\n', both(True)),
    ('features . hooks = false\n', both(True)),
    ('a = 1\r\n[features]\r\nhooks = false\r\n', both(True)),
    ('features = {hooks=false,more={a=[1,2]}}\n', both(True)),
    # Real files: strings and arrays of several lines, other tables and values.
    ('model = "x"\nnotes = """\n[features]\nhooks = true\n"""\n[mcp_servers.a]\nargs = [\n  "one", # first\n  "two",\n]\n\n'
     '[features]\napps = true\nhooks = false\n', both(True)),
    ("p = 'C:\\Users\\x'\nq = " + 3 * "'" + "\nit's \"quoted\" # not a comment\n" + 3 * "'" + "\n[features]\nhooks = false\n",
     both(True)),
    ('s = """a""""\nt = """\\\n  folded \\"""\\" text"""\n[features]\nhooks = false\n', both(True)),
    ('when = 1979-05-27 07:32:00\nd = 1979-05-27T07:32:00Z\nf = -1.5e-3\nh = 0xDEAD_BEEF\ni = +inf\n[features]\nhooks = false\n',
     both(True)),
    ('arr = [[1, 2], ["a]", "b#"], [{x = 1}, {y = [1, {z = "}"}]}]]\n[[servers]]\nname = "a"\n[servers.opts]\nhooks = true\n'
     '[features]\nhooks = false\n[features.more]\nz = 1\n', both(True)),
    # Not off.
    ('', both(False)),
    ('features = { hooks = true }\n', both(False)),
    ('[other]\nhooks = false\n', both(False)),
    ('# features.hooks = false\n', both(False)),
    ('[features]\nhooks = true\n', both(False)),
    ('[features]\nnote = "hooks = false"\n', both(False)),
    ('[features]\nnote = """\nhooks = false\n"""\n', both(False)),
    ('[features]\nhooks_enabled = false\n"hooks2" = false\n', both(False)),
    ('[features.sub]\nhooks = false\n', both(False)),
    ('[features]\nhooks = "false"\n', both(False)),
    ('[other]\nfeatures = { hooks = false }\n', both(False)),
    ('title = "[features]"\nkey = "a # b"\n[other]\n"features.hooks" = false\n', both(False)),
    ('[[servers]]\nname = "a"\n[servers.opts]\nhooks = false\n', both(False)),
    ('features = false\n', both(False)),
    # Not TOML: nothing is known about the hooks.
    ('[features]\nhooks = false\nthis line is not TOML\n', both(None)),
    ('[features]\nhooks = False\n', both(None)),
    ('[features\nhooks = false\n', both(None)),
    ('features = { hooks = false, }\n', {"with": trailing_comma, "without": None}),
    ('s = "no end\n[features]\nhooks = false\n', both(None)),
    ('[features]\nhooks = true\n[features]\nhooks = false\n', both(None)),
    # The limits of the reader for old Pythons: an escaped key is not
    # followed, and a table that TOML forbids to open again is.
    ('[features]\n"ho\\u006fks" = false\n', {"with": True, "without": None}),
    ('features.hooks = false\n[features]\nx = 1\n', {"with": None, "without": True}),
]
wrong = []
for text, want in samples:
    Path(sys.argv[2]).write_bytes(text.encode("utf-8"))
    got = space["codex_hooks_off"](Path(sys.argv[2]))
    if got is not want[sys.argv[3]]:
        wrong.append("%r: want %s, got %s" % (text, want[sys.argv[3]], got))
got = space["codex_hooks_off"](Path(sys.argv[2] + ".absent"))
if got is not False:
    wrong.append("no file: want False, got %s" % got)
Path(sys.argv[2]).write_bytes(b"[features]\nhooks = false\n\xff\xfe")
got = space["codex_hooks_off"](Path(sys.argv[2]))
if got is not None:
    wrong.append("a file that is not UTF-8: want None, got %s" % got)
if wrong:
    print("\n".join(wrong))
    sys.exit(1)
PY
}
out="$(toml_matrix python3 with 2>&1)" || fail "config.toml samples, with tomllib: $out"
out="$(toml_matrix python3 without 2>&1)" || fail "config.toml samples, without tomllib: $out"
if [[ -n "$oldpy" ]]; then
  out="$(toml_matrix "$oldpy" without 2>&1)" || fail "config.toml samples, $oldpy: $out"
fi
# The same through the whole doctor, on the python without tomllib.
for spelling in '[features]\n"hooks" = false\n' "[features]\n'hooks' = false\n" 'features = { "hooks" = false }\n' \
  '"features"."hooks" = false\n' "['features']\nhooks = false\n"; do
  printf '%b' "$spelling" >"$TMP_ROOT/home-codex/.codex/config.toml"
  fails="$(failing_checks "$TMP_ROOT/home-codex" "$TMP_ROOT/no-tomllib")"
  [[ "$fails" == *"~/.codex/config.toml"* && "$fails" == *"turned off"* ]] \
    || fail "Codex hooks off as '$spelling' must fail without tomllib: $fails"
done
# One of them with tomllib and on the old system Python: the same verdict.
printf '[features]\n"hooks" = false\n' >"$TMP_ROOT/home-codex/.codex/config.toml"
fails="$(failing_checks "$TMP_ROOT/home-codex")"
[[ "$fails" == *"~/.codex/config.toml"* && "$fails" == *"turned off"* ]] || fail "a quoted key must fail with tomllib: $fails"
if [[ -n "$shim" ]]; then
  fails="$(failing_checks "$TMP_ROOT/home-codex" "$shim")"
  [[ "$fails" == *"~/.codex/config.toml"* && "$fails" == *"turned off"* ]] || fail "a quoted key must fail on $oldpy: $fails"
fi
# A file no reader can follow is named as not checked: silence would read
# as "the hooks are on". It is a warning: the doctor knows nothing here.
printf '[features]\nhooks = false\nthis line is not TOML\n' >"$TMP_ROOT/home-codex/.codex/config.toml"
for dir in "" "$TMP_ROOT/no-tomllib"; do
  out="$({ cd "$target" && HOME="$TMP_ROOT/home-codex" PATH="${dir:+$dir:}$PATH" "${plain[@]}" scripts/verify-ai-deps.sh 2>&1; } || true)"
  [[ "$out" == *"~/.codex/config.toml"*"not checked"* ]] \
    || fail "a config.toml that cannot be read must be named as not checked (python: ${dir:-default}): $(printf '%s' "$out" | tail -5)"
done
rm "$TMP_ROOT/home-codex/.codex/config.toml"
# The self-test leaves the state of the project alone: a context document
# changed after preflight is still reported, by the doctor and by the next check.
guard preflight >/dev/null 2>&1 || fail "preflight"
guard check >/dev/null 2>&1 || fail "check must pass right after preflight"
cp "$target/docs/agent-configs/project-agent-context.md" "$TMP_ROOT/context.md"
printf '\nextra line\n' >>"$target/docs/agent-configs/project-agent-context.md"
if guard check >/dev/null 2>&1; then fail "a changed context document must be stale"; fi
fails="$(failing_checks)"
[[ -n "$fails" ]] || fail "the doctor must still report the changed context document"
if guard check >/dev/null 2>&1; then fail "the doctor must not refresh the context pack"; fi
cp "$TMP_ROOT/context.md" "$target/docs/agent-configs/project-agent-context.md"
guard preflight >/dev/null 2>&1 || fail "preflight after restoring the context document"
[[ -z "$(failing_checks)" ]] || fail "the restored context document must pass again: $(failing_checks)"
# A project whose policy does not protect the kit scripts: the edit guard is
# not tested, and the doctor says so instead of counting it as blocked.
cp "$target/docs/agent-configs/context-policy.json" "$TMP_ROOT/policy.json"
python3 - "$target/docs/agent-configs/context-policy.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["protected_paths"] = [x for x in d["protected_paths"] if not x["pattern"].startswith("scripts/")]
json.dump(d, open(p, "w"), indent=2)
PY
out="$({ cd "$target" && HOME="$TMP_ROOT/home" "${plain[@]}" scripts/verify-ai-deps.sh 2>&1; } || true)"
[[ "$out" == *"hook self-test: the edit guard was not tested"* ]] || fail "an unprotected kit script must be named: $out"
[[ "$out" != *"canned calls are blocked"* ]] || fail "one canned call is not a tested edit guard: $out"
cp "$TMP_ROOT/policy.json" "$target/docs/agent-configs/context-policy.json"
guard preflight >/dev/null 2>&1 || fail "preflight after restoring the policy"
[[ -z "$(failing_checks)" ]] || fail "the restored policy must pass again: $(failing_checks)"
# A hook that lets everything through fails the self-test.
cp -p "$target/scripts/agent-hook.sh" "$TMP_ROOT/agent-hook.sh"
printf '#!/usr/bin/env bash\ncat >/dev/null 2>&1 || true\nexit 0\n' >"$target/scripts/agent-hook.sh"
fails="$(failing_checks)"
[[ "$fails" == *"hook self-test"* ]] || fail "a hook that blocks nothing must fail the self-test: $fails"
cp -p "$TMP_ROOT/agent-hook.sh" "$target/scripts/agent-hook.sh"

if [[ -s "$TMP_ROOT/failures" ]]; then
  printf 'workflow-reliability-test: %s failure(s)\n' "$(wc -l <"$TMP_ROOT/failures" | tr -d ' ')" >&2
  exit 1
fi
echo "workflow-reliability-test: ok"
