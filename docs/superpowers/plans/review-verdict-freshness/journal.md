# Review verdict and review freshness — journal

Spec: `docs/superpowers/plans/review-verdict-freshness/spec.md`, local draft 4.
The draft stays local and, by the owner's choice, no short spec is cut from
it for this commit: this journal, the README and the CHANGELOG say what was
built.

The release branch `feature/release-v2026.12.29.1` starts from `main` at
`c5b73c9` (kit 2026.12.23.2). The PR targets `main` with one commit.
PR #33 had already brought the two earlier commits on
`feature/workflow-improvement` into `main` as a single commit.

## 2026-12-29 — built, reviewed six times, committed as 2026.12.29.1

Why: two independent reviews of 2026.12.23.2 on 2026-12-26, one per vendor,
agreed on two findings. A review was approved by its first word, so `yes/no`
and `pass / changes_required` passed a gate. And a review written before a
packet went back still counted after the packet came forward again. The
owner fixed four design decisions and two rules that day and ordered the
build on 2026-12-27.

What the commit holds (the 2026.12.29.1 notes of the CHANGELOG have the
detail):

- A review approves with one verdict line that holds the word alone;
  anything else on that line reads `unclear` and passes no gate.
- After a move back, a review counts only from an attempt written once
  `tier advance` has brought the packet back into the review's phase.
- `@build` of a large packet starts only on a gate review that counts, in
  both modes and from every way the kit starts it.
- A packet record that cannot be looked up, listed or read is never taken
  for a missing one.
- A command that decides on a packet or writes its records takes the
  packet's lock first. Without the lock it decides nothing and writes
  nothing, on a file system without file locks as well; under the lock it
  works on the folder it locked and stops when another folder sits at the
  packet's path. A command that only adds a note checks the folder before
  its write and not after it, and a command that finds nothing to do
  answers before its last check.
- A command that only reads or reports works without the packet's lock.
  `tier report` reads the resource figures under a lock of their own and
  says that they are not available where the file system has no file
  locks; the reviews are printed all the same.
- `tier suggest`, `tier measure` and `tier show` say in one fixed line on
  standard error when the note they owe the record was left out: behind a
  lock they did not get, and on a read-only packet.
- A start of `@build` that names no task does not pass over a packet whose
  state is gone while its record shows it was under way.
- The Codex launcher reads its saved start once and never writes it in
  place.

Review rounds. The second vendor reviewed the build on the tree as it stood
and asked for changes each time:

- 2026-12-27, first review: two P1 and two P2. Fixed the same day.
- 2026-12-27, second review: three P1 of one class, a failed lookup taken
  for "nothing there". The owner chose a fix for the class; it was built and
  verified on 2026-12-28.
- 2026-12-28, third review: two P1, two P2 and a planted defect that the new
  suite missed. It is the same class, met where the kit takes a lock or
  writes a whole record. Fixed on 2026-12-28 in a fourth round; a sweep and
  three read-only passes of that round found more of the class, the last
  two in the round's own fixes, and those were fixed with it.
- 2026-12-28, fourth review: two P1 and three P2, again of the class. Where
  the kit took the file system for one without file locks, a command went
  on without the lock, and a later write replaced a move back; the lock
  guarded a folder that a copy had replaced; a start without a task passed
  over a packet that had lost its state; the saved start could be written
  in place and cut short; a seat change landed after a close. Five defects
  the reviewer planted were refused by the build and not noticed by the
  cases chosen for them: the cases were thin.
- 2026-12-29, fifth review: the five findings of the fourth are closed. Two
  P2 where the build did less than two of the owner's decisions say, both
  as on the released kit: `tier report` ended before its review part when
  the lock of the resource ledger's folder was not given on a file system
  without file locks, and `tier measure` and `tier show` left the coding
  start out on a read-only packet without a word.
- 2026-12-29, sixth review, kept by the owner to the sixth round: both
  findings are closed, no serious regression was found, and the change is
  approved for integration. The review also corrected three things in the
  round's own report; they stand at the end of this entry.

The fifth round (2026-12-28 and 29) is a stabilization round with a frozen
scope. The owner fixed nine decisions for it. A command that decides on a
packet or writes its records is refused without the packet's lock, whatever
kept the lock away; only three errors are read as "no file locks", and none
of them lets such a command go on; `tier suggest`, `measure` and
`show` keep exit 0 and say in one line when their note was not recorded; the
session hint tries the lock once and never presents an unchecked review as
approved; the revision rounds are given again once per decision of the user;
a council journal is written only under its lock. Two commands that update
`ACTIVE` at once, and review files that are no UTF-8, are left for after
the release.

Each of the five findings was reproduced on the fourth build before any
change, the cases were written and seen failing, then the code was changed.
One read-only pass over the finished code found two gaps in rules of the
round (a tier record whose status or history cannot be read, and the lock
refusals of a coordinator's commands); both were fixed the same way. What
that pass found and what is left as it is stands under "Limits" in the
spec.

Verification of the fifth round, on the frozen tree (2026-12-29). The five
findings no longer reproduce: 51 cases, of which 32 showed a finding on the
fourth build. The new suite, 66 cases, passes on Python 3.9.6 and 3.13.2.
The upgrade check from 2026.12.23.2 and the hook checks with made-up
payloads for both hosts pass, and `scripts/test.sh --full -j 1` passes with
its 48 suites. Of 143 defects planted one at a time, 133 made a labelled
expectation fail. One of the ten others showed a branch of a rule of this
round that no case tried: a tier record that is no JSON object, in a folder
without its state. The code was right; a step was added to the suite, and
the suite was run again. The detail is in the local packet's round report.

The sixth round (2026-12-29) closes those two and nothing else; its scope
was frozen by the owner. The fixed line for a note that was left out is
given on a read-only packet as well: the exception this change had kept for
it is gone. Each finding was reproduced
on the fifth build first, with the kit's commands on a stand-in project (55
rows, 20 of them short of what the decisions ask) and with two new cases of
the suite (32 expectations failed there); then the code was changed, in the
report's budget line and in the note of the coding start. Left for after the
release, by the owner's decision: three planted variants that the case on a
replaced packet folder does not notice, and the seven points recorded after
the fifth build. They stand under "Limits" in the spec.

Verification of the sixth round, on the frozen tree (2026-12-29). The two
findings no longer reproduce: 55 rows, none short. The suite, now 68 cases,
passes on Python 3.9.6 and 3.13.2. The reproductions of the earlier rounds
give the tables of the fifth build again, once run folders, times and
counted lines are set aside. The upgrade check from 2026.12.23.2 and the
hook checks with made-up payloads pass, and the four files on the hooks'
hot path are unchanged. `scripts/test.sh --full -j 1` passes with its 48
suites. Of the 143 defects planted for the fifth round, 134 make a labelled
expectation fail and the nine others are the ones explained there; the
twelve planted for this round are all noticed by what the kit does.

What the sixth review corrected. The check of the close-out command in the
fourth, fifth and sixth rounds had recorded the exit status of the program
that wrote its table and not of the command: every run in those tables
ended with 1, on the old build and on the new one alike, so the tables said
nothing about the tier step. The second vendor found that the context pack
was missing and ran the command after `preflight`: seven situations of
seven pass on the fifth build and on the sixth. A limit was added: with the
ledger's lock given, a read of the ledger file that fails with one of the
three "no file locks" errors is reported by `tier report` as missing file
locks, with exit 0; the figures stay unknown and nothing is written. It is
left for after the release. And a sentence of this journal about the fifth
round said more than the kit does; it is corrected above.

After the version was set to 2026.12.29.1, the release check and all 48
suites of `scripts/test.sh --full -j 1` passed. Only this journal changed
after that run to record the release branch and PR target.

Not done at this commit: a push and a PR, CI on Ubuntu and macOS, the
release smoke on real hosts and the tag. Python 3.8 is not on this machine;
the second vendor ran the fifth build's suite and the two new cases of the
sixth on 3.8.20.
