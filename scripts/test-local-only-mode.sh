#!/usr/bin/env bash
set -euo pipefail

# Local-only mode in a generated project: of the development records only specs
# of started work and plan journals reach the index with `git add -A`. Draft
# specs, analyses and plans stay local, and the pre-push check reports any other
# development record that was force-added. A journal entry lives in a commit:
# closing a packet changes no tracked file.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/local-only-mode-test.XXXXXX")"
TMP_ROOT="$(cd "$TMP_ROOT" && pwd -P)"
trap 'rm -rf "$TMP_ROOT"' EXIT

# TEST_KEEP_GOING=1 lists every failure instead of stopping at the first.
fail() {
  printf 'local-only-mode-test: FAIL: %s\n' "$*" >&2
  [[ "${TEST_KEEP_GOING:-}" == 1 ]] || exit 1
  echo x >>"$TMP_ROOT/failures"
}

target="$TMP_ROOT/project"
mkdir -p "$target"
git -C "$target" init -q
bash "$ROOT_DIR/agent-bootstrap/bootstrap-multi-agent-project.sh" --target "$target" --workflow full >/dev/null 2>&1

# The startup prompt tells agents where packets and Markdown records go.
agents="$(cat "$target/AGENTS.md")"
for phrase in "## Development Records" ".agents/tasks/<task-id>/" "docs/superpowers/plans/<topic>/" \
  "in the first commit that" "docs/superpowers/plans/<topic>/journal.md" \
  "superpowers brainstorming and writing-plans" "plans never leave"; do
  [[ "$agents" == *"$phrase"* ]] || fail "AGENTS.md must state the development-record rule: $phrase"
done

pushed=(
  src/app.txt
  docs/superpowers/specs/checkout/design.md
  docs/superpowers/plans/checkout/journal.md
)
local_only=(
  docs/superpowers/plans/checkout/plan.md
  docs/superpowers/plans/checkout/summary.md
  docs/superpowers/plans/refunds/design.md
  docs/superpowers/plans/refunds/analysis.md
  docs/superpowers/plans/2026-10-14-refunds.md
  .superpowers/brainstorm/1-2/content/screen.html
  docs/superpowers/plans/README.md
  docs/superpowers/reviews/checkout.md
  docs/superpowers/archive/old.md
  .agents/tasks/checkout/task.md
  .agents/tasks/checkout/evidence/run.log
  docs/superpowers/specs/project-tech-stack.json
)
for rel in "${pushed[@]}" "${local_only[@]}"; do
  mkdir -p "$target/$(dirname "$rel")"
  [[ -e "$target/$rel" ]] || printf 'sample\n' > "$target/$rel"
done

git -C "$target" add -A
# The kit's ignore block lives in .git/info/exclude, never in a tracked file.
exclude_file="$(git -C "$target" rev-parse --git-path info/exclude)"
case "$exclude_file" in /*) ;; *) exclude_file="$target/$exclude_file" ;; esac
marker='# >>> multi-agent bootstrap local state >>>'
grep -Fq "$marker" "$exclude_file" || fail "the ignore block must be written to $exclude_file"
if [[ -f "$target/.gitignore" ]] && grep -Fq "$marker" "$target/.gitignore"; then
  fail "the ignore block must not be written to .gitignore by default"
fi
tracked="$(git -C "$target" ls-files)"
for rel in "${pushed[@]}"; do
  grep -qxF "$rel" <<<"$tracked" || fail "$rel must be pushable"
done
for rel in "${local_only[@]}"; do
  if grep -qxF "$rel" <<<"$tracked"; then
    fail "$rel must stay local-only"
  fi
done
unexpected="$(grep -E '^(docs/superpowers/|\.agents/)' <<<"$tracked" |
  grep -vE '^docs/superpowers/specs/|^docs/superpowers/plans/[^/]+/journal\.md$' || true)"
[[ -z "$unexpected" ]] || fail "unexpected development records reached the index: $unexpected"

(cd "$target" && bash scripts/agent-local-only-check.sh status >/dev/null 2>&1) ||
  fail "specs and journals must pass the local-only check"

git -C "$target" add -f docs/superpowers/plans/checkout/plan.md docs/superpowers/plans/checkout/summary.md \
  .agents/tasks/checkout/task.md
set +e
out="$(cd "$target" && bash scripts/agent-local-only-check.sh status 2>&1)"
rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail "a force-added plan must fail the local-only check"
[[ "$out" == *"docs/superpowers/plans/checkout/plan.md"*"local-only development record"* ]] ||
  fail "the check must name the plan as a development record: $out"
[[ "$out" == *"docs/superpowers/plans/checkout/summary.md"* ]] || fail "the check must name the summary: $out"
[[ "$out" == *".agents/tasks/checkout/task.md"* ]] || fail "the check must name the task packet: $out"
[[ "$out" != *"journal.md"* && "$out" != *"specs/checkout/design.md"* ]] ||
  fail "pushable records must not be reported: $out"

# Design case 10: a tracked plain .gitignore (without the block) passes the check.
git -C "$target" rm -q --cached -f docs/superpowers/plans/checkout/plan.md docs/superpowers/plans/checkout/summary.md \
  .agents/tasks/checkout/task.md
printf 'node_modules/\n' > "$target/.gitignore"
git -C "$target" add .gitignore
(cd "$target" && bash scripts/agent-local-only-check.sh status >/dev/null 2>&1) ||
  fail "a tracked plain .gitignore must pass the local-only check"

# --ignore-target gitignore keeps the block in .gitignore only.
gi_target="$TMP_ROOT/gitignore-project"
mkdir -p "$gi_target"
git -C "$gi_target" init -q
bash "$ROOT_DIR/agent-bootstrap/bootstrap-multi-agent-project.sh" --target "$gi_target" --workflow full \
  --ignore-target gitignore >/dev/null 2>&1
grep -Fq "$marker" "$gi_target/.gitignore" || fail "--ignore-target gitignore must write .gitignore"
gi_exclude="$(git -C "$gi_target" rev-parse --git-path info/exclude)"
case "$gi_exclude" in /*) ;; *) gi_exclude="$gi_target/$gi_exclude" ;; esac
if [[ -f "$gi_exclude" ]] && grep -Fq "$marker" "$gi_exclude"; then
  fail "--ignore-target gitignore must not also write the exclude file"
fi
# A rerun keeps the block where it already is.
bash "$ROOT_DIR/agent-bootstrap/bootstrap-multi-agent-project.sh" --target "$gi_target" --workflow full --force >/dev/null 2>&1
if [[ -f "$gi_exclude" ]] && grep -Fq "$marker" "$gi_exclude"; then
  fail "a rerun must keep the block in .gitignore"
fi

# A linked worktree writes to the common exclude file.
wt_repo="$TMP_ROOT/wt-repo"
mkdir -p "$wt_repo"
git -C "$wt_repo" init -q
git -C "$wt_repo" -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m seed
git -C "$wt_repo" worktree add -q "$TMP_ROOT/wt-second"
bash "$ROOT_DIR/agent-bootstrap/bootstrap-multi-agent-project.sh" --target "$TMP_ROOT/wt-second" --workflow full >/dev/null 2>&1
wt_exclude="$(git -C "$TMP_ROOT/wt-second" rev-parse --git-path info/exclude)"
case "$wt_exclude" in /*) ;; *) wt_exclude="$TMP_ROOT/wt-second/$wt_exclude" ;; esac
grep -Fq "$marker" "$wt_exclude" || fail "worktree block must land in the common exclude file: $wt_exclude"
[[ "$wt_exclude" == "$wt_repo/.git/info/exclude" ]] || fail "worktree exclude must be the common one, got $wt_exclude"
[[ ! -f "$TMP_ROOT/wt-second/.gitignore" ]] || ! grep -Fq "$marker" "$TMP_ROOT/wt-second/.gitignore" ||
  fail "worktree must not write the block to .gitignore"

# Monorepo subprojects: the block is anchored under each subproject prefix.
mono="$TMP_ROOT/mono"
mkdir -p "$mono/apps/a" "$mono/apps/b"
git -C "$mono" init -q
kit() { bash "$ROOT_DIR/agent-bootstrap/bootstrap-multi-agent-project.sh" --target "$1" --workflow full >/dev/null 2>&1; }
ignored() { git -C "$mono" check-ignore -q "$1"; }
kit "$mono/apps/a"
printf 'x\n' > "$mono/AGENTS.md"; printf 'x\n' > "$mono/apps/b/AGENTS.md"; mkdir -p "$mono/apps/a/sub"; printf 'x\n' > "$mono/apps/a/sub/x.bak.1"
ignored apps/a/AGENTS.md || fail "apps/a/AGENTS.md must be ignored"
ignored apps/a/.agents/x || fail "apps/a/.agents/ must be ignored"
ignored apps/a/sub/x.bak.1 || fail "slash-less patterns must still match at depth inside apps/a"
ignored AGENTS.md && fail "root AGENTS.md must not be ignored"
ignored apps/b/AGENTS.md && fail "apps/b/AGENTS.md must not be ignored"
kit "$mono/apps/b"
ignored apps/b/AGENTS.md || fail "apps/b/AGENTS.md must be ignored after generating apps/b"
ignored AGENTS.md && fail "root AGENTS.md must stay unignored"
mono_ex="$mono/.git/info/exclude"
grep -Fxq "$marker apps/a/" "$mono_ex" || fail "apps/a block marker missing"
grep -Fxq "$marker apps/b/" "$mono_ex" || fail "apps/b block marker missing"
before="$(cat "$mono_ex")"
kit "$mono/apps/a"; kit "$mono/apps/b"
[[ "$(cat "$mono_ex")" == "$before" ]] || fail "rerun must be idempotent"
[[ "$(grep -Fc "$marker" "$mono_ex")" -eq 2 ]] || fail "expected exactly two blocks"

# ---- The journal: an entry lives in a commit; closing a packet changes no tracked file ----
kit_run() {  # <kit folder> <project> [bootstrap options]: generate or upgrade without host variables
  local kit="$1" project="$2"
  shift 2
  env -u CLAUDECODE -u CLAUDE_CODE_SESSION_ID -u CODEX_THREAD_ID -u CODEX_HARNESS_SESSION \
    -u AGENT_HOST_SESSION_ID -u AGENT_ORCH_PARENT \
    bash "$kit/bootstrap-multi-agent-project.sh" --target "$project" --workflow full "$@" >/dev/null 2>&1
}
# flat <file>: the text with each run of whitespace as one space (the docs wrap lines).
flat() { tr -s '[:space:]' ' ' <"$1"; }
doc_rule() {  # <project> <file> has|lacks <phrase>...
  local project="$1" file="$2" mode="$3" text phrase
  shift 3
  [[ -f "$project/$file" ]] || { fail "missing generated doc $file"; return 0; }
  text="$(flat "$project/$file")"
  for phrase in "$@"; do
    if [[ "$mode" == has ]]; then
      [[ "$text" == *"$phrase"* ]] || fail "$file must contain: $phrase"
    else
      [[ "$text" != *"$phrase"* ]] || fail "$file must not contain: $phrase"
    fi
  done
}
JOURNAL_DOCS=(AGENTS.md docs/agent-configs/task-journal.md docs/superpowers/plans/README.md
  docs/agent-configs/agent-handoff-reference.md)
journal_rules() {  # <project>: every generated doc states the rule and none keeps the older one
  local doc
  doc_rule "$1" AGENTS.md has 'the committing seat adds one in each commit that changes tracked files' \
    'For closure, a merge or later results, write only to the packet, no tracked file.'
  doc_rule "$1" docs/agent-configs/task-journal.md has 'in each commit that changes tracked files' \
    'complete before a push or PR/MR' 'no merge, CI pass or acceptance that has not happened' \
    'Closure, a merge and later results add no entry'
  doc_rule "$1" docs/superpowers/plans/README.md has \
    'in each commit that changes tracked files; closure and merges add none'
  doc_rule "$1" docs/agent-configs/agent-handoff-reference.md has 'gets no closure entry' \
    'at close also remote CI, PR/MR link and merge commit' '`tier close` prints the final arrangement.'
  for doc in "${JOURNAL_DOCS[@]}"; do
    doc_rule "$1" "$doc" lacks 'recording closure adds the final' 'final journal entry' 'Manually mirror' \
      'arrangement for the journal' 'with each commit that changes tracked files'
  done
}

jr="$TMP_ROOT/journal-rule"
mkdir -p "$jr/src" "$jr/docs/superpowers/plans/checkout"
git -C "$jr" init -q -b main
git -C "$jr" config user.name Test
git -C "$jr" config user.email test@example.invalid
printf 'a\n' >"$jr/src/app.txt"
printf 'b\n' >"$jr/src/lib.txt"
printf '# Checkout journal\n\n## 2026-01-02\n\n- Added the app.\n' >"$jr/docs/superpowers/plans/checkout/journal.md"
kit_run "$ROOT_DIR/agent-bootstrap" "$jr" || fail "journal fixture: generation failed"
git -C "$jr" add -A
git -C "$jr" commit -q -m init
journal_rules "$jr"

# Closing leaves git exactly as it was: a clean tree stays clean, and a tree
# with the user's staged, unstaged and untracked changes keeps each of them.
# Every tier, both modes, and a terminal, Claude and Codex as the host.
python3 -I -B - "$jr" <<'PY' || fail "closing a packet changed git state"
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
os.chdir(root)
base = {k: v for k, v in os.environ.items() if not k.startswith(("AGENT_", "CODEX_", "CLAUDE"))}
envelope = json.dumps(dict(original_workspace=str(root), target_repository=str(root),
                           target_source="user", session_id="alpha"))
HOSTS = dict(terminal=base, codex=dict(base, CODEX_THREAD_ID="beta"),
             claude=dict(base, CLAUDECODE="1", AGENT_HOST_SESSION_ID="alpha", AGENT_WORKSPACE_CONTEXT=envelope))
JOURNAL = root / "docs/superpowers/plans/checkout/journal.md"


def sh(*cmd, env=base):
    done = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=120)
    assert done.returncode == 0, (cmd, done.returncode, done.stdout[-400:], done.stderr[-400:])
    return done.stdout


def tier(*args, task, env):
    return sh("scripts/agent-guard.sh", "tier", *args, "--task", task, env=env)


def review(task, name, key, value):
    head = "Cross-review attempt" if name == "audit-review.md" else "Attempt"
    (root / ".agents/tasks" / task / name).write_text(f"## {head} 1\n\n{key}: {value}\n", encoding="utf-8")


def state(task):
    return json.loads((root / ".agents/tasks" / task / "state.json").read_text(encoding="utf-8"))


def to_resolution(task, size, mode, env):
    tier("set", size, task=task, env=env)
    if size != "small":
        tier("mode", mode, task=task, env=env)
    tier("advance", task=task, env=env)
    if size == "large":
        review(task, "gate-review.md", "sufficient_for_coding_model", "yes")
        tier("advance", task=task, env=env)
    tier("advance", task=task, env=env)
    if size != "small":
        review(task, "verify-review.md", "verdict", "pass")
        tier("advance", task=task, env=env)
    if size == "large":
        review(task, "audit-review.md", "verdict", "pass")
        tier("advance", task=task, env=env)
    assert state(task)["phase"] == "resolution", (task, state(task))


def git_state():
    found = {name: sh("git", *args) for name, args in (
        ("status", ("status", "--porcelain=v1", "--untracked-files=all")),
        ("staged", ("diff", "--cached")), ("unstaged", ("diff",)),
        ("head", ("rev-parse", "HEAD")), ("stash", ("stash", "list")))}
    found["journal"] = hashlib.sha256(JOURNAL.read_bytes()).hexdigest()
    found["journals"] = sorted(str(p) for p in (root / "docs/superpowers/plans").rglob("journal.md"))
    return found


def close_keeps(task, env, reason=None, clean=False):
    before = git_state()
    if clean:
        assert before["status"] == "", ("the tree must start clean", before["status"])
    tier("close", *(("--reason", reason) if reason else ()), task=task, env=env)
    assert state(task)["status"] == "closed", (task, state(task))
    after = git_state()
    changed = [key for key in before if before[key] != after[key]]
    assert not changed, (task, changed, after["status"])


CASES = (("small", "standalone", "terminal"), ("medium", "standalone", "claude"), ("large", "standalone", "codex"),
         ("medium", "orchestrator", "claude"), ("large", "orchestrator", "codex"), ("medium", "orchestrator", "codex"),
         ("large", "orchestrator", "claude"))
for size, mode, host in CASES:
    task = f"clean-{size}-{mode}-{host}"
    to_resolution(task, size, mode, HOSTS[host])
    close_keeps(task, HOSTS[host], clean=True)

# An analysis or review packet that never changed a tracked file: closing it
# creates no journal and no other tracked change.
tier("set", "small", task="review-only", env=base)
close_keeps("review-only", base, reason="user: the review is done", clean=True)
assert not (root / "docs/superpowers/plans/review-only").exists()

# The user's own work in progress, the journal included, survives a close.
(root / "src/app.txt").write_text("a\nstaged by the user\n", encoding="utf-8")
sh("git", "add", "src/app.txt")
(root / "src/lib.txt").write_text("b\nnot staged\n", encoding="utf-8")
JOURNAL.write_text(JOURNAL.read_text(encoding="utf-8") + "\n## 2026-01-03\n\n- Draft entry of the next commit.\n",
                   encoding="utf-8")
(root / "notes.txt").write_text("untracked\n", encoding="utf-8")
dirty = git_state()
assert dirty["staged"] and dirty["unstaged"] and "?? notes.txt" in dirty["status"], dirty["status"]
for size, mode, host in CASES:
    task = f"dirty-{size}-{mode}-{host}"
    to_resolution(task, size, mode, HOSTS[host])
    close_keeps(task, HOSTS[host])
assert git_state() == dirty
PY

# An upgrade replaces the older rule in every doc, keeps the user's own text
# and leaves the project's journal alone. "Kit old" is a copy of the bundle
# whose generator still writes the older rule.
kit_old="$TMP_ROOT/kit-old"
cp -R "$ROOT_DIR/agent-bootstrap" "$kit_old"
python3 -I -B - "$kit_old" <<'PY' || fail "could not build the older kit for the journal upgrade"
import sys
from pathlib import Path

lib = Path(sys.argv[1]) / "lib"
SWAPS = (("in each commit that changes tracked files",
          "with each commit that changes tracked files, and the seat recording closure adds the final one", 3),
         ("gets no closure entry", "takes the final journal entry", 1))
for new, old, wanted in SWAPS:
    seen = 0
    for name in ("writers-docs.sh", "onboarding.sh"):
        text = (lib / name).read_text(encoding="utf-8")
        seen += text.count(new)
        (lib / name).write_text(text.replace(new, old), encoding="utf-8")
    assert seen == wanted, (new, seen, wanted)
PY
up="$TMP_ROOT/journal-upgrade"
mkdir -p "$up/docs/superpowers/plans/checkout"
git -C "$up" init -q -b main
printf '# Checkout journal\n\n## 2026-01-02\n\n- Added the app.\n' >"$up/docs/superpowers/plans/checkout/journal.md"
kit_run "$kit_old" "$up" || fail "journal upgrade: the older kit failed to generate"
for doc in AGENTS.md docs/agent-configs/task-journal.md docs/superpowers/plans/README.md; do
  doc_rule "$up" "$doc" has 'recording closure adds the final'
done
doc_rule "$up" docs/agent-configs/agent-handoff-reference.md has 'final journal entry'
python3 -I -B - "$up/AGENTS.md" <<'PY' || fail "journal upgrade: no USER block to edit in AGENTS.md"
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
marker = "<!-- BEGIN USER: agents:extra -->\n"
assert text.count(marker) == 1
path.write_text(text.replace(marker, marker + "Team rule: release notes stay in French.\n"), encoding="utf-8")
PY
journal_before="$(shasum -a 256 <"$up/docs/superpowers/plans/checkout/journal.md")"
kit_run "$ROOT_DIR/agent-bootstrap" "$up" || fail "journal upgrade: the upgrade failed"
journal_rules "$up"
grep -Fq 'Team rule: release notes stay in French.' "$up/AGENTS.md" ||
  fail "journal upgrade: the user's own AGENTS.md text was lost"
[[ "$(shasum -a 256 <"$up/docs/superpowers/plans/checkout/journal.md")" == "$journal_before" ]] ||
  fail "journal upgrade: the project's journal changed"
for doc in "${JOURNAL_DOCS[@]}"; do
  [[ -z "$(find "$up/$(dirname "$doc")" -maxdepth 1 -name "$(basename "$doc").generated.*" -print -quit)" ]] ||
    fail "journal upgrade: $doc was left as a candidate, so the older rule stays in force"
done

if [[ -s "$TMP_ROOT/failures" ]]; then
  printf 'local-only-mode-test: %s failure(s)\n' "$(wc -l <"$TMP_ROOT/failures" | tr -d ' ')" >&2
  exit 1
fi

printf 'local-only-mode-test: ok\n'
