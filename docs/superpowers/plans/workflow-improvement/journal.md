# Workflow reliability — journal

Spec: `docs/superpowers/specs/2026-12-23-workflow-improvement-design.md`.
Branch `feature/workflow-improvement`, from main `6f6ef73` (release
2026.12.23.1). The release bump to 2026.12.23.2 ships in the same commit.

## 2026-12-25 — delivered in one commit

Why: the stage 1 appraisal graded the kit's automation C, and six of its
findings reproduced on a scratch project of 2026.12.23.1: a Stop that
checked nothing and said nothing, a missing test tool that blocked every
turn, a large packet that closed with no review, a doctor that passed with
hooks off, records that named the wrong actor, and packet phases edited by
hand. The same day a downstream session was paused three times by a host
notice. The owner chose group A, `tier advance` and the notice fix as one
version, and fixes found in downstream projects join that version.

What shipped (the CHANGELOG entry has the detail):

- `tier advance` moves a packet to its next phase and writes the state
  fields that agents edited by hand. In orchestrator mode only the running
  seat can ask for the handoff, and the packet moves when its turn ends
  complete.
- `tier close` on a medium or large packet names the reviews that have not
  passed and needs the user's words to close without them.
- A Stop that does not check the change says so and is logged. A check
  command that is not on `PATH` warns instead of blocking every turn.
- The doctor fails when hooks are turned off and sends canned calls through
  the hooks.
- History entries and guard events name the host. `stats` counts denied and
  acknowledged edits and the Stops that did not check.
- Claude Code: a notice that a background command ended no longer pauses the
  conversation.
- Direct Codex coordination on macOS: `codex-mode.sh coordinate` starts the
  coordinator from a host terminal with the `dispatch_seat` tool
  (`agent-bootstrap/seat-host.py`). Host kit code runs from protected copies
  and the host `PATH` holds only folders the sandbox cannot write.
  `--resume` repeats that test under the folders the CLI restores for the
  conversation and refuses a conversation it cannot confirm.
- Claude seat commands request `claude-opus-5-6`. The `@build` contract gains
  the comment rule: documentation comments, English only, no task or packet
  ids.
- The journal rule: an entry is written in the commit it describes, and
  closing a packet changes no tracked file. This entry follows it.

Owner decisions:

- Everything on this branch ships as one version (2026-12-23).
- The doctor's notice line stays at 5,900 tokens. Four repeated sentences
  were shortened to pay for the comment rule.
- `coordinate` keeps the sandbox boundary: a sandboxed session must not be
  able to make the host run code outside the approved verification contract.
- The journal rule, the resume `PATH` gap and the drift-test fixture below
  were fixed before closing the version (2026-12-25).

Reviews: nine review-and-fix rounds from 2026-12-23 to 2026-12-25. In each
round one host wrote the change and the other reviewed it independently
(Claude Code and Codex, in both directions). The spec records what the
rounds changed. The last review, by Codex, approved the code of this commit
with non-blocking follow-ups.

Found late, fixed in this commit:

- `coordinate --resume` tested the host `PATH` under the current config,
  while a resumed conversation keeps the writable folders it was created
  with. A `PATH` folder that was writable then stayed on the host `PATH`.
- The drift test's `contracts` group failed when the caller's Codex config
  held approved hooks, because the doctor asks the CLI about hooks and the
  test's stand-in CLI counts every call. The group now runs with a home and
  a `CODEX_HOME` of its own. A temporary home alone was not enough.

Verification before this commit, on macOS with Codex CLI 0.178.0 and a
stand-in model on loopback:

- The resume gap reproduced on the earlier code (2 of 2 real-terminal runs)
  and is closed on this code (2 of 2), measured by the author and again by
  the independent reviewer.
- `test-host-codex.sh` (26 coordinate cases, 19 worker cases),
  `test-seat-contracts.sh`, `test-direct-sessions.sh`, `test-shellcheck.sh`
  (ShellCheck 0.11.0), `test-rule-inventory.sh` (8,048 of 8,051 words) and
  `release.sh --check-tag v2026.12.23.2` pass.
- The six drift groups pass. Five of them last ran before the fixture
  change, which touches only the `contracts` group.
- The fast tier of `scripts/test.sh` on this tree: 36 of 37 suites pass.
  `verification-evidence` fails one case on the author's machine and passes
  with an empty home (first follow-up below).
- A fresh install and an upgrade from the 2026.12.23.1 tag: 5,875 tokens on
  the test project (notice line 5,900, gate 6,200). The upgrade keeps the
  project's own rules, its open packet and its journal.

Not done at this commit:

- The full suite has not run on this exact tree. The pull request's CI is
  its first full run, with an older ShellCheck (0.9) than the one used here.
- No run against a real model or account. `release-smoke.sh` was not run.
- Downstream projects are not upgraded.

Follow-ups, not in this change:

- `test-verification-evidence.sh` sets no home of its own. When the caller's
  Codex config holds approved hooks, the launcher asks the suite's stand-in
  CLI about hooks first and the SIGTERM case fails. It fails the same way on
  the code before the last fix round and passes with an empty home. Same
  cause as the `contracts` fixture above; not fixed here.
- Resumed coordinator turns sometimes arrive without workspace metadata: 5 of
  27 real-terminal resumes across both reviewers, under load, with a stand-in
  model. The tool refuses such a turn before a seat starts. The rate with a
  real model is not measured.
- `coordinate --resume` does not recheck folders granted while a conversation
  is open, and it refuses a conversation that uses a permission profile.
- A `PATH` entry linked through a writable place, or hard-linked into one.
- A detached process left by an earlier conversation keeps the sandbox rights
  it started with.
- The one-hour seat limit is not documented.
- The doctor prints per-slot hook lines after its summary warning.
- No automated test drives the interactive terminal UI.
- The five other drift groups still run their setup doctor with the caller's
  home, where a real Codex CLI writes its state.

## 2026-12-26 — CI fix: seat test with `PATH` unset

Why: the pull request's first CI run failed `seats-no-path` on Ubuntu. A
line added to `scripts/test-agent-seats.py` in the seventh review round read
`os.environ["PATH"]`, and that suite runs the seat tests with `PATH` unset.
The suite is in the full tier only, which had not run on this tree before
the pull request. Three macOS jobs of that run were cancelled before any
step started (runner capacity), so they showed nothing.

What changed: that one line falls back to `os.defpath`, as the helper near
the top of the same file already does. No product file changed.

Verification before this commit:

- `test-seats-no-path.sh` failed locally with `KeyError: 'PATH'` before the
  change and passes after it (227 passed, 1 skipped as before).
- First CI run, on the first commit: lint with ShellCheck 0.9 and the three
  other Ubuntu groups passed.
- `release-smoke.sh` on the real hosts passes: after `cd`, Claude Code's edit
  guard still refused `AGENTS.md`, and a Codex session with the launcher's
  options wrote its packet and could not write `.agents/skills/`.

Not done at this commit: the macOS CI groups have not run on this tree.
