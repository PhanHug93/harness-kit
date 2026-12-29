# Harness Kit

Use this multi-agent harness kit to coordinate Claude Code and Codex in
an existing Git project. It adds local instructions, task records and
verification commands and leaves your application code unchanged.

Current release: [`2026.12.29.1`](agent-bootstrap/VERSION)

> The installer below works once the matching tag is published. See the
> [release notes](CHANGELOG.md) for changes. To try a checkout before tagging,
> use [a fresh test project](#try-this-checkout) with the `full` preset.

## What you get

A **packet** is the local record of one change in `.agents/tasks/<id>/`.
It carries the request, decisions, current owner and evidence across sessions.
Three choices determine how work proceeds.

| Choice | What it controls |
| --- | --- |
| [Tier](#pick-a-tier-for-each-change) | Which reviews the change needs. |
| [Mode](#select-a-packet-mode) | Whether you open each session or a coordinator calls the assigned Codex seats. |
| [Seats](#seats) | Which host and model handle each step. You own the final decision. |

For example, adding a payment flow calls for a large packet. You can keep
one Claude Code conversation open to coordinate the work. Claude writes
the spec, then calls the assigned Codex CLI seats one at a time for the
technical gate, implementation and verification. A fresh Claude session
cross-reviews the result. You decide whether to close the packet.

**Start here** · [Install manually](#set-up-by-hand) · [Install with an agent](#set-up-with-an-agent)
· [Resume a packet](#continue-a-packet) · [Ask for a council](#ask-for-a-council)
· [Check app and CLI setup](#open-a-project-directly)

## Requirements

- Bash, `python3`, Git, and `sha256sum` or `shasum`.
- The project is a Git work tree.
- Claude Code and Codex are the supported hosts (see
  [Supported hosts](#supported-hosts)).
- For agentmemory and CodeGraph: Node.js 20 or newer with npm.

There are two ways to set up: [by hand](#set-up-by-hand), or
[with an agent](#set-up-with-an-agent) that reads this file and runs the steps.
Both run the same commands.

## Set up by hand

**1. Install the kit** from the project root.
This installs release `2026.12.29.1`:

```bash
cd /path/to/project
curl -fsSL https://raw.githubusercontent.com/PhanHug93/harness-kit/v2026.12.29.1/agent-bootstrap/harness-kit-one-shot.sh | bash
```

Options go after `| bash -s --`: `--to latest` installs the newest release,
`--workflow infra` the smaller preset (agent files and checks without the seat
workflow; the default is `full`). The install fetches the release into
`.harness-kit/v<version>/` and adds `scripts/harness-kit.sh`, so later runs
need no curl. Offline, point it at a local checkout:
`bash /path/to/harness-kit/agent-bootstrap/harness-kit-one-shot.sh --source-dir /path/to/harness-kit`.

You should see a summary that ends with `RESULT: done`. `RESULT: needs review`
lists what to look at, each with its command (see
[Read the result](#read-the-result-and-undo)).

**2. Finish onboarding**, which fills the project brief from your code:

```bash
scripts/agent-onboarding.sh next     # what is still missing
# open an agent session and run /project-onboarding
scripts/agent-onboarding.sh check    # passes when onboarding is complete
```

**3. Install or upgrade agentmemory and CodeGraph** to the versions this kit
release was tested with:

```bash
scripts/harness-kit.sh --tool agentmemory   # shows the plan, asks, then acts
scripts/harness-kit.sh --tool codegraph
```

Each command shows what is installed, the tested version and the plan, then
asks `[y/N]`. Nothing changes until you answer `y`, and nothing is ever
downgraded. The agentmemory upgrade stops the server, backs up its data to
`~/.agentmemory/backups/`, installs the tested version, reconnects the hooks
that were connected, starts the server and compares the record counts. If you
start the server with your own script, say so:
`AGENTMEMORY_START_CMD="/path/to/start.sh" scripts/harness-kit.sh --tool agentmemory`.
It then offers the graph migration, which is one way and takes about 20
minutes on a 1 GB store; say no and run it later with
`agentmemory graph-index migrate --allow-legacy-scan`. The CodeGraph upgrade
stops CodeGraph's running processes (open sessions lose it until they
restart), installs the tested version, adds missing MCP entries and rebuilds
the project's index.

It ends with `done`, or `done with warnings` and the warnings. On a failure it
prints the error, the log path and the command to go back. Restart Claude Code
and Codex afterwards; Codex asks once to trust the agentmemory hooks. If a
session has no CodeGraph or agentmemory tools, see
[When the tools are missing](#when-the-tools-are-missing).

**4. Later, update the kit:**

```bash
scripts/harness-kit.sh --to latest  # update to the newest release
scripts/harness-kit.sh              # reinstall the installed version
scripts/harness-kit.sh --plan       # preview; writes only local kit state
```

In a terminal, the update ends by offering the agentmemory and CodeGraph
versions of the new release, with the same question as step 3. A project on
kit `2026.11.12.1` or older can also run
`scripts/harness-kit.sh --to latest --tool codegraph`: the old entry script
fetches the new kit and hands it the tool.

With the optional shell helpers, `agent-memory-update` and
`agent-codegraph-update` do the same from any folder, `agent-mcp-check` runs
the check of [missing tools](#when-the-tools-are-missing), and `agent-upgrade`,
`agent-init` and `agent-update --check` manage a kit copy on your machine; see
the
[reference](docs/agent-configs/bootstrap-multi-agent-project/README.md#home-install-and-shell-helpers).

### Try this checkout

To try unreleased changes, point the local installer at this repository
from a fresh Git project. The installer reuses any cached bundle with the
same version, even with `--source-dir`.

```bash
kit=/absolute/path/to/harness-kit
cd /path/to/fresh-test-project
bash "$kit/agent-bootstrap/harness-kit-one-shot.sh" --source-dir "$kit" --workflow full
```

Run the packet commands below in the generated project. Review its
[hooks](#open-a-project-directly) before relying on them.

## Set up with an agent

Paste this to Claude Code or Codex in the project:

> Read the "Set up with an agent" section of
> https://github.com/PhanHug93/harness-kit/blob/main/README.md and follow it
> in this project.

Agent, follow these steps in order. Run each command from the project root,
read its exit code, and report to the user in short sentences.

1. **Check the basics.** `git rev-parse --is-inside-work-tree` prints `true`,
   and `python3 --version` works. For step 4, `node --version` is 20 or newer
   and `npm --version` works. If one fails, stop and tell the user what to
   install.
2. **Install or update the kit.** No `scripts/harness-kit.sh` yet: run the
   install line of [Set up by hand](#set-up-by-hand), step 1. Otherwise run
   `scripts/harness-kit.sh --to latest --json`. Exit `0`: done. Exit `3`:
   needs review; show the user the open items and their commands from the
   report, and do not choose for them. Exit `1` or `2`: show the error and
   stop.
3. **Onboarding.** Run `scripts/agent-onboarding.sh next`. If something is
   missing, follow `/project-onboarding` (Claude Code) or the
   `project-onboarding` skill (Codex), then run
   `scripts/agent-onboarding.sh check`.
4. **agentmemory and CodeGraph.** For each tool, first check:
   `scripts/harness-kit.sh --tool agentmemory --check --json` (then
   `--tool codegraph`). Read `action`:
   - `none` or `newer-than-pin`: nothing to do.
   - `install` or `upgrade`: tell the user the plan and ask before you go on.
     Always say what `needs_consent` means: `stop-server` stops the agentmemory
     server for a few minutes; `stop-processes` stops every running CodeGraph,
     your own CodeGraph tools included, until the session restarts, so finish
     your code lookups first. `optional_steps` holds `migrate-graph`: one way,
     about 20 minutes; offer it, do not assume it.
   - Only after the user agrees, run
     `scripts/harness-kit.sh --tool <tool> --yes --json`, plus
     `--migrate-graph` when the user wants the migration. If the user starts
     agentmemory with their own script, set `AGENTMEMORY_START_CMD` to it.
   - Exit `0` (`result` `done`): tell the user to restart the sessions.
     Exit `3` (`done-with-warnings`): show `warnings` and `log`. Exit `1`
     (`failed`): show the error lines and `log`, and stop; do not retry with
     other options on your own.
5. **Never** run `codegraph install`, `codegraph upgrade` or `npm install -g`
   for these tools yourself, never change an MCP entry in the host settings
   except as `scripts/harness-kit.sh --tool mcp` prints it and the user
   agreed, never pass `--yes` without the user's agreement, and never print
   `~/.agentmemory/secret`.

The `--json` report of `--tool agentmemory|codegraph` has these keys:
`schema` (`agent-tools-v1`), `tool`, `installed` (`null` when missing), `pin`,
`action`, `needs_consent`, `optional_steps`, `result` (`checked`, `done`,
`done-with-warnings`, `failed`), `warnings` and `log`. Exit codes: `0` nothing to do or done, `3`
work pending or done with warnings, `1` refused or failed, `2` usage error.

## Read the result and undo

The run picks its mode from the installed version: install, reinstall or
update. A downgrade is refused. It creates no branch unless you pass
`--branch feature/<slug>` or `--branch bugfix/<slug>`.

**Your edits are never overwritten.** The kit remembers what it last wrote. If
you edited a file and the kit did not change it, yours stays. If both changed
it, the kit merges; when the merge fails, yours stays and the kit's version is
saved next to it as `<path>.generated.<STAMP>`. The
[reference](docs/agent-configs/bootstrap-multi-agent-project/README.md#how-upgrades-treat-your-files)
lists every case. Filled briefs, the tech-stack contract, `seats.json` and USER
sections always survive.

The summary has at most 12 lines and ends with
`RESULT: done | needs review | failed`. Exit codes: `0` done, `3` needs review,
`1` refused or failed, `2` usage error. The full report is
`.tools/agent-state/upgrades/<STAMP>/report.json` (`--json` prints it).

Choose the applicable action for each open item. The summary supplies
the actual path, ID or timestamp for these examples.

```bash
scripts/harness-kit.sh --resolved "<path>" --reason "<why>"  # keep your file
scripts/harness-kit.sh --take-kit "<path>"    # back up your file and use the kit version
scripts/harness-kit.sh --keep-local "<path>"  # pin your file across future updates
scripts/harness-kit.sh --accept "<id>"        # apply a pending migration
scripts/harness-kit.sh --decline "<id>"       # skip it until its facts change
scripts/harness-kit.sh --rollback "<STAMP>"   # undo the recorded run
```

If a file or a folder below the project root is a symbolic link, review its
candidate by hand. `--take-kit all` skips linked files. `--reset` backs up
and replaces kit files, including links at the file itself. It preserves
existing files under linked folders. If a linked folder prevents a lock
update, restore a regular folder and retry.

Other options include `--knowledge` (what the kit knows about the project),
`--project-verify` (also run the project's fast tests), `--skip-verify`.

## Pick a tier for each change

Work in the generated project. The agent gathers facts and suggests a tier.
You confirm the tier first. For a new medium or large packet the agent then
asks you to choose a mode.

| Tier | Review path | Mode |
| --- | --- | --- |
| Small | One agent implements and checks the change, then PR review | Standalone |
| Medium | Short `task.md`, implementation, then fresh `@verify` or documented human PR review | Ask |
| Large | `@spec` → `@gate` → `@build` → `@verify` → `@audit` → your decision | Ask |

For example, a planned 80-line settings screen change can qualify as medium.

```bash
scripts/agent-guard.sh tier suggest --task settings-screen --lines 80 --paths app/settings/SettingsView.swift
# After you confirm medium
scripts/agent-guard.sh tier set medium --task settings-screen
```

The first `tier set` copies the project roster into the packet. A later
change to the project defaults leaves that assignment in place.

### Select a packet mode

At `mode: pending`, wait for the user's choice. Record **one** of the
following in the conversation that will handle the packet.

| Mode | Command | Next step |
| --- | --- | --- |
| Standalone | `scripts/agent-guard.sh tier mode standalone --task settings-screen` | You open each assigned session. |
| Orchestrator | `scripts/agent-guard.sh tier mode orchestrator --task settings-screen` | One Claude Code or direct Codex conversation coordinates the packet. |

Older packets without a mode use standalone. Confirming the same tier
keeps the choice. Switching to a different medium or large tier asks again.

For direct Codex on macOS, review the project and trust it in Codex first.
A missing or disabled trust record stops the launch. From a host terminal
at the project root, run

```bash
.codex/codex-mode.sh coordinate --task settings-screen
```

Select orchestrator in that conversation. Call `dispatch_seat` once for
the current seat, then read the tier report. This session grants the tool
for the named task. The launcher uses protected kit files in `.codex/`
and removes sandbox-writable directories from the host `PATH`. After an
upgrade, run `.codex/codex-mode.sh doctor` and review modified hooks in
`/hooks`. Codex skips them until you approve the new commands.
**Project checks run on the host outside the sandbox**, including tests
the worker writes. Review contract changes and restart `coordinate`.
The launcher passes selected build variables and the active provider key.
See [host environment and resume](docs/agent-configs/bootstrap-multi-agent-project/README.md#packet-coordination).

In orchestrator mode the coordinator checks the current owner and phase.
For example, a Claude coordinator can use the following commands **only
after** the packet enters implementation with Codex assigned to `@build`.

```bash
.codex/codex-mode.sh @build --task settings-screen --exec
scripts/agent-guard.sh tier report --task settings-screen
```

The launcher checks the coordinating session, task, seat, model and effort.
Large builds require a consistent `@gate` approval. The coordinator waits
for the result and stops at a failure, missing evidence or owner decision.
It cannot retry the same seat in the same revision without an explicit
[retry decision](docs/agent-configs/bootstrap-multi-agent-project/README.md#packet-coordination).

The report lists each Codex call, elapsed time, exit status, review result
and evidence paths. Token totals cover Codex workers that supplied usage.
Check the coverage count. Cached inputs are already included in input tokens.
A separate budget line combines these counters with usage recorded for
Claude, Codex and the coordinator. Missing readings stay unknown.

### Control packet costs

Choose limits with the user. These example values apply across sessions.
A related packet can share the same limits and previously recorded costs.

```bash
scripts/agent-guard.sh tier budget --task settings-screen --tokens 300000 --dispatches 3 --checks 4 --reason "Owner selected a cap"
scripts/agent-guard.sh tier budget --task settings-fix --share-with settings-screen --reason "Same scope"
scripts/agent-guard.sh tier report --task settings-screen
```

A paused budget stops the next managed dispatch or fresh packet check.
Ask before raising a limit. Use [the accounting guide](docs/agent-configs/bootstrap-multi-agent-project/README.md#packet-budgets)
for direct sessions, missing usage and limits of enforcement.

### Change a request during a turn

Every coordinator and seat pauses at the next safe point and asks what to
do with the new input. If the hook blocks the message, resend the request
with one of these prefixes. The kit keeps no copy of the blocked text.

| Choice | What happens |
| --- | --- |
| `MERGE:` or `GỘP:` | Add the new requirement and reassess the tier and affected evidence. |
| `REPLACE:` or `NẠP CHỒNG:` | Stop the old scope safely, preserve work and evidence, confirm the new scope and tier, then select the mode before dispatch. |

Covered tools and dispatches wait for the decision. An already running
command can finish. Replacing scope leaves earlier messages in the
conversation. A message queued until after the previous turn ends can
arrive as a new request. In Claude Code, a notice that a background
command or agent ended is not a new request and does not pause. See [mid-turn input](docs/agent-configs/bootstrap-multi-agent-project/README.md#mid-turn-input)
for hook coverage and recovery.

### How the kit suggests a tier

- **Large** covers sensitive paths such as `auth`, `payment`, `migrations/`,
  `.env` or `Dockerfile`, stored or transmitted data, access changes,
  handoff to another coding agent (`--handoff`), more than 15 files or
  more than 500 changed lines.
- **Medium** covers more than 3 files or 60 changed lines, a dependency
  change, unclear scope, or a binary outside the image, font, audio,
  video and PDF categories.
- **Small** covers the remaining changes. Tests, lock files and generated
  files are excluded from size counts. Pure moves count toward medium only.

In `docs/superpowers/specs/project-tech-stack.json`, set `risk_paths` for
project-specific risks and `tier_base` for a nondefault starting branch
such as `origin/develop`. See [tier measurement](docs/agent-configs/bootstrap-multi-agent-project/README.md#tier-measurement).

Tier suggestions are advisory. A lower selection needs a reason. When the
change grows, pre-final, Claude Stop and the optional pre-push hook suggest
raising the tier or splitting the work. The coordinated launcher separately
checks whether the current seat may run.

`tier advance` moves a packet along the phases of its tier and counts
revision rounds, so agents do not edit `state.json` by hand. Skipping a
review that has not passed, or closing a medium or large packet without
its reviews, needs `--reason` with your words and is recorded. A seat the
coordinator started hands its packet on when its turn ends complete.

A review approves with one verdict line that holds the word alone, such as
`verdict: pass`; notes go on other lines. After a packet goes back, the
reviews from that phase on are due again: each counts once `tier advance`
has brought the packet back into its phase and the reviewer has added a
new attempt. `@build` of a large packet starts only on a `@gate` review
that counts, and `--reason` does not replace it. A packet record that a
start of `@build`, a move or a close needs and cannot read stops that
command; it is never taken for a missing one, and lists count it as
skipped. A command that decides on a packet or writes its records takes
the packet's lock first: `tier set`, `tier advance`, `tier close`, and the
gate question that a start of `@build` asks for an open large packet. When
the lock cannot be taken it decides nothing and writes nothing. That holds
on a file system without file locks as well (some network shares): keep
the project on a disk that has them. Commands that only read or report
still work there. `tier report` then says that the resource figures are
not available, since it reads them under a lock of their own
(`.agents/state`), and still prints the reviews.
`tier report` says why a review reads `unclear` or `outdated`.

```bash
scripts/agent-guard.sh tier show --task settings-screen --pr-line  # copy into the PR
scripts/agent-guard.sh tier list                                   # open packets
scripts/agent-guard.sh tier advance --task settings-screen         # hand off: next phase and seat
scripts/agent-guard.sh tier close --task settings-screen           # only when you say done
scripts/agent-guard.sh tier stats --since 2026-10-23               # packets, tiers and pre-final checks
scripts/agent-guard.sh tier stats --json                           # all packets waiting on you
"$AGENT_BOOTSTRAP_HOME/kit-stats.sh" . "../other project"          # compare projects from a home install
```

## Seats

The full preset starts with these assignments for new projects.

| Seat | Responsibility | Default host and model | Effort |
| --- | --- | --- | --- |
| `@spec` | Define the request and acceptance criteria | Claude Opus 5.6 | `xhigh` |
| `@gate` | Check the spec and write the plan | Codex `gpt-6.3-astra` | `xhigh` |
| `@build` | Implement and verify the change | Codex `gpt-6.3-astra` | `xhigh` |
| `@verify` | Independently review the diff and build evidence | Codex `gpt-6.3-astra` | `xhigh` |
| `@audit` | Cross-check coverage, decisions and unresolved risks | Claude Opus 5.6 | `xhigh` |
| `@owner` | Resolve open questions and close the task | You | — |

Claude Code offers `/spec`, `/gate`, `/build`, `/verify` and `/audit`.
Each requests `claude-opus-5-6`, which needs Claude Code 2.1.354 or later.
If you assign `@build` to Claude, `/build`
requests `medium` effort. The other commands request `xhigh`.

The default Codex seats share a model. Use a fresh session for independent
review. The configured fallback is `gpt-5.6-terra` at `xhigh`. Coordinated
calls require the assigned model and effort.

### Configure seats

Project defaults live in `docs/agent-configs/seats.json`. The wizard and
`set` update the roster in `AGENTS.md`. To inspect or change those defaults,
run the relevant command.

```bash
scripts/agent-seats.sh show
scripts/agent-seats.sh wizard
scripts/agent-seats.sh set gate --host codex --model gpt-6.3-astra --effort xhigh
```

For a change limited to one packet, include its ID and record your reason.

```bash
scripts/agent-seats.sh show --task settings-screen
scripts/agent-seats.sh use claude --task settings-screen --reason "Codex is busy this week"
scripts/agent-seats.sh history --task settings-screen
```

### Open a project directly

For local Claude Code and Codex app or CLI sessions, review the project
hooks in Codex Settings > Hooks or CLI `/hooks` and in Claude Code `/hooks`.
Reopen the session after changes. The full preset supplies packet guidance
on startup. When several packets are open, choose one explicitly.

The full preset disables native Codex subagents. In standalone mode,
Claude Code asks before each foreground agent and blocks nested, resumed
and background delegation through `Agent` or `Task`. Every coordinator
must use the packet launcher for Codex seats and avoid native subagents.

If a direct Codex session cannot write its packet, stop and report the
blocked handoff. The full-flow launcher requests write access to
`.agents/tasks/` and `.agents/state/`. See [direct sessions and trust](docs/agent-configs/bootstrap-multi-agent-project/README.md#direct-sessions-and-trust)
for setup, manual handoff and sandbox limits.

### Continue a packet

```bash
scripts/agent-guard.sh tier show --task settings-screen
scripts/agent-seats.sh handoff verify --task settings-screen
```

Start with `state.json`, owner decisions and the latest relevant attempts.
The handoff command points to files and lines. Reuse the approved plan and
unchanged evidence. Check the actual diff and form your own verdict.
For coordinated `@gate`, `@verify` and `@audit` calls, the launcher requires
a fresh review attempt with a verdict. An approval is one verdict line with
the word alone; a veto, with or without a note, completes the turn as well:
a completed review can still report blocking findings.

## Ask for a council

**Only you can request a council.** Use `/council` in Claude Code or
explicitly ask Claude or Codex for a council on a specific question.
An ordinary review, a large tier, disagreement or a serious risk leaves
the decision with the current seat. A prior request covers only that
question and its agreed rounds. Starting another council requires a new request.

In a full project, use the same terminal command with Claude Code or
Codex. Choose by number or type an option. From this source checkout,
use `agent-bootstrap/agent-seats.sh` in place of `scripts/agent-seats.sh`.

```bash
scripts/agent-seats.sh council --wizard
```

After your explicit request, either agent can use
`council --user-requested --menu` for missing choices. It can then pass
your answer as one quoted string. The flag declares your request for
that invocation only.

```bash
scripts/agent-seats.sh council --user-requested --task timer-sync \
  --question "Can a reconnect save a workout twice?" \
  --answer "1 | Kotlin Coroutines | normal | 2 | 1"
```

The five fields select the panel, specialty, level, round limit and session
format. In this example all three seniors specialize in Kotlin Coroutines.
One proposes a design, one seeks a counterexample and one assesses evidence.
A hybrid panel instead covers scope, architecture, regressions and tests.

| Suggested level | Signal | Maximum rounds |
| --- | --- | --- |
| Light | Reversible local change | 1 · collect positions |
| Normal | Disputed choice or several affected components | 2 · revisit the disputed point with a counterexample |
| Heavy | Hard to undo or potential data loss | 3 · check new evidence only |

The default command previews the plan. Add `--start` to open a separate
local review, with or without a packet, including after the packet closes.
Use `--id` to collect contributions, resolve disagreement and record
[the final report](docs/agent-configs/bootstrap-multi-agent-project/README.md#council-journal).
The CLI does not call models. Use one session by default. Separate reviewers
require their own approval. Retain minority objections and report gaps.

The current seat keeps ownership. A council request neither authorizes
additional agents nor counts as independent verification or cross-review.

## Checks before hand-off

Run `scripts/agent-guard.sh preflight` at startup. The seat that changed
code owns verification. Check the latest report before starting another run.

Both presets generate `.agents/skills/harness-verification/SKILL.md` for
Claude Code and Codex. It adapts
[Superpowers' verification workflow](https://github.com/obra/superpowers/blob/main/skills/verification-before-completion/SKILL.md)
to seat handoffs. Before claiming success, match the diff and each acceptance
criterion to evidence. Read the full output of any check you claim to have
run. A launcher or hook that runs after your reply is still pending.

| Session | Who runs the fast check |
| --- | --- |
| Codex `@build` through the launcher | The launcher runs it at close-out. |
| Direct Codex `@build` | The seat runs `scripts/agent-guard.sh pre-final --run-verify`. |
| Claude Code with the Stop hook | The hook checks changed files and can reuse a matching coordinated build report. |
| Review or council | Inspect the evidence. Refer any gaps to the seat responsible for the check. |

To share a stable fast result, set `AGENT_VERIFY_ENVIRONMENT` to a non-secret
identifier covering the actual toolchain and external dependencies. Pass
`--task <id>` to pre-final. Add `--refresh` to force a fresh check.
Fast checks come from `verification[]` in
`docs/superpowers/specs/project-tech-stack.json`. If nothing ran, the
result is `unverified`. Reuse requires matching inputs, scope, environment
and report. Cite earlier results as read and new runs separately. See
[reusing evidence](docs/agent-configs/bootstrap-multi-agent-project/README.md#reusing-evidence)
for the comparison command and its limits.

For example, `passed_now=1 reused=2 skipped=1` means one command passed
in this run, two earlier results were reused and one command was skipped.
These counts describe commands. Check their logs for test counts and failures.
Advisory mode can exit zero even when verification fails.

Before a release or risky PR, review the heavier commands and run
`scripts/agent-guard.sh pre-final --run-verify --verify-scope full`.
Install the optional pre-push hook with `scripts/install-git-hooks.sh`.
It reports open packets on the branch and warns about failed or missing
checks. It skips tier measurement when no task is in progress and refuses
pushes that include kit files designated local-only.

## Claude Desktop/Cowork

Use manual handoffs in Cowork. For a large packet with the default
roster, follow these steps after a full install.

1. Open the generated target in Cowork.
2. In Cowork, copy the Folder Instructions from `.claude/README.md` once.
3. Give Claude the problem so it creates or resumes the task packet.
4. Use routed Codex for technical review, implementation, and final review.
5. Return to Claude for independent cross-review in a fresh session. Make
   the final decision yourself.

Do not assume Claude Code hooks run in Cowork. If Bash is unavailable, Claude
keeps its analysis or cross-review role and records verification as blocked
with a reason.

The collaboration records are not security controls:

- packet ownership and append-only history are conventions;
- host, model, and session independence are declarations rather than proof;
- @gate authorization entries are audit declarations.

## Agentmemory (Claude Code and Codex)

[agentmemory](https://github.com/rohitg00/agentmemory) gives agents memory
that outlives one session. The kit supports it for Claude Code and Codex
only, for now. Each kit release names the agentmemory version it was tested
with (this one: `0.9.34`); `scripts/harness-kit.sh --tool agentmemory`
installs or upgrades to it ([step 3](#set-up-by-hand)), and
`scripts/harness-kit.sh` and `/doctor` say when yours is older.

Without the kit's command, once per machine:

```bash
npm install -g @agentmemory/agentmemory@0.9.34
agentmemory                                    # start the server
agentmemory connect claude-code --with-hooks
agentmemory connect codex --with-hooks         # then open codex once and trust the hooks
```

Re-run both `connect` commands after every agentmemory upgrade: the hooks
point into the installed package. Optionally copy the upstream `lesson`,
`remember`, `recall` and `forget` skills from the package's `plugin/skills/`
into your skills folder, so you can type `/lesson` or `/recall`.

What the seats do with it:

| Part | Used for | Example |
| --- | --- | --- |
| Memories | decisions and facts, with the reason | "pinned agentmemory 0.9.31 because 0.9.30 changed auth" |
| Lessons | do-not-repeat rules that grow stronger when repeated | `@verify` finds a fragile test and saves the rule |
| Actions | follow-up work outside the current task | the closing seat files "hook takes 1.8 s; fix separately" |
| Profile | the files and topics the project touches most | an agent new to the project reads it first |

The task packet in `.agents/tasks/` still owns the current task; memory is
advisory and never holds secrets.

## CodeGraph (Claude Code and Codex)

[CodeGraph](https://github.com/colbymchenry/codegraph) indexes the code into a
local graph that agents query through MCP instead of reading files one by one.
This release was tested with `1.6.7`. `scripts/harness-kit.sh --tool codegraph`:

- installs `@colbymchenry/codegraph@1.6.7` with the npm of the Node.js that
  already owns CodeGraph, after it stops CodeGraph's running processes;
- turns telemetry off (`codegraph telemetry off`, and `DO_NOT_TRACK=1` in the
  MCP entry);
- adds the MCP server to Claude Code and Codex when they have none, with eight
  tools (`explore`, `search`, `node`, `callers`, `callees`, `impact`,
  `status`, `files`) and `CODEGRAPH_EXPLORE_MAX_CHARS=8000`; an entry you
  already have is kept, and the kit prints its own for comparison;
- rebuilds the project's `.codegraph/` index and warns when a source language
  has fewer indexed files than before.

It never runs `codegraph install` or `codegraph upgrade`: the kit, not
CodeGraph, picks the version and the MCP entry. Why `1.6.7`: on two mobile
projects a full index took 6 s instead of 19–32 s with the same files per
language, and an edit was searchable in about 2 s; `0.9.7` also indexed
Git-ignored copies under `.agents/`.

## When the tools are missing

An entry in the settings does not mean the server starts. When Codex or
Claude Code has no CodeGraph or agentmemory tools, run this in the project,
also from inside that session:

```bash
scripts/harness-kit.sh --tool mcp
```

It starts each entry twice, with the PATH of this shell and with the short
PATH a desktop app gets when it cannot read your login shell in time (often
right after a reboot), and prints one line per entry, the change that it saw
work, and what to do next. It changes nothing.

| It says | Cause | Next |
| --- | --- | --- |
| `ok` | the entry starts | open a new session; the old one began before it worked |
| `FAILS when the app starts with a short PATH` | the command, or its `node`, is outside the system folders | make the printed change, then open a new session |
| `DOES NOT START` | the same in this shell, or another error it names | as printed |
| `NO SERVER` | the agentmemory server is down, too old or uses another secret | start or update it, then open a new session |
| `not testable here` | a sandbox blocks the test | run it in a terminal |

It also names commands your terminal has and this shell lacks (`adb`, `gh`,
...): quit and reopen the app for those. A changed entry names the folder of
one Node.js version, so run the check again after you change Node.js.
`--json` prints `result` (`ok`, `action-needed`, `not-tested`), `entries`,
`shell` and `next`. Exit codes: `0` every entry starts, `3` something to do or
not testable, `1` failed, `2` usage error.

## Supported hosts

| Host | How it reads the kit |
| --- | --- |
| Claude Code | `CLAUDE.md` imports `AGENTS.md`. Project hooks and `/` commands guide each seat. |
| Codex | `AGENTS.md`, trusted project hooks and the seat launcher `.codex/codex-mode.sh` |
| Cursor, Windsurf, Antigravity | read `AGENTS.md` on their own; no kit hooks |
| Gemini CLI | set `context.fileName` to `AGENTS.md` in its settings |

## What is pushed and what stays local

What was done goes to Git; work in progress and the harness stay on your
machine. The kit's ignore block goes to `.git/info/exclude` by default, so
harness files never show in `git status` (`--ignore-target gitignore` writes
it to `.gitignore` instead).

**Pushed:**

| Path | Content |
|---|---|
| Project files | Source, tests, build and project configuration; the kit does not change them. |
| `docs/superpowers/specs/<topic>/` | Specs of work that has started or shipped. |
| `docs/superpowers/plans/<topic>/journal.md` | Dated record of what was done, finished or not. An entry is written in the commit it describes; closing a packet or a merge adds none. |

**Local only:**

| Group | Paths |
|---|---|
| Agent entry files | `AGENTS.md`, `CLAUDE.md` |
| Agent configuration | `docs/agent-configs/`, `.agents/`, `.claude/`, `.codex/` |
| Harness scripts | `scripts/agent-*.sh`, `scripts/agent-tier.py`, `scripts/detect-agent-tech-stack.sh`, `scripts/verify-ai-deps.sh`, `scripts/install-git-hooks.sh`, `scripts/harness-kit.sh`, `scripts/githooks/` |
| Onboarding scaffolds | `docs/superpowers/specs/README.md`, `docs/superpowers/specs/project-tech-stack.{md,json}`, `docs/superpowers/plans/README.md` |
| Work in progress | Task packets in `.agents/tasks/<task-id>/`; draft specs, analyses and plans in `docs/superpowers/plans/<topic>/`; every other `docs/superpowers/` folder |
| Kit copies and candidates | `/.harness-kit/`, `/agent-bootstrap/`, `*.generated.*` candidates |
| Personal and machine state | `*.local.md`, `.claude/settings.local.json`, `.tools/`, `*.bak.*` and tool caches |

A spec starts as a draft in `docs/superpowers/plans/<topic>/` and moves to
`docs/superpowers/specs/<topic>/` in the first commit that implements it.

If local files were already pushed, the run offers the
`untrack-local-records` decision; accept it and commit the removal before
pushing (the files stay on disk). The pre-push check
(`scripts/agent-local-only-check.sh`) names any that are still tracked.

## Limits

- Agent Guard is a thin file-edit guardrail,
  not a security boundary for arbitrary Bash commands.
- Seats, packets and reviews are recorded conventions; they cannot prove which
  model or person did the work.
- The kit runs its checks locally. Your project configures remote CI separately.
- [Superpowers](https://github.com/obra/superpowers) is a separate project the
  kit relies on for brainstorming and plans; the kit does not install it.

## More

- [Reference](docs/agent-configs/bootstrap-multi-agent-project/README.md):
  file layout, generator commands, upgrade rules, budgets, schemas.
- [Contributing](CONTRIBUTING.md): changing, testing and releasing the kit.
- [Changelog](CHANGELOG.md).
- In a generated project: `docs/agent-configs/RECOVERY.md` for a partial
  upgrade or a lost local setting.

## License

MIT — see [`LICENSE`](LICENSE). The `doubt-driven` skill is adapted from
[`addyosmani/agent-skills`](https://github.com/addyosmani/agent-skills) (MIT) —
see [`NOTICE`](NOTICE).
