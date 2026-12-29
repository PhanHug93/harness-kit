# Changelog

## 2026.12.29.1 — Strict review verdicts, reviews due again after a move back and packet commands under the packet's lock

- A review approves with one verdict line that holds the word alone:
  `sufficient_for_coding_model: yes` for `@gate`, `verdict: pass` for
  `@verify` and `@audit`. Case, spaces and paired `*` or backticks around
  the word do not matter. An approval with anything else on that line
  (`verdict: pass (two nits)`, `yes/no`, `pass / changes_required`), or
  with a second verdict line beside it that is no veto (a second approval,
  a template line left in), now reads `unclear`: it passes no gate and it
  is no veto. The refusal names the lines, and the reviewer adds a new
  attempt with the note on a line of its own. A veto may still carry a
  note, and an approval and a veto in one attempt read as the veto. A
  template line alone (`verdict: pass | changes_required`) is no verdict:
  the review stays `pending`. Before, the first word decided, so `yes/no`
  and `pass / changes_required` counted as approvals. Upgrade note: an open
  packet whose latest approval carries a note needs one new attempt before
  its next move or close.
- A review is due again after a packet goes back. A move to an earlier
  phase, or a repair of the phase, makes due every review of that phase
  and of the phases after it, also when no code changed. Such a review
  reads `outdated` until `tier advance` brings the packet into the review's
  phase and the reviewer adds an attempt after that move. The move records
  what the review files hold (`reviews_seen` in `tier.json`), so an attempt
  it recorded, a copy of one or an old file put back does not count.
  `tier close`, a skipped phase or a reason given to another command does
  not renew a review. `--reason` still moves on or closes without the
  review, for that one command, and the history names the seats it went
  past. A packet that never goes back behaves as before. Upgrade note:
  2026.12.23.2 kept the moves in the history, but not what the review
  files held. A packet it moved back and forward again has a review that
  reads `outdated`; the refusal names the way (to `resolution` and back
  with your reason, then a new attempt).
- `@build` of a large packet starts only on a `@gate` review that counts.
  `tier advance` lets a large packet into `implementation` only then,
  wherever the move starts, and `--reason` does not replace that review.
  The launcher started by hand, `agent-seats.sh check build` and the
  session hint stop with one fixed line, so a change of mode no longer
  starts `@build` on a gate review that is negative, missing, unclear or
  outdated. The session hint tries the packet's lock once: while another
  command holds the packet it says that the gate review was not checked,
  which is no approval, and goes on to its other lines; a real start
  waits for the lock and checks. Upgrade note: a large packet that sits in `implementation`
  without a gate review that counts gets that line at its next `@build`
  start.
- Whether a seat may start is decided on the packets of the project the
  script is installed in. `agent-seats.sh check`, `resolve` and
  `open-packet` no longer follow an `AGENT_SEATS_PROJECT_ROOT` inherited
  from the environment, and the Codex launcher sets it to its own project
  for every seat-script call it makes. Before, that variable could point
  the gate check at another project's packet while `@build` started here.
- A packet record that cannot be looked up, listed or read is no longer
  taken for a missing one. Only "nothing at that path" means absent. A
  link whose target is gone is an error, and so is a file where the task
  folder or a packet named with `--task` belongs; neither reads as "no
  packet". (A plain file inside the task folder is not a packet, as
  before.) Any other failure stops a command that decides (a seat start,
  `tier set`, `tier advance`, `tier close`) before it writes, and the
  message names the path; lists and reports count such a record as
  skipped. Before, a failed lookup of `state.json` made `tier set` or
  `tier advance` write a new state over the old one. A `tier.json` or
  `state.json` that holds `null`, a tier, status or mode that the tier
  script does not write, and, after a cut-off move, a `state.json` that
  is gone or whose phase is none the kit writes (no phase, an empty or
  blank text, another word, other letter case) no longer read as
  "nothing to check". A link whose
  target is gone, and a file nested too deep to parse, are files that
  cannot be read, not missing ones. `tier set` reads `state.json` before it
  writes anything and is refused when the state cannot be used. A roster
  that is there and cannot be read (also one that is a link whose target
  is gone) stops `tier set` and `tier advance` before they write; before,
  they wrote Claude as the owner of the phase.
  `agent-seats.sh use project --task <id> --reason` repairs a roster whose
  content is wrong; one that it could not read stays where it is, and the
  command stops.
- A start without `--task` says when it cannot tell which packet is open.
  When a packet's `state.json` cannot be read and at most one other packet
  is open, `@build` stops and names the packet and the two ways on
  (`--task <id>`, or restore the packet's records); another seat goes on
  with a note. Before, such a packet was skipped without a word and
  `@build` could start on the project roster. A packet whose `state.json`
  is gone counts the same when its tier record does not say whether the
  packet is open or holds a history that cannot be read, or is open and
  marks its last move as cut off: that packet was under way. A folder
  that holds only a tier record and never moved is passed over as before.
  Where only the `state.json` is gone, `tier set <tier> --task <id>`
  writes a new one.
  `agent-seats.sh open-packet` takes
  `--seat <seat>` and `--locked <id>` for the Codex launcher, which no
  longer looks up the packet of its lock file by itself.
- The Codex launcher reads its saved start (`.codex-mode-lock`) once and
  whole, through `agent-seats.sh saved-start`, and writes it in one step:
  a new file renamed into place, and for a saved start that is a link a
  new file beside the file the link leads to, so the link stays. The text
  is never written into the saved start itself. Limit: a folder that
  takes no new file now refuses the start; before, the text was written
  in place there and through a link, and a write cut short could leave a
  saved start that read whole and named no packet. `run` stops when the saved start cannot be read or holds a
  value the launcher never writes; it names the file and says how to
  start the seat again. `status` and `doctor` say so and show the
  defaults. A start whose choice cannot be saved stops and opens no seat.
  Before, `run` read the seat and the packet separately: a failed read of
  the packet, or another start between the two reads, could start
  `@build` on the project roster or on the packet of the other start.
- A command that decides on a packet or writes its records takes the
  packet's lock first: the gate question that a `@build` start asks for an
  open large packet, `tier set`, `tier advance` and `tier close`. A
  `tier advance` in another terminal
  then cannot change the packet between the reads of the gate question.
  When the lock is not obtained, the command decides nothing and writes
  nothing, whatever kept the lock away: the packet folder cannot be
  opened, the lock request fails, another command keeps the lock for the
  whole wait, or the file system has no file locks. The message says
  which one it was, and a start says that the gate review could not be
  checked. Before, every case but a busy lock warned and ran unlocked.
  `agent-seats.sh` does the same where it writes a packet's seats, the
  project roster or a council journal, and before `use project` puts
  seats that are no JSON aside; showing a council journal takes no lock.
  Limit: on a file system without file locks (some network shares) these
  commands are refused, so keep the project on a disk that has them.
  Commands that only read or report still work there.
- `tier report` reads the resource figures under the file lock of the
  resource ledger's own folder (`.agents/state`), which is not the
  packet's lock. On a file system without file locks its budget line now
  says that the figures are not available and gives none, no ledger is
  made or written, and the rest of the report is printed with exit 0, the
  reviews among them. Before, the report ended there with an error ahead
  of its review part, so the reason a gate held `@build` back could not be
  read. Any other failure of that lock request and a damaged ledger are
  errors as before, and `tier budget` and `tier usage`, which write the
  ledger, keep needing its lock.
- A command that holds a packet's lock works on the folder it locked. It
  reads and writes the packet's files through that folder, not through
  the path a second time. When another folder takes the place of the
  packet folder while the command runs (a restore from a copy, a rename),
  the command stops with a message: it gives no answer made of the old
  folder's history and the new folder's state or review, it writes
  nothing into the new folder, and it reports no success for what it
  wrote into the old one. Run the command again. Two limits: a command
  that only adds a note (next entry) checks the folder before its write
  and not after it, so a folder replaced in that moment gets no note and
  no message; and a command that finds nothing to do (a close of a closed
  packet, a seat change that changes nothing) answers before its last
  check.
- `tier suggest --task` and the first `tier measure` or `tier show` after
  a code change write their note (the suggestion, the coding start) only
  while they hold the packet's lock. Without it they print their result
  and exit 0, and one line on standard error says that the note is left
  out. That line starts with `tier <command>: not recorded (` for all
  three commands; a script that needs the note on record looks for it.
  Nothing writes the note later on its own: the result is calculated and
  stands, and the record is as it was. Before, a note written
  without the lock could remove a move that another command had just
  recorded, and a busy lock failed the command. A read-only packet (a
  sandbox that keeps `.agents` read-only) gives the same line: before,
  `tier measure` and `tier show` left the coding start out there without
  a word, and only `tier suggest` said so. No line is given when no note
  is owed: no code changed yet, or the coding start is on record.
  `tier suggest --task`
  without facts no longer replaces a suggestion that was recorded while
  it ran, neither with the facts of the suggestion before it nor with none.
- `agent-seats.sh check` prints `ok:` only after it has gathered its
  hints, and the push check says how many open packets its list could not
  read. `tier list`, `tier stats` and the push check count an older packet
  (a `state.json` and no tier record) whose state cannot be read as
  skipped; before, it was left out without a word.
- A reason that a seat gives inside its own coordinated turn no longer
  moves the packet past that seat's review to the next seat. The seat can
  still hand the decision to the user with `--to resolution --reason`,
  and the refusal names that way whether the seat gave a reason or not.
- A move into the phase of a review that is due is written in steps: the
  history entry, then the phase in `state.json`, then a second read of the
  review files, which the entry records. A move whose last step failed is
  unfinished: the packet is in the phase, and the review of that phase
  does not count until `tier advance`, `tier close` or the start of a
  coordinated seat finishes the move. `tier advance --to <the current
  phase>` does only that. `tier close --reason` can close a packet whose
  unfinished move it cannot finish (a review file that cannot be read);
  the history then keeps that the packet was in that phase (`reached`), so
  the review still reads `outdated` after the close and a second try of
  the close needs the reason again. The same mark is written when a move,
  a repair (`tier advance --to <phase> --reason`), a close with a reason
  or a `tier set` that writes a new state takes a packet on whose
  `state.json` is gone or names no phase the kit writes after a cut-off
  move: the move may have taken place, so the review it made due stays
  due, and a return to `implementation` kept that way counts as a
  revision round. The revision rounds are given again once for each
  decision of the user to leave `resolution`, which is a move out of it
  that carries their reason; a decision that was cut off and finished
  later, or asked for a second time, gives no second set. A move kept that way is finished only while the packet
  is in its phase; elsewhere its review waits for a new move into that
  phase.
- To decide, one command reads each review file once, the older file
  before the seat's own, and it reads the packet's history and state once
  and hands them to every check. A read that fails stays failed for the
  whole command: a second try can no longer give one part of the command
  another answer, and a history or state that cannot be read never counts
  as "no move back". A review file that changes while a command runs can
  no longer give one part of that command an approval and another part a
  veto. A seat start is more than one command (the launcher, the seat
  check, the gate question); the gate question alone decides on the
  review, in one command and under the packet's lock. The lock keeps other
  tier commands out, not a reviewer who edits a review file. This holds
  for review files that are appended to, as the seat
  contracts ask; a file replaced by a version without its earlier attempts
  is outside it. (A move that records reads the review files a second
  time, as above; the push check also lists every open packet.)
- The end of a coordinated review turn reads the file the packet check
  decides on, also when the seat wrote its attempt to the older review
  file, and ends `blocked` with `review=unclear` or `review=outdated` when
  that attempt does not count. The `already attempted` refusal names the
  retry command.
- `tier report` and the refusals of `tier advance` and `tier close` say why
  a review is `unclear` or `outdated` and what to do next. `tier close`
  lists every review that is not passed with its state and names the phase
  to start in. The hand-off lines of `@gate`, `@verify` and `@audit` end
  with "One verdict line, the word alone."

## 2026.12.23.2 — Tier advance, review check at close, visible Stop skips and no pause on background notices

- Claude Code: a notice that a background command or agent ended no longer
  pauses the conversation. Claude Code delivers that notice the way it
  delivers a message you type, so the kit took it for a new request during
  a turn, paused, and refused every tool until you answered `MERGE:` or
  `REPLACE:`. A message you type during a turn still pauses as before.
  Only a text made of whole `<task-notification>` blocks counts as a
  notice, each with one task id, one status and one summary that hold
  text; a part given twice makes it a message.
  Claude Code also sends a `prompt_id`: a notice whose id belongs to no
  earlier prompt of the conversation pauses like a message you type. When
  no id is sent, the shape decides. Limit: seen on Claude Code 2.1.357
  for a command that ended in the turn that started it; a notice that a
  host gave an id of its own would pause, and `MERGE: <text>` goes on.
  Codex handles background notices as before.
- Direct Codex coordination on macOS requires a trusted project. Start
  `.codex/codex-mode.sh coordinate --task <id>` at the project root. The
  CLI grants `dispatch_seat` for that packet and session only. Host kit
  code runs from protected `.codex/` copies. The launcher filters host
  `PATH` through the workspace sandbox. `--resume` repeats that test under
  the folders the CLI restores for the conversation and refuses one it
  cannot confirm. Doctor, seat launches and
  `coordinate` warn when Codex skips modified hooks after an upgrade.
  Review them in `/hooks`. Project checks, including worker-written tests, run
  outside the sandbox. A changed verification contract requires a restart.
  A disconnected coordinator interrupts its active seat. The host forwards
  selected build variables and the provider's required key. The launcher
  changes no trust record or persistent MCP settings.
- New `scripts/agent-guard.sh tier advance --task <id>` moves a packet to
  the next phase of its tier: it writes `phase`, `seat`, `owner` and
  `status`, counts returns to `implementation`, and prints the next seat
  with its host. A move past a review that has not passed, or straight to
  the user's decision, needs `--reason` and is recorded. After two revision
  rounds it refuses and names the move to `resolution`. It never blocks a
  push and edits no review file. Agents no longer edit those state fields
  by hand. A move cut off by a failed write is finished by the same
  command once; a retry that differs (a reason given now, a review that
  turned negative, another tier or host) is recorded as its own move, with
  its reason, tier and host.
- Orchestrator mode: while a seat the coordinator started is running,
  only that seat can ask for the handoff, and the packet moves when its
  turn ends complete. A seat that ends blocked leaves the packet in its
  phase, so the next seat cannot start; moving on then needs `--reason`
  with your words, or a retry you approve. The launcher tells each seat its
  run and its task: a seat of an earlier run (after a retry), of another
  task, or whose turn has ended moves nothing. A Codex seat's shell receives
  that identity through Codex's own filter: the generated
  `.codex/config.toml` lists the four `AGENT_ORCH_*` names in
  `include_only`, and the launcher sets them and the seat mark with
  `shell_environment_policy.set`. Which filter is in force is Codex's
  choice: the project's file counts only in a project your Codex config
  trusts. So before each seat the launcher asks Codex which variables a
  shell receives (`codex sandbox`, no model). When the identity would not
  arrive, it passes for that turn an `include_only` that names exactly the
  variables the filter in force lets through, plus the identity: nothing
  that filter drops comes back, and no file is rewritten. When Codex
  cannot answer, the seat is not started. Checked on Codex CLI 0.178.0
  with the project trusted, with no trust record and marked untrusted (there
  Codex itself refuses the seat's commands). A review turn counts only
  when the attempt it added holds the verdict: an attempt left as the
  template ends the turn blocked, whatever an older attempt said, and uses
  no revision round. Standalone packets work as before.
- `tier close` on a medium or large packet whose reviews have not passed
  stops and names them. `--reason` with the user's words closes it and
  records the reviews it skipped; the PR line then says so. Pre-final and
  the PR line of an open packet name the reviews still to come. A small
  packet closes as before. Limit: a review that passed before later work
  was sent back still counts as passed.
- Claude Code Stop hook: a Stop that does not check the change now tells
  the user and is logged (no start snapshot, a Codex seat still running, a
  second Stop in one turn, work in a linked worktree). A check command
  that is not on the PATH of the session warns instead of blocking every
  turn; the next Stop tries again, and `pre-final --run-verify` still
  fails. The verify report gives that case the reason `command_not_found`
  (it was `failed_to_start`). A command that PATH holds but that cannot
  start still blocks and keeps `failed_to_start`.
- `/doctor` (`scripts/verify-ai-deps.sh`) fails when hooks are turned off
  and names the file (`disableAllHooks` in Claude settings, also
  `settings.local.json`; `features.hooks = false` in a Codex config, in
  any TOML spelling, also on a Python without `tomllib`). A Codex config
  that cannot be read as TOML is a warning "not checked", not a pass. It
  also sends canned calls through the hooks, in a state folder of its own,
  and says when the edit guard could not be tested. This shows that the
  scripts answer, not that the host calls them.
- History entries and guard events name the `host` (`claude`, `codex` or
  `terminal`). Each denied or acknowledged edit of a protected path is
  logged, and `scripts/agent-guard.sh stats` counts them and the Stops that
  did not check. `stats` skips an event line that is not JSON, not UTF-8
  or not an object, and an event whose counted fields are missing or of
  the wrong type (a close-out: gate status and verification status; an
  edit: action, path, pattern, time and host); none of them stops the
  count. A Stop that did not check is counted only as the event schema
  describes it: a time, one of the five reasons, host `claude` (only
  Claude Code's Stop hook writes it), and a detail that is a text when it
  is there. A detail of `null` is not a text. Fields that are not counted
  are not checked.
- Claude seat commands (`/spec`, `/gate`, `/build`, `/verify`, `/audit`)
  request `claude-opus-5-6` (was `claude-opus-5-5`). Effort is unchanged:
  `xhigh`, and `medium` for `/build`. An upgrade rewrites the five command
  files. Needs Claude Code 2.1.354 or later. Limits: effort levels are not
  the same across the two models, so compare a few closed packets before
  lowering it; an account that cannot use Opus 5.6 (zero data retention)
  gets an error from these commands.
- `@build` contract: every function, class or enum that is added or
  changed gets a documentation comment, business logic gets a short
  summary, and comments are in English only, without task or packet ids.
  The rule is in `docs/agent-configs/agent-mode-contracts.md`, which seat
  sessions and large packets read; a small task in plain chat does not
  read it. The rule costs 22 words and 34 tokens of the on-demand
  estimate. Four sentences in the seat contracts and `AGENTS.md` that
  repeated a rule stated beside them were shortened to pay for 27 of them,
  so the doctor's notice line stays at 5,900: the kit's test project
  measures 5,877 (5,875 with the journal rule below). The number moves by a
  few tokens with the project's name and grows with your own project
  content, which only warns.
- The journal: an entry is written in the commit it describes, and closing
  a packet changes no tracked file. Before, the generated rules told the
  seat that records closure to add a final entry to
  `docs/superpowers/plans/<topic>/journal.md`. That file is tracked, so the
  working tree was modified again after the PR/MR had merged and the packet
  was closed. Now the committing seat adds the entry in each commit that
  changes tracked files and completes it before a push or PR/MR, with only
  what is done and proven by then: no merge, CI pass or acceptance that has
  not happened. What comes after that commit (remote CI, the PR/MR link,
  the merge commit, your final decision) goes in the packet, in
  `user-decision.md`. A fix after a review updates the journal in the
  commit that holds the fix; a packet that changes no tracked file gets no
  journal. The rule changed in `AGENTS.md`,
  `docs/agent-configs/task-journal.md`,
  `docs/agent-configs/agent-handoff-reference.md` and
  `docs/superpowers/plans/README.md`; an upgrade replaces the older text
  and keeps your own blocks. No script changed: `tier close` already
  changed no tracked file, and a new test keeps it so for every tier, both
  modes and both hosts, on a clean tree and on one that holds your own
  changes.
  Journals already written are not edited. Cost: 2 tokens fewer in the
  on-demand estimate and 4 words more (8,048 of 8,051); one sentence of the
  journal guide that repeated the local-only rule was cut to pay for it.

## 2026.12.23.1 — MCP check for missing CodeGraph and agentmemory tools

- New `scripts/harness-kit.sh --tool mcp` (from any folder:
  `agent-mcp-check`) says why a Codex or Claude Code session has no CodeGraph
  or agentmemory tools. It starts each MCP entry with the PATH of this shell
  and with the short PATH a desktop app gets when it cannot read the login
  shell in time, for example after a reboot. It prints one line per entry, a
  change that it saw work, the commands this shell lacks, and the next step.
  It never writes a host setting and shows no secret. It needs only Python
  3.9, so it also runs inside the session that lost the tools; in a sandbox
  it says what it could not test.
- The CodeGraph MCP entry that `--tool codegraph` adds now carries a `PATH`
  with its own Node.js. Without it the entry failed with `env: node: No such
  file or directory` when the app had only the system PATH. An entry you
  already have is kept; `--tool mcp` shows whether it needs the change.
- The `agentmemory-mcp` skill no longer guesses "the server was not reached"
  when tools are missing: it sends the agent to `--tool mcp`.

## 2026.12.20.1 — Upgrade safety, late Stop, stale packet repair and usage report

- Upgrades and installs never write through a linked folder. When a kit
  file sits under a link (for example `.claude` linking to
  `config/claude`), the kit keeps the file as it is and puts its version in
  a `.generated.` candidate beside it, as it already did for a linked file.
  Forced writes, the lock refresh, executable modes and candidate promotion
  follow the same rule, and preview and apply decide alike. The Git check
  looks a write up under the path Git tracks, matches names the way Git
  does (case and Unicode forms when Git ignores them) and stops on a Git
  error, so a tracked file behind a link on a protected branch is refused.
- Claude Code and Codex: a late Stop or StopFailure without a turn ID no
  longer ends a newer turn (after `REPLACE:`) when it cannot show that the
  turn it saw is still the current one. It keeps the turn and warns.
- A task created before the repository's first commit can follow its work
  branch: pre-final and `tier show` print the "run tier set" hint, and
  `tier set` on that branch moves the task, keeping every other field and
  `state.json` as they are. The move alone does not confirm the tier:
  review notes and the request to confirm after a higher suggestion stay.
  When `tier set` does not move a task, it says why. To repair an existing stale packet, upgrade, check out its branch and
  run `scripts/agent-guard.sh tier set <tier> --task <id>`.
- `tier stats` also reports packets by status (with the ones waiting on
  you), the latest verification of each packet, revision rounds, packets
  with a failed gate or verification at pre-final, stale open packets
  (packets on other branches are listed apart) and the last activity. It
  never fetches, also in a partial clone.
  The home-only `kit-stats.sh PROJECT...` prints one row per project
  without changing any project file.

## 2026.12.15.1 — Council review fixes for turns, delegation, checks and upgrades

- Claude Code: Esc and exit end the turn (`Interrupt`, `SessionEnd`), and a
  resumed session ends a turn left by a crash. The next prompt no longer
  asks for `MERGE:` or `REPLACE:`. A turn that another window of the same
  session still runs stays open (the kit records the host process of each
  turn), so a second window asks for the prefix, and its Esc, Stop or exit
  leave that turn running. When the process list cannot be read, a resume,
  Esc or exit keeps the turn as before (the next prompt asks). The kit
  queues events per conversation and decides prompts before looking up the
  window. A matching Codex turn ID needs no lookup. If the queue fails or
  expires, tools still check for a pause, and prompts and turn endings use
  the ordinary lock without ordering. Claude Esc and exit still keep a turn
  that another window may run. A changed turn token protects a replacement
  from a late Stop. Hooks clear invalid queue entries when possible.
- Claude Code: the delegation guard asks in `auto` mode too, so subagents
  work in the mode most sessions use. `dontAsk` and `bypassPermissions`
  still refuse.
- Verification `paths` take common globs: `src/**/*.tsx` covers
  `src/Button.tsx`, a folder covers its files and `./` the whole project,
  also below the Git root. A skipped targeted check prints a note.
- Claude Stop rechecks a failed worker check, also one an earlier release
  marked, and waits while a seat it started is still running (a reused
  process id or an ended, unreaped process does not count; an age it cannot read, also from a failed
  `ps`, counts as running, and a retry waits too). When another seat holds the verification
  lock, Stop warns and the next Stop verifies the change. A linked state
  folder, `diff.relative=true`, staged-only changes, a folder name with a
  leading space and a damaged packet no longer break close-out. A turn record that cannot be written warns instead of blocking.
- Codex hooks find the nearest kit (a folder with the kit lock, or a Git
  root with a kit hook) when it sits below the Git root, and block when that
  kit's hook is missing or not an executable file. Root
  installs keep the same commands; installs in a subfolder must trust the
  hooks again with `/hooks`.
- An update whose apply or migration failed resumes as an update on the next
  run, so its migrations run. The record keeps the start version of the
  oldest unfinished update and counts while the installed lock is newer, so
  a later failed update or its rollback does not lose it. A record that
  cannot be read, or a record without the installed lock, stops the run
  until it is fixed or removed.
- `.claude/settings.json` merges key by key when a line merge fails (a
  reformatted file). A project's own settings file gains the kit's hooks
  instead of a candidate. A kit entry that replaces another takes its place;
  repeated or reordered list entries, an entry with no clear place, or one
  the project placed against the kit's order, stay a conflict. A linked kit
  file is never updated or merged (a candidate goes beside it; the preview
  sees the link, and the lock change it causes; `--reset` still replaces
  it; `--take-kit all` leaves it and its candidate for review, and the report
  marks it and says how to merge it by hand). A stale pin through a link
  says to replace the link first (`--keep-local` refuses links). The run
  report lists every open item in full (`open`), not only the first few the
  console shows. A line merge that would repeat a list entry, such as a hook, is no
  merge. A replaced file keeps its mode, and
  temporary copies stay private until it is set. A temporary file that
  cannot be created stops the run with that reason.
- A `CLAUDE.md` without the `@AGENTS.md` import gains it, with a backup; the
  upgrade plan shows it as a merge and counts it as a write of a tracked
  file, also when the preview cannot write it. A pinned file (also a stale pin, or any while the project knowledge
  is damaged), a link or a read-only file is only reported, and the doctor
  warns while the import is missing.
- `release-smoke.sh` runs from inside a Claude Code or Codex session. The
  tool version check reads through wrapper scripts such as an nvm shim
  (only the command they run and the variables it uses).

## 2026.12.14.1 — Packet orchestration, resource budgets and reusable verification across seats

- Prepare the release from its proposed tag with `scripts/release.sh --prepare-tag`.
  Release PRs check the tag against the bundle version, installer defaults and
  documentation before merge. Existing installers keep their version checks.

- Add the project-local `harness-verification` skill to both presets. Claude
  Code and Codex distinguish fresh checks, prior evidence and pending work.
  The guard, build launcher and orchestrator show command counts. Failed or
  unverified advisory runs no longer print `pre-final ok`.

- Only the user can request a council. Claude Code disables automatic
  invocation of `/council`. Noninteractive previews require `--user-requested`.
  Preview with `scripts/agent-seats.sh council`. Use `--start` for a separate
  journal, including reviews of closed packets. Record contributions, round
  decisions, evidence, gaps and the chair's report without changing a seat.
  Choose a panel, specialty, level, round limit and session format by
  number or name. Both hosts can use the same menu and packet references.

- Share labelled fast verification across seats with `AGENT_VERIFY_ENVIRONMENT`.
  Target checks by project paths. Read the original logs or force a fresh run
  with `--refresh`. Full verification stays fresh.
- `tier budget` pools resource limits across related tasks. `tier usage`
  records direct session counters. Managed dispatch and verification pause
  at the configured limits. Handoffs point to current evidence and warn
  about large packets. Both hosts flag repeated large prompts.
- Full installations ask for standalone or orchestrator after a medium or
  large tier. One Claude Code or direct Codex conversation can dispatch a
  packet's current Codex seat and report its usage and results. Claude Stop
  reuses unchanged build verification. Mid-turn prompts request a merge or
  replacement decision. Review the new hooks in each client.
- Direct local Claude Code and Codex sessions get packet guidance at startup
  in full installations. Codex disables native subagents in the full preset.
  Both presets include a Codex delegation guard. Review each hook in the
  client after upgrading.
- Seat handoffs point to relevant packet attempts. Compare a check's
  declared inputs with `agent-seats.sh basis` before citing previous results.
- Skills stop at seat boundaries. Claude asks before direct foreground
  delegation and blocks nested or unattended requests through Agent/Task.
  In standalone mode Claude hands Codex work to the user.
- New Codex seats use `gpt-6.3-astra` at `xhigh` for gate, build and verify.
  Existing project rosters and packet assignments stay in place.
- Claude Code seat commands request Opus 5.5 at `xhigh` for spec, gate,
  verify and audit, and `medium` for build.

## 2026.12.03.1 — Claude runs a Codex seat's turn with --exec

- **Claude runs a Codex seat's turn: `.codex/codex-mode.sh --exec`.** The
  launcher keeps the seat lock, model, effort, sandbox, `--add-dir` folders,
  seed and workspace envelope, and runs `codex exec` instead of the
  interactive Codex. Codex cannot ask mid-run (no `-a`; the summary shows
  `approval=never`) and its stdin is closed. Its last message goes to
  `.agents/tasks/<task-id>/codex-exec/<UTC time>-<seat>.md`, or to
  `.agents/state/codex-exec/` when the packet does not exist yet, so a run
  never creates a packet folder. The launcher prints the path and exits with
  Codex's exit code; `@build` still runs its close-out afterwards.
  `CLAUDE.md` tells Claude to name the seat and the reason, run the command
  in the background and report the answer file.
  - Why: Claude could only print the launch command; the user had to run
    each Codex seat by hand and relay the result.
- **Research: `CLAUDE.md` stays.** Claude Code 2.1.334 loads `AGENTS.md`
  by itself only when a project has no `CLAUDE.md` (its `instructionFiles`
  default, checked by a run with each layout). The kit's `CLAUDE.md` starts
  with `@AGENTS.md` and adds the Claude-only lines, so it stays as it is.
- Agent docs word ceiling 7,987 → 8,029 (owner decision, 2026-12-03).

## 2026.12.02.2 — agentmemory upgrade backs up a store that is a directory

- **agentmemory upgrade: a store that is a directory.** The backup check
  compared `state_store.db` with `cmp`, which reads one file. With
  agentmemory `0.9.33` the store can be a directory of per-key files: the
  upgrade then stopped the server, copied the data, failed with "backup
  check failed" and installed nothing. The check now compares a directory
  with `diff -rq` and a file with `cmp`, as before. Finding the data dir
  without a running engine, and the data dir prompt, accept a directory
  store too.
  - Why: with a directory store, every upgrade to `0.9.34` stopped the
    server and failed, leaving agentmemory at `0.9.33`.

## 2026.12.02.1 — agentmemory and CodeGraph pinned by the kit, setup in two tracks

- **agentmemory skill: the exact `project` name.** The skill now says what
  `project` must be: the repository's top folder name (in a worktree, the
  main repository's), or `AGENTMEMORY_PROJECT_NAME` when set. Never a path,
  even where a tool calls the field "Project path": `/Users/me/shop-ios` is
  `shop-ios`.
  - Why: in one store, 29 of 43 actions and 5 of 15 lessons had a project
    value that no session used, such as full paths and `challenge-iOS`. A
    search by the real name missed them. Several agentmemory tools describe
    the field as "Project path" (`memory_action_create`, `memory_profile`),
    and a subagent sees only that description, not the skill.
- **agentmemory skill: missing tools.** When `memory_action_create` or
  `memory_profile` is missing, the MCP shim did not reach the server. The
  skill says to keep lessons and actions in the packet until the tools are
  back, instead of saving them as plain memories.
- **agentmemory and CodeGraph, installed and pinned by the kit.** A new
  `agent-bootstrap/agent-tools.sh` installs or upgrades agentmemory `0.9.34`
  and CodeGraph `1.6.7`, the versions this release was tested with
  (`AGENTMEMORY_TESTED` and the new `CODEGRAPH_TESTED` in the verifier). It
  shows the status and the plan, asks before it changes anything, and never
  downgrades.
  - Commands: `scripts/harness-kit.sh --tool agentmemory|codegraph` in a
    project, `agent-memory-update` and `agent-codegraph-update` from the shell
    block. `--check` only reports, `--yes` acts without asking, `--json` prints
    one report for agents (`agent-tools-v1`).
  - agentmemory: stops the server, backs up its data to
    `~/.agentmemory/backups/` and checks the copy, installs with the npm of the
    Node.js that owns the install, reconnects only the hooks that were
    connected, starts the server (`AGENTMEMORY_START_CMD` for your own start
    script), and compares the record counts. The graph migration is one way
    and runs only on its own `[y/N]` or `--migrate-graph`. On a new machine it
    installs, runs `agentmemory init`, starts the server and connects Claude
    Code and Codex.
  - CodeGraph: stops only the processes of that install, installs, turns
    telemetry off, adds the MCP server to Claude Code and Codex when missing
    (eight tools, explore capped at 8,000 characters), keeps an entry you
    already have, and rebuilds the project's index. It warns when a source
    language has fewer indexed files than before; Git-ignored copies do not
    count. It never runs `codegraph install` or `codegraph upgrade`.
  - Offers: a kit update in a terminal ends by offering both tools; the home
    installer offers them too. Without a terminal, each offer is one note
    line. `scripts/harness-kit.sh`, `/doctor` and the run report name an old
    CodeGraph as they do an old agentmemory, and the agentmemory note now
    points to the new command instead of a bare `npm install`.
  - `agent-update --self-update` refreshes the managed `~/.zshrc` block when
    it already holds one for that home (new installer flag `--refresh-zshrc`).
  - Why: agentmemory `0.9.34` keeps the store's data (637 memories, 27
    lessons and 74 actions on a copy, ids identical) and recovers dead-lettered
    observations. CodeGraph `1.6.7` built a full index of two mobile projects
    in 6 s instead of 19–32 s, with the same files per language, made edits
    searchable in about 2 s, and does not index Git-ignored copies under
    `.agents/`, which `0.9.7` added back on each session.
  - Tested: Claude Code and Codex ran the seat flow in a worktree against
    an unpatched `0.9.34` server on a copy of a real store; both passed the
    main repository's folder name as `project`, with `agentId` `spec` on the
    save and the action. `agent-tools.sh codegraph --yes` upgraded a real
    `0.9.7` install to `1.6.7` on a copy of an indexed project (same counts
    per language, eight MCP tools). New `scripts/test-agent-tools.sh` covers
    both tools with stubs.
  - Still open: a Claude Code subagent that saves a lesson may leave
    `project` out. Saving the same lesson again does not add the project:
    a lesson's id comes from its text, so the second save only strengthens
    the first.
- **README: setup in two tracks.** "Set up by hand" walks through the kit
  install, onboarding, the two tools and later updates, with the expected
  result of each step. "Set up with an agent" is written for an agent to
  follow: check first, ask the user before any step that stops a server or
  CodeGraph, then act, and never run the tools' own installers.
- **Budgets.** The agent docs hold 7,987 words; the ceiling moves from 7,942
  to 7,987 for the text above. To pay for part of it, the skill no longer
  repeats README's sentence about the optional upstream user skills.

## 2026.11.12.1 — Mobile skill as design with a review mode, evidence principle

- **Mobile optimization skill: design instead of recipes.** The catalog and
  the two overlays no longer say which API to call. Each catalog line names
  what to look for, where the fix goes and what must stay true. The overlays
  name where that shows up on Android and on iOS and which choices change
  behavior. Their code examples are gone; the two worked examples stay.
  - Why: two API recipes were wrong by the language. The lookup recipe
    (`associateBy`, `Dictionary(uniqueKeysWithValues:)`) changed which
    element wins when a key repeats, and the Swift form stops the app
    ("Duplicate values for key"). The Swift blank check
    `allSatisfy(\.isWhitespace)` is not the same test as a trim: it differs
    on a zero-width space (U+200B), on a combining mark after a space, and on
    a newline when the code trimmed `.whitespaces`.
  - The catalog now states the rule in both cases: the same element must win
    when a key repeats and a repeated key must not crash; a blank test treats
    the same characters as blank as the original.
  - A shared regex or formatter must be safe across threads and is never
    changed after creation.
  - The Kotlin overlay keeps one language fact, because a trial run got it
    wrong without it: Kotlin's `trim()` and `isBlank()` test the same
    characters, Java's `String.trim()` tests a different set.
  - Merging passes has a stated condition: if a callback may change the
    data, each read keeps its original moment. The Kotlin worked example
    names that assumption under Trade-offs.
  - The Patch step leaves the idiom to the agent; it must keep the listed
    invariants.
  - The Swift worked example no longer says "only the final sort allocates".
- **Mobile optimization skill: a review mode.** Asked to review, or not
  allowed to edit, the skill stops after the scan and reports findings
  (where, the cost, the fix in words). It writes no patch and no test and
  runs no gate; it lists the tests to write. A catalog action that moves
  code to another file is a finding unless that file is in scope.
- **Mobile optimization skill: the gate runs once, no fixed scope.** The
  Validate step runs the targeted test and compiles the edited module. The
  project gate (`scripts/agent-guard.sh pre-final --run-verify`) runs once at
  hand-off, by whoever AGENTS.md names: the agent or the host (the Codex
  launcher, the Claude Stop hook). The skill no longer adds
  `--verify-scope fast`. The Claude command `optimize-code` follows the
  skill's mode instead of always patching. A project that already installed
  the skill gets the new text with `--add-skill mobile-optimization`; the
  default update keeps the installed copy.
- **Evidence principle in AGENTS.md.** "No success claim without fresh
  verification or a clear reason it was not run" became three sentences:
  claim only what your evidence covers (what was checked, how, on which code
  version); after a related change, say if the earlier result still holds;
  keep apart what you ran, read and left unchecked. The infra-only
  AGENTS.md has them too. "Skipped or unavailable checks never pass" stays
  in the seat contracts.
- **doubt-driven.** Each finding gives where, trigger, evidence, effect and
  fix. `contract-misread` is defined. No substantive finding is a valid
  result. With no fresh reviewer, the result is called a self-review. The
  list of decisions lives in the description only.
- **agentmemory skill.** `memory_smart_search` passes `targetLayer: memory`
  first: the default also returns raw tool observations. `memory_profile`
  is for an agent that is new to the project.
- **Plans.** A plan written with `superpowers:writing-plans` drops the
  `REQUIRED SUB-SKILL` header. A plan or a skill never widens a seat's
  rights or the Git rules.
- **Budgets.** The agent docs hold 7,942 words; the ceiling moves from 7,900
  to 7,942 for the text above. On-demand kit text is 5,203 tokens, exactly
  the unchanged ceiling of 5,203. To pay for those tokens, AGENTS.md no
  longer repeats two notes of the agentmemory skill ("Claude Code and
  Codex", "It is advisory; current files win"), and its rtk line is shorter:
  "Run git directly; rtk is retired."

## 2026.11.10.1 — Open packets at push, tier_base, and host fixes for Claude and Codex

- **A push names the packets that are still open.**
  - The pre-push check lists the packets still open on the pushed branch
    and counts the other ones that are not closed. Before, it only looked
    at the task in `.agents/tasks/ACTIVE`, so a packet left open on the
    branch went unmentioned. The branch is the one the push sends, also
    when another one is checked out or the push sends several. A push that
    only sends tags names no packet.
  - `scripts/agent-guard.sh tier list` shows every packet that is not
    closed, the ones on the current branch first. It only reads, so it
    also runs in the Codex sandbox. Agents run it when asked to push
    (AGENTS.md, "Pick a tier", step 4).
  - `tier close` also closes an older packet that has a `state.json` and no
    tier record.
- **A push with no task in progress is not measured.** After `tier close`
  the check printed "no tier declared; measured: ...", counted from the
  default branch, which can be far from where the branch started (one
  project got `large (588 files)` for a one-commit push). That line is gone
  at push; a session still gets it.
- **The pre-push check warns; it does not refuse a push.** A failed
  verification, or none that could run, stopped the push. It is a warning
  now, as the tier already was, and the check ends with "verification did
  not pass; the push goes ahead". The one thing that still refuses a push is
  a kit local-only file in the pushed commits. Projects that armed the hook
  get this with the update; there is nothing to run.
- **`tier_base`: the branch your work starts from.** A project whose
  branches start from `develop` while the repository's default branch is an
  old `master` got counts like 589 files for a small change, in every
  session and for every task without `--base`. Name the branch once in
  `docs/superpowers/specs/project-tech-stack.json`
  (`"tier_base": "origin/develop"`; a short name like `develop` or
  `release/next` is looked up as a local branch, then on `origin`). The
  no-tier warning now also says what its count starts from:
  `since origin/master, 2023-04-13`.
- **The PR line follows the review.** `tier show --pr-line` kept "lowered
  despite a negative @audit review" after a later attempt passed, because it
  read the note stored at the last `tier set`. It now names only the reviews
  that are still negative, and nothing once none is. The words also say
  what the set did: "lowered", "kept below the suggestion" or "set below the
  suggestion". The history in `tier.json` is unchanged.
- **Claude hooks keep working after `cd`.**
  - `.claude/settings.json` started the hooks with `./scripts/agent-hook.sh`.
    Claude Code runs a hook in the session's current directory, so after the
    agent ran `cd src` no hook started: the edit guard and the close-out
    check were off, with no message. The commands now start with
    `"$CLAUDE_PROJECT_DIR"/scripts/agent-hook.sh`.
  - The verifier warns when a `settings.json` kept from an older kit still
    has the relative path.
- **An edited `.claude/settings.json` merges on update.** A JSON file with a
  local edit and a kit change always became a conflict, and the doctor then
  failed the update until you merged by hand. This file is now merged like
  a text file when the three-way merge is clean and the result is still
  valid JSON with no key twice in one object. Edits at the same place, and
  every other JSON file, stay a conflict as before.
- **Codex seats can write their packet.** Codex keeps `.agents/` read-only
  in its workspace sandbox, so in full flow (`workspace-write`, approvals
  off) `@gate`, `@build` and `@verify` could not write their review files.
  The launcher now adds `.agents/tasks` and `.agents/state` as writable
  folders (`--add-dir`), next to the ones your own Codex config names;
  `.agents/skills` stays read-only.
- **`apply_state` ignores your own generated files.** A project file named
  like `R.generated.swift`, or a dependency's `x.generated.d.ts`, kept the
  lock at `"apply_state": "pending"`. Only kit candidates count now:
  `<file>.generated.<YYYYMMDD-HHMMSS>`.
- **Checks on the real hosts, for contributors.** The two host defects
  fixed above shipped because no suite starts a host.
  - `scripts/test.sh` gains `host-codex`: the launcher's own options go to
    the installed Codex, with no model call (skipped where Codex is not
    installed).
  - `scripts/release-smoke.sh` starts one real Claude Code session and one
    real Codex session in a scratch project before a release.

## 2026.11.05.2 — Edit guard for outside paths, NotebookEdit and Codex

- **Claude can write outside the project again.**
  - Since 2026.10.20.1 the edit hook blocked every Edit or Write outside the
    project, so Claude could not save its memory
    (`~/.claude/projects/<slug>/memory/`) or use its scratchpad.
  - `scripts/agent-guard.sh pre-edit` now exits 4 for a path that is outside
    the project and does not resolve into it. The hook leaves that call to
    Claude Code's own permissions.
  - A cross-repository session is still asked first.
- **Agent instructions outside the project still need you.** Claude asks
  first, also in auto mode, before it writes outside the project to:
  - the Claude or Codex home (`~/.claude`, `~/.codex`) or `~/.agents`;
  - `~/.claude.json` (MCP servers, allowed tools) and your git config
    (`~/.gitconfig`, `~/.config/git/config`), whose hooks run code;
  - another repository's `AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, `.mcp.json`,
    `.claude/`, `.codex/`, `.agents/`, `.cursor/`, `.gemini/`, `.git/hooks/`
    or `.git/config`.
  The Codex hook blocks those writes, because Codex hooks cannot ask. This
  keeps a prompt injection from planting instructions for a later session.
  The one exception is the Markdown files of this project's own Claude auto
  memory, which are written directly, as Claude Code does. Names match in
  any case (`agents.md`, `~/.CODEX/`), because a case-insensitive volume
  opens them as the same file.
- **Escapes still block.** A path inside the project that leaves it through a
  symlink or `..` still exits 2, also through an alias of the root. The
  message is now "path escapes the project root".
  - A path written from outside that resolves inside is checked as inside.
    Example: `/x/../<project>/AGENTS.md` is a protected file.
  - A `..` after a link blocks when it can name a file in the project, as in
    `/var/../<project>/scripts/agent-hook.sh` on macOS: the guard follows the
    `/var` link, while a host may drop `..` as text and write the project
    file.
  - The project root under another spelling (another case on macOS, a bind
    mount) is found by inode. An existing file is matched by its name on
    disk, so on macOS `claude.md` is the protected `CLAUDE.md`.
- **Large edits are checked.** Both hooks read their JSON on stdin. Before,
  a Claude Write over about 1 MiB on macOS (128 KiB on Linux) could not
  start python, and the edit skipped the guard.
- **A broken path no longer slips through.** A path that is not valid UTF-8
  still asks, and a Claude edit call without a path blocks: Claude Code only
  blocks on exit 2, and these used to end with exit 1.
- **NotebookEdit is guarded.** It is in the Claude matcher
  (`Edit|Write|MultiEdit|NotebookEdit`), and the hook reads `notebook_path`.
- **Codex edit guard.**
  - New kit file `.codex/hooks.json`: a `PreToolUse` hook runs
    `scripts/agent-hook.sh codex-pretool` for `apply_patch`.
  - Every file a patch adds, updates, deletes or moves goes through
    `pre-edit`. A protected path blocks the patch until it is acked, as for
    Claude. A path outside the project is left to the Codex sandbox.
  - Header lines are read as Codex reads them: an indent, or Unicode
    whitespace around a header, does not hide a path. Neither does a NUL. A
    path that starts with `~` is checked as written and expanded. A Codex
    `Edit` or `Write` call is checked by its `file_path`.
  - A patch that names more than 100 files is blocked ("split the patch"):
    each path costs one guard run, and the hook has 30 s.
  - An ack from a Codex shell counts. Codex keeps `.agents/` read-only in
    its sandbox, so that ack lands in the state dir under `TMPDIR` (or
    `/tmp`). The hook now reads it there too.
  - A log in a temp dir counts only when the log, its state dir and the
    `agent-bootstrap-state` dir above it are yours, nobody else can write
    them, and none is a link. This also holds when the hook's own state dir
    is that temp dir. The guard makes those dirs private also under umask
    002 (Ubuntu, Fedora), and an ack closes your own ones that are open to
    the group.
  - Codex runs the hook only after you trust it: open `codex`, run
    `/hooks`. Trust covers the hook as written; a changed hook needs review
    again. Until the first trust `.codex/codex-mode.sh` and its `doctor` warn.
    After it, the `doctor` only finds the trust record and cannot tell if it
    covers the current hook, so it says "not verified: check /hooks" instead
    of `ok`.
  - A project that already has its own `.codex/hooks.json` keeps it. The
    update writes a `.generated` candidate to merge, and
    `scripts/verify-ai-deps.sh` fails until the hook is in.
  - The verifier wants the kit hook command exactly, as a `command` hook
    that is not `async` (Codex does not wait for one). A command that only
    names the guard, such as an `echo`, fails.
  - An edited `.claude/settings.json` is kept on update; the verifier and
    doctor then say "does not guard NotebookEdit" until its matcher has it.
- **Codex shells find `bash` and other system tools.** The kit's
  `.codex/config.toml` had `inherit = "none"`, so `include_only` had nothing
  to keep: on Codex 0.166 the shell `PATH` held only Codex's own folder, and
  `bash scripts/agent-guard.sh ...` failed with "command not found". It is now
  `inherit = "core"`, and `TMPDIR` joins `include_only`.
- **Tests.** New fast suite `scripts/test-edit-guard-hosts.sh`. The hot-path
  budgets now cover NotebookEdit, an outside Write and a three-file Codex
  patch.

## 2026.11.05.1 — Seats replace modes, seats per packet

- **@gate writes the plan.** @gate checks the spec as requirements, writes the
  plan @build follows and records its verdict. Only a spec finding (an unclear
  or conflicting requirement, a missing owner decision, a scope change) goes
  back to @spec; a technical finding is answered in the plan and listed in
  `gate-review.md` as `resolved_in_plan`. @build sends a gap in the plan to
  @gate and a gap in the spec to @spec. At tier small one seat checks the
  request, plans, codes and runs pre-final.
- **Seats replace modes.**
  - `docs/agent-configs/agent-mode-contracts.md` is now "Seat Contracts": one
    section per seat with the same seven labels (Duty, Starts when, Writes,
    Never, Exits, By tier, End of turn). Each review file's checklist is in
    its section of the handoff reference.
  - Claude Code: `/spec`, `/gate`, `/build`, `/verify` and `/audit` replace
    `/planning`, `/coding` and `/reviewing` (and the `-full-flow` aliases).
  - Codex: one seat prompt points to the seat's section; `planning`,
    `coding` and `reviewing` exit 2 with the seat to use.
  - `task.md` requires the request, user-visible behaviour, observable
    criteria, scope, constraints, owner decisions, assumptions and evidence;
    interfaces, edge cases and implementation notes are optional.
  - Migration `2026.11.05.1-remove-mode-commands` (auto) removes the old command files
    when they are unedited and untracked, with backups. Edited or tracked
    copies stay, and the doctor warns about each one until it is deleted.
- **Seats per packet.** A packet keeps its own seats in
  `.agents/tasks/<id>/seats.json`, copied from the project roster at its
  first `tier set`.
  - `scripts/agent-seats.sh show|use|set|history --task <id>`; presets
    `project`, `claude` and `codex`; each change keeps the user's words
    (`--reason`) and is only appended.
  - `.codex/codex-mode.sh @<seat> --task <id>` and the Claude seat commands
    refuse a seat that the packet gives to another host. Without `--task`
    they use the only open packet, else the project roster. A task with no
    packet yet (`/spec <new-id>`) follows the project roster.
  - Who codes is the packet's @build, on the host the user picks per task;
    `tier set` prints the tier's seats and the command that moves @build.
    `tier close` prints the final arrangement and the number of changes.
  - `use project --task <id>` also repairs a broken packet `seats.json`,
    keeping the bad file beside it; the @build close-out checks the
    launched packet.
- **Updates no longer fail their own check.** The update ran the doctor
  before preflight, so the context pack of the old install (made before
  AGENTS.md and the lock changed) failed the guard check with "stale
  required context". Preflight now runs first and rewrites the pack.
- **Same budgets.** The agent docs stay under 7,900 words and the on-demand
  kit text under its 5,203-token ratchet.

## 2026.11.04.2 — Faster tests and CI, a lighter hook

- **Faster tests and CI.**
  - One runner, `scripts/test.sh`, runs every suite in parallel: the fast tier
    went from 23 to about 8 minutes, the full tier from about 73 to 13
    minutes on an idle Mac.
  - The drift test has six groups that can run side by side (`--group`). It no
    longer writes into the source tree and no longer reruns other suites at
    its end.
  - CI runs a tree gate, a Linux lint job, four test groups per OS in parallel
    and a record job. A push to `main` or a tag whose tree already passed
    skips the heavy jobs.
- **Lighter Claude hook.** A Bash call now starts 2 `python3` and 2 `git`
  processes (was 75 and 16, about 4 s), and an Edit call 3 and 2 (was 89
  and 24, about 3 s). The changes:
  - one python run loads the policy and refreshes the context pack, only when
    its content changed;
  - `json_escape` is pure bash;
  - Bash calls make one workspace check;
  - session start refreshes the pack.
- **Kit python in the guard and the hook runs with `-I -S`**, so a `json.py`
  in a project is never imported by kit code.
- **`guard-local-state`** asks git once instead of about 52 times; it runs at
  every Codex launch.
- **One source for runtime scripts.** The writers copy
  `agent-bootstrap/agent-hook.sh`, `verify-ai-deps.sh`,
  `detect-agent-tech-stack.sh` and `agent-tech-stack-lib.sh`. About 2,900
  heredoc lines and `scripts/sync-runtime-snapshots.sh` are gone; generated
  projects are byte-identical.
- **Fixed: a false check failure on a busy machine.** Under `pipefail`,
  `printf … | grep -q` could report a match as a miss (SIGPIPE). The
  verifier's "no-scan guard paths are incomplete", the Codex doctor, the
  pre-push local-only check and three migrations could be affected. All such
  sites now use here-strings; `scripts/test-pipe-safety.sh` keeps it so.
- **Fixed in tests:** the Ctrl-C checks no longer hang when a suite is started
  with `&` (SIGINT ignored), and the dormant guard/hook focus regression runs
  again.

## 2026.11.04.1 — No rtk, lean agent docs and the agentmemory flow

- rtk is gone from the kit; agents run `git` directly, and one line in
  AGENTS.md says so. A 30-day log study and a 32-run trial with rtk on and off
  found:
  - about 311K tokens saved in a month across all projects, once output is
    capped at Claude Code's own 30,000-character limit (rtk reported 3.35M);
  - no accuracy gain, and 6% more cost with rtk in the trial;
  - output kept in a file was wrong: `rtk git diff > x.patch` is not an
    applicable patch, and `rtk git show REV:<binary>` corrupts the bytes. The
    Claude hook rewrote `git diff > file` to rtk without saying so.
- The kit no longer writes `scripts/rtk`, `scripts/install-rtk.sh` or the rtk
  checksum file, and the Claude hook passes commands through unchanged. The
  verifier, the Codex doctor, onboarding and `--first-10` drop their rtk
  checks and steps. The lock no longer records `rtk`; older locks still
  validate.
- Migration `2026.11.04.1-remove-rtk` (auto) removes, on update, the rtk files an older
  kit wrote and the pinned binary in `.tools/rtk/`, when they are exactly what
  a kit wrote (or the project's harness baseline holds), untracked, and not
  called by a tracked file other than Markdown or `.gitignore`. Backups go to
  the run journal. Edited, tracked or called copies stay and are named in the
  report; while `scripts/rtk` stays, so does the binary it runs.
- The home install moves its unedited rtk copies aside as `<file>.bak.<STAMP>`.
- Documentation is split by reader, each paragraph in one place: README.md
  is the user guide (about a third of its old length), the new
  CONTRIBUTING.md holds tests, releases, migrations and campaign rules, and
  `docs/agent-configs/bootstrap-multi-agent-project/README.md` is the
  reference (layout, commands, upgrade rules, budgets, schemas). The bundle
  README lists its contents and links to the three.
- `CLAUDE.md` is the only tool wrapper left. It starts with `@AGENTS.md`, so
  Claude Code loads the shared rules itself, and keeps only Claude's seats,
  commands and close-out note. `GEMINI.md`, `.windsurfrules` and
  `.cursor/rules/agent-conventions.mdc` are no longer written: Cursor,
  Windsurf and Antigravity read `AGENTS.md`, and Gemini CLI can with its
  `context.fileName` setting.
- Migration `2026.11.04.1-remove-legacy-entrypoints` (auto) removes those three files
  on update when they are exactly what a kit release wrote (or what the
  harness baseline holds) and untracked, with backups. Edited, tracked,
  linked, outside or behind-a-link copies stay and are named in the report.
  The `.cursor/` folders it empties go too; a mobile-optimization pointer
  keeps them.
- The agent docs a fresh `full` project gets drop from 10,353 to 7,899 words
  (-24%): a shorter agentmemory skill, Codex and Claude READMEs, RECOVERY
  (each case: what you see, then what to run), mode contracts and onboarding.
  In an `infra` project, AGENTS.md now says itself to read the project context
  first and to run `no-scan-paths` before broad search (only the removed
  wrappers said so). `scripts/rule-inventory.tsv` lists 222 mandatory rules
  with their owner file; `scripts/test-rule-inventory.sh` (seconds) checks each
  one, the wrapper rules and a 7,900-word ceiling. It replaces about 130
  wording checks in the 50-minute drift test.
- Agentmemory use covers all four parts: the `agentmemory-mcp` skill (1,340 →
  507 words) gives each seat its moments for memories, lessons, actions and
  the profile, always with `project`, and `agentId` only on saves. The mode
  contracts add one line: `@verify` and `@audit` save lessons; the closing
  seat files follow-ups as actions. Supported hosts: Claude Code and Codex.
- Each release names the agentmemory version it was tested with (now
  `0.9.31`). `scripts/verify-ai-deps.sh --agentmemory` reads the installed
  version from `package.json` without running agentmemory and prints the
  upgrade steps when it is older (a prerelease counts as older); the update
  summary and the Codex doctor show that line. Exit codes do not change.

## 2026.10.24.1 — Quieter tier warnings and tier stats

- Quieter tier warnings. A 20-task trial of 2026.10.20.1 found three kinds of
  warning that were noise:
  - the `--base` reminder now appears only when the task started on commits
    the default branch does not have (a branch cut from another branch, or
    work committed before `tier set`);
  - images, fonts, audio, video and PDF count like any other file, so
    replacing a logo stays small; other binaries (`.jar`, `.so`, an unknown
    type) are still at least medium. Projects add their own types as
    `binary_asset_extensions` in `project-tech-stack.json`;
  - files that were only moved count toward medium but never make a change
    large: moving 20 files without edits is medium, not large.
- `tier suggest --handoff`: two or more agents share the task (for example
  Claude writes the spec and Codex codes), so the suggestion is large, the
  full seat cycle.
- `tier stats [--since YYYY-MM-DD] [--json]`: tasks per tier, how often the
  suggestion was kept, lowered or raised, how often a tier went up after
  coding started, the warnings at pre-final and at push, and the median time
  to close, from this machine's records. The
  `pre_final` event's tier block records `committed`, so push warnings can be
  told apart.
- Fewer false verifier failures, found on a real iOS project:
  - `scripts/verify-ai-deps.sh` and `.codex/codex-mode.sh doctor` accept a
    Claude hook path that starts at `"$CLAUDE_PROJECT_DIR"` (for example
    `"$CLAUDE_PROJECT_DIR"/scripts/agent-hook.sh claude-pretool`), not only
    `./scripts/...`. Before, this working hook failed both checks;
  - when the Codex doctor fails, the verifier names its first failure;
  - projects no longer get the "smoke test missing" warning: that test lives
    only in the kit repository.

## 2026.10.20.1 — Change tiers, one-shot install and update, real verification evidence

- Change tiers: every task gets a tier.
  - small: one agent, pre-final, PR review;
  - medium: one agent writes `task.md` and codes, then a fresh `@verify` or the human PR review;
  - large: the full seat cycle.

  How to use it:
  1. `scripts/agent-guard.sh tier suggest --task <id> --paths <files> [--data] [--access] [--dependency] [--unclear]` prints the tier and the reasons. Called with no facts, it keeps the ones on record.
  2. `tier set <tier> --task <id>` records it after the user says yes. A tier lower than the suggestion needs `--reason`.
  3. `tier show --pr-line` prints one line for the PR body.
  4. `tier close` ends the task.

  The rules and lists live in `context-policy.json`. Projects add their own
  risky folders as `risk_paths` in `project-tech-stack.json`, and onboarding
  asks for them. As in `.gitignore`, a `risk_paths` or `generated_files`
  pattern that names a folder (`app/ledger`) covers the files inside it. The
  thresholds are a first guess.
- `pre-final` measures the real change against the declared tier:
  - committed, staged and unstaged work, renames, binaries and submodules;
  - on a feature branch, from the merge-base with the default branch;
  - on the default branch, from `tier set`, minus the commits pulled from its
    remote branch and the commits already pushed there.

  The pre-push hook counts only committed work (`pre-final --committed`), not
  draft files. A plain `mv` or a staged `git mv` counts the file once but
  keeps every path it had for the risk check. A task started on the default
  branch moves to a new branch made from its work when `tier set` runs there;
  until then pre-final calls it stale and says so (also after
  `git branch -m`). A stacked branch counts only its own work once the parent
  is merged. `--base` can be given on any later `tier set`, recorded in the
  history; it warns while a review is negative. With no known default
  branch the measure is partial and says how to set it.
- `scripts/install-git-hooks.sh` and the pre-push hook work for a kit in a
  subdirectory. When git cannot tell the task's work apart (a rebase or
  reset of the start commit, a merge pull on top of older local commits, or a
  `--base` ref that is gone), the measure is partial: pre-final warns with the
  cause and does not fail.

  Tests, lock files and generated files are not counted.

  Tier checks recommend, never block: a change above the tier warns with the
  reasons and the next step in pre-final, the Stop hook and the pre-push hook
  (`pre-final --committed`, on the commits of the checked-out branch; a push
  that only deletes branches is skipped). The exit code stays the
  verification's. The report and the `pre_final` event carry a `tier` block,
  and `tier show --pr-line` adds "measured medium, above the tier" or
  "@verify review still needed" for the PR reviewer. A partial measure still
  recommends, with its cause next to each step. With no tier declared,
  pre-final only warns.
- The Claude Code Stop hook warns on a change above its tier (with the
  reasons), and when a tier was raised after coding ("@verify should review
  it") until the reviews the new tier needs pass. Its warnings, and the unverified
  one, now reach the user as `systemMessage`; before, a hook that exits 0 had
  its stderr shown nowhere. Pre-final and pre-push keep that recommendation until
  those reviews pass.
- Lowering a tier while the latest `@gate`, `@verify` or `@audit` review is
  negative needs `--reason`; it then warns, and the PR line says "lowered
  despite a negative @gate review". Lowering means below the higher of the
  declared tier and the current suggestion, so a first set or a checkpoint
  "keep" counts too.
  Older packets' `codex-review.md` and `claude-review.md` count while the
  seat's own file has no attempt; a pending own review never borrows their
  pass. A `--reason` covers only the suggestion it was given against; a later,
  higher suggestion needs the user's confirmation again. At push, a human
  `@verify` with `pr: pending` counts, because the PR needs the push. `audit-review.md`
  gains `verdict: pass | changes_required`. A human `@verify` needs a `pr:` link
  or number.
- A confirmed small or medium tier is the user's decision for the active seat
  to implement; the `@gate` rules apply to large only.
- `@spec`, `@gate` and the medium coding seat end with a one-key tier
  checkpoint that passes the files it knows.
- New `docs/agent-configs/tier-medium.md`, and context budgets reported per
  tier (`context_budget.tiers`).
- Generated `AGENTS.md` asks every seat for short output in plain words, with
  an example instead of jargon.
- New bundle file `agent-tier.py`, installed as `scripts/agent-tier.py`
  (local-only, protected), and schema `harness-tier-v1`.
- One command installs, reinstalls or updates a project. The first time, run
  `curl -fsSL https://raw.githubusercontent.com/PhanHug93/harness-kit/v<ver>/agent-bootstrap/harness-kit-one-shot.sh | bash`
  (`| bash -s -- --to latest` for the newest release); after that,
  `scripts/harness-kit.sh` reinstalls the installed version and
  `scripts/harness-kit.sh --to latest` updates. The entry fetches the release
  into `<project>/.harness-kit/v<ver>/` (or copies it with `--source-dir DIR`)
  and runs that version's `harness-kit-run.sh`. A downgrade is refused with a
  `--rollback <STAMP>` suggestion. `harness-kit-one-shot-upgrade.sh` stays as
  an identical copy for existing links.
- Each run goes through preflight, stage, apply, migrate, verify and report,
  and prints a summary of at most 12 lines with the exact next command for each
  open item. Exit codes: 0 done, 3 needs review, 1 refused or failed, 2 usage
  error. The report is `.tools/agent-state/upgrades/<STAMP>/report.json`
  (`harness-kit-run-report/v1`), and what the kit knows about the project is
  kept in `.tools/agent-state/project-knowledge.json` (`--knowledge` prints
  it).
- New options: `--plan`, `--reset` (the kit wins for kit-owned files; the
  brief, the tech-stack contract, `seats.json` and USER overlays stay),
  `--rollback STAMP`, `--knowledge`, `--workflow infra|full`,
  `--ignore-target exclude|gitignore`, `--source-dir DIR`, `--take-kit PATH`,
  `--resolved PATH [--reason TEXT]`, `--keep-local PATH`, `--accept ID`,
  `--decline ID`, `--branch feature/x|bugfix/x`, `--project-verify`, `--json`
  and `--skip-verify`. Old options keep working with a note: `--no-branch` and
  `--allow-dirty` are now the defaults, `--dry-run` means `--plan`,
  `--apply-retirements` accepts the retire-files decision, and
  `--apply-candidates` points to `--take-kit` and `--resolved`.
- No branch is created or switched unless `--branch` is given; the one-shot
  upgrader used to create `feature/upgrade-harness-kit`.
- Harness files never show in `git status`. The local-only ignore block now
  goes to `.git/info/exclude` by default, and `/.harness-kit/` and `/.tools/`
  are excluded before anything is written. `.gitignore` is used only with
  `--ignore-target gitignore`, or when a project already has the block there;
  such projects get the `ignore-block-to-exclude` decision.
- Local edits are never overwritten. Every file is classed as create,
  unchanged, update, kept, merge, conflict, unsafe or pinned; a conflict keeps
  the local file and writes the kit's next to it.
- Migrations live in `agent-bootstrap/migrations/`. Unreleased ones are named
  `next-<slug>.sh`, and `scripts/release.sh <version>` renames them to
  `<version>-<slug>.sh`. An `auto` migration runs by itself; a `decision`
  needs `--accept`, and `--decline` is remembered until the facts change. This
  release adds three decisions: `2026.10.20.1-untrack-local-records` (untrack
  local-only harness files; the files stay on disk),
  `2026.10.20.1-ignore-block-to-exclude` (move the ignore block from `.gitignore` to
  `.git/info/exclude`) and `2026.10.20.1-retire-files` (remove retired harness files,
  with backups).
- Verification evidence: `agent-guard.sh pre-final` takes its commands from
  `verification[]` in the tech-stack contract first, and detector commands
  only when that list is empty. When no command could run, the result is
  `unverified`, which is never a pass: exit 4, strict mode fails and advisory
  mode warns. Strict `pre-final` (the default) now fails projects without a
  runnable verification command; fill `verification[]` in
  `docs/superpowers/specs/project-tech-stack.json`. The report schema is
  `agent-guard-verification/v2`.
- New `agent-guard.sh baseline` checks the current commit before the first
  `@gate` round. Its result is cached by commit, verification commands,
  toolchain fingerprint and scope.
- The Claude Code Stop hook verifies only when the session changed files and
  writes its own report, so it never overwrites `@build`'s evidence. The Codex
  `@build` seat runs pre-final once when its session ends. A later `@gate`
  round reads its previous verdict and the specification sections changed
  since then, not a git diff.
- Seats: `planning` mode opens `@spec`, and `@gate` has its own lock. The
  launcher never writes an authorization; a model overlap is reported as
  `model_overlap=`. All 31 findings of the seat process audit are fixed, so
  the docs and scripts agree. `agent-seats.sh validate` now rejects unknown
  keys and seats. Generated `AGENTS.md` asks every seat for short output in
  plain words, with a concrete example instead of jargon.
- Context budget: only the kit's own text fails the gate; project content (the
  brief, the project context, USER blocks and detected blocks) only warns. The
  kit's on-demand text is trimmed from 6,793 to 5,210 estimated tokens.
- Generator: plain `--apply-candidates` now keeps files with local edits
  unless they are named with `--only`. `--keep PATH` (repeatable) leaves a
  file untouched, and `--ignore-target exclude|gitignore` picks where the
  ignore block goes.

## 2026.10.13.2 — Fast upgrades on large projects, reliable guard checks, local-only development records

- Large Android checkouts upgrade in seconds again. Previews (`--status`,
  `--diff`, `--upgrade-plan`, `--apply-candidates` and the one-shot upgrader)
  no longer walk nested `build/`, project Gradle homes (`.gradle-*`) or other
  ignored directories. Path checks in the generator and the detector run in
  the shell instead of one `python3` process per path; links and unusual
  spellings still use the Python policy. A downstream Android + Wear OS
  checkout (157k files) took 87 minutes for `--apply-candidates` and more
  than 2 hours for `--status` on 2026.10.13.1.
- Wear OS: the compile command follows the module's product flavor
  (`:wear:compileProdDebugKotlin`) and is emitted only when `:wear` is a
  Gradle module, not for `wear-api` alone.
- The `local.properties` and `keystore.properties` warnings work again; their
  presence is checked without opening them.
- Detection always lists at least one verification entry, so a `wear/`
  folder without Gradle settings no longer stops generation on bash 3.2.
- Previews never copy personal or secret files into the temporary snapshot:
  `*.local.*` (such as `.claude/settings.local.json`), `.p12`/`.pfx`,
  provisioning profiles, `*.xcconfig`, Firebase config files, `.netrc`,
  `.npmrc` and `.pypirc`. Generation does not read them, and other sessions
  could read the copy under `$TMPDIR`.
- `agent-guard.sh preflight` writes the context pack to a temporary file and
  renames it into place. Concurrent `check`, `doctor`, `pre-final` and hook
  runs no longer fail with "cannot read context pack" (53 of 64 failed in the
  new race test before the fix).
- CI: clean under Ubuntu's shellcheck 0.9, and the historical migration test
  allows 600 seconds per upgrade on slow runners.
- Local-only mode covers development records. In generated projects only
  specs of started work (`docs/superpowers/specs/`) and plan journals
  (`docs/superpowers/plans/<topic>/journal.md`) are pushed. Plans, reviews,
  archives and other `docs/superpowers/` folders join the `.gitignore` block,
  and `agent-local-only-check.sh` (pre-push) reports them when they are already
  tracked; untrack them with `git rm --cached`.
- Draft specs and analyses for work that has not started live in
  `docs/superpowers/plans/<topic>/` (local) and move to
  `docs/superpowers/specs/` in the first commit that implements them. The specs
  README, plans README and task journal say so.
- Kit repository: `.agents/` task packets and evidence are no longer tracked
  (362 files left the index and stay on disk); its policy allows specs of
  started work and plan journals only.
- Generated `AGENTS.md` has a short Development Records section: open each
  task as a local packet, draft specs and plans in
  `docs/superpowers/plans/<topic>/`, move a spec to `docs/superpowers/specs/`
  when work starts, and record what was done in the journal. It overrides
  skill defaults for where specs and plans are written.
- Superpowers brainstorming is the explicit anchor of `@spec`. The mode
  contracts say that `@spec` opens new behaviour with
  `superpowers:brainstorming` and that other seats never brainstorm. The
  skill's size call picks one owner for the design: `task.md` for small work,
  `docs/superpowers/plans/<topic>/design.md` for a project. The builder check
  writes no file, `@gate` stays the only blocking verdict, and for a project
  `@build` writes the plan after `@gate` approves. `AGENTS.md` tells
  brainstorming and writing-plans to keep drafts in
  `docs/superpowers/plans/<topic>/`, uncommitted. The Superpowers policy now
  says the guidance is written for v7.0.0 and stays compatible with v5.0.7.
- Verification is split, not repeated. `@build`'s report (command, exit code,
  key output, commit) is the test evidence. `@verify` checks it against the
  diff and re-runs only missing, stale or doubtful checks. The full suite runs
  once before hand-off and again only at close or after a change or failure.
  Seats do not spawn extra reviewer helpers.
- Kit CI runs for pull requests, pushes to `main` and release tags; before, it
  tested every pull request commit twice. A newer push cancels the older run.
  Locally, the fast tier is the default and the full tier is for reproducing a
  CI failure.

## 2026.10.13.1 — Safer upgrades and releases, advisory workspace guard

- Upgrades and detection stay inside the project: the generator and
  tech-stack detector no longer read or copy through links that leave the
  target, `agent-seats` checks its destination root before writing, and
  onboarding status reports outside links instead of opening them.
- Flutter projects: nested `android/` modules are detected (also through
  in-project links) and get `flutter build appbundle --release` and
  `./android/gradlew -p android testDebugUnitTest`; Xcode discovery passes an
  explicit `-workspace`/`-project`, and Flutter iOS adds
  `flutter build ios --release --no-codesign`.
- `agent-guard verify` prints one escaped line per failed, errored or timed-out
  command (index, executable, exit, timeout, log) without echoing arguments.
- Historical upgrade tests run from packaged bundles
  (`scripts/fixtures/historical-bundles/`) or release tags, and the test shims
  work without `PATH`.
- The workspace guard is advisory: workspace status never changes the exit
  code of guard commands, git hooks, host hooks or the launcher, so people
  editing without AI and `git push` are never blocked. Claude Code hooks anchor
  the session's project and ask before acting in another repository; the Codex
  launcher records where it started and warns on a mismatch.
- Leaner startup context: host files keep a short guard summary, `CLAUDE.md`
  drops text repeated from AGENTS.md, and reference material moves from the
  handoff schema to `agent-handoff-reference.md` (20-35% less startup text).
  AGENTS.md gains `## Working Economy`, and mode contracts require each
  acceptance criterion to name its test and fixtures to cross the real
  boundary (a real HTTP 401, not `status: 401` in JSON).
- Generated docs: the lock refresh command works inside projects, Codex seat
  examples say which seats belong to Claude by default, and a stray backslash
  is gone.
- One-command releases: `scripts/release.sh <version>` bumps every version pin
  from `agent-bootstrap/VERSION`, releases the `## Unreleased` notes and syncs
  mirrors; `--check` reports drift and `--check-tag` refuses a tag that differs
  from `VERSION` (CI runs it on tag pushes).
- Runtime snapshots are regenerated with `scripts/sync-runtime-snapshots.sh`
  instead of copied by hand.
- `agent-update --apply` keeps a project's installed workflow; it previously
  read the preset from the wrong lock field and regenerated `full` projects as
  `infra`.
- The one-shot upgrader keeps the installed workflow (new `--workflow`
  option) and defaults to the `feature/upgrade-harness-kit` branch.
- Fast test tier: `scripts/test-fast.sh` runs the quick checks in about 4
  minutes and reports every failure at once; the full suites run before a PR or
  release. The launcher test no longer writes results into the repository.
- `--apply-candidates --only <path>` promotes reviewed candidates one file at a
  time.
- Upgrades keep a local-only baseline of the kit output: unedited files update
  in place, edited files get kit changes merged in (a candidate only when edits
  overlap), `--upgrade-plan --json` previews each file, and
  `--rollback <upgrade-id>` undoes a run.
- Process: one task packet per downstream report, and apps upgrade only to
  published kit releases.
- Preserve branch naming in repository and generated instructions:
  `feature/<slug>` for features, `bugfix/<slug>` for fixes; no `codex/` or
  agent-name prefixes, regardless of host defaults.
- Require explicit Git-flow authorization in repository contributor instructions
  and generated full/infra agent instructions: a user-named PR/MR target,
  separate merge authorization, and an explicit source branch for every tag.
- Prohibit force-pushing main/dev/develop and bypassing PRs with direct target
  updates. Prefer one commit and ask before exceeding two instead of silently
  squashing or rewriting history. Existing hooks and release pins are unchanged.
- Old projects can now clean up the retired agent-guard CI workflow and its
  template copy on purpose: `--retirement-plan` shows them, and
  `--apply-retirements` removes only untouched copies after saving a verified
  backup next to each one. Upgrades, `--force` and candidate promotion still
  never delete them; edited files, links and stale candidates are kept for review.
- `--status --json` is unchanged; `--status --json --status-version 2` adds the
  retirement report. The one-shot upgrader gains `--apply-retirements`, and its
  `--dry-run` now prints the retirement plan from a local source without
  downloading anything.

## 2026.09.10.1 — Correct default seat effort catalogs

- Fresh seat catalogs match the approved JSON: Astra gains `max`, Terra gains
  `ultra`, and all three bundled models omit `none`. Luna supports through
  `max`. Model assignments and default/fallback efforts are unchanged.
- Existing project seats and customized legacy choices remain preserved during
  upgrades. Documentation explains updating only effort arrays without resetting
  the roster. The full default JSON is available as a regression fixture.
- Tests check complete generated JSON, new effort launch arguments, refusal of
  removed defaults, and preservation of legacy `none` choices.

## 2026.09.08.1 — Agent seats and configuration-preserving upgrades

- **Configurable seats.** Fixed `@spec`, `@gate`, `@build`, `@verify`, `@audit`
  and `@owner` tags separate workflow responsibilities from host/model choices.
  The seats CLI validates assignments, supports a terminal wizard, and updates
  the AGENTS roster. Fresh gate/verify defaults use `gpt-6-astra` at `ultra`.
- **Safe migration.** Missing seats migrate a customized legacy default profile
  with its model, effort and fallback settings. Existing seats and legacy input
  files are preserved. Old exact bundle defaults adopt the new seats with a
  note; invalid input is reported without silently resetting configuration.
  Historical-release upgrade tests retain USER overlays and filled briefs.
- **Deterministic launch configuration.** The launcher reads lossless seat
  fields, validates effort against the effective model, supports the existing
  route aliases, and refuses launches with invalid or non-Codex assignments. Python warnings
  stay on stderr; they cannot become parsed configuration or trigger a wrong
  launch. Seeds record the requested `launch_model`.
- **Seat diagnostics.** Status and doctor report the locked occupant, including
  host-controlled seats. Doctor retains the read-only guard check and onboarding
  warning. Retired legacy candidates do not leave the upgrade lock pending.
- **Review audit compatibility.** `gate_coding` records a build launch using
  the primary review model; `sol_coding` remains a documented legacy alias.
  Model profile selection is deprecated in favor of seats for this release.
- **Atomic writes and release coverage.** Seats writes preserve prior bytes on
  failure, serialize writers, and recheck init after waiting. Generator,
  installer, schema, verifier and Bash 3.2 tests ship with the same contracts.

## 2026.09.07.1 — Task relations and unacked-edit denial

- **Guard denies unacked edits.** Claude Code Edit/Write/MultiEdit hooks
  return exit 2 for protected paths until an exact-path CLI acknowledgement
  is available within its TTL.
- **Optional relations.** `source_task` records a task's cause and `blocks`
  lists blocked tasks, with backward-compatible defaults and manually reviewed
  split, cycle, and closed-edge conventions. No runtime validator is added.
- **Closure outcomes.** Tasks record Summary, Evidence, and Effect on source
  in `task.md`, with optional manual journal mirroring and no automatic writes.
- **User checkpoint.** Two unsuccessful remediation returns trigger a user
  decision; an authorized bounded pass may continue in the same task.
- **Contract coverage.** Generated-document assertions normalize whitespace;
  compacted guidance preserves the existing context limits and obligations.
- **Development records.** Approved specs are tracked; plans and reviews stay
  local-only.

## 2026.08.29.1 — Local-only enforcement

- **No generated remote workflow.** Removed the bundled GitHub Actions template and all installer, renderer, manifest, and generator wiring that emitted it into target projects.
- **Explicit local, opt-in gates.** Harness verification remains available through direct `agent-guard.sh` commands and the optional pre-push hook; the kit does not install or enforce remote checks.
- **Regression coverage.** Bundle inventory, canonical export, documentation mirrors, and generated targets now assert the remote automation surface stays absent.

## 2026.08.10.1 — Claude-Codex collaboration flow

- **Claude/Cowork-Codex contracts.** Canonical role, phase, transition, and escalation rules live in `agent-mode-contracts.md`; task packet, findings, and disposition formats live in `agent-handoff-schema.md`.
- **Sol/Luna/Sol routing with explicit Terra fallbacks.** Three Codex routes only; Claude cross-review is host behavior, not a route.
- **Strict profile diagnostics and an accidental nesting guard.** Command dispatch is parsed before strict profile loading so `status`, `doctor`, and `help` still report a broken profile.
- **Journal-independent pre-final.** `agent-guard.sh pre-final` no longer reads the newest task journal for memory or recall fields.
- **Corrected context reporters.** Both reporters use the real `6200` gate with an amber band below it instead of a looser `6500` advisory.
- **Non-destructive candidate migration.** An existing target model profile is preserved; the new bundle profile arrives as a reviewable candidate.
- **External pinned-release Superpowers policy.** No installer, no updater, no automatic `main` tracking.

## 2026.07.04.1 — Local-only harness Git hygiene

- **Local-only harness footprint.** Generated harness docs, runtime scripts,
  skills, tool config, and harness source/cache copies are ignored in target
  projects so they stay local by default.
- **Pre-push protection.** Added `agent-local-only-check.sh` and wired the
  generated pre-push hook to block already-tracked harness files before they can
  reach a remote.
- **Version bump.** Patch release for the gitignore optimization and agent file
  push guard.

## 2026.07.04.0 — Optional skill skew + telemetry

- **Hash-based optional skill skew.** `agent-bootstrap.lock.json` now records
  per-skill `installed_from_version` and `content_hash`; `--status --json`
  reports mobile skill skew from content hash differences, not bundle version
  noise.
- **Self-report skill usage telemetry.** `scripts/agent-guard.sh skill-note
  mobile-optimization` appends a convention-based `skill_note` JSONL event, and
  `agent-guard.sh stats` counts optional skill usage without changing the
  existing close-out event totals.
- **Optional-skill release discipline.** Mobile optimization now records usage
  at the start of its process, and `EXTENSION-GUIDE.md` documents the deliberate
  choice to avoid uninstalled-skill "available" advisories.

## 2026.07.03.1 — Optional mobile optimization skill

- **Opt-in mobile optimization skill.** Added `--add-skill mobile-optimization`
  to emit a Kotlin/Swift optimization skill only when explicitly requested,
  with stack-selected overlays, few-shots, and thin pointers for Codex, Claude,
  Cursor, and Windsurf.
- **Lock-backed optional skill registry.** `agent-bootstrap.lock.json` now
  records installed optional skills so default updates preserve the AGENTS.md
  pointer and `--apply-candidates` can promote optional skill candidates without
  requiring operators to remember the install flag.
- **Candidate hygiene.** Identical generated content no longer creates
  `.generated.*` candidates, while real managed-file drift still surfaces for
  review and promotion.

## 2026.06.24.3 — Observability + portable close-out enforcement

- **Agent Guard stats.** `scripts/agent-guard.sh stats` aggregates close-out
  telemetry (`agent-guard-event/v2` pre-final events) and reports gate status,
  verification status, and the `verification:none` rate.
- **Recovery surfacing.** `scripts/agent-guard.sh status` now surfaces pending
  bootstrap-managed generated candidates and parked USER-overlay orphans, and
  generated targets include `docs/agent-configs/RECOVERY.md` with concrete
  partial-upgrade recovery commands.
- **Opt-in portable enforcement.** Generated targets ship
  `scripts/githooks/pre-push`, `scripts/install-git-hooks.sh`, and a GitHub
  Actions workflow template that run `preflight` before close-out verification;
  the installer refuses to overwrite an existing `core.hooksPath` unless
  `--force` is used.

## 2026.06.24.2 — Harness Path B hardening

- **behavioral close-out hardening.** Claude Code targets now get a Stop hook
  that runs fast close-out verification through `scripts/agent-hook.sh close-out`
  when the tree has changes; non-Claude surfaces remain advisory and must run
  `scripts/agent-guard.sh pre-final --run-verify` manually.
- **Honest verification telemetry.** `agent-guard.sh` emits
  `agent-guard-event/v2` close-out events with separate `gate_status` and
  `verification.status`, including fail, warn, none, skipped, and error paths.
- **Safer verification runner.** Detected verification commands now run with
  `shell=False`, all-skipped runs warn instead of printing a false green, and a
  total wall-clock budget prevents interactive close-out from multiplying the
  per-command timeout across every detected command.
- **Maintainability rails.** Runtime snapshot drift is discovery-based, the
  schema catalog includes close-out events, and the extension guide maps the
  exact files/tests to touch when adding stacks, tool surfaces, or guard checks.

## 2026.06.24.1 — Harness closed-loop verification

- **Closed-loop pre-final verification.** `agent-guard.sh pre-final --run-verify`
  consumes detector JSON, runs concrete fast verification commands by default,
  records per-command results, and leaves full/build commands behind an explicit
  `--verify-scope full` opt-in.
- **Stack drift and telemetry.** `pre-final` now checks the live detector summary
  against the bootstrap lock and appends compact JSONL session events without
  reusing stale verification reports for no-verify invocations.
- **Tool-surface parity.** A shared managed tool contract is rendered into
  Claude, Gemini, Windsurf, and Cursor entrypoints, with a synced template
  catalog mirror and regression coverage.
- **Sandbox-safe hardening.** Verification reports work when state lives outside
  the project through `$AGENT_STATE_DIR` or TMPDIR fallback, and integration
  tests use a fixture-local `npm` shim instead of requiring npm on PATH.

## 2026.06.22.2 — Sandbox-safe upgrades, USER overlays, hygiene + git workflow

- **Sandbox-safe apply/guard/verify.** `agent-guard.sh` resolves a writable state
  directory (`$AGENT_STATE_DIR` → `.agents/state` → `$TMPDIR`) and degrades to
  advisory when none is writable; `--apply-candidates` skips read-only targets
  with guidance instead of aborting and backs up best-effort; the generated
  verifier downgrades a read-only-blocked Codex doctor candidate to a warning
  rather than a hard failure.
- **`apply_state` in the lock.** `agent-bootstrap.lock.json` records
  `complete` | `pending` | `blocked-readonly`; it is normalized out of the
  generated-file drift comparison.
- **USER overlays.** A keyed `<!-- BEGIN USER: <key> --> … <!-- END USER -->`
  engine (`lib/overlays.sh`) preserves project customizations across
  regeneration for `AGENTS.md`, `.codex/README.md`, and
  `agent-mode-contracts.md`; orphaned keys are parked, never dropped.
- **Upgrade hygiene.** New `--cleanup-backups` removes harness-stamped
  `.bak.<timestamp>`/`.generated.<timestamp>` leftovers; the verifier warns on
  stale harness-version references; the one-shot upgrader flags pre-overlay files
  to wrap in USER markers (retrofit).
- **Git Workflow conventions** in generated `AGENTS.md` (infra + full):
  one-branch-one-commit via `git commit --amend`; `feature/<slug>` and
  `bugfix/<slug>` branch naming off the latest default branch; Conventional
  Commits; no AI/agent identifiers or `Co-Authored-By` agent trailers in commits
  or branch names; `--force-with-lease`-only amended pushes on your own branch;
  and an explicit human-approval gate for commit/push/tag/merge.
- **Memory discipline gate.** The generated agentmemory skill now teaches
  type-first recall/save discipline and compact Memory Briefs; the task journal
  close-out records save decisions, evidence, and protected-path recall
  verification; `agent-guard.sh pre-final` validates the journal and fails
  protected-path changes that skip recall verification.

## 2026.06.21.2 — Journal clarity + budget headroom

- Made every generated mode contract, Claude command, Council/Karpathy
  procedure, task-journal doc, and Codex mode seed name the concrete per-task
  journal target (`docs/superpowers/plans/<topic>/journal.md`) while using
  `docs/agent-configs/task-journal.md` only as the schema/guidance document.
- Slimmed generated methodology docs without removing close-out requirements,
  restoring full-workflow on-demand context headroom; the integration test now
  fails if the estimate regresses above 6100 tokens.
- Preserved filled onboarding/context files during harness upgrades:
  `project-agent-context.md`, `project-brief.md`, and project tech-stack docs no
  longer receive empty generated candidates once filled, and
  `--apply-candidates` skips stale empty candidates for those files.
- Made generated diff previews portable on macOS by using a `cp`/`find` copy
  path instead of depending on Apple `openrsync`; one-shot upgrades now treat
  diff preview failures as warnings and continue to generate candidates.
- Hardened generated verifier smoke checks for non-interactive runs: CI-style
  stdin skips the recursive bootstrap smoke, and interactive smoke uses
  `timeout` when available.
- Ignored `.bak.*` and `.generated.*` template leftovers in drift comparisons,
  raised the default core startup budget to 4000 tokens, and restored
  module-aware Gradle verification candidates for detected modules/flavors.

## 2026.06.21.1 — Operationalize methodology + unified task-journal

- Operationalized the three work-modes (Planning, Coding, Reviewing) and the
  Council and Karpathy methodologies into runnable procedures, each closing out
  by appending a structured entry to a durable, git-tracked task journal.
- Added the task-journal working-memory doc (`docs/agent-configs/task-journal.md`):
  a Layer 1, append-only, per-task record (`docs/superpowers/plans/<topic>/journal.md`)
  that survives context compaction, with a conditional bridge to Layer 2
  long-term memory (`memory_save`/`lesson_save`) at decided/done close-out.
- Added `/council` and `/karpathy` commands and per-mode "Output" close-out
  blocks in the mode contracts; documented the journal in the plans scaffold
  README and added an AGENTS.md resume pointer plus AGENTS.md/CLAUDE.md
  on-demand listings.
- Reached Codex parity: the journal step is seeded into all six `codex-mode.sh`
  mode prompts, and the journal doc plus the new commands are registered in the
  doctor budget and file lists.
- Added the task-journal doc to the recommended-context policy, an advisory
  journal reminder to `agent-guard.sh` pre-final, and reduced the vestigial
  council/karpathy/three-mode workflow template stubs to one-line pointers.

## 2026.06.16.5 — Semantic adversarial onboarding hardening

- Hardened `scripts/agent-onboarding.sh check` so `filled` cannot pass when
  source evidence paths are unsafe or missing, verification entries have empty
  fields, evidence claims are empty, or `project-tech-stack.md` still carries
  unfilled scaffold content.
- Tightened project tech-stack contract validation in the generated verifier so
  verification entries and source evidence entries must be non-empty and
  evidence paths must be safe project-relative files that exist in the checkout.
- Added adversarial onboarding fixture cases for missing evidence files, unsafe
  evidence paths, empty verification fields, empty evidence claims, and unfilled
  tech-stack Markdown, so these false-greens are regression-tested before the
  happy-path filled contracts pass.

## 2026.06.16.4 — First 10 Minutes and onboarding contract

- Added a generated `scripts/agent-onboarding.sh` readiness helper with
  `status`, `next`, and strict `check` commands. It computes readiness from
  `project-brief.md` and `project-tech-stack.json` each run instead of writing a
  stale-prone status file.
- Added `agent-init --first-10`/`--next`, generated
  `docs/agent-configs/first-10-minutes.md`, and post-generation guidance so a
  fresh full-workflow target has an executable path from bootstrap to onboarding
  readiness.
- Integrated onboarding readiness into `scripts/verify-ai-deps.sh`: fresh
  unfilled projects warn with a concrete next command, while invalid onboarding
  status is treated as a verifier failure.
- Extended `agent-init --status --json` with `onboarding_status` and updated the
  status schema, bundle inventory, canonical installer, README docs, and drift
  tests.

## 2026.06.16.3 — Post-council enforcement hardening

- Fixed post-council P1s before marking the guard release stable: unsafe
  dot-segment policy patterns are now rejected, Claude `Edit`/`Write`/
  `MultiEdit` hooks are path-aware, and protected edit acknowledgements are
  recorded under `.agents/state/guard-ack.log`.
- Hardened verifier contract checks so context policy and project tech-stack
  contracts reject unexpected JSON properties and unsafe project-relative
  protected/generated path entries instead of producing schema false-greens.
- Scoped `--apply-candidates` to the bootstrap generated-file allowlist and made
  it resolve workflow from the installed lock, preventing project files such as
  `src/api.generated.ts` from being promoted accidentally.
- Added regression coverage for missing context packs, policy dot-segment
  patterns, Claude edit hook enforcement, schema extra-property failures,
  unsafe project tech-stack paths, project-pattern neighbor overmatch, and
  non-bootstrap `*.generated.*` source files.

## 2026.06.16.2 — Guard integrity hardening

- Added heavy-council regression coverage for Agent Guard false-green cases:
  required-context drift, path normalization bypass, glob overmatch, adapter
  control files, project-specific protected paths, compact policy JSON, policy
  path traversal, strict protected-edit acknowledgement, and verifier/doctor
  read-only behavior.
- Hardened `scripts/agent-guard.sh` with canonical project-relative path
  normalization, unsafe policy path rejection, project tech-stack protected path
  merging, strict `pre-edit` with `--ack`, read-only `check`, and `pre-final`
  validation of required-context hashes.
- Changed generated verifier and Codex doctor to use read-only guard checks
  instead of refreshing `.agents/state/context-pack.json`.
- Expanded the default context policy to protect agent adapter/control surfaces
  such as `.codex/**`, `.claude/settings.json`, `.cursor/**`, `GEMINI.md`, and
  `.windsurfrules`.
- Made Ubuntu CI install shellcheck deterministically and fixed infra-only docs
  so they no longer reference a full-workflow handoff schema that is not
  generated in the infra preset.

## 2026.06.16.1 — Multi-agent harness guard lite

- Repositioned the bundle as a multi-agent harness kit rather than only a
  bootstrap config generator.
- Added Agent Guard Lite: `docs/agent-configs/context-policy.json`,
  `scripts/agent-guard.sh`, and a context-policy JSON Schema.
- Integrated guard preflight into the shared agent hook, generated verifier, and
  Codex doctor so context-pack drift is checked by normal harness validation.
- Added regression coverage for generated policy/schema files, guard preflight,
  protected-path classification, canonical export, and infra-only generation.

## 2026.06.14.13 — Generated candidate lifecycle hardening

- Added `--apply-candidates` to promote the latest reviewed `*.generated.*`
  candidate for each generated path and remove older candidates for that path.
- Added `generated_file_drift` to `--status --json`, backed by the same
  regenerated-output comparison used by `--diff`, so stale generated docs are
  visible even when the lock file exists.
- Changed lock writes to honor `--skip-existing` instead of silently bumping
  `installed_version` while generated files remain stale.
- Fixed lifecycle diff/status coverage for the managed `.gitignore` block so a
  missing generated block is reported as generated-file drift.
- Made the generated `agentmemory-mcp` skill portable by removing author-machine
  paths and Android/iOS-specific defaults from its frontmatter and operational
  setup guidance.
- Tightened bundle inventory tests against the actual `agent-bootstrap/` tree
  and added temp cleanup traps for lifecycle preview/apply helpers.
- Updated the solo workflow design doc and added test guards so bundle
  directory docs, lifecycle commands, and onboarding validation stay aligned.

## 2026.06.14.12 — Lifecycle parser and eval hardening

- Replaced lifecycle lock-field reads with JSON parsing when `python3` is
  available, preserving escaped values such as quoted/backslash project names.
- Expanded CI shellcheck coverage to include the bundle entrypoint, libraries,
  runtime snapshots, and generated target scripts when shellcheck is available.
- Upgraded onboarding fixture evals from scaffold checks to filled golden
  `project-tech-stack.json` contracts with source evidence, then validates them
  through the generated verifier.

## 2026.06.14.11 — Project tech-stack contract and CI gates

- Added a lightweight `agent-project-tech-stack/v1` JSON contract beside the
  Markdown project tech-stack spec so onboarding remains source-backed and
  machine-checkable without increasing startup context.
- Extended generated verifier checks to validate the project tech-stack
  contract in full-workflow targets.
- Added CI steps for a generated-target verifier smoke and optional shellcheck
  when the runner has it installed.
- Added onboarding fixture eval coverage and weird target path coverage; fixed
  lifecycle status/diff to preserve custom `project_name` from lock and fixed
  generated hook detector invocation for paths containing spaces or shell
  metacharacters.
- Extracted the small base/overlay/workflow templates into the portable bundle
  and changed the generator to copy those files instead of maintaining duplicate
  heredocs.

## 2026.06.14.10 — Model-profile contract validation

- Added a dedicated JSON Schema artifact for `agent-model-profiles/v1` and
  generate it into target projects with the other bootstrap schemas.
- Extended the generated verifier with dependency-free Python contract checks
  for the bootstrap lock, model profile catalog, schema catalog, and rtk
  checksum provenance manifest.
- Updated drift tests so canonical exports, generated targets, and verifier
  output all cover the model-profile schema and contract validation path.

## 2026.06.14.9 — Model profiles, schemas, and provenance

- Added source and generated model profile catalog
  `docs/agent-configs/model-profiles.json` with schema
  `agent-model-profiles/v1`.
- Updated generated Codex helper to load model defaults and fallback models from
  the model profile catalog while preserving one-shot environment overrides.
- Added JSON Schema artifacts for lock, status, and verifier report outputs and
  generate them into target projects.
- Added rtk provenance checksum manifest and updated generated `install-rtk.sh`
  to resolve expected checksums from that manifest.
- Extended verifier and drift tests to validate model profile/schema/provenance
  presence and JSON parseability.

## 2026.06.14.8 — Lifecycle and verifier hardening

- Added target lifecycle commands to the bootstrap entrypoint:
  `--status`, `--status --json`, `--diff`, and `--upgrade-plan`.
- Added machine-readable generated verifier output via
  `scripts/verify-ai-deps.sh --json` with schema
  `agent-bootstrap-verify-report/v1`.
- Added schema-aware verifier checks for `agent-bootstrap-lock/v1` and valid
  `workflow_preset`.
- Added generated-file diff preview that materializes into a temp copy and
  normalizes volatile timestamps/temporary paths before comparison.
- Added drift-test coverage that source templates under `docs/.../templates/`
  stay byte-identical with generated target templates.

## 2026.06.14.7 — Standalone root cleanup and onboarding guidance

- Removed stale generated runtime snapshots from root `scripts/`; the root now
  keeps only bootstrap/install compatibility wrappers and the drift test.
- Added drift-test guardrails so stale root runtime scripts cannot be
  reintroduced silently.
- Added `docs/superpowers/specs/project-tech-stack.md` to generated
  full-workflow projects and strengthened onboarding instructions for scanning
  the target project before filling project-specific tech-stack/spec context.
- Removed stale `--workflow three-mode` wording; supported presets remain
  `infra` and `full`.

## 2026.06.14.6 — Initial standalone extraction

Extracted from the ESPL Android repo (`android_2.0-main`) into an independent,
self-testing repository. No behavior change vs the in-repo bundle at this version.

Capabilities at extraction:

- Modular generator: thin entrypoint + sourced `lib/{core,detect,render,writers-runtime,writers-docs,onboarding}.sh`.
- Stack overlays auto-detected: `android_kotlin`, `ios_swift`, `node_js`, `python`, `generic`.
- Workflow presets: `infra` and `full` (legacy phantom presets removed).
- Onboarding scaffold: procedure + empty `project-brief.md` (with `<!-- UNFILLED -->`
  marker) + `docs/superpowers/{specs,plans}` skeleton, plus a startup trigger in
  `AGENTS.md`/`CLAUDE.md`/`GEMINI.md`.
- `doubt-driven` adversarial-review skill (adapted from addyosmani/agent-skills, MIT).
- Token economy: progressive startup-context disclosure + estimated token-budget
  reporting in the generated doctor/verifier (always-on core target ≤3000).
- Portability: bash 3.2 safe; `curl`/`wget` + `sha256sum`/`shasum` fallbacks; pure-bash
  placeholder substitution (no python3 dependency); atomic temp-then-rename writes.
- Detector-lock drift warns (non-blocking) in the generated Claude hook.
- Non-destructive: visible `*.generated.*` candidates + `--skip-existing`; backups
  ignored, candidates surfaced by the verifier.
- Drift test with a MANIFEST/installer/test inventory cross-check guard.
