# Upgrade safety fixes, a per-project usage report and stale packet repair

Date: 2026-12-19. Branch: `feature/upgrade-safety-usage-report` from main
`7c0afaf` (release 2026.12.15.1). One commit; the release bump rides in it.
Packet: `upgrade-safety-usage-report`, tier large, every seat, plus two
independent cross-check reviewers for parts A and B.

Owner decisions (2026-12-19): parts A, B and C in one branch (part D, stale
packets made before the first commit, added on the owner's request of
2026-12-20). The owner keeps the stale-tier warning: pre-final does not
fail on a stale tier. @gate (2026-12-20): pass with required changes, folded
in below as "@gate amendments". A large packet with the full roster;
after @build, two extra reviewers (one Claude, one Codex) check A and B on
their own and the coordinator reconciles their findings with @verify and
@audit before @owner.

## Why

- Codex reviewed PR #30 at `a49893b` (the same tree as main `7c0afaf`) and
  asked for changes; the PR was already merged and tagged. Its `replay.sh`
  reproduced both findings on main on 2026-12-19:
  - linked `.claude`: upgrade exit 0, tracked `config/claude/settings.json`
    changed (+114/-1) on protected `main`; the regular folder is refused;
  - Stop paused before its first token read: the REPLACE turn ends
    (`active False`, the next prompt is not asked).
- None of the owner's seven kit projects has a linked kit folder, so no
  damage is known; the defect ships in a release all the same.
- Whether the kit helps a project is not measured. The projects already
  record what is needed (packets, verification, tier, pre-final events), but
  only `tier stats` reads any of it, and only the tier records.

## Part A: upgrades never write through a linked folder

### Defect

`harness_path_is_link` (`agent-bootstrap/lib/core.sh`) tests only the last
path part. The plan step in `bootstrap-multi-agent-project.sh` (the loop that
turns `update`/`merge` of a link into `conflict`) does the same, while its own
`local_sha256` helper already walks every part. `gate_check`
(`harness-kit-run.sh`) runs `git ls-files` on the unresolved path; Git
refuses a path beyond a link, the error is discarded, and the write counts as
untracked. So the no-baseline `.claude/settings.json` branch merges into the
real tracked file.

### Rule

A managed path is **linked** when the file, or any folder between the project
root and the file, is a symbolic link. The project root itself is not
checked (it may sit under a link such as `/tmp`).

1. An existing file on a linked path is never replaced or merged in place:
   `kept` when the kit output did not change since the baseline, else a
   candidate beside it (`<path>.generated.<STAMP>`), as for a linked file
   today. The no-baseline `.claude/settings.json` branch follows the same
   rule.
2. One rule for every caller: `harness_path_is_link` (used by the upgrade
   decision, `lib/render.sh` lock state and `lib/writers-docs.sh` CLAUDE.md)
   and the plan step in `bootstrap-multi-agent-project.sh`.
3. Preview (`--plan`, `--upgrade-plan`) and apply give every path the same
   action.
4. `gate_check` looks a write up under the path Git tracks: the resolved
   path relative to the repository root. A tracked file reached through a
   link counts as a tracked write. A resolved path outside the repository is
   not a tracked file of this repository; that case behaves as today.
5. Creating a missing file is unchanged.

### @gate amendments

- Forced writes (`write_file` with `FORCE=true`, the machine lock refresh)
  bypass the upgrade decision: a linked ancestor is never written through
  there either. The leaf-only exceptions (force, reset, lock replacement of a
  linked leaf) stay. A lock behind a linked ancestor is never refreshed; the
  run reports a conflict instead of claiming a done upgrade.
- Staged generation (preview) checks every component against the original
  project, so preview and apply decide alike; the Python digest and the plan
  step share one component check.
- `gate_check` maps each planned write (imports, promotions, reset
  replacements included) to its physical path relative to the Git top level,
  reads the tracked set once, and fails on Git errors instead of ignoring
  them.
- A preserved linked original is never `chmod`ed; candidate promotion
  (also `--apply-candidates --only`) checks the destination and refuses a
  linked ancestor, a link, a folder or a collision.
- Pending candidates under a linked parent stay visible to status and
  verification through the logical managed path.

### Tests

Fixture: `.claude` links to `config/claude`, both tracked, branch `main`.

| Id | Case | Expected |
|---|---|---|
| A-1 | upgrade, settings without a baseline (the replay case) | tracked file byte-identical; a candidate is reported |
| A-2 | upgrade, baseline, file not edited, kit changed | candidate, not `update`; file byte-identical |
| A-3 | upgrade, baseline, file edited, kit changed | candidate; file byte-identical |
| A-4 | fresh install into a project whose linked `.claude` has a tracked settings file | candidate, not `merge`; file byte-identical |
| A-5 | `--upgrade-plan` then apply on the A-2 fixture | same action for every linked path |
| A-6 | `--take-kit .claude/settings.json` on `main` | refused, as for a regular folder |
| A-7 | the file itself is a link | unchanged from today |

## Part B: an expired Stop never ends a newer turn

### Defect

`context_event` (`agent-tier.py`) registers the turn ticket, then
`terminal_event` reads the `seen` token. A Stop without a turn id that is
paused between the two can wake after its ticket expired and after a
`REPLACE:` prompt wrote a new token. It then reads the new token as `seen`,
finds no change, and the forced fallback path sets `active` to false.

### Rule

A Stop or StopFailure without a turn id that runs without turn ordering may
end only a turn whose token was current when the hook joined the queue. When
it cannot show that, it keeps the turn and prints the existing "without turn
ordering" warning. Suggested mechanism, for @gate to confirm: read the token
before `ticket.register()` and pass it to `terminal_event`.

@gate amendment: the token read before registration is an immutable
admission token, kept apart from the `seen` value used around process
lookup. On an unordered decision the hook may end the turn only when the
admission token is valid, not empty and equal to the current token under
the decision lock; two missing tokens are no proof.

Unchanged: ordered decisions, events with a turn id, and the documented
broken-queue fallback (README, "Packet coordination") when no REPLACE came in
between.

### Tests

| Id | Case | Expected |
|---|---|---|
| B-1 | both hosts: Stop paused after joining the queue, before its first token read; REPLACE accepted; Stop resumes | turn active; the next prompt is asked |
| B-2 | the existing case in `scripts/test-orchestration.sh` (pause in the lock poll, after the first read) | still passes; its comment says where it really pauses |
| B-3 | broken-queue matrix (Interrupt, SessionEnd, Stop, StopFailure) | same results as today |

## Part C: a usage report built on `tier stats`

### Today

`tier stats` (`op_stats` in `agent-tier.py`) reads `tier.json` records:
tasks per tier, suggestion kept/lowered/raised, pre-final and push warnings,
median time to close. Packets without a tier record are not counted. The
iOS project has 102 packets with a `state.json`, 65 of them with a tier
record.

### Additions to `tier stats`

Text and `--json`. Existing JSON keys keep their meaning; only new keys are
added. `--since` filters every section.

1. **Packets** from each `state.json`, with or without a tier record:
   counts by status (`open`, `awaiting_user`, `parked`, `closed`, other) and
   the packets waiting on the owner, oldest first (text shows five with their
   age; JSON lists all). Age and `--since` use the first tier history time,
   else `updated_at`.
2. **Verification** per packet from `verification.status`, normalized:

   | Recorded | Reported |
   |---|---|
   | `pass`, `passed` | pass |
   | `pass_with_conditions`, `passed_with_conditions`, `pass_with_findings` | pass with conditions |
   | `fail`, `failed` | fail |
   | `blocked` | blocked |
   | `not_run` | not run |
   | missing or null | not recorded |
   | anything else | other (JSON lists the raw values) |

3. **Revisions**: packets with `revision_rounds` above zero, and the total.
4. **Pre-final checks** from the event log (`TIER_EVENTS`): packets with at
   least one `gate_status: fail`, packets with at least one verification
   fail, events by gate status, and events with no tier block (turns outside
   a packet) as one count. Counts are per packet, never per event.
5. **Read-only**: `tier stats` writes nothing in the project (no lock file,
   no healing, no state). A test checks the tree is byte-identical.
6. **Stale open packets**: open packets with a declared tier that are
   stuck: the task can move to the current branch (the part D hint), or its
   recorded branch is gone and is not the default branch. Packets on other
   existing branches, and every packet recorded on a named branch when HEAD
   is detached, are listed apart as `elsewhere` (`tier show` still calls
   those stale for the current checkout). Computed read-only (no
   measurement, no record update, no fetch); a repository, object or ref
   that cannot be read puts the packet under `unavailable`, never stale.
7. **Last activity**: the latest valid packet update, tier history or event
   time; unknown when there is none.

@gate amendments: packet sections count readable `state.json` files (with
or without a tier record); failure counts are distinct packet ids from
`event.tier.task` (a tier block with a null task is unattributed; `ACTIVE` is
never used); the gate status histogram and the no-tier-block count are per
event; past verification failures stay apart from the latest status;
`--since` is an inclusive UTC date.

### Cross-project summary

A new bundle script, `agent-bootstrap/kit-stats.sh <project>...` (@gate may
rename it), runs from the home install and is never copied into projects.
For each project it runs the home's `agent-tier.py --root <project> stats
--json` in a fresh process, with the project as working folder and an
absolute `TIER_EVENTS` for that project's log, and
reads the kit version from the project's lock. One row per project: kit
version, last activity, packets (closed / waiting on the owner / open),
packets with a verification fail, packets with a gate fail, tier lowered and
raised. `--json` prints the rows. A project with no kit data prints "no kit
data". Projects on older kit versions get the same report, because the
home's code reads their files.

### Tests

| Id | Case | Expected |
|---|---|---|
| C-1 | fixture with packets for every status and verification value, with and without tier records, and an event log | expected counts in text and JSON |
| C-2 | existing `tier stats` tests | unchanged |
| C-3 | read-only | tree byte-identical after `tier stats` and `kit-stats.sh` |
| C-4 | `kit-stats.sh` over one project with data and one without | two rows; valid JSON |
| C-5 | drift test | the new script is in the bundle and the home, not in generated projects |

## Part D: a packet made before the first commit can follow its branch

Reported twice on 2026-12-19/20 from `android_audio_vtvr` (kit 2026.12.15.1,
whose `agent-tier.py` equals main): Codex finding F06 and the owner's bug
report "Tier stale không thể khôi phục khi packet được tạo trước commit đầu
tiên". Reproduced on main in a scratch project (generated runtime, isolated
HOME): steps and output in the packet's evidence.

### Root cause

`tier set` on an unborn branch records `start_commit: EMPTY_TREE` and the
unborn branch name (change-tiers spec: "with no HEAD at tier set: the empty
tree"). The move rule (change-tiers spec rule 5, `follows_branch`) rejects an
`EMPTY_TREE` start together with a missing commit ("a start that is not
here"). The case was never specified, and it ends in a dead end:

| Step (scratch reproduction) | Today |
|---|---|
| `tier set large` before any commit | record `main`, start `EMPTY_TREE` |
| first commit on `main` | measured, not stale |
| `feature/x` with work | stale, **no hint** |
| `tier set large` on `feature/x` | prints "Tier set: large" but **does not move** the task |
| `tier set large --base main` | sets the base, **still stale** |
| pre-final | exit 0, `gate_status: pass`, "the tier is not checked" |
| control: task started after a commit, same steps | hint shown; `tier set` moves it |

Classification: an unspecified case that behaves as a bug (no way out
without editing `tier.json`, which only the tier commands may write), plus a
misleading success line from `tier set`.

### Rule

1. A task follows the current branch on `tier set` when all hold:
   - its start is `EMPTY_TREE` and its recorded branch is the default
     branch (the name the unborn branch had);
   - HEAD has a commit, the current branch is not the default branch;
   - HEAD shares history with the default branch (a merge base exists), so
     an orphan branch never takes the task.
   This is the existing rule 5 with the empty tree as a start on the default
   branch. Ancestry cannot tell a related branch from an unrelated one that
   forked from the default branch; that holds for every task today, and the
   guard is the same: the task moves only when the owner runs `tier set
   --task <id>` on that branch. Nothing moves a task automatically.
2. pre-final and `tier show` print the existing hint ("run tier set on this
   branch to move the task") whenever rule 1 holds.
3. A `tier set` on another branch that does not move the task says so and
   why, instead of only "Tier set: <tier>".
4. The move appends to the history and changes only `branch`. Start
   (`EMPTY_TREE`), declared tier, reason, mode, `coding_started_tier`,
   review verdicts, budgets and `state.json` stay as they are. The empty
   tree keeps its meaning everywhere else.
5. After the move the task is measured like any task moved from the default
   branch: from the merge base with the default branch. All work on the task
   branch and all uncommitted work count; commits already on the default
   branch are the shared base. For `android-base-architecture` that leaves
   out only the root commit `eb8d00e` (4 files: journals and the app scope
   spec) and keeps P0–P4.

Rejected: rewriting `start_commit` to the root commit or to `state.json`
`base_commit` (changes recorded data, and `base_commit` is written by seats,
not by the tier commands); a new `tier move` command (more surface, the same
guard as `tier set`); keeping the empty tree as the measure base on the task
branch (counts teammates' commits merged from the default branch).

### pre-final when the tier is not checked

A stale tier stays a warning and pre-final passes (owner, 2026-12-20,
consistent with the 2026-11-10 decision that checks warn and do not block).
Every stale task that can move is told how, and Part C's `tier stats` lists
open packets that are stale.

### @gate amendments

- The empty tree gets its own decision path (known default ref, recorded
  branch equal to it, named current branch, a HEAD commit, a merge base);
  one helper gives eligibility and the reason to both `collect` and
  `op_set`, so the hint and the move never disagree. `--base` never
  authorizes a move onto an orphan branch.
- The recovery `tier set` is a branch repair: every tier field except
  `branch` and the appended history stays (null `coding_started_tier`
  included) and `state.json` stays byte-identical. When nothing moves,
  `tier set` keeps its line and adds why, e.g. "Task remains on main. The
  current branch other has no shared history with main."

### Tests

| Id | Case | Expected |
|---|---|---|
| D-1 | task set on an unborn `main` | record `main`, start `EMPTY_TREE` (unchanged) |
| D-2 | first commit on `main`; `feature/x` with work; `tier show`, pre-final | stale, with the hint |
| D-3 | `tier set large --task demo` on `feature/x` | branch `feature/x`; start, declared tier, mode, reason, `coding_started_tier` unchanged; history longer by the new entries only |
| D-4 | pre-final after D-3 | tier checked again; measured from the merge base with `main`; the work on `feature/x` and uncommitted files counted |
| D-5 | orphan branch (no shared history); `tier set` | not moved; the output says why |
| D-6 | recorded branch is not the default branch and still exists | not moved (unchanged) |
| D-7 | task started after a commit | behaviour unchanged (existing tests) |

### Recovery and upgrade

- Existing stale packets: upgrade the kit, check out the task branch, run
  `scripts/agent-guard.sh tier show --task <id>` (the hint appears), then
  `scripts/agent-guard.sh tier set <declared tier> --task <id>`. No manual
  edit; back up the packet folder first.
- Other projects: a normal upgrade. Only open packets whose `tier.json` has
  `"start_commit": "4b825dc642cb6eb9a060e54bf8d69288fbee4904"` and a branch
  other than the current one need the step above. The README section "Tier
  measurement" says so.

## Out of scope

Follow-ups, only if the report shows a need:

- review findings recorded as JSON; token cost per packet;
- rework after close (the task's file list is not recorded);
- one enforced verification status list when seats write `state.json`;
- splitting turn and queue handling out of `agent-tier.py` (3,622 lines);
  trigger: one more race in that area after this release;
- cleaning `.displaced-*` files;
- linked-ancestor hardening of secondary writers found by @gate (A-F5):
  the `.gitignore` and exclude writers, migration cleanup, the one-shot
  direct writes and pin hashing (deferred by the coordinator on
  2026-12-20 for a fast release; none writes a tracked file through a link
  in the reproduced case);
- linked or aliased destinations found by the A/B cross-checkers, all
  present before this change: two managed folders linked to one physical
  folder (`.codex` to `.claude`: preview and apply differ, a candidate can
  be promoted onto the wrong file), `.agents/state` linked into a tracked
  folder, a linked `scripts` folder, a parent folder replaced while the kit
  writes, `--force --upgrade-plan` leaving out a dangling leaf, and
  candidates left under a linked folder after `--rollback`. A real fix
  needs one map from every logical managed path to its physical
  destination, refusing ambiguous ones; that is a design task, not a patch;
- test runs inherit agent session variables (`CLAUDECODE`,
  `CLAUDE_CODE_SESSION_ID`): five fast-tier suites fail with "nested Codex
  launch blocked" when run from an agent session (seen on main 7c0afaf).
- a read-only `.agents/state` makes the guard read the events log from its
  fallback state folder, so `tier stats` can show fewer gate and
  verification failures than the project's log holds (inherited behaviour);
- `--take-kit` can leave the lock's `apply_state` at `pending` after a
  completed promotion, because the lock is computed before promotion
  (predates this change).

## Delivery

- Seats: @spec Claude; @gate, @build and @verify Codex `gpt-6.3-astra`
  xhigh; @audit Claude in a fresh read-only session; @owner the user. The
  two extra reviewers run after @build in fresh read-only sessions and see
  the code, not each other's findings.
- This repository has no generated runtime: the packet lives in
  `.agents/tasks/upgrade-safety-usage-report/` (local only), Codex seats run
  with `codex exec`, and the coordinator keeps `state.json` by hand.
- Verification: the affected suites from CONTRIBUTING.md while working, then
  `bash scripts/test.sh --full` once; Codex's `replay.sh` prints PASS for the
  linked fixture and `active True` for both pause points; CI green.
- Docs: README "How upgrades treat your files" (links, leaf or parent),
  "Tier measurement" (`tier stats` additions), the home section
  (`kit-stats.sh`); CHANGELOG.
- Release: `scripts/release.sh` in this branch; one commit; the owner names
  the PR target; tag after merge only with the owner's authorization.
- Size estimate: A 60–120 lines of code plus tests, B 10–30 plus tests, C
  150–250 plus tests, D 20–40 plus tests.
