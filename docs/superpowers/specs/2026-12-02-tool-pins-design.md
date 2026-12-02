# Tool pins: install and upgrade agentmemory and CodeGraph with the kit

Date: 2026-12-02. Branch: `feature/next-release` (released in the same
commit as the rest of the branch). Owner decisions: ask before acting; install,
pin and wire MCP; configurable start command; pins agentmemory `0.9.34` and
CodeGraph `1.6.7`; a separate script; README setup in two tracks (by hand, by
an agent) for the whole setup.

## Goal

- A new install gets the pinned versions of agentmemory and CodeGraph.
- A user of an older kit is offered the upgrade when the kit updates.
- Two commands upgrade either tool on demand, through the same code.
- Each kit release names the versions it was tested with; nothing installs a
  version the kit did not test, and nothing downgrades.

## Pins

`agent-bootstrap/verify-ai-deps.sh` stays the single source:

```bash
AGENTMEMORY_TESTED="0.9.34"
CODEGRAPH_TESTED="1.6.7"
```

`verify-ai-deps.sh --codegraph` prints one line when the installed CodeGraph
is older than `CODEGRAPH_TESTED` or unreadable, like `--agentmemory` today
(reads `package.json`, never runs the tool, never changes an exit status).
The Codex doctor and the one-shot report relay both lines. `release.sh` never
moves a pin.

## `agent-bootstrap/agent-tools.sh` (new)

Kit-home and release-copy script; never emitted into projects. MANIFEST row,
home export (`copy_file`), shellcheck, its own test.

```
agent-tools.sh agentmemory|codegraph [--check | --yes | --offer] [--json]
               [--migrate-graph] [--no-backup] [--prefix DIR] [--project DIR]...
```

| Mode | Behaviour |
|---|---|
| default | print status and plan; with a TTY ask `[y/N]`, then apply; without a TTY act like `--check` |
| `--check` | status and plan only, never asks, never changes anything |
| `--yes` | apply without asking (the agent track uses it only after the user agreed) |
| `--offer` | silent when the installed version is at or above the pin; with a TTY one `[y/N]` question, then apply; without a TTY one note line with the command; always exits 0 |

- `--json` (with `--check`, default or `--yes`) prints one JSON object
  instead of text: `schema` (`agent-tools-v1`), `tool`, `installed` (null when
  missing), `pin`, `action` (`none`, `install`, `upgrade`, `newer-than-pin`),
  `needs_consent` (list of `stop-server`, `stop-processes`, `migrate-graph`),
  `result` (`checked`, `done`, `done-with-warnings`, `failed`), `warnings`,
  `log`. Documented in README and `--help`; no schema file.
- Exit codes: 0 nothing to do or done; 3 work pending (`--check`, or default
  without a TTY) or done with warnings; 1 refused or failed; 2 usage error.
- Install detection: the command on `PATH`, `realpath`, walk up to the
  package's `package.json` (as `verify-ai-deps.sh`). A wrapper script (no
  `package.json` above it) is searched for absolute `.../bin` directories
  holding the package. The npm prefix is the directory that holds
  `lib/node_modules/<package>`; npm runs as `<prefix>/bin/npm` with
  `<prefix>/bin` first on `PATH`, so the owning node is used. More than one
  distinct install: stop (exit 1), list them, ask for `--prefix DIR`.
  Missing tool: npm and node from `PATH`; node 20 or newer required.
- Newer than the pin: report `newer-than-pin`, change nothing (no downgrade).
- Log: `$AGENT_BOOTSTRAP_HOME/logs/agent-tools-<tool>-<stamp>.log` when that
  home exists, else `${XDG_STATE_HOME:-~/.local/state}/harness-kit/logs/`
  (falls back to `$TMPDIR`), mode 600. Command output goes there; the console
  gets short lines. At the end the log is redacted: the bearer value and
  `*SECRET*`/`*TOKEN*`/`*PASSWORD*`/`*API_KEY*` assignments become `***`. A
  started server writes to its own `-server.log`, never the run log.
- `--check` makes no internet call; it probes only local state (the
  agentmemory URL, `ps`, files).

### agentmemory flow

1. Status: version; server up when `AGENTMEMORY_URL` (default
   `http://localhost:3111`) answers HTTP; data dir from
   `AGENTMEMORY_DATA_DIR`, else the running `iii compose ... --file
   <dir>/compose/worker-compose.yaml` for the URL's port, else the one of
   `~/data`, the platform default (`~/Library/Application Support/agentmemory`,
   `${XDG_DATA_HOME:-~/.local/share}/agentmemory`) holding `state_store.db`
   (two such: unknown, set `AGENTMEMORY_DATA_DIR`);
   record counts (memories, lessons, actions) through REST with the bearer
   from `AGENTMEMORY_SECRET` or `~/.agentmemory/secret`, best effort: the
   reported `total`, else every page through `nextCursor`; an unpaged list
   that fills the limit is no count;
   connected hosts (Claude Code: `~/.claude/settings.json` hook commands name
   agentmemory; Codex: `~/.codex/hooks.json` or `config.toml` does).
2. Ask (default mode). Consent covers stopping the server.
3. `agentmemory stop --port <URL port>` when the URL answers or a process
   still names the data dir (a hung server); wait until the URL stops
   answering and no process names the data dir (30 s each; an unreadable
   process list never counts as stopped), else start the old server again and
   fail with the manual command. An unknown data dir without `--no-backup`
   refuses before the stop.
4. Back up the data dir to `~/.agentmemory/backups/<stamp>-<old>/` (mode 700,
   `cp -c` clone on APFS, else `cp -R`; `~/agentmemory-backups/` when the data
   dir contains the backups dir); `state_store.db` must compare equal (a file
   byte for byte, a directory of per-key files with `diff -rq`). Data
   dir unknown: ask for it (TTY), else fail; `--no-backup` skips with a
   warning. Any failure after the stop starts the old server again.
5. `npm install -g @agentmemory/agentmemory@<pin>`; verify the version from
   `package.json`.
6. Reconnect hooks only for hosts already connected:
   `agentmemory connect claude-code --with-hooks`,
   `agentmemory connect codex --with-hooks` (note: open Codex once and trust
   the hooks).
7. Start: `AGENTMEMORY_START_CMD` when set (run through `bash -c`), else
   `agentmemory` detached with output in the log; wait up to 180 s for the
   URL to answer.
8. Compare counts with step 1; a lower count is a warning (exit 3).
9. Graph migration (`agentmemory graph-index migrate --allow-legacy-scan`,
   one way, about 20 minutes on a 1 GB store): a separate `[y/N]` in default
   mode; `--yes` alone skips it with a note; `--migrate-graph` runs it.
- New install: `npm install -g`, `agentmemory init`, start, connect the hosts
  whose CLI is present.
- Rollback line printed on failure: stop, `npm install -g
  @agentmemory/agentmemory@<old>`, restore the backup, start.

### CodeGraph flow

1. Status: version; MCP entries (`claude mcp get codegraph`,
   `codex mcp get codegraph`, exit status only); processes of this install
   (`ps -ww`: the executable lives under the install's `bin/codegraph` or
   package dir, or it is `node` running a script there; a mere mention, such
   as an editor with a package file open, does not count);
   index of each `--project DIR` (or the current Git root) that has
   `.codegraph/`.
2. Ask (default mode). Consent covers stopping running processes, which ends
   CodeGraph in open sessions, the caller's own included, until they restart.
3. Stop this install's processes: SIGTERM, then SIGKILL after 5 s only for
   pids that still match.
4. `npm install -g @colbymchenry/codegraph@<pin>`; verify. Never
   `codegraph upgrade` or `codegraph install`.
5. `codegraph telemetry off`.
6. MCP per host whose CLI is present: no entry, add it
   (`claude mcp add --scope user codegraph -e DO_NOT_TRACK=1 -e
   CODEGRAPH_MCP_TOOLS=explore,search,node,callers,callees,impact,status,files
   -e CODEGRAPH_EXPLORE_MAX_CHARS=8000 -- codegraph serve --mcp`;
   `codex mcp add codegraph --env ... -- codegraph serve --mcp`). An entry
   exists: keep it, print the recommended command, warn that `context` and
   `trace` are gone from the default tool list (Codex approvals may name
   them).
7. Re-index each project from step 1: `codegraph index <dir>` (1.6.7
   migrates a 0.9.7 database in place). Compare per-language file counts
   before and after (python `sqlite3` with `query_only` and a busy timeout,
   retried three times; unreadable counts are a warning, not a comparison;
   only paths Git tracks or does not ignore, so stale `.agents` copies do not
   count); a drop in a source language is a warning (exit 3). Markup and data
   languages (xml, yaml, json, properties, toml, markdown) are exempt.
- New install: same, plus offer `codegraph init -y <git root>` for the current
  project in a terminal; otherwise print the command (`--yes` does not index
  a project on its own).
- Rollback line printed on failure: `npm install -g
  @colbymchenry/codegraph@<old>` with the same npm.

## Entry points

| Who | Command |
|---|---|
| Any project with this kit | `scripts/harness-kit.sh --tool agentmemory|codegraph [options]`: `harness-kit-run.sh --tool NAME ...` execs `$KIT_DIR/agent-tools.sh NAME --project <target> ...` before any run phase (no lock, no project writes; the entry script still keeps its kit copy and Git excludes as on every run). A project on an older kit runs `scripts/harness-kit.sh --to latest --tool NAME`: its old entry script passes `--tool` to the new kit |
| Kit home with the shell block | `agent-memory-update [options]`, `agent-codegraph-update [options]` |
| An agent | the `--tool` command with `--check --json`, then `--yes` after the user agrees |

Offers (`--offer`, never fail the caller; an accepted offer exits 0 too):
- `install-agent-bootstrap-home.sh` end, unless `--dry-run`.
- `harness-kit-run.sh` `finish()`, only in a terminal, unless `--plan`,
  `--json` or a failed run. Without a terminal the run report already carries
  the `--agentmemory` and `--codegraph` lines.
- Questions read `/dev/tty`, never stdin (an install piped into bash keeps its
  script there).

Shell block: `install-agent-bootstrap-home.sh` prints one block (one
function for write and print) with the two new functions.
`--refresh-zshrc` (new) rewrites the block only when the rc file has one and
its `AGENT_BOOTSTRAP_HOME` equals the destination; the updater's
`--self-update` passes it. An older updater does not, so the first
self-update prints the block as today.

## README: setup in two tracks

The setup part (Install, Update, the setup half of Agentmemory, new CodeGraph)
becomes:

1. Set up by hand: install the kit in a project, onboarding,
   `scripts/harness-kit.sh --tool agentmemory`, `--tool codegraph`, later
   `--to latest`; each with the expected result and what to do on failure.
2. Set up with an agent: preconditions; commands with `--check --json` first;
   stop and ask the user before `--yes` when `needs_consent` is not empty
   (server stop, process stop that ends the agent's own CodeGraph, graph
   migration); exit codes; never `codegraph install`/`upgrade`, never edit
   host MCP entries by hand, never `--yes` without consent; a sentence the
   user pastes to an agent.
3. Reference kept: run result and exit codes, follow-up options, overwrite
   rules. Agentmemory section keeps what the kit uses it for; a short
   CodeGraph section says what the kit sets and why.

`agent-bootstrap/README.md` gets one line pointing at both tracks.

## Tests

`scripts/test-agent-tools.sh` (fast tier, ci-4): fake HOME, stub `npm`,
`agentmemory`, `codegraph`, `claude`, `codex`, `curl`-free HTTP via a stub
URL that is down. Cases: check with nothing installed (exit 3, `install`),
at pin (exit 0, `none`), newer (`newer-than-pin`), older (exit 3); `--yes`
upgrade of each tool runs the expected stub commands in order; agentmemory
graph migration only with `--migrate-graph`; MCP add when missing, kept when
present; two installs refuse; `--offer` silent at pin, one note without TTY,
exit 0; `--json` parses; secret never in output or log; installer block has
both functions; `--tool` dispatch through `harness-kit-run.sh`.
`test-agentmemory-check.sh` extends to `--codegraph` and the docs pins.

## Release gate

- Seat flow (Phase 2) on agentmemory 0.9.34 without local patches, trial
  server on port 3211, both hosts, before the pin moves (CONTRIBUTING).
  Done 2026-12-02: both hosts passed.
- CodeGraph real-package smoke: a private prefix with the real 0.9.7, a copy
  of an indexed project, `--yes` to 1.6.7, same counts, eight MCP tools.
  Done 2026-12-02.
- Full suite once, then `scripts/release.sh <version>`; one commit.
- Out of the kit: the owner's live upgrade waits for the
  `patch-agentmemory.js` fix in codex-cliproxy-provider (two patches are
  `missing` on 0.9.34, so the script writes nothing).

## Not in scope

No schema file, no network in `--check`, no downgrade, no automatic graph
migration, no `codegraph install`/`upgrade`, no edits to existing MCP entries.
