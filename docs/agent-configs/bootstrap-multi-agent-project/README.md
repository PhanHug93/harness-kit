# Harness Kit Reference

The details behind [README.md](../../../README.md): file layout, commands,
upgrade rules, budgets and contracts. Changing the kit itself is in
[CONTRIBUTING.md](../../../CONTRIBUTING.md).

## Bundle and home layout

`agent-bootstrap/` is the whole kit as one copyable folder; `MANIFEST.md`
lists every file and its drift rule.

```text
agent-bootstrap/
├── VERSION, MANIFEST.md, README.md
├── harness-kit-one-shot.sh        # entry: fetch a release, run it
├── harness-kit-run.sh             # install, reinstall or update one project
├── bootstrap-multi-agent-project.sh  # the generator
├── agent-bootstrap-update.sh, install-agent-bootstrap-home.sh
├── kit-stats.sh                   # compare projects from the home install
├── agent-mcp-check.py             # why MCP tools are missing (read-only)
├── lib/                           # generator libraries; keep beside the entry
├── migrations/                    # one-time update steps
├── model-profiles/                # legacy defaults, read only during migration
├── policies/                      # context policy, retired-file inventory
├── schemas/                       # JSON schemas for the kit's files
├── templates/                     # base, overlays, workflows, tool contract
└── agent-*.sh, agent-tier.py, detect-agent-tech-stack.sh, verify-ai-deps.sh,
    install-git-hooks.sh, githooks/   # runtime scripts
```

The runtime scripts at the bottom are what the generator copies into a
project's `scripts/`; run them from a generated project, not from the
bundle. The home install (`$HOME/dev/agent-bootstrap` by default) holds the
same files.

## Home install and shell helpers

```bash
agent-bootstrap/install-agent-bootstrap-home.sh --write-zshrc   # from a checkout
source ~/.zshrc
```

- `--home DIR` picks another folder; `--dry-run` previews; `--no-git` skips
  the local history.
- The installer copies the bundle, backs up each changed file before replacing
  it, and adds a managed block to `~/.zshrc` only with `--write-zshrc`.

The block exports `AGENT_BOOTSTRAP_HOME` and defines:

- `agent-upgrade`: `scripts/harness-kit.sh --to latest`, or the home's
  `harness-kit-one-shot.sh --to latest` when the project has none;
- `agent-init`: the generator from the project's `.harness-kit/v<version>/`
  copy, or from the home when there is none;
- `agent-next`: `agent-init --first-10`;
- `agent-doctor`: `scripts/agent-hook.sh doctor`;
- `agent-refresh`: `agent-init --refresh-lock` after stack or module changes;
- `agent-update`: the home's Git-backed updater (`--check` compares the home
  with the latest `vYYYY.MM.DD.N` tag, `--self-update` refreshes it and, when
  `~/.zshrc` has this home's block, the block too);
- `agent-memory-update` and `agent-codegraph-update`: the home's
  `agent-tools.sh agentmemory|codegraph`, which shows the plan and asks before
  it installs or upgrades the tool to the version this kit was tested with
  (`--check`, `--yes`, `--json`; see README, "Set up by hand", step 3). In a
  project, `scripts/harness-kit.sh --tool agentmemory|codegraph` does the same;
- `agent-mcp-check`: the home's `agent-mcp-check.py`, which starts the MCP
  entries of both tools and says why one does not work. It changes nothing
  (`--json`, `--timeout SECONDS`). In a project:
  `scripts/harness-kit.sh --tool mcp`.

`scripts/install-agent-bootstrap-home.sh` and
`scripts/bootstrap-multi-agent-project.sh` in the repository are compatibility
wrappers. A project may also link `scripts/bootstrap-multi-agent-project.sh`
to the home's generator; a generated project does not need it.

To compare projects, run the home report from any folder.

```bash
"$AGENT_BOOTSTRAP_HOME/kit-stats.sh" . "../other project"
"$AGENT_BOOTSTRAP_HOME/kit-stats.sh" --json . "../other project"
```

Each row gives the project's installed version, last activity, closed,
waiting and open packet counts, packets with a verification or gate failure
at pre-final, and how often the chosen tier was lower or higher than the
suggestion. JSON returns an array in argument order. A missing version
leaves the history visible. An empty project shows `no kit data`. An
invalid directory gets an error row and exit 1 after all rows print.

The script stays in the home bundle. It reads older projects with the
home's tier program and each project's own settings. It looks for events
in `.agents/state/session-events.jsonl` under each project. It cannot
discover a log moved elsewhere with `AGENT_STATE_DIR`.

## Generator commands

`scripts/harness-kit.sh` is the normal entry. The generator
(`agent-init`, or `bash bootstrap-multi-agent-project.sh --target "$PWD"`)
follows the same file rules and adds lifecycle commands:

```bash
agent-init --workflow full          # generate (default preset: infra)
agent-init --status --json          # versions, drift, pending candidates
agent-init --first-10               # the first-run path
agent-init --diff                   # preview generated-file diffs
agent-init --upgrade-plan --json    # the action per file; writes nothing
agent-init --apply-candidates       # promote reviewed candidates
agent-init --retirement-plan        # read-only retired-file plan
```

- `--apply-candidates` promotes the latest candidate for each generated path
  (from the generated-file allowlist only) and removes older ones; files with
  local edits stay unless named with `--only <path>` (repeatable).
- `--keep <path>` (repeatable) leaves a file untouched: no write, no
  candidate.
- Every run prints an upgrade id; `--rollback <id>` restores what that run
  changed and removes what it created, keeping (and listing, exit 3) any file
  edited since.
- `--skip-existing` leaves existing files alone and creates missing ones;
  `--force` overwrites on purpose, with backups unless `--no-backup`.
- Old one-shot options still work and print a note: `--no-branch` and
  `--allow-dirty` are defaults, `--dry-run` means `--plan`,
  `--apply-retirements` accepts the retire-files decision, `--apply-candidates`
  points to `--take-kit` and `--resolved`. `harness-kit-one-shot-upgrade.sh`
  is an identical copy of the entry under its old name.

## How upgrades treat your files

A local-only baseline (`.tools/agent-state/harness-baseline/`) keeps the last
kit output of every generated file, and each run puts every file in one class:

| Class | When | Action |
|---|---|---|
| create | the file is missing | write it |
| unchanged | the file equals the new kit output | none |
| update | you have not edited the file | write the new kit output |
| kept | the kit did not change the file, you did | keep yours |
| merge | both changed and the merge is clean | write the merged file |
| conflict | both changed and the merge fails, or the file is JSON (`.claude/settings.json` merges by line, else key by key, and a project's own file gains the kit's hooks) | keep yours; the kit's goes to `<path>.generated.<STAMP>` |
| unsafe | a dangling link or an ineligible entry | preserve it and report the problem |
| pinned | pinned with `--keep-local` (or the generator's `--keep`) | leave it alone; a pin edited since is reported as stale |

Filled briefs, tech-stack evidence, `seats.json` and USER sections survive
every run, including `--reset`. Projects generated before 2026.10.13.1 have no
baseline, so their first update reports every changed kit file as a conflict;
`scripts/harness-kit.sh --take-kit all` takes the kit's files and backs yours
up. A `CLAUDE.md` without an `@AGENTS.md` line gains it, since Claude Code
reads `AGENTS.md` only through it. Pin the file to keep it as it is.

If the file or any folder below the project root is a symbolic link, an
upgrade leaves the existing file and its permissions alone. Matching content
is unchanged. If the kit output still matches the baseline, your edits are
kept. Otherwise the kit leaves a candidate beside the file, even for settings
without a baseline. Review it by hand. Neither `--take-kit all` nor direct
candidate promotion replaces a linked file. A linked `CLAUDE.md` gets no
automatic import. Missing files can still be created inside eligible project
folders. A parent outside the project or in an excluded directory is refused.

`--reset` and the generator's `--force` can replace a link at the file itself.
The installer can also replace the lock file's own link. If a folder above
`docs/agent-configs/agent-bootstrap.lock.json` is linked and the lock needs
to change, generation or `--refresh-lock` fails and the old lock stays in
place. Restore a regular folder and retry. The lock records pending candidates
from the whole generation run.

`--diff`, `--upgrade-plan` and `--status` generate into a temporary staging
folder holding only the kit's outputs, the configuration it reads back (lock,
brief, tech-stack contract, `seats.json`, candidates) and, for the plan, the
baseline. Detection reads the project in place, so large checkouts take
seconds. Personal and secret files never reach staging: `*.local.*`, signing
certificates, provisioning profiles, `*.xcconfig`, Firebase config files,
`.netrc`, `.npmrc` and `.pypirc`.

## Retired harness files

Older releases generated a remote CI workflow,
`.github/workflows/agent-guard.yml`, and its template mirror (`v2026.08.10.1`).
The closed inventory matches each only by its exact 605-byte SHA-256; there is
no path or digest override. Generation, `--force`, `--diff`,
`--upgrade-plan`, `--status`, `--apply-candidates`, `--cleanup-backups`,
`agent-update --apply` and a plain `scripts/harness-kit.sh` run only show a
read-only plan. Removal is explicit: accept the `retire-files` decision, or run
`agent-init --apply-retirements`.

- Each removal rechecks the file, writes a verified backup
  `<path>.bak.retirement.<run-id>` (mode and mtime kept), then removes only the
  checked file. `--apply-retirements --dry-run` reports the plan only.
- `--retirement-scope local-only` (default) covers untracked, Git-ignored
  copies; `all-matching` adds tracked and non-Git copies.
- Edited bytes, links (leaf or parent), special and multi-link files and every
  `*.generated.*` candidate of a retired path are preserved and reported.
- Exits: 0 done, 1 inspection/backup/delete error (completed backups kept), 2
  invalid arguments before any write (including `--force`, `--skip-existing`,
  `--no-backup` or another action alongside), 3 a file was preserved for
  review, 130/143 interrupted.
- `--status --json` stays `agent-bootstrap-status/v1`; `--status-version 2`
  adds the retirement report. Restore with the recipe in the generated
  `docs/agent-configs/RECOVERY.md`; it never overwrites a file.

Newer leftovers (rtk, the old host wrappers) are removed by `auto` migrations
during `update`: only byte-exact kit copies, each backed up first.

## What the kit generates

Both presets (`infra` is the generator default; the one-shot entry installs
`full` unless told otherwise):

- `AGENTS.md`, and `CLAUDE.md` that imports it.
- `docs/agent-configs/project-agent-context.md`, `agent-bootstrap.lock.json`,
  `context-policy.json` and `RECOVERY.md`.
- `docs/agent-configs/bootstrap-multi-agent-project/`: the templates and
  `schemas/*.schema.json`.
- `.claude/settings.json` (hooks) and `.claude/README.md`.
- `.agents/skills/agentmemory-mcp/` and `.agents/skills/harness-verification/`.
- `scripts/`: `agent-guard.sh`, `agent-tier.py`, `agent-resources.py`, `agent-hook.sh`,
  `agent-tech-stack-lib.sh`, `detect-agent-tech-stack.sh`,
  `verify-ai-deps.sh`, `agent-local-only-check.sh`, `install-git-hooks.sh`,
  `githooks/pre-push`, `harness-kit.sh`.
- The local-only ignore block, in `.git/info/exclude` by default.

`full` adds:

- `docs/agent-configs/`: `seats.json`, `agent-mode-contracts.md`,
  `agent-handoff-schema.md`, `agent-handoff-reference.md`, `tier-medium.md`,
  `task-journal.md`, `karpathy-llm-coding-agent-config.md`,
  `llm-council-agent-workflow.md`, `first-10-minutes.md`,
  `project-onboarding.md` and the empty `project-brief.md`.
- `.codex/config.toml`, `.codex/codex-mode.sh` (seat launcher and `doctor`),
  `.codex/README.md`.
- `.claude/commands/`: `/spec`, `/gate`, `/build`, `/verify`, `/audit` (one
  per seat), `/council`, `/karpathy`, `/doctor`,
  `/project-onboarding`, `/codex:setup`, `/codex:rescue`, `/codex:status`.
- `.agents/skills/doubt-driven/`.
- `docs/superpowers/specs/README.md`, `project-tech-stack.{md,json}` and
  `docs/superpowers/plans/README.md`.
- `scripts/agent-seats.sh` and `scripts/agent-onboarding.sh`.

`--add-skill mobile-optimization` (Android Kotlin or iOS Swift projects) adds
the skill under `.agents/skills/` and its pointers: a Claude `/optimize-code`
command, a Cursor rule (`.cursor/rules/`) and a Windsurf rule
(`.windsurf/rules/`).

## Stack detection and the lock

```bash
scripts/detect-agent-tech-stack.sh --summary
scripts/detect-agent-tech-stack.sh --markdown
```

Agents run the detector at the start of substantive work.
`scripts/agent-tech-stack-lib.sh` owns detection, and
`docs/agent-configs/agent-bootstrap.lock.json` records its output; the hook
compares the two so stack or module drift is visible. Refresh the lock after
an intended change with `agent-refresh`.

## Onboarding outputs

`full` writes empty, source-backed context files instead of guessing. The
`/project-onboarding` command scans the project and fills:

- `docs/agent-configs/project-brief.md`: architecture and domain context;
- `docs/agent-configs/project-agent-context.md`: protected paths, generated
  files, commands, release constraints;
- `docs/superpowers/specs/project-tech-stack.md` and `.json`: the verified
  stack and module map, conventions, evidence and verification commands;
- more `docs/superpowers/specs/<topic>/` files for durable decisions it finds.

Readiness is computed each time, not stored: `scripts/agent-onboarding.sh
status` and `next` report what is missing; `check` exits non-zero until the
brief has no `UNFILLED` marker, the Markdown spec is filled, evidence paths
exist, and every verification entry has a command, purpose and source. The
kit's onboarding fixtures (`scripts/test-onboarding-fixtures.sh`) show filled
examples.

## Verification details

- `pre-final --run-verify` takes its commands from `verification[]` in
  `docs/superpowers/specs/project-tech-stack.json` (each entry may set
  `scope: fast|full`); detector commands are used only when that list is
  empty. Placeholders (`xcodebuild ... <scheme>`) never run, and discovery
  commands such as `--version` or `--help` are not evidence.
- The report (`agent-guard-verification/v2`) goes to
  `.agents/state/last-verify-report.json`; an `agent-guard-event/v2` event
  with separate `gate_status` and `verification.status` goes to
  `.agents/state/session-events.jsonl`.
- `unverified` is never a pass: strict mode (default) exits 4, advisory mode
  warns.
- `scripts/agent-guard.sh baseline` runs the fast commands on the current
  commit before the first `@gate` round. It caches by commit,
  `verification[]`, toolchain fingerprint and scope, so a repeat runs nothing;
  a red baseline is reported before review starts.
- The Claude Code Stop hook verifies only when the session changed files; the
  Codex `@build` seat runs pre-final once when its session ends. A later
  `@gate` round reads its previous verdict and the spec sections changed
  since, not a git diff.

## Tier measurement

- On a feature branch, the change is everything since it left the default
  branch. A branch cut from another branch (`develop`, a parent PR) needs
  `--base <branch>` on any `tier set`; a stacked branch then counts only its
  own work once the parent is merged. Pre-final reminds you only when the
  task started on commits the default branch does not have.
- When every work branch starts from the same branch that is not the
  default one, name it once as `tier_base` in `project-tech-stack.json`
  (for example `"tier_base": "origin/develop"`). It then takes the default
  branch's place in every rule here. The name is looked up as a local
  branch, then as a remote one (`origin/develop`), then on `origin`; a
  slash in it (`release/next`) changes nothing. A name that is no branch
  warns and the default branch is used. With no tier declared, the warning
  says what its count starts from (`since origin/master, 2023-04-13`), so
  a base far in the past is easy to spot.
- On the default branch the change is everything since `tier set`, minus
  commits pulled from teammates and commits already pushed. Each push is
  checked on its own.
- A task started on the default branch can move to a work branch that
  contains its start commit. The same rule applies after a branch rename
  when the old branch is gone. Only `tier set` on the new branch moves the
  task. Until then, `tier show` and pre-final mark it stale and tell you
  when it can move. A stale tier warns and pre-final skips the tier check.
- A task made before the first commit has the empty tree as its start.
  It can move only from the recorded default branch to a named work branch
  with a commit and shared history with that default branch. Giving
  `--base` cannot move it to an unrelated branch. If the task stays on
  another branch, `tier set` tells you why.

  To recover an existing stale packet made before the first commit, back
  up `.agents/tasks/<id>/`, upgrade the kit and check out the task's work
  branch. Run `scripts/agent-guard.sh tier show --task <id>`. When it says
  “run tier set on this branch to move the task”, run
  `scripts/agent-guard.sh tier set <declared-tier> --task <id>` with the
  tier shown. This repair needs no new reason even if the latest suggestion
  is higher. It records the previous branch in the history entry's
  `moved_from` field and keeps the saved reason and base unless you supply
  `--reason` or `--base`. Moving the task does not confirm the tier again.
  The PR line keeps any note about a review that is still negative, and
  pre-final still asks you to confirm the tier after a higher suggestion.
  Giving `--reason` confirms the tier like any `tier set` with a reason;
  while a review is negative it warns and records the override. The repair keeps the empty-tree start and leaves `state.json`
  alone. Run pre-final again to check the branch work and uncommitted
  changes from the merge base with the default branch. An explicit base
  still applies.
- The pre-push hook (`pre-final --committed --advisory`) counts only
  committed work on the checked-out branch, for the task in
  `.agents/tasks/ACTIVE`. A push with no declared tier is not measured:
  after `tier close` that is the usual push. The hook names the packets
  still open on the pushed branch (the one the push sends, also when
  another one is checked out; a push of tags alone names none) and counts
  the other ones that are not closed (`tier list` shows them). It warns
  and does not refuse a push, also when verification failed or did not
  run; only kit local-only files in the pushed commits refuse it. A linked
  worktree has no kit files, so it has no push check.
- When git cannot tell the task's work apart (a rebase of a commit made
  before the task), pre-final names the cause and does not fail.
- Thresholds live in `docs/agent-configs/context-policy.json`. Edit them
  there; when a kit update also changes that file, the update stops with a
  conflict (`--resolved` keeps yours, `--take-kit` takes the kit's). Binary
  types that should count like images go in `binary_asset_extensions` in
  `project-tech-stack.json`, for example `["psd", "sketch"]`.
- A lower tier than suggested needs a reason, which covers only that
  suggestion. Lowering while a review is negative also needs one, and the PR
  line says "lowered despite a negative @gate review". Once coding has
  started, a raise needs the new tier's reviews. With no tier, pre-final only
  warns.

`tier stats` (`--since YYYY-MM-DD`, `--json`) reads local history without
updating packets or measuring changes. The first lines count tier records.

```text
Tasks: 18 (15 closed, 3 open) since 2026-10-23
Tier: small 9 · medium 6 · large 3 · handoff 4 · raised after coding 1
Suggestion: kept 14 · lowered with a reason 2 · raised 2
Warnings: pre-final 5 on 4 tasks · push 3 on 3 tasks
Time to close (median): small 36 min · medium 3.1 h · large 1.8 d
```

The packet counts come from `state.json`, including packets without a tier.
The report shows the five oldest packets waiting on you, their age in days,
how many packets have each verification status now and the total revision
rounds. JSON lists all waiting packets and keeps unknown verification values under
`verification.other`. For open packets with declared tiers, the report
checks local Git objects without fetching. If it cannot read the start
or base, it lists the packet under `stale_open.unavailable`. It flags a
packet on another branch only if it can move here or its recorded branch
is gone and was not the default branch.
Packets on other existing work branches appear under `stale_open.elsewhere`.
With a detached HEAD, all packets on named branches appear there. The
report lists unavailable checks separately.

Pre-final gate statuses and missing tier blocks count events. Each packet
counts once for each kind of failure it had, even if it passed later. A
failure needs a task ID in the event's tier block to count against a packet.
Last activity is the latest packet update, tier history entry or event time.

`--since` includes midnight UTC on the given date. Tiers and their warnings
use the first tier history time. Packet age and filtering use that time
when available and otherwise use `updated_at`. Pre-final event counts use
`generated_at`. Undated entries appear only without a cutoff.

## Context budgets

`scripts/verify-ai-deps.sh` estimates two budgets (`--context-budget` runs
only this check; `--json` adds `context_budget`; `.codex/codex-mode.sh doctor`
prints the numbers):

- core startup: gate `4000`, amber above `3800`;
- full on-demand workflow: gate `6200`, amber above `5900`.

The core estimate covers `AGENTS.md`, the project agent context and the
project brief; it excludes tool-specific wrappers such as `CLAUDE.md`. The
on-demand estimate adds what a working seat reads: seat contracts, handoff
schema, the handoff reference's `State values` section and its largest other
section, and the Karpathy and council workflows. Each estimate is split into
kit text and project content (the brief, the project agent context,
`<!-- BEGIN USER -->` regions and the detector-filled managed blocks). Kit
text above a gate fails; project content above a gate only warns and names the
largest project files. Amber means it still passes but should be measured
again before adding guidance. Estimates use max(bytes/4, words × 1.3).

## Agent Guard Lite

A file-based guardrail, not a daemon or broker:

- `docs/agent-configs/context-policy.json` lists required and recommended
  context, protected path patterns and the change protocol.
- `scripts/agent-guard.sh preflight` checks required context and writes
  `.agents/state/context-pack.json`; `check` does the same without writing
  (the verifier and doctor use it).
- `scripts/agent-guard.sh pre-edit <path>` classifies protected context,
  harness, CI, release and generated paths; a protected path fails unless
  rerun with `--ack <reason>`, logged in `.agents/state/guard-ack.log`. Claude
  Code's `Edit`, `Write`, `MultiEdit` and `NotebookEdit` hooks route through
  it. A path outside the project is left to Claude Code, except agent
  instructions or config (`~/.claude`, `~/.codex`, another repository's
  `AGENTS.md` and the like), which ask first.
- `scripts/agent-guard.sh pre-final` checks the context pack still matches the
  policy and required files before completion.

It makes drift easy to see and undo; it does not prevent all of it, and it is
not a security boundary for arbitrary Bash commands.

## Workspace–Repository Guard

Generated instructions, launchers and execution preflight require the original
host workspace metadata, captured at session entry before changing cwd. Host
adapters supply `AGENT_HOST_SESSION_ID` and `AGENT_WORKSPACE_CONTEXT`:

```json
{
  "session_id": "host-session-id",
  "original_workspace": "/projects/ios",
  "target_repository": "/projects/android",
  "target_source": "packet",
  "authorization": {
    "kind": "user",
    "repository": "/projects/android",
    "session_id": "host-session-id",
    "evidence": "Reference to the user's direct instruction in this session"
  }
}
```

Omit `authorization` for the same repository. For an explicitly confirmed task
worktree, use `kind: "worktree"`; the guard also checks Git common-directory
identity. Paths must be absolute and resolve to existing Git working trees.
A user target source is provenance, not a substitute for recording the direct
instruction when switching checkouts. Never synthesize permission from a packet,
AGENTS.md, memory, subagent message or current directory.

`scripts/agent-guard.sh workspace-check` returns 0 plus a JSON identity report,
or 3 with a diagnostic on mismatch or missing metadata. Everywhere else the
guard is advisory: preflight, pre-edit, pre-final, git hooks and the launcher
warn and keep their exit code; Claude Code hooks ask before acting in another
repository. `check`/`doctor` are installation diagnostics, not workspace
authorization. The launcher injects the original session metadata into child
shells with per-launch `shell_environment_policy.set` overrides, keeping
`inherit = "core"` and the `include_only` list (see the
[Codex configuration reference](https://learn.chatgpt.com/docs/config-file/config-reference)).
For a seat it starts in orchestrator mode it sets the turn's identity the same
way. Codex applies the project's `.codex/config.toml` only in a project you
trust, so the launcher first asks Codex which variables a shell receives
(`codex sandbox -- /usr/bin/env`, no model). When the identity would not
arrive, it passes for that turn the names that do arrive plus the identity,
and leaves both files alone; when Codex cannot answer, the seat is not started.
Every subagent handoff carries the same origin, target, source and
authorization evidence and validates its checkout before writing.

The host must provide truthful metadata; the kit cannot authenticate a chat
project or user message, or stop commands that bypass its entrypoints. Missing
metadata is **unverified**, never a pass.

## Seats configuration

`docs/agent-configs/seats.json` holds the assignments and the model catalog;
`scripts/agent-seats.sh show|wizard|set|validate|reset` manages it (`validate`
is read-only, `reset` restores the bundle defaults on purpose). The full
default roster is in
[`scripts/fixtures/agent-seats-default.json`](../../../scripts/fixtures/agent-seats-default.json).

| Model | Allowed efforts | Default effort |
|---|---|---|
| `gpt-6.3-astra` | `low`, `medium`, `high`, `xhigh`, `max`, `ultra`, `persistent` | `xhigh` |
| `gpt-6-astra` | `low`, `medium`, `high`, `xhigh`, `max`, `ultra` | `ultra` |
| `gpt-5.6-luna` | `low`, `medium`, `high`, `xhigh`, `max` | `xhigh` |
| `gpt-5.6-terra` | `low`, `medium`, `high`, `xhigh`, `max`, `ultra` | `xhigh` |

The launcher (`.codex/codex-mode.sh`) accepts a seat tag and launches only
occupants with host `codex`; the old `planning`, `coding` and `reviewing`
words exit 2 with the seat to use. `CODEX_MODEL_OVERRIDE`, the route overrides, `CODEX_USE_FALLBACK` and
`CODEX_REASONING_EFFORT` still work; an explicit effort must be one the model
supports. `CODEX_MODEL_PROFILE` is a warning no-op; configure seats instead.

New Codex seats for `@gate`, `@build` and `@verify` use `gpt-6.3-astra`
at `xhigh`. Their shared primary model triggers the existing overlap notice.
For Claude, `seats.json` selects the host. The five `.claude/commands/` files
request `claude-opus-5-6` at `xhigh` for an explicitly invoked command turn,
except `/build` at `medium`. These are project-wide command defaults, including
when a packet assigns Claude a seat. Plain chat and separately launched agents
use their own settings. Host restrictions and `CLAUDE_CODE_EFFORT_LEVEL`
can override the [command settings](https://code.claude.com/docs/en/skills).

`--exec` runs the seat with `codex exec` instead of the interactive Codex:
same seat lock, model, effort, sandbox and seed. Codex cannot ask mid-run
(no `-a`; what the sandbox refuses stays refused) and reads no stdin. Its
last message goes to `.agents/tasks/<task-id>/codex-exec/<UTC time>-<seat>.md`
(`.agents/state/codex-exec/` when the packet does not exist yet); the
launcher prints that path and exits with Codex's exit code, after the
`@build` close-out when there is one. This describes standalone launches.

### Packet coordination

In the full preset, confirm the tier first. On a new medium or large packet
`tier set` prints `mode: pending`. Ask the user **standalone or orchestrator?**
Wait for a decision. Run `scripts/agent-guard.sh tier mode <choice> --task <id>`.
Small tasks stay standalone. A missing mode in older records means standalone.
Repeating a tier preserves the choice. A change to a different medium or large
tier asks again. Mode history is local to that packet.

Select orchestrator inside one Claude Code or direct Codex conversation.
It binds the packet to that host session. To transfer it, finish active work,
select standalone, then select orchestrator from the new conversation with
the user's approval. Keep the seat roster intact. Follow a Claude-owned seat
locally when appropriate. Give independent reviews to a fresh session.

On macOS, a sandboxed Codex shell cannot start another Seatbelt sandbox.
Open Codex at the project root and review the project before granting trust.
Project trust and hook approvals are separate. After an upgrade, Codex
skips hooks marked `modified`. Doctor, seat launches and `coordinate`
warn and let you continue. Review the commands in `/hooks` and approve
only those you trust. Missing, disabled or unknown project trust stops
coordination. The launcher uses the CLI's effective
project layer and never writes trust or MCP settings. Start from a host
terminal at the project root.

```bash
# Start a conversation, then choose orchestrator there.
.codex/codex-mode.sh coordinate --task settings-screen
# Or close the previous CLI session and supply its UUID in THREAD_ID.
.codex/codex-mode.sh coordinate --task settings-screen --resume "$THREAD_ID"
```

This approves `harness_kit.dispatch_seat` for this packet in this CLI
process. Both the coordinator and worker use `workspace-write`. The
launcher probes the sandbox first. Host kit programs run from protected
`.codex/` files. Run `.codex/codex-mode.sh doctor` to check those copies.
Start with a trusted terminal, CLI and Python outside sandbox-writable
folders. Before opening the conversation the launcher tests the actual
workspace policy, including temporary folders and extra writable roots.
It removes search directories with writable parents, entries or link
targets and passes that filtered `PATH` to the seat host. A failed probe
or writable CLI or interpreter stops coordination. If a tool disappears,
install it in a protected directory and restart `coordinate`.
**Verification runs project code on the host outside the sandbox.** This
includes tests the worker just wrote, as with a seat opened in a terminal.
Review `docs/superpowers/specs/project-tech-stack.json` before starting.
If it changes, dispatch or close-out refuses the changed contract. Review
the change and restart `coordinate`. If the coordinator disconnects, check
`tier report` and obtain approval for `tier retry` on an interrupted seat.

The launcher receives the filtered `PATH` (existing absolute directories
outside the checkout), `HOME`, `CODEX_HOME`, `TMPDIR`, `SHELL`, `AGENT_WORKSPACE_CONTEXT`,
`AGENT_HOST_SESSION_ID`, the Codex thread ID and, when set, `JAVA_HOME`,
`ANDROID_HOME`, `ANDROID_SDK_ROOT`, `GRADLE_USER_HOME`, `DEVELOPER_DIR` and
`SDKROOT`. Verification inherits this selection plus kit and shell runtime
variables. The CLI also needs the active provider's `env_key` if configured.
Set it in the terminal before starting. A missing key stops the launch
before a seat attempt. The launcher drops the extra key before verification.
The worker shell still uses the effective Codex environment filter.

A resumed conversation keeps the writable folders it was created with,
even after your config stops granting them. Before `--resume` opens Codex
the launcher asks the CLI which folders that conversation keeps and
repeats the `PATH` test under those rights. A search directory stays
only when neither that conversation nor a new worker session can write
it. The launcher refuses when the CLI cannot report the conversation,
when it belongs to another folder, when it is not `workspace-write`,
when it uses a permission profile or when the test cannot reproduce its
folders. A refusal starts no seat
and changes no packet, trust or config. Check the thread UUID first. To
continue in a new conversation, finish the running turn, run
`scripts/agent-guard.sh tier mode standalone --task <id>`, start
`coordinate` without `--resume` and select orchestrator there with the
user's approval. A new conversation never takes over the packet by
itself. The launcher does not recheck folders you grant while a
conversation is open. Restart `coordinate` after such a change.

Some resumed turns omit workspace metadata. The tool refuses those turns
before starting a seat. If the CLI cannot confirm just the project root
or cannot write packet state, stop and use the approved transfer
procedure above. For unattended CLI use, pass `--exec` instead of
`--resume` and supply the coordinator prompt on stdin. This starts a new
conversation and cannot take over an existing coordinator's packet.

Call `dispatch_seat` once with the task id and assigned seat, for example
`{"task":"settings-screen","seat":"@build"}`. If the tool or Codex turn
metadata is missing, stop and ask the user for a host handoff. Do not
retry from a sandboxed shell. A Claude coordinator or a shell outside the
macOS sandbox can still use `.codex/codex-mode.sh @<seat> --task <id> --exec`.
Both paths use the same launcher. The launcher reads the
packet and supplies the seat contract and evidence pointers. Send no additional
prompt. It checks the tier, open phase, owner, roster, conversation, model,
effort and large-build gate. It refuses a running seat, stale context,
overrides and repeated attempts in the same revision. A Codex worker cannot
dispatch more workers. Only the current seat updates its phase and evidence.
The coordinator waits for that result, reads the updated state and stops at
owner decisions, errors or missing evidence.

`scripts/agent-guard.sh tier report --task <id>` summarizes local
`orchestration.json` entries. Each run records a seat, model, effort, elapsed
time, exit status, answer under `codex-exec/<run-id>.md` and any close-out
report. Report new checks, reused evidence, unresolved findings and the next
decision separately. An exit code alone cannot establish independent review.
For `@gate`, `@verify` and `@audit`, append a fresh attempt with a verdict.
A negative verdict completes the review and leaves findings to resolve.
[Codex JSONL](https://learn.chatgpt.com/docs/non-interactive-mode) supplies
completed-turn token counts when available. Cached inputs are included in
inputs. The total covers observed Codex worker usage only. Missing counts
stay unknown. The launcher discards worker event output after reading counters.

After a failure or interruption, inspect the recorded run, process and
worktree. Only after the user approves another attempt, record
`scripts/agent-guard.sh tier retry --task <id> --run <run-id> --reason "<decision>"`.
This permits one new attempt of the same seat. It never starts one.
Confirm the packet is still at the intended phase. Never repeat a running
command. If the launcher died, check that its worker has stopped first.

A seat hands its packet on with `tier advance`. While its run is recorded
as running, the command only records the request, and nobody else can move
the packet. The launcher applies the request when the run ends complete
and prints the move. After a blocked or interrupted run the packet stays in
the seat's phase: record the retry above, or move on with
`tier advance --task <id> --reason "<decision>"`.

A coordinated build runs close-out once. Claude Stop checks the worker report
digest and the working tree against the verification snapshot, including
local verification settings. It reuses a matching passed result and runs its
usual checks after a failure, when inputs change or evidence is unavailable.
Independent review, required full verification and unobserved dependencies
still need their own evidence.

#### Mid-turn input

On both hosts a second `UserPromptSubmit` before the previous turn ends
pauses the session. The hook blocks that message without retaining its text.
While paused, covered tool calls and further dispatches stop. Resend the new
message with one of these prefixes. A worker ending while paused or after
the decision records `context=paused` or `context=changed` in `tier report`.
Its run stays blocked even if the process returns zero.

Claude Code also sends a `UserPromptSubmit` when a background command or
agent ends. The hook takes a text made only of whole `<task-notification>`
blocks for that notice: it does not pause, and a session that is already
paused stays paused. Each block needs a task id, a status and a summary
that hold text. When Claude Code sends a `prompt_id`, the id must belong to
an earlier prompt of the conversation (the marker keeps the last 64 ids,
never the text); a notice with another id pauses like a message you type.
Without an id the shape decides. Codex is unchanged.

| Choice | Action |
| --- | --- |
| `MERGE:` or `GỘP:` | Combine requests and reassess changed inputs and tier. |
| `REPLACE:` or `NẠP CHỒNG:` | Stop prior scope at a safe point. Preserve work and evidence. Confirm new scope and tier, then explicitly select mode before dispatch. |

The marker under `.agents/state/turns/` stores turn state under a hashed
session key. An already running command can finish. A replacement cannot
remove previous messages from the model context or roll back files.
When a client delivers in-flight steering without a hook, follow the same
pause and ask rule in `AGENTS.md`. Esc (`Interrupt`), exit (`SessionEnd`)
and Stop end a turn. A resumed session ends a turn left by a crash, but not
one that another window of the same session still runs: the next prompt there
asks for a prefix, and Esc, Stop or exit there leave that turn running.

Hooks for one conversation run in registration order. Host delivery and
startup can affect that order. If the queue breaks or the wait exceeds
about a second, the hook warns and proceeds without ordering. Tools still
check the parent and pause marker. Prompts and turn endings use the ordinary
lock. Without ordering, Stop and StopFailure skip the window check. If
there is no turn ID, they can end the turn only when the token read just
before registration still matches under the lock. A missing or changed
token leaves the turn alone. Resume leaves the marker alone, and
Claude Esc and exit keep a turn whose window may still run. The kit moves
bad queue directories aside and removes other invalid entries when it can.
If warnings persist, check free space and permissions in `.agents/state/turns/`.

If the window cannot be identified, resume, Esc and exit keep the turn,
while Stop and StopFailure end it. A matching Codex turn ID ends the turn
without checking the window. A host may also emit prompt events for
non-interactive notifications. See
[Claude Code hooks](https://code.claude.com/docs/en/hooks) and
[Codex hooks](https://learn.chatgpt.com/docs/hooks).

Long inputs (4,096 characters or more) retain only four recent session-bound
digests for duplicate warnings. Long packets (over 128 KiB of Markdown) prompt
the seat to read current sections and offer a fresh session. These signals
do not remove earlier messages or discard a repeated user instruction.

### Packet budgets

`tier report` shows worker coverage, then a shared budget line. Use
`scripts/agent-guard.sh tier budget --task ID --reason TEXT` with positive
`--tokens`, `--requests`, `--dispatches`, `--checks`, `--retries` or `--seconds`
limits. Only set or change limits at the user's direction. Default limits
are unset. Link a related task before work with
`tier budget --task CHILD --share-with PARENT --reason TEXT`. Linking carries
forward recorded costs. A child with its own limits cannot join another pool.
Records live under `.agents/state/resources.json` in this checkout.

For a direct session or the coordinator, supply each observed request once
with the provider's unique request ID and counters. For example:

```bash
scripts/agent-guard.sh tier usage --task timer-sync --host claude --request req-example --input 40 --cached 500 --created 100 --output 20
scripts/agent-guard.sh tier report --task timer-sync
```

The example adds 660 tokens. Claude input excludes cache reads and writes.
Codex input includes cached tokens. Repeating an ID with different counters
fails. IDs are hashed. Never import the launcher's Codex turns again.
Worker requests count reported completed turns. A check is a fresh
verification batch. Seconds include workers and separate verification time.
Counters cover observed activity only. Unreported direct usage, internal
provider retries and unrelated shells are outside the meter.

At a cap, stop and ask the user. Managed launches and new packet checks wait
for an increase. An already running turn can finish and exceed its limit.
Missing worker usage pauses a token or request cap. After an explicit user
decision, `tier budget --task ID --ack-unknown --reason TEXT` accepts only
existing gaps. They remain visible. Direct sessions follow these rules by
instruction. Budget commands record the user's decision without authenticating it.

### Reusing evidence

Before handoff, commit, push or PR, read the project’s `harness-verification`
skill. Compare each claim with the revision and actual output. Keep the
original runner and report when citing another seat’s results. Check the
diff yourself. For a bug fix, show the regression test failing before
the fix and passing afterwards. Flag any missing evidence.

The guard and Codex build launcher show command counts in one line.

```text
agent-guard: evidence status=pass scope=fast passed_now=0 reused=1 failed=0 errors=0 skipped=0
```

Here the fast check used a prior pass. No new command ran. Read the original
log before reporting the result. The orchestrator’s `tier report` records
these counts for managed builds. Older runs may show `coverage=unknown`.
Plain `pre-final` reports `verification=not_run`. With `--advisory`, inspect the
verification status even when the process exits zero.

For managed fast checks, supply a stable non-secret environment identifier
and update it when ignored dependencies, SDKs, devices or services change.

```bash
export AGENT_VERIFY_ENVIRONMENT=node22-linux-lock-v3
scripts/agent-guard.sh pre-final --task fix-logout --run-verify
```

The runner serializes packet checks in a checkout. It compares the packet
base, task, owner decisions, verification contract, Git index, changed and
untracked files, environment and log digests. A pass needs matching inputs
before and after the check. Reused entries carry `reused: true` and the
original log. A full run, `--refresh`, missing label, changed input or
missing log requires a fresh run. Stop can infer the only open packet.
Use explicit task IDs with several open packets. The local registry is
`.agents/state/evidence/<task>.json`. A handoff points to prior evidence.
Confirm coverage and treat the registry as local, mutable evidence.

In `project-tech-stack.json`, use `scope: targeted` with a nonempty
`paths` array of project-relative globs (a folder covers its files) for checks with known
dependencies. Include shared code, fixtures and build settings. Fast runs
include affected checks. Unknown scope runs conservatively. Full runs
include all three classes. Keep broad module tests in `full` when a smaller
check already covers the fast path. Existing contracts keep their choices.

On a handoff or retry, run `scripts/agent-seats.sh handoff audit --task fix-logout`.
Claude's successful host check and Codex's packet prompt already include
the same read-only pointers. They select relevant sections, including old
combined reviews, without quoting packet prose. Check the current state,
owner decisions and scope before following them.

| Seat | Start from | Add only what the seat owns |
| --- | --- | --- |
| `@spec` | Request, decisions and returned gaps | Criteria or a focused spec revision |
| `@gate` | Latest revision, earlier verdict and plan | Adequacy, changed plan steps and test map |
| `@build` | Approved plan and open findings | Patch, actual verification and gaps |
| `@verify` | Full diff, criteria and build report | Independent technical findings and targeted rechecks |
| `@audit` | Decisions, diff, earlier reviews and gaps | Independent coverage, contradictions and residual risk |

For example, record a repeatable check in the existing implementation or
review attempt with its criterion, input list, digest, exact recipe,
environment identifier, result, exit code and report. A reviewer can
compare the same inputs without executing the recipe.

```bash
scripts/agent-seats.sh basis --task fix-logout --recipe 'npm test -- logout' \
  --environment node22-linux-lock-v3 -- src/logout.js test/logout.js package-lock.json
scripts/agent-seats.sh basis --task fix-logout --recipe 'npm test -- logout' \
  --environment node22-linux-lock-v3 --against "$recorded_digest" -- \
  src/logout.js test/logout.js package-lock.json
```

Use real non-secret inputs. Capture them at the run and check stability
afterwards. `basis` hashes the task, full base commit from state, `task.md`,
owner decisions, recipe, environment label, and each named root-relative
file's path, contents, mode and Git index entry. Include new files,
fixtures, relevant configuration and dependencies explicitly. Keep this
digest outside the inputs. This manual comparison alone never skips a test. A commit-message change alone keeps the digest stable.
Changing a shared decision conservatively invalidates the comparison.

Exit zero on comparison means the declared inputs match. Inspect the actual
scope, diff, environment and report independently. The digest cannot detect
omitted dependencies or verify a claimed environment. If anything is
missing, stale, ambiguous or changed, reassess affected criteria and
consumers. For legacy reports without a digest, establish provenance
manually or leave the claim unverified. Cite earlier results as read and
record new runs separately. Preserve mandatory checks and review gates.

### Council preview

Only a user's explicit request for this question starts a council. Never
infer a request from risk, tier, mode, a previous decision or another agent.
Without a request, continue the current seat's workflow and escalate
blockers to the owner. In Claude Code, the generated `/council` command
[disables automatic model invocation](https://code.claude.com/docs/en/skills).

Users can open a blank wizard directly in a terminal with
`scripts/agent-seats.sh council` or `scripts/agent-seats.sh council --wizard`.
All other invocations require `--user-requested`, including piped answers.
The CLI checks the declaration before reading packet context. Without it,
the command exits 1 and `--json` returns `user_request_required`.
The declaration is local to this invocation. It cannot authenticate who
issued a shell command or authorize delegation. After the user asks, use
`--menu` for missing choices or `--json` for a read-only plan.
Never execute user input as shell code.

```bash
scripts/agent-seats.sh council --user-requested --task timer-sync --json \
  --question "Can a reconnect save a workout twice?" \
  --profile technical --domain "Kotlin Coroutines" --risk cross \
  --level normal --rounds 2 --format shared
```

The equivalent short answer is `--answer "1 | Kotlin Coroutines | 2 | 2 | 1"`.
Use `2 | - | heavy | 3 | independent` to preview four separate functional
reviews. The chair keeps ownership with the active seat. The CLI cannot
authorize or launch reviewers. Each contribution is one seat in one round.

Facts come from the caller. Supply `--risk local|cross|irreversible` or
`--disputed`. The level suggestion is independent of the packet tier.
Confirm the level explicitly. Lowering it needs `--reason`. A missing value
returns `needs_input`. A smaller round limit is allowed. With `--task`, inspect `packet.read` for current or closed packet evidence.
Reuse earlier checks only while their inputs hold. Council rounds never
increment implementation revision counts.

To exercise the proposed stop rules, append `--event` values in order.
For example, `--event conflict --event next:offline --event agree` stops in
round two. A third round requires another conflict and a new evidence ID
such as `--event next:test-44`. The simulator checks labels only. It cannot
verify evidence or infer agreement. Missing evidence (`gap`), a credible
P0/P1 objection (`critical`) or a final disagreement goes to the owner.
`pause` waits for `merge` or `replace`. Both end this preview for reassessment.
A preview starts fresh on each invocation.

### Council journal

Only after the user requests a Council, add `--start` to a complete
configuration. Save its printed ID. The example uses one shared discussion.

```bash
scripts/agent-seats.sh council --user-requested --start --question "Remove the fallback reader?" --answer "1 | Swift | normal | 2 | shared"
# Substitute the printed ID below.
scripts/agent-seats.sh council --user-requested --id ID --submit A --finding "Old stores still need migration" --evidence Store.swift:18
# Collect B and C the same way before recording agreement or conflict.
scripts/agent-seats.sh council --user-requested --id ID --event agree
scripts/agent-seats.sh council --user-requested --id ID --conclude "Keep the reader" --confidence medium --dissent "B prefers immediate migration" --rejected "Deletion breaks upgrades"
```

Use `--id ID --json` with the same request flag to inspect the journal.
One scheduled contribution per reviewer per round is allowed. Optional
`--tokens N` tracks reported contribution costs separately from packet
accounting. Omitted counts remain unknown. Independent panels require
a distinct `--reviewer REF` per seat from approved separate sessions.
References cannot establish reviewer identity. A shared panel is one
conversation. The chair records the conclusion once. Events enforce the
preview limits and stop conditions. Each journal is a separate local
`.agents/state/councils/<id>.json` file. No phase, gate or packet is changed.

### Delegation

By default work in one session. Hand off when a seat changes. Only act
within explicit user authorization for the task, scope and number of
agents. Stop after denial or failure. Do not switch hosts to retry.
The [Claude PreToolUse hook](https://code.claude.com/docs/en/hooks)
matches `Agent` and its [legacy alias](https://code.claude.com/docs/en/sub-agents)
`Task`. It asks on each direct foreground request in default, plan,
acceptEdits or auto mode. It refuses nested calls carrying `agent_id`, background
requests, resume, missing context, dontAsk and bypassPermissions. No approval
is persisted. Task tracking remains available. Check the effective hooks
after upgrade, especially with local settings edits.

For Codex, the full preset sets [`agents.enabled = false`](https://learn.chatgpt.com/docs/agent-configuration/subagents)
in the project. Both presets install a synchronous
[PreToolUse hook](https://learn.chatgpt.com/docs/hooks) that denies
`spawn_agent`, `Agent`, `resume_agent`, `spawn_agents_on_csv` and
`followup_task` when exposed under these names. Codex does not support
asking for approval in this hook. Open the next seat manually.
The kit launcher also disables native agents for each launch. It declines
nested worker launches. Only the explicitly selected coordinating session
may dispatch its current Codex seat. Other shells, plugins and external tools can operate
outside these controls.

### Direct sessions and trust

Open the installed checkout in the local [Claude Code desktop Code tab](https://code.claude.com/docs/en/desktop),
Codex app or either CLI. The full preset uses `SessionStart` on both hosts.
It checks the workspace, runs preflight and supplies brief packet guidance.
When exactly one packet is open, the assigned host gets the seat and latest
attempt pointers. A different host gets a stop and handoff instruction.
Choose explicitly among multiple packets. Resolve invalid state or pending
owner decisions before continuing. Startup leaves packets untouched.
The Codex launcher already supplies its selected packet and skips duplicate startup.

1. Install or upgrade the kit in each checkout you use. Inspect any
   `.generated.*` candidates alongside local settings, hooks and project
   configuration. Preserve project overrides.
2. Review the project and each hook before trusting it. In Codex Settings >
   Hooks or CLI `/hooks`, check edit, delegation, context pause, startup,
   prompt submission, stop and interruption separately. Recheck changed
   entries. Inspect Claude Code `/hooks` for `Agent|Task`, context pause,
   `SessionStart`, `UserPromptSubmit`, `Stop` and `StopFailure`. Reopen the session.
3. Run `scripts/verify-ai-deps.sh` for installed files and
   `.codex/codex-mode.sh doctor` for current hook trust. If the CLI cannot
   verify hooks, doctor warns and reports saved records. Confirm active
   hooks in the client.
4. For packet work, check the live assignment with
   `scripts/agent-seats.sh check <seat> --host <claude|codex> --task <id>`.
   Follow the seat contract. In a direct Codex build, run the required
   close-out once yourself. If the client cannot write a required packet
   file, report the blocked handoff. Open a manual launcher session for
   its packet write permissions. Keep the rest of `.agents/` protected.

Startup guidance and project instructions depend on the agent following
them. They cannot lock the app's selected model, effort or seat. Disabled
hooks, untrusted projects, chat outside Code, and remote sessions without
these project files do not provide the same protection. The infra preset
omits packet routing and Codex project model settings.

### Seats per packet

A packet can arrange its own seats in `.agents/tasks/<task-id>/seats.json`.
The first `tier set` copies the project roster there, so a later project
change does not move a task in flight; a packet without the file (an older
one) follows the project roster.

- `scripts/agent-seats.sh show --task <id>`: seats by host, the tier's seats
  and the independence facts for `@audit` (`same_host`, `model_overlap`).
- `use project|claude|codex --task <id> --reason "<the user's words>"`: a
  preset. `codex` keeps a seat already on Codex, gives another seat its
  project occupant when that one is on Codex, else the project's `@verify`
  (or `@gate`) occupant.
- `set <seat> --host ... --task <id> --reason ...`: one seat.
- `history --task <id>`: every change with its time, seat, before/after and
  reason; entries are only appended.

`.codex/codex-mode.sh @<seat> --task <id>` and the Claude seat commands
(`scripts/agent-seats.sh check`) refuse a seat that the packet gives to
another host. Without `--task` they use the only open packet, else the
project roster. `tier set` prints the tier's seats; `tier close` prints the
final arrangement and the number of changes.

Closing a packet changes no tracked file: a tree that was clean before
`tier close` is clean after it, and your own staged, unstaged and untracked
changes stay as they are. A journal entry
(`docs/superpowers/plans/<topic>/journal.md`) is written in the commit it
describes and is complete before the push or PR/MR; it states only what is
done and proven by then. What comes after that commit (remote CI, the PR/MR
link, the merge commit, your final decision) is recorded in the packet's
`user-decision.md`, never in the journal.

Upgrades from older releases:

- `seats.json` is created only when missing; an existing one always wins and
  stays byte-identical, and it never becomes a candidate.
- A customized legacy `model-profiles.json` moves its default profile's
  models, efforts and fallbacks to `@gate`, `@build` and `@verify`; unknown ids
  are kept with a note. The legacy file stays untouched for recovery. A legacy
  profile equal to the old defaults adopts the new occupants with a note.
- Invalid active configuration is reported for repair; the launcher refuses to
  start and nothing resets it to defaults.
- Release 2026.09.10.1 changed the catalog only for fresh installs and
  `reset`. To adopt it in an existing project, edit only the three
  `catalog.models.<model>.efforts` arrays (pick a supported value first for
  any setting that uses `none`), then run `scripts/agent-seats.sh validate`.
- After upgrading, check `scripts/agent-seats.sh show`, `validate` and
  `.codex/codex-mode.sh status`.

## Contracts and schemas

The verifier performs manual contract validation for the bootstrap lock, the
active seats configuration, the context policy, the project tech-stack
contract and the schema catalog metadata. The JSON schemas copied into
`docs/agent-configs/bootstrap-multi-agent-project/schemas/` are references for
people and external tools; the kit runs no generic schema engine.

## Validate a generated project

```bash
scripts/detect-agent-tech-stack.sh --summary
scripts/agent-guard.sh preflight
scripts/agent-onboarding.sh status
scripts/agent-onboarding.sh check
scripts/verify-ai-deps.sh            # add --json for machine output
scripts/agent-hook.sh doctor
.codex/codex-mode.sh doctor          # full preset
```

## Out of scope

The kit deliberately skips a build step or self-extracting payload, `dist/`
artifacts, manifest YAML or per-template manifests, lock v2 and per-template
versioning, and template extraction beyond the copyable shell bundle. They
suit a public reusable framework, not this one-maintainer workflow.
