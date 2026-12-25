# Workflow reliability: visible skips, required reviews, real actors and `tier advance`

Date: 2026-12-23. Branch: `feature/workflow-improvement` (from main `6f6ef73`).
Owner decision, 2026-12-23: from the stage 1 appraisal take group A (A1 to A4)
and the `tier advance` command (B1); the same day a downstream session was
paused three times by a host notice, which added the fix in "Background
notices" below. Owner, same day: all of it ships as one version.

## The case

The stage 1 appraisal graded the kit's automation C. These findings were run
again on a scratch project of kit 2026.12.23.1:

- A Stop for a session with no snapshot exits 0 with one stderr line, which
  Claude Code does not show. A failing test passes unseen.
- With the test tool off the hook's PATH, Stop exits 2 ("verification error,
  npm, exit 127") on every turn. The model cannot fix a PATH, so each turn
  costs one forced extra turn.
- A large packet closes right after `tier set`, with no review file.
- The doctor ends with "Fail: 0" while `disableAllHooks` is true, and prints
  nothing for the same key in `.claude/settings.local.json`.
- `tier close` writes `closed_by: user` whoever ran it. A denied edit and the
  acknowledgement that opens the path leave no event.
- The script writes `phase` when a packet opens and when it closes. Between
  those, agents edit `state.json` by hand: in this repository 12 of 24 packets
  are not closed, with phases such as `released` and `delivery`.

## A1. Close-out says when it did not check

`agent-hook.sh close-out` keeps its exit codes, with one exception below. Every
path that ends without a check now does three things: the stderr line, a
`systemMessage` on stdout (the way the existing warnings reach the user), and
one `closeout_skipped` event in `session-events.jsonl`.

| Reason | When | Message says |
|---|---|---|
| `no_snapshot` | no python3, no usable session id or state folder, or no snapshot file | this turn was not checked; run pre-final |
| `seat_running` | a Codex seat of this conversation is still running | as today, now visible |
| `not_rechecked` | second Stop of a turn (`stop_hook_active`) while the snapshot still differs | the earlier failure was not checked again; the next Stop checks |
| `other_worktree` | the payload `cwd` is a linked worktree of this repository | close-out covers the main checkout only; once per session and worktree |
| `command_not_found` | every failing result is a verification command that is not on PATH | the change is unverified; names the command and the PATH fix |

`command_not_found` is the exception: Stop no longer exits 2 for it. It warns,
keeps the snapshot (the next Stop tries again) and logs the event. The guard
marks such a result `reason: command_not_found`; the report status stays
`error` and an explicit `pre-final --run-verify` still exits 2. A command that
starts and then fails is a failure as before, also with exit 127 from a
wrapper.

`agent-guard.sh stats` gains one line: close-outs not checked, by reason.

## A2. The tier's reviews are named, and a close without them needs a reason

Today `missing_reviews` exists only after a raise during coding. New:
`pending_reviews` lists the reviews the declared tier needs (medium: `@verify`;
large: `@gate`, `@verify`, `@audit`) whose latest attempt does not pass.

- Pre-final: the tier block carries `pending_reviews`; an `ok` summary ends
  with "; @verify review to come". No warning and no change of gate status: a
  build runs before its review.
- `tier show --pr-line`: "· @verify review not passed yet".
- `tier close`: with pending reviews it stops and names them. With
  `--reason TEXT` (the user's words) it closes, warns, and records the seats in
  the close entry (`overrode`); the PR line then says "closed without @verify
  review". Small packets and packets with no tier record close as today.

## A3. The doctor fails when hooks are off

- `disableAllHooks: true` in `.claude/settings.json`,
  `.claude/settings.local.json` or `~/.claude/settings.json` is a FAIL that
  names the file. So is `features.hooks = false` in `.codex/config.toml` or
  `~/.codex/config.toml`, in any TOML spelling (see "After the second
  review").
- A self-test sends three canned payloads through `scripts/agent-hook.sh` and
  expects exit 2 from each: a Claude Edit of a protected kit file, a background
  Agent call, and a Codex `apply_patch` on a protected kit file. It ignores
  stored acknowledgements and writes no events. A wrong exit code is a FAIL.

The self-test proves the scripts answer. It cannot prove that the host calls
them; that needs a real session (candidate C1, not in this change).

## A4. Records name the host that ran the command

- Every `tier.json` history entry gains `host`: `claude`, `codex` or
  `terminal`, read from the environment the same way `coordinator()` does.
  `closed_by: user` stays: the state contract defines it as the user's
  decision, and the new field says where it was recorded.
- `pre-edit` appends an `edit_guard` event for each denial and each
  acknowledgement (`action`, `path`, `pattern`, `host`). `stats` prints one
  line with both counts. No new protected paths in this change.

## B1. `tier advance`

```
tier advance --task <id> [--to <phase>] [--reason TEXT] [--action TEXT] [--by @seat]
```

It is the only writer of `phase`, `seat`, `owner`, `occupant`, `status`,
`revision_rounds` and `updated_at` between `tier set` and `tier close`. It
needs a declared tier and an open packet, runs under the packet lock and keeps
every other field of `state.json` (a missing `state.json` is first written in
its initial form, as `tier close` does).

Without `--to` it takes the next phase of the tier's path:

- small: `analysis` → `implementation` → `resolution`
- medium: `analysis` → `implementation` → `verification` → `resolution`
- large: `analysis` → `technical_review` → `implementation` → `verification` →
  `cross_review` → `resolution`

`--to` names any other move. The allowed set is each seat's "Exits" list in
the seat contracts, by tier:

| Move | Rule |
|---|---|
| back to `analysis`, `technical_review` (large) or `implementation` | allowed; `--reason` optional |
| back to `implementation` from `verification` or `cross_review` | adds 1 to `revision_rounds`; refused at 2, with the command that escalates |
| to `resolution` before the path gets there | needs `--reason`; stored as `escalation_reason` |
| from `resolution` to an earlier phase | needs `--reason` (the user's words); `revision_rounds` back to 0 |
| from a phase the kit does not know (`released`, ...) | needs `--to` and `--reason`: a repair |

A forward move past a review needs that review's latest attempt to pass:
`technical_review` → `implementation` (`@gate`), `verification` onward
(`@verify`), `cross_review` → `resolution` (`@audit`). Otherwise it stops and
names the two ways on: go back, or give `--reason`; with a reason it moves,
warns and records the seat (`overrode`), like a lowered tier. The orchestrator
launch of a large `@build` keeps its own hard check.

What it writes: `status` is `awaiting_user` at `resolution` and `open`
elsewhere; `seat` follows the phase; `owner` and `occupant` come from the
packet's `seats.json` (`user` at `resolution`); `requested_action` is a short
kit text for the target phase, or `--action`; `base_commit` is filled on the
first entry into `implementation` when it is null. `tier.json` gets an
`advance` entry with `from`, `to`, `by`, `host` and the reason. It prints the
move, the round count and the next seat with its launch line.

`tier close` stays the only way to `closed`.

### A move that was cut off

`tier.json` is written first, with `"applied": false` on the new entry, then
`state.json`, then the mark is removed. A failed write leaves either nothing
(the first write failed) or a marked entry that `state.json` does not have.
The next `tier advance` looks at the latest `advance` entry only:

| The latest `advance` entry | What happens |
|---|---|
| marked, and `state.json` is at its `to` | only the mark was left behind: it is cleared, the move counts |
| marked, `state.json` still at its `from`, same request (target, reason, reviews gone past, who moves, tier, host) | the move is finished: one entry |
| marked, `state.json` still at its `from`, another request (a reason given now, a review that turned negative, another target, tier or host) | the entry stays, marked, as a move that never took place; the new move is an entry of its own with its reason, `overrode`, tier and host |
| not marked | the move took place; a `state.json` deleted and written again at `analysis` starts new moves |

A marked entry is never a revision round. Entries of other kinds between the
failure and the retry (`mode`, `retry`, `set`) do not hide it. A refused retry
writes nothing. The `--action` text is not part of the request: a retry with
another text finishes the same move and its text is kept. Limits: `tier
close` does not clear a mark, so a closed record can keep one entry "not
applied"; a third write that fails leaves the mark on a move that took place,
and the next `tier advance` clears it. Older kits ignore the key when they
read the record.

### A packet whose seat is running

In orchestrator mode the launcher records a run (`turn-start`), and `AGENTS.md`
tells every seat to hand off with `tier advance`. While a run is `running`:

- `tier advance` from anyone but that seat is refused and writes nothing (the
  coordinator, a terminal, another conversation), as `tier mode` and `tier
  close` already were.
- `tier advance` from the seat itself is checked in full and kept with its
  run as a handoff request. `state.json` and the history do not change. The
  seat is the process that holds the id of the run and its task
  (`AGENT_ORCH_RUN`, `AGENT_ORCH_TASK`) next to the coordinator's key and
  generation (`AGENT_ORCH_PARENT`, `AGENT_ORCH_GENERATION`); the launcher
  gives it all four. The key and the generation alone are shared by every
  seat one conversation starts, so they do not tell the seat of a retry from
  the seat of the run before it. It prints "Handoff recorded" and tells the
  seat to end its turn.
  On Codex the seat's shell does not inherit the launcher's variables: Codex
  builds them from `inherit`, then `set`, then `include_only` (0.178.0). So
  the launcher passes the four values and the mark of a started seat
  (`CODEX_HARNESS_SESSION`) with `shell_environment_policy.set`, and the
  generated `.codex/config.toml` lists the four names in `include_only`.
  Which filter is in force is Codex's choice: the project's file counts only
  in a project the user's Codex config trusts, and with no trust record, or
  with the project marked untrusted, the user's own policy applies. So the
  launcher does not read either file. Before the run is recorded it asks
  Codex: `codex sandbox <the turn's options> -- /usr/bin/env -0` runs one
  command under the policy in force, with no model, and lists the variables
  it received (names only are kept). When the five arrive, nothing is added.
  When one is dropped, the launcher passes for that turn an `include_only`
  that names exactly the variables that arrived plus the five, and asks
  again: the five must arrive and the set of names must be the first set
  plus the five. So nothing the filter in force drops comes back, the user's
  entries stay and no file is rewritten. When Codex cannot answer (the
  command fails, a config it reads cannot be loaded, the answer cannot be
  confirmed, a name with `*` or `?` passes the filter), the seat is not
  started and nothing is recorded: a seat without its identity could move
  another packet, so this check fails closed.
- `tier advance` from a started seat whose run is not the one running is
  refused and writes nothing: a seat of an earlier run, a seat started for
  another task, a seat whose turn has ended. The coordinator or the user
  moves the packet then. A seat started by hand in a standalone packet holds
  none of these values and moves its packet as before.
- `turn-end` applies the request when the run ends `complete`, under the same
  lock, and prints the move. A run that ends `blocked` (non-zero exit, no
  answer, failed build verification, changed context, missing or stale review)
  drops it and says so. The packet stays in the seat's phase, so no next seat
  can start.

A review that ran and says no is a complete run: its request (`--to
implementation`) is applied and counts a round. Only the attempt the turn
added counts: when the newest attempt holds no verdict (the template left as
it was), the review is pending, the run ends `blocked`, the request is dropped
and no round is used, whatever an older attempt said. After a `blocked` or
`interrupted` run of the phase's seat in the current round, a move on needs
`--reason` with the user's words and is noted; the retry decision (`tier
retry`) is unchanged, and nothing is dispatched by itself. A run still marked
`running` whose launcher is gone holds the packet until the user records that
decision. A seat that ended complete without asking leaves the move to the
coordinator. Standalone packets are not affected. The lock is held for one
command at a time, never for the length of a run, and a push is never blocked.

## Background notices do not pause a turn

Claude Code sends the end of a background command or agent through
UserPromptSubmit, as a prompt made only of `<task-notification>` blocks. The
turn guard took it for a new request from the user and paused the turn until
`MERGE:` or `REPLACE:`. On Claude such a prompt is now a host notice: it never
pauses, is never held back, changes neither scope nor generation, and during a
real pause passes with a "still paused" note without answering the pause.

Two things tell a notice from a message of the user:

- Shape. The prompt is made only of whole blocks. Each starts with `<task-id>`
  and has `<status>` and `<summary>`; each of the three is given once and
  holds text. Text around the blocks, a block that is not whole, or a required
  part that is empty, blank or given twice make it a prompt of the user, as
  before.
- Prompt id. Claude Code 2.1.357 sends `prompt_id` with every prompt, and the
  notice seen there carried the id of the prompt that started the turn. The
  guard keeps the ids of the last 64 prompts of the user in the turn record
  (ids, never text): every accepted prompt, and every message a pause held
  back. A notice-shaped prompt whose id is not among them is treated as any
  new prompt: it pauses the turn.

The id is a hint, not proof. `prompt_id` is not in the published hook
reference, so when the prompt carries none, or the turn record holds none (a
record written by an older kit, a host that sends none), the shape alone
decides. `turn_id` is Codex's field and plays no part here.

Not verified on a real host: which id a notice carries when its command ends
in a later turn, or after a `MERGE:` answer. Any kept id is accepted, which
covers the starting prompt and the latest one. A host that gave such a notice
an id of its own would pause that turn, and `MERGE: <text>` goes on. The
answer to a pause keeps its released form: the keyword alone does not answer.
Codex is unchanged: no such notice was seen there. Other host-made prompts are
not covered.

## After the independent review

A Codex council read the change on a frozen copy (2026-12-23) and reported 3
P1, 9 P2 and 1 P3; each was reproduced and fixed with a test. What they change
in the text above:

- A1: a command that PATH holds but that cannot start (a missing interpreter),
  and a path that does not exist, stay `failed_to_start` and block. The
  worktree note is marked as shown only once it has reached the user.
- A3: the self-test runs in its own state folder, and says so when the edit
  guard could not be tried. `features = { hooks = false }` is read on Python
  without `tomllib`.
- A4: a path that is not valid UTF-8 is logged with `?` for the odd bytes;
  `stats` skips a line it cannot read (which lines: the second review,
  below). The hooks pass the host to the guard, so a refusal made by a hook
  is logged as `claude` or `codex`.
- B1: history is written before `state.json`; a damaged `state.json`, a seat
  missing from the roster and a wrong round count are reported in plain words,
  and rounds are counted again from the history.

## After the second review

Codex read the `2026.12.23.2` tree on a frozen copy, with a fresh install and
an upgrade from `2026.12.23.1` (both passed), and found five round-one fixes
incomplete and one new defect. Each was reproduced on that tree with a test
that failed first:

- B1, a move that was cut off: the recovery read only the last history entry
  and its `from` and `to`. A retry with a reason lost the reason and
  `overrode`; an entry of another kind in between hid the move and counted it
  as a round; a repair was recorded twice. Now an explicit mark (above).
- B1, output: the first line printed the review verdict in place of the phase
  the packet left ("passed -> resolution").
- B1, a running seat (new): `tier advance` moved a packet whose seat was still
  running, so a build that then failed left the packet at `verification` and
  the next seat could start. Now the rule above.
- A3: a Python without `tomllib` missed quoted keys and table names. It now
  uses a small reader of the kit: tables, dotted and quoted keys, strings
  (also of several lines), arrays and inline tables. Its two known limits: a
  key written with escapes is "not checked", and it accepts some files that
  TOML rejects (a table opened twice). A file that is there and cannot be read
  as TOML is a warning that names it, never a silent pass.
- Notices: the shape alone decided, and blocks with empty parts passed. Now
  the two rules above.
- Documents: the hand-off reference again says that the user's decision entry
  records the reset of `revision_rounds`; `tier advance` does the reset.

`stats` skips an event line that is not JSON, not UTF-8 or not an object, and
an edit-guard event with a field of the wrong type. A field of the wrong type
in another event could still stop it, as in the release before (closed by the
third and fourth reviews, below).

## After the third review

Codex read the tree after the second round (fingerprint `83a670ab`) and asked
for changes again: two defects to fix before delivery and three small points.
Each was reproduced on that tree with a test that failed first:

- A running seat, review: at `turn-end` a new attempt that held only the
  template took the verdict of an older attempt, so the run ended `complete`
  and negative, the handoff was applied and a revision round was used. Now
  only the newest attempt counts for the turn that wrote it.
- A running seat, identity: a seat was known by the coordinator's key and
  generation, so the seat of an earlier run replaced the handoff of the retry,
  and a seat of one packet moved another. Now the run and the task are part of
  it (above).
- B1, a move that was cut off: a retry after `tier set`, or from another
  host, finished the old entry, so the history named the old tier and host.
  Both are part of the request now.
- Notices: a block with a blank `<status>` and a second, filled one passed.
  Each required part is given once.
- `stats`: an edit-guard line with a field of the wrong type or a byte that is
  not UTF-8 was counted, and a `pre_final` line with a field of the wrong type
  stopped the count. `stats` now skips such a line (a null or missing counted
  field was still counted until the fourth review).

Two additions of the owner ride in the same version:

- Claude seat commands request `claude-opus-5-6` (was `claude-opus-5-5`),
  effort unchanged. Anthropic's guidance for the model is to keep prompts and
  to tune effort by measurement, so no generated instruction text changes.
  Needs Claude Code 2.1.354 or later; not checked by the doctor.
- The `@build` contract asks for a documentation comment on every function,
  class or enum that is added or changed, a short summary on business logic,
  and comments in English only without task or packet ids. It names no comment
  format: the language's own form applies. Sessions that do not read the seat
  contracts (a small task in plain chat) do not see it, and no seat checks it.

## After the fourth review

Codex read the tree after the third round (fingerprint `2ca72e6b`, before the
notice line was changed) and asked for changes again. Each point was
reproduced first:

- A Codex seat lost its identity. The launcher exported the seat mark and set
  the four identity values, but the generated `include_only` did not list the
  four names and `inherit = "core"` does not pass on an exported variable. In
  the seat's shell the seat check stopped, `tier advance` on the seat's own
  packet was refused, and `tier advance` on another packet of the same
  coordinator that no seat was running for went through. Seen with the real
  Codex CLI 0.178.0 against a local stand-in for the model. Fixed as written
  under "A packet whose seat is running". The earlier tests passed because
  the stand-in for Codex ran the seat's commands with the launcher's own
  variables; it now builds the shell the way Codex does, and
  `test-host-codex.sh` runs a worker turn through the installed CLI.
- Budget: with the `@build` rule a new project measured 5,898 to 5,904 tokens
  on demand, at or over the notice line of 5,900. The owner had set the line
  to 6,000 on 2026-12-24; this round asks to keep the line and shorten the
  text, so the line is 5,900 again and four sentences that repeated a rule
  beside them were shortened (27 tokens): the `@build` "Starts when" and
  "Never" lines, "Stop before planning" under `@spec`, and the startup list
  item that "Start: run ..." already covers. No rule was dropped.
- `stats` still counted a close-out whose gate status was null or missing and
  a skipped Stop whose host was not a text. It now requires the fields it
  counts; every event the kit has written holds them.
- The smoke script of the task packet wrote to the wrong event file. It now
  writes `session-events.jsonl` and reads `stats --json`.

## After the fifth review

Codex read the tree after the fourth round (fingerprint `c28c29cd`),
confirmed its 20 checks, and found the identity fix incomplete. Both points
were reproduced first with the installed Codex CLI 0.178.0:

- With no trust record for the project, Codex leaves the project's
  `.codex/config.toml` out and applies the user's own policy. The launcher
  read the project's `include_only` first, found the five names there and
  added nothing, so under a user filter without them the seat lost its
  identity and could move another packet of the same coordinator. The same
  cause gave the opposite fault: a project list written before this version
  became the turn's filter although Codex was not using it, so a variable
  the user's filter dropped came back and one it allowed was lost. The
  fourth round's test always marked the project trusted.
  This was the second round on the same class of fault (the launcher's
  picture of Codex's filter differs from the filter in force), so the reader
  of config files is gone: the launcher measures what a shell receives, as
  written under "A packet whose seat is running". `test-host-codex.sh` runs
  the trust states (trusted, no record, marked untrusted) against the
  installed CLI with made-up variables that show whose filter ran, and the
  stand-in in `test-orchestration.sh` applies the project's file only when
  the user's config trusts the project. Marked untrusted, Codex itself
  refuses every command of the seat: the turn ends blocked and nothing moves.
- `stats` counted a skipped Stop whose `detail` was `null`, and one whose
  host was `codex` or `terminal`, although the event schema says a text and
  `claude`. It now counts a skipped Stop only as the schema describes it; a
  detail that is left out still counts. The event is new in this version, so
  no earlier log holds another shape.

Limits: checked on Codex CLI 0.178.0 on macOS only. `codex sandbox` on Linux
is not checked here. Each orchestrated Codex seat costs one or two extra
`codex sandbox` calls (about 0.1 s each).

## Direct Codex on macOS

A coordinator inside Seatbelt cannot run the worker's sandbox probe.
Start `.codex/codex-mode.sh coordinate --task <id>` from the host terminal.
Require the active project layer reported by the CLI. Absent, disabled or
indeterminate trust stops startup. Verify that workspace-write denies
creation in `.codex/` before enabling the single stdio tool. Codex supplies
the thread and workspace. The launcher checks the assigned seat, packet
and coordinator. Approval applies to this CLI process only.

The host reads kit programs from generated `.codex/` copies. Doctor compares
them with bundle digests. Use isolated Python and bind the verification
contract at startup, including detector defaults when needed. Check the same
bytes used to select commands. Refuse a changed contract and require a new
`coordinate` session. Checks still execute project code outside the sandbox,
including new worker tests. This exception also applies to terminal seats.

Ask the CLI's `hooks/list` for project hook trust. Warn on modified hooks
at doctor, seat launch and coordination. Keep project trust mandatory and
hook approvals manual. Check both the upgrade and the approved state.

Probe host search paths in the workspace sandbox before launching Codex.
Keep only protected directories and tools. Include temporary folders,
extra writable roots and link targets in the check. Bind the filtered
path to the MCP process so CLI-added search paths cannot reach dispatch.
Refuse a failed probe or a writable CLI or Python.

A resumed conversation keeps the folders it was created with. On
`--resume`, ask the CLI's `thread/resume` for that conversation's
project, sandbox type and writable folders before opening Codex. Run the
probe a second time under exactly those folders and keep a directory
only when both probes protect it. The second probe must find every
restored folder writable, or it does not count. Refuse a conversation
the CLI cannot report, one from another folder, one outside
`workspace-write` or one with a custom permission profile. A refusal
launches nothing and names the transfer steps. Store no session record.
Folders granted while a conversation is open are out of scope.

Forward filtered host paths, workspace identity and the Android and Apple build
variables listed in the [guide](../../agent-configs/bootstrap-multi-agent-project/README.md#packet-coordination).
Check the effective provider's `env_key` before reserving a turn. Drop the
extra key before checks. Keep the worker shell's measured filter. On loss of
the CLI or stdio, cancellation or timeout, stop the active launcher group
and record an interrupted reservation for explicit retry.

The offline macOS tests exercise a real CLI coordinator and workers with a
loopback provider. They cover protected copies, import isolation, contract
changes, trust, environment, interruption, repeated or mismatched requests,
one build verification and an independent worker returning the packet.
Resume cases use real conversations up to the point where the terminal
UI opens: an unchanged one, one that kept a folder the config no longer
grants, an unknown one and one from another folder.

## Journal entries live in commits

The case: in a project that uses the kit, a merge request was merged, the
owner asked to close the packet, and the seat then edited the tracked
`docs/superpowers/plans/<topic>/journal.md`. The working tree was modified
again after the work was done. The cause is text, not code: `AGENTS.md`, the
journal guide, the plans README and the hand-off reference told "the seat
recording closure" to add a final journal entry that mirrors the packet's
`## Outcome`. No script edits a journal, and `tier close` already left git as
it was.

The rule (owner decision, 2026-12-25):

- The committing seat adds the entry in each commit that changes tracked
  files and completes it before a push or PR/MR. The last commit of a piece
  of work carries the implementation and its entry together.
- An entry states only what is done and proven at commit time: no merge, CI
  pass or acceptance that has not happened.
- Closing a packet, a merge and later results add no entry and change no
  tracked file. They go in the packet: the `## Outcome` section written on
  the way to `resolution`, and the close entry of `user-decision.md` for
  remote CI, the PR/MR link and the merge commit. No new kind of record.
- A fix after a review updates the journal in the commit that holds the
  fix. A packet that changes no tracked file gets no journal.

Not changed: `journal.md` stays tracked and outside the ignore block,
journals already written are not edited, and tier, commit, push and merge
permissions are as before. No automation was added: an instruction caused
the edit, so the instruction is what changed. The hand-off reference no
longer says that the seat arrangement `tier close` prints is for the journal.

## Documents

Generated text changes: the ceiling is 8,051 words (raised from 8,029 by the
22 words of the `@build` rule, an owner request). The rule adds 34 tokens to
the on-demand estimate and the trims of the fourth round take 27 back: the
kit's test project measures 5,877 (kit part 5,209, limit in the tests 5,210,
was 5,203), a four-letter name 5,872 and a 38-letter name 5,889. The journal
rule then takes 2 tokens off and adds 4 words: 5,875 (kit part 5,207), 5,870
and 5,887, and 8,048 words; one sentence of the journal guide that repeated
the local-only rule was cut to pay for it. The doctor's
notice line stays at 5,900 and the gate at 6,200; an earlier design says the
line is raised only by the owner. The estimate grows with the project's own
content, which only warns. In detail:
step 4 of `AGENTS.md`, which every seat reads on both hosts, names `tier
advance` as the handoff and says that what it sets is not edited by hand; the
hand-off reference names it for another pass; the tier usage text lists it.
The seat contracts' "End of turn" sections do not repeat the command: the
words went to restoring older rules. A seat started by the coordinator learns
from the command's own output that its move waits for the end of the turn.
Schemas: the tier record (`host`, `from`, `to`, `applied`, event `advance`)
and the guard event (two new events).

## Not in this change

Worktrees that hold no kit files (C3), a real-host run in the release smoke
(C1), Claude seats launched by the orchestrator (C2), protecting `state.json`
against hand edits, the mid-turn message text (B4), stale packet cleanup (B3).

## Tests

New cases beside the existing ones, written before the code: `test-change-tiers.sh`
(advance moves, refusals, rounds, repair, close with pending reviews, the PR
line, `host`), the hook and evidence suites (each skip reason: exit code,
`systemMessage`, event; `command_not_found` end to end with a short PATH), the
doctor cases (three files, Codex flag, self-test) and the schema fixtures.

As built: the new cases live in `scripts/test-workflow-reliability.sh` (in the
fast tier and CI group 4), `test-orchestration.sh` (notices and their ids,
handoffs while a seat runs) and `test-verification-evidence.sh` (close-out).
Older checks that pinned the replaced behaviour were updated: `test-change-tiers.sh`, `test-packet-seats.sh`
(a large packet closes with a reason), the pre-final part of
`test-bootstrap-multi-agent-project.sh` (`command_not_found`) and
`test-onboarding-fixtures.sh`.

The journal rule: `test-local-only-mode.sh` checks the rule's text in the four
generated docs and that none keeps the older text. It closes packets of each
tier, in both modes, with a terminal, Claude and Codex as the host, and
compares `git status --porcelain=v1`, the staged and unstaged diffs, HEAD, the
stash list and the journal before and after: on a clean tree, on a tree with
the user's staged, unstaged and untracked changes, and for a packet that never
changed a tracked file. It upgrades a project made by a kit that still writes
the older rule and checks that the rule is replaced, the user's own
`AGENTS.md` text stays and the project's journal is untouched. The closing
cases passed before the text changed, which is how the cause was told apart.
