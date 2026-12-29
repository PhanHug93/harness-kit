"""Review verdicts and review freshness, end to end with the kit's commands
(docs/superpowers/plans/review-verdict-freshness/journal.md names the spec).

Offline. Every project, the stand-in home and the stand-in Codex program live
in one temporary folder. No model runs.

TEST_KEEP_GOING=1 lists every failure instead of stopping at the first.
TEST_ONLY=name,name runs only the named cases.
"""
import errno
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
TMP = Path(tempfile.mkdtemp(prefix="review-freshness."))
HOME = TMP / "home"
STUB = TMP / "stub"
FAULTS = TMP / "faults.py"
SEQUENCE = TMP / "sequence.py"
SWAP = TMP / "swap.py"
SHIM = TMP / "shim"
KEEP_GOING = os.environ.get("TEST_KEEP_GOING") == "1"
ONLY = [name for name in os.environ.get("TEST_ONLY", "").split(",") if name]
BASE = {key: value for key, value in os.environ.items()
        if not key.startswith(("AGENT_", "CODEX_", "CLAUDE", "TEST_", "TIER_"))}
BASE.update(HOME=str(HOME), CODEX_HOME=str(HOME / ".codex"), LANG="en_US.UTF-8")

GATE, VERIFY, AUDIT = "gate-review.md", "verify-review.md", "audit-review.md"
OLDER, OLDER_AUDIT = "codex-review.md", "claude-review.md"
YES, NO = "sufficient_for_coding_model: yes", "sufficient_for_coding_model: no"
PASS, VETO = "verdict: pass", "verdict: changes_required"
NO_PASS = "has no passing latest attempt"
FAILURES = []
CASES = []

# Runs the tier script, or the seat script's program, with controlled
# disturbances. The spec is a JSON object: TIER_FAULTS for the tier script
# (started through this helper), SEAT_FAULTS for the seat script's program
# (the stand-in python3 of a FaultProject puts this helper in front of it).
# {"actions": [...], "count": [file names], "trace": [folder, ...]}.
#
# An action fires at the nth event of one kind on a file of that name
# ("nth": "every": each time):
#   "on": "replace"  os.replace onto the file (the kit's writer ends in it)
#   "on": "open"     an open for reading; a path that does not exist counts too
#   "on": "stat"     a lookup of what sits at the path (os.stat, os.lstat)
#   "on": "list"     a listing of the folder
#   "on": "dir"      a folder opened for reading (how both programs reach a
#                    packet's lock)
#   "on": "lock"     a request for the file lock of such a folder
# A program that holds a packet folder's lock reaches the files in it through
# the folder's descriptor; such a call counts as one on the file's path.
# "in": label limits it to one command of one program ("tier/build-gate",
# "seats/check"). It makes that event fail ("do": "fail": with EIO, or with
# the error "errno" names, such as "ENOTSUP"), appends
# text to other files as a reviewer in another terminal would ("do":
# "write"; "mode": "w" replaces the file; "when": "after" acts right after a
# replace), changes permission bits ("do": "chmod"), or runs another command
# to its end first, as a second terminal would ("do": "run": "command",
# "cwd", "env" to add, "timeout"). "after": name / "before": name count an
# action only once a file of that name was replaced / only until then.
#
# A name is a file's base name, "<folder>/<base name>" for the file of one
# packet ("<task>/tier.json"), or, with "trace", "@" and the path below a
# traced folder ("@<task>/tier.json", "@<task>" for a packet folder, "@."
# for the folder itself). "trace" writes down every lookup, listing and read
# below those folders, with a count per kind and name.
#
# Every line goes to stderr with "faults:" in front and, when FAULTS_LOG
# names a file, to that file with the program and its command in front
# ("tier/advance: ..."): the seat script drops what the tier script writes
# to stderr.
FAULTS_SOURCE = r'''
import builtins, errno, fcntl, io, json, os, sys

SEATS = __name__ != "__main__"
spec = json.loads(os.environ.get("SEAT_FAULTS" if SEATS else "TIER_FAULTS") or "{}")
if not SEATS:
    script = sys.argv[1]
    sys.argv = sys.argv[1:]


def command_word():
    """The first word of the command line that is neither an option nor the
    value of --root: the subcommand, for the label of this run."""
    skip = False
    for word in sys.argv[1:]:
        if skip:
            skip = False
        elif word == "--root":
            skip = True
        elif not word.startswith("-"):
            return word
    return "none"


LABEL = ("seats/" if SEATS else "tier/") + command_word()
LOG = os.environ.get("FAULTS_LOG")
TRACED = [os.path.abspath(folder) for folder in spec.get("trace", [])]
real_replace, real_open, real_stat, real_lstat = os.replace, builtins.open, os.stat, os.lstat
real_listdir, real_scandir, real_folder_open, real_flock = os.listdir, os.scandir, os.open, fcntl.flock
hits, busy, replaced, seen, folders = {}, [False], set(), {}, {}
reads = {name: 0 for name in spec.get("count", [])}
WORDS = {"open": "read", "stat": "lookup", "list": "listing", "dir": "folder open", "lock": "lock request"}


def say(text):
    """One line to standard error, and to the shared log when the test set one."""
    sys.stderr.write("faults: %s\n" % text)
    if LOG:
        with real_open(LOG, "a", encoding="utf-8") as handle:
            handle.write("%s: %s\n" % (LABEL, text))


def act(action):
    """Carries out one action of the spec: writes to files, changes permission
    bits or runs a command. The stand-ins are off meanwhile, so that what the
    action does is neither counted nor failed itself."""
    busy[0] = True
    try:
        if action["do"] == "write":
            for path, text in action["writes"]:
                with real_open(path, action.get("mode", "a"), encoding="utf-8") as handle:
                    handle.write(text)
                say("wrote to %s" % os.path.basename(path))
        elif action["do"] == "chmod":
            os.chmod(action["path"], action["to"])
            say("permission bits of %s set to %o" % (os.path.basename(action["path"]), action["to"]))
        elif action["do"] == "run":
            import subprocess
            env = {key: value for key, value in os.environ.items() if key not in ("TIER_FAULTS", "SEAT_FAULTS")}
            env.update(action.get("env", {}))
            name = action.get("label", "a command")
            try:
                done = subprocess.run(action["command"], cwd=action.get("cwd"), env=env, stdin=subprocess.DEVNULL,
                                      stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True,
                                      timeout=action.get("timeout", 60))
                say("ran %s: exit %d: %s" % (name, done.returncode, " ".join(done.stdout.split())[:300]))
            except subprocess.TimeoutExpired:
                say("ran %s: no end in time" % name)
    finally:
        busy[0] = False


def names_of(path):
    """The names a spec may use for a path: its base name, "<folder>/<base
    name>", and "@<path inside a traced folder>" when it lies in one."""
    path = os.path.abspath(os.fsdecode(os.fspath(path)))
    base = os.path.basename(path)
    names = [base, os.path.basename(os.path.dirname(path)) + "/" + base]
    for folder in TRACED:
        if path == folder or path.startswith(folder + os.sep):
            names.append("@" + os.path.relpath(path, folder))
            break
    return names


def due(kind, names):
    """The actions of the spec that fall on this event: the right kind, file
    and program, inside their "after" and "before" window, at the occurrence
    they name."""
    found = []
    for index, action in enumerate(spec.get("actions", [])):
        if action["on"] != kind or action["file"] not in names or action.get("in", LABEL) != LABEL:
            continue
        if action.get("after") is not None and action["after"] not in replaced:
            continue
        if action.get("before") in replaced:
            continue
        hits[index] = hits.get(index, 0) + 1
        if action.get("nth", 1) in (hits[index], "every"):
            found.append(action)
    return found


def below(path, dir_fd):
    """The full path of a name that a call gives relative to a folder
    descriptor: the one of a folder remembered by folder_opened (a packet
    folder a program holds the lock of), else None. A program that works on
    such a folder through its descriptor is seen like one that names the same
    files by their paths."""
    if dir_fd in folders and isinstance(path, (str, bytes, os.PathLike)):
        return os.path.join(os.fsdecode(os.fspath(folders[dir_fd])), os.fsdecode(os.fspath(path)))
    return None


def replace(src, dst, *args, **kwargs):
    """os.replace with the actions of the spec: a write that fails before the
    rename, or an action carried out just before or just after it. A target
    named relative to a remembered folder descriptor counts as its path."""
    if kwargs.get("dst_dir_fd") is not None:
        full = below(dst, kwargs["dst_dir_fd"])
        if full is None:
            return real_replace(src, dst, *args, **kwargs)
    else:
        full = dst
    names = names_of(full)
    actions = due("replace", names)
    for action in actions:
        if action["do"] == "fail":
            say("write %d of %s fails" % (action.get("nth", 1), action["file"]))
            code = getattr(errno, action.get("errno", "EIO"))
            reason = "controlled I/O failure" if code == errno.EIO else os.strerror(code)
            raise OSError(code, reason, os.fsdecode(os.fspath(full)))
        if action.get("when", "before") == "before":
            act(action)
    result = real_replace(src, dst, *args, **kwargs)
    replaced.update(names)
    if names[-1].startswith("@"):
        say("replaced %s" % names[-1])
    for action in actions:
        if action.get("when") == "after":
            act(action)
    return result


def event(kind, path):
    """Takes note of one read, lookup, listing, folder open or lock request:
    counts it, writes it to the trace when the path lies in a traced folder,
    and fails it or acts on it when the spec says so."""
    names = names_of(path)
    if kind == "open":
        for name in names:
            if name in reads:
                reads[name] += 1
    if names[-1].startswith("@"):
        key = (kind, names[-1])
        seen[key] = seen.get(key, 0) + 1
        say("trace %s %s %d" % (kind, names[-1], seen[key]))
    for action in due(kind, names):
        if action["do"] == "fail":
            say("%s %s of %s fails" % (WORDS[kind], action.get("nth", 1), action["file"]))
            code = getattr(errno, action.get("errno", "EIO"))
            reason = "controlled I/O failure" if code == errno.EIO else os.strerror(code)
            raise OSError(code, reason, os.fsdecode(os.fspath(path)))
        act(action)


def opened(file, mode="r", *args, **kwargs):
    """open() with an open for reading seen as a read; every other open
    passes through."""
    if not busy[0] and isinstance(file, (str, bytes, os.PathLike)) and "r" in mode and "+" not in mode:
        event("open", file)
    return real_open(file, mode, *args, **kwargs)


def watched(real, kind):
    """A stand-in for a lookup or listing function of os: each call on a path
    is an event of that kind before the real function runs. So is a call
    that names its file relative to a remembered folder descriptor, and one
    that names such a folder by the descriptor itself."""
    def call(path=".", *args, **kwargs):
        """The watched call: the event first, then the real function."""
        if not busy[0]:
            if isinstance(path, int):
                full = folders.get(path)
            elif kwargs.get("dir_fd") is not None:
                full = below(path, kwargs["dir_fd"])
            else:
                full = path if isinstance(path, (str, bytes, os.PathLike)) else None
            if full is not None:
                event(kind, full)
        return real(path, *args, **kwargs)
    return call


def folder_opened(path, flags, *args, **kwargs):
    """os.open with a folder opened for reading seen as an event: that is how
    both programs take a packet's lock. The descriptor of such a folder is
    remembered with its path, for the lock request that follows."""
    folder = False
    if (not busy[0] and isinstance(path, (str, bytes, os.PathLike)) and kwargs.get("dir_fd") is None
            and flags & (os.O_WRONLY | os.O_RDWR | os.O_CREAT) == 0):
        try:
            folder = real_stat(path).st_mode & 0o170000 == 0o040000
        except OSError:
            folder = False
        if folder:
            event("dir", path)
    fd = real_folder_open(path, flags, *args, **kwargs)
    folders.pop(fd, None)
    if folder:
        folders[fd] = path
    return fd


def flocked(fd, operation):
    """fcntl.flock with a request for the lock of a remembered folder seen as
    an event; giving the lock back is not one."""
    if not busy[0] and fd in folders and not operation & fcntl.LOCK_UN:
        event("lock", folders[fd])
    return real_flock(fd, operation)


class Standin:
    """What takes the place of a function of os, io or builtins. It is an
    object that can be called and not a function: before Python 3.11 pathlib
    keeps those functions as attributes of a class, and a function kept there
    is handed the instance as an extra first argument. The built-in ones are
    not, and neither is this."""

    def __init__(self, call):
        """Keeps the function that does the work."""
        self.call = call

    def __call__(self, *args, **kwargs):
        """Passes the call on unchanged."""
        return self.call(*args, **kwargs)


if hasattr(sys.modules.get("pathlib"), "_NormalAccessor"):
    # Before Python 3.11 pathlib takes its references when it is imported. One
    # taken before this point would go past the stand-ins, and the lookups
    # and listings made through pathlib would be missing from every sweep.
    raise SystemExit("faults: pathlib was imported before the stand-ins were set")
os.replace = Standin(replace)
os.open = Standin(folder_opened)
fcntl.flock = Standin(flocked)
builtins.open = io.open = Standin(opened)
os.stat, os.lstat = Standin(watched(real_stat, "stat")), Standin(watched(real_lstat, "stat"))
os.listdir, os.scandir = Standin(watched(real_listdir, "list")), Standin(watched(real_scandir, "list"))


def report():
    """Prints how often each counted file was opened for reading."""
    for name in sorted(reads):
        say("reads of %s: %d" % (name, reads[name]))


if SEATS:
    import atexit
    if TRACED:
        say("argv " + " ".join(sys.argv[1:]))
    atexit.register(report)
else:
    import runpy
    try:
        runpy.run_path(script, run_name="__main__")
    finally:
        report()
'''


def run(*command, cwd, env=None, data=None, timeout=180):
    """One command: (exit code, standard output and error together)."""
    done = subprocess.run([str(part) for part in command], cwd=str(cwd), env=env or BASE, capture_output=True,
                          text=True, timeout=timeout, input=json.dumps(data) if data is not None else "")
    return done.returncode, (done.stdout + done.stderr).strip()


def one_line(text, width=400):
    """The text on one line, cut to width, for a failure message."""
    return " ".join(str(text).split())[:width]


def check(ok, label, detail=""):
    """Records a failed expectation; stops the run unless TEST_KEEP_GOING=1."""
    if ok:
        return
    FAILURES.append(label)
    print("review-freshness-test: FAIL: %s%s" % (label, ": " + one_line(detail) if detail else ""), file=sys.stderr)
    if not KEEP_GOING:
        raise SystemExit(1)


def passes(result, label):
    """Expects a command result (exit code, output) with exit 0."""
    check(result[0] == 0, label + " must pass", "exit %s: %s" % result)


def refused(result, label, *needles):
    """Exit 1 (2 for the launcher is checked by its own case) with every needle in the output."""
    code, text = result
    check(code == 1 and all(needle in text for needle in needles), label + " must be refused",
          "exit %s, wanted %s: %s" % (code, list(needles), text))
    check("waits waits" not in text and "  " not in text.strip(), label + ": the refusal reads as written", text)


def case(function):
    """Registers a test case; main() runs the cases in this order."""
    CASES.append(function)
    return function


def attempt(name, line, number=1, part=False):
    """The text of one attempt; part: as a third-level section of an older review file."""
    head = "Cross-review attempt" if name in (AUDIT, OLDER_AUDIT) else "Attempt"
    return "\n%s %s %d\n\n%s\n" % ("###" if part else "##", head, number, line)


class Project:
    """A fresh git project with the kit of this working tree installed."""

    def __init__(self, name):
        """A new git project with the kit installed in the full workflow."""
        self.root = TMP / name
        self.root.mkdir()
        for command in (("git", "init", "-q", "-b", "main"), ("git", "config", "user.name", "Test"),
                        ("git", "config", "user.email", "test@example.invalid")):
            assert run(*command, cwd=self.root)[0] == 0
        (self.root / "src").mkdir()
        (self.root / "src" / "app.ts").write_text("export const a = 1;\n")
        assert run("git", "add", "src/app.ts", cwd=self.root)[0] == 0
        assert run("git", "commit", "-q", "-m", "init", cwd=self.root)[0] == 0
        code, text = run("bash", ROOT / "agent-bootstrap" / "bootstrap-multi-agent-project.sh", "--target", self.root,
                         "--workflow", "full", "--project-name", name, cwd=self.root, timeout=600)
        assert code == 0, text[-800:]
        self.envelope = json.dumps(dict(original_workspace=str(self.root), target_repository=str(self.root),
                                        target_source="user", session_id="alpha"))
        self.plain = dict(BASE)

    # ---- commands ----
    def tier(self, *args, env=None):
        """A tier command through the guard script, as a user types it: (exit code, output)."""
        return run("scripts/agent-guard.sh", "tier", *args, cwd=self.root, env=env or self.plain)

    def apart(self, *args, env=None):
        """A tier command through the guard script, with its two streams kept apart: (exit code, standard
        output, standard error)."""
        done = subprocess.run(["scripts/agent-guard.sh", "tier"] + [str(part) for part in args], cwd=str(self.root),
                              env=env or self.plain, capture_output=True, text=True, timeout=180, input="")
        return done.returncode, done.stdout, done.stderr

    def tool(self, *args, env=None, data=None, faults=None):
        """The tier script as the launcher calls it; faults: a TIER_FAULTS object."""
        env = dict(env or self.plain)
        head = ["python3", "-I", "-S"]
        if faults is not None:
            env["TIER_FAULTS"] = json.dumps(faults)
            head.append(FAULTS)
        return run(*head, "scripts/agent-tier.py", *args, cwd=self.root, env=env, data=data)

    def seats(self, *args, env=None):
        """A seat script command: (exit code, output)."""
        return run("scripts/agent-seats.sh", *args, cwd=self.root, env=env or self.plain)

    def launcher(self, *words, env=None):
        """The Codex launcher as a user types it: (exit code, whether the
        stand-in Codex program got the seat, output). given: the words the
        stand-in program was started with, the seat's first prompt among them."""
        log = TMP / "codex.log"
        log.write_text("")
        env = dict(env or self.plain)
        env.update(PATH=str(STUB) + os.pathsep + env["PATH"], STUB_LOG=str(log), CODEX_SKIP_CLOSEOUT="1")
        code, text = run(".codex/codex-mode.sh", *words, cwd=self.root, env=env, timeout=300)
        self.given = log.read_text()
        return code, "stand-in codex:" in self.given, text

    # ---- packet files ----
    def packet(self, task):
        """The folder of a task's packet."""
        return self.root / ".agents" / "tasks" / task

    def file(self, task, name):
        """The path of one file of a packet."""
        return self.packet(task) / name

    def state(self, task):
        """The packet's state.json, parsed."""
        return json.loads(self.file(task, "state.json").read_text())

    def record(self, task):
        """The packet's tier.json, parsed."""
        return json.loads(self.file(task, "tier.json").read_text())

    def edit(self, task, name, change):
        """Changes a packet's JSON file by hand."""
        path = self.file(task, name)
        data = json.loads(path.read_text())
        change(data)
        path.write_text(json.dumps(data, indent=2) + "\n")

    def moves(self, task):
        """The advance entries of the packet's history, oldest first."""
        return [entry for entry in self.record(task)["history"] if entry.get("event") == "advance"]

    def runs(self, task):
        """The packet's coordinated runs; none when it has no run history."""
        path = self.file(task, "orchestration.json")
        return json.loads(path.read_text()) if path.exists() else []

    def write(self, task, name, text):
        """Writes one file of a packet anew."""
        self.file(task, name).write_text(text)

    def review(self, task, name, line, number=1):
        """Writes the review file anew with one attempt."""
        self.write(task, name, attempt(name, line, number).lstrip("\n"))

    def add(self, task, name, line, number, part=False):
        """Appends one attempt to a review file."""
        with open(self.file(task, name), "a", encoding="utf-8") as handle:
            handle.write(attempt(name, line, number, part))

    def reviews(self, task, env=None):
        """The state word of each seat's review, as tier report prints it."""
        code, text = self.tool("report", "--task", task, env=env)
        line = next((row for row in text.splitlines() if row.startswith("Recorded reviews")), "")
        found = {}
        for part in line.split(":", 1)[-1].split(","):
            bits = part.split()
            if len(bits) >= 2:
                found[bits[0]] = " ".join(bits[1:])
        return found

    # ---- a coordinated packet ----
    def coordinator(self, task):
        """The environment of the Claude Code conversation that coordinates the task."""
        return dict(BASE, CLAUDECODE="1", AGENT_HOST_SESSION_ID="alpha", AGENT_WORKSPACE_CONTEXT=self.envelope,
                    CLAUDE_CODE_SESSION_ID=task)

    def start(self, task, seat, env, faults=None):
        """turn-start as the launcher reads it: (exit code, the run id or the
        refusal, the seat's environment, what the command warned about)."""
        occupant = json.loads(self.file(task, "seats.json").read_text())["seats"][seat]
        command = ["python3", "-I", "-S"] + ([str(FAULTS)] if faults is not None else []) + [
            "scripts/agent-tier.py", "turn-start", "--task", task, "--seat", seat, "--model", occupant["model"],
            "--effort", occupant["effort"], "--pid", str(os.getpid())]
        env = dict(env, TIER_FAULTS=json.dumps(faults)) if faults is not None else env
        done = subprocess.run(command, cwd=str(self.root), env=env, capture_output=True, text=True, timeout=180, input="")
        parts = done.stdout.split()
        seat_env = dict(BASE, CODEX_HARNESS_SESSION="1", AGENT_WORKSPACE_CONTEXT=self.envelope,
                        AGENT_HOST_SESSION_ID="alpha")
        if done.returncode == 0:
            seat_env.update(AGENT_ORCH_PARENT=parts[1], AGENT_ORCH_GENERATION=parts[2] if len(parts) > 2 else "",
                            AGENT_ORCH_RUN=parts[0], AGENT_ORCH_TASK=task)
            return 0, parts[0], seat_env, done.stderr.strip()
        return done.returncode, (done.stdout + done.stderr).strip(), seat_env, done.stderr.strip()

    def finish(self, task, run_id, env, faults=None):
        """turn-end of a run whose Codex program ended with exit 0."""
        answer = self.packet(task) / "codex-exec" / (run_id + ".md")
        answer.parent.mkdir(exist_ok=True)
        answer.write_text("done\n")
        used = {"type": "turn.completed", "usage": {"input_tokens": 100, "cached_input_tokens": 90, "output_tokens": 7}}
        return self.tool("turn-end", "--task", task, "--pid", str(os.getpid()), "--run", run_id, "--exit", "0",
                         "--verification", "pass", env=env, data=used, faults=faults)


def walk(project, task, level, stop="resolution", env=None, mode="standalone"):
    """A new packet moved forward to stop, with a passing review written in each review phase."""
    def tier(*args):
        """The project's tier command for this task."""
        return project.tier(*args, "--task", task, env=env)

    assert tier("set", level)[0] == 0 and tier("mode", mode)[0] == 0
    for _ in range(8):
        phase = project.state(task)["phase"] if project.file(task, "state.json").exists() else "analysis"
        if phase == stop:
            break
        if phase == "technical_review":
            project.review(task, GATE, YES)
        if phase == "verification":
            project.review(task, VERIFY, PASS)
        if phase == "cross_review":
            project.review(task, AUDIT, PASS)
        code, text = tier("advance")
        assert code == 0, (phase, text)
    return tier


def reads_of(text, name):
    """How often the faults helper saw the file opened for reading."""
    for line in text.splitlines():
        if line.startswith("faults: reads of %s:" % name):
            return int(line.rsplit(" ", 1)[1])
    return None


def fails(name, nth=1, **more):
    """The nth write of a file of that name fails; more: "after" / "before" another file's write, "errno": the
    error it fails with (EIO when none is named)."""
    return dict({"on": "replace", "file": name, "nth": nth, "do": "fail"}, **more)


def fails_read(name, nth=1):
    """The nth open for reading of a file of that name fails with EIO; "every": each one."""
    return {"on": "open", "file": name, "nth": nth, "do": "fail"}


def writes(event, name, pairs, nth=1, **more):
    """The faults action that writes the given files when the nth event on a file happens."""
    return dict({"on": event, "file": name, "nth": nth, "do": "write", "writes": [[str(path), text] for path, text in pairs]},
                **more)


def back_from_resolution(project, task, level="medium"):
    """A packet that went through every review and is back in implementation by the user's decision."""
    tier = walk(project, task, level)
    assert tier("advance", "--to", "implementation", "--reason", "user: one more fix")[0] == 0
    return tier


# =====================================================================
# One clear verdict: the reader
# =====================================================================
def kit_module():
    """The tier script loaded as a module, for the cases that call its reader directly."""
    spec = importlib.util.spec_from_file_location("kit_tier", ROOT / "agent-bootstrap" / "agent-tier.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# The decision line(s) of the newest attempt, for @verify: what the review reads as.
VERDICTS = (
    (("pass",), "passed"), (("Pass",), "passed"), (("**pass**",), "passed"), (("`pass`",), "passed"),
    (("pass**",), "passed"),
    (("changes_required",), "negative"), (("blocked",), "negative"), (("changes_required (3 blockers)",), "negative"),
    (("changes_required / pass",), "negative"), (("blocked/pass",), "negative"),
    (("pass | changes_required | blocked",), "pending"), (("",), "pending"), (("approved",), "pending"),
    (("passed",), "pending"), (("yes",), "pending"),
    (("pass / changes_required",), "unclear"), (("pass/blocked",), "unclear"), (("pass or changes_required",), "unclear"),
    (("pass?",), "unclear"), (("pass_pending",), "unclear"), (("pass, pending the audit",), "unclear"),
    (("pass (two nits)",), "unclear"), (("pass - with notes",), "unclear"), (("pass.",), "unclear"),
    (("pass*",), "unclear"), (("*pass",), "unclear"), (("`pass",), "unclear"),
    (("pass", "pass"), "unclear"), (("pass", "pass (two nits)"), "unclear"),
    (("pass", "pass | changes_required | blocked"), "unclear"), (("pass", "see below"), "unclear"),
    (("pass", "changes_required / pass"), "negative"), (("pass", "changes_required"), "negative"),
)
GATE_WORDS = {"pass": "yes", "Pass": "Yes", "changes_required": "no", "blocked": "no"}


@case
def reader_table():
    """The state the reader gives for each shape of a seat's decision line, row by row."""
    kit = kit_module()
    folder = TMP / "reader"
    folder.mkdir()

    def state(seat, own=None, older=None, **options):
        """Sets the seat's own and older review file to the given texts and gives the state the reader
        reads."""
        for name in (GATE, VERIFY, AUDIT, OLDER, OLDER_AUDIT):
            (folder / name).unlink(missing_ok=True)
        if own is not None:
            (folder / kit.REVIEWS[seat][0]).write_text(own)
        if older is not None:
            (folder / kit.LEGACY_REVIEWS[seat][0]).write_text(older)
        return kit.seat_review(str(folder), seat, trail=kit.Trail([], None), **options).state

    def older_text(seat, body):
        """A review in the older shared file's layout, with one attempt."""
        part = kit.LEGACY_REVIEWS[seat][1]
        head = "Cross-review attempt" if seat == "@audit" else "Attempt"
        return ("## %s\n\n" % part.capitalize() if part else "") + "### %s 1\n\n%s\n" % (head, body)

    for values, want in VERDICTS:
        body = "\n".join("verdict: " + value for value in values)
        check(state("@verify", attempt(VERIFY, body)) == want, "@verify own file %r reads %s" % (values, want),
              state("@verify", attempt(VERIFY, body)))
        check(state("@verify", older=older_text("@verify", body)) == want, "@verify older file %r reads %s" % (values, want),
              state("@verify", older=older_text("@verify", body)))
    # @audit has one veto word; blocked is not a verdict of that seat.
    for values, want in VERDICTS:
        if any("blocked" in value for value in values):
            continue
        body = "\n".join("verdict: " + value for value in values)
        got = state("@audit", attempt(AUDIT, body))
        check(got == want, "@audit own file %r reads %s" % (values, want), got)
    check(state("@audit", attempt(AUDIT, "verdict: blocked")) == "pending", "blocked is no verdict of @audit")
    # @gate reads its own key and its own words.
    for value, want in (("yes", "passed"), ("**yes**", "passed"), ("no", "negative"), ("no (2 blockers)", "negative"),
                        ("yes (if the owner agrees)", "unclear"), ("yes / no", "unclear"), ("pass", "pending"),
                        ("yes | no", "pending")):
        got = state("@gate", attempt(GATE, "sufficient_for_coding_model: " + value))
        check(got == want, "@gate own file %r reads %s" % (value, want), got)
        got = state("@gate", older=older_text("@gate", "sufficient_for_coding_model: " + value))
        check(got == want, "@gate older file %r reads %s" % (value, want), got)
    got = state("@gate", attempt(GATE, YES + "\n" + YES))
    check(got == "unclear", "two approving lines are not one clear verdict", got)
    # Whatever follows the approving word on its line, the line is no approval.
    for seat, name, line in (("@gate", GATE, YES), ("@verify", VERIFY, PASS), ("@audit", AUDIT, PASS)):
        for tail in (" (note)", "(note)", " (two nits)", " (see below)", " - note", " -- note", ", note", "; note",
                     ": note", " note", " with notes", ".", "!", "?", " ✅", " // note", " # note", " [note]", " + note",
                     " / note", "_note", " 1", "es"):
            got = state(seat, attempt(name, line + tail))
            check(got != "passed", "%s %r is not an approval" % (seat, line + tail), got)
        for tail in (" (note)", " (two nits)", " - note", ", note", "."):
            got = state(seat, attempt(name, line + tail))
            check(got == "unclear", "%s %r reads unclear" % (seat, line + tail), got)
    # How a line may be written: a bold key, a whole line in bold, a bullet.
    for line in ("**verdict:** pass", "**verdict**: pass", "**verdict: pass**", "* verdict: pass", "- verdict: `pass`"):
        got = state("@verify", attempt(VERIFY, line))
        check(got == "passed", "%r is the word alone" % line, got)
    got = state("@verify", attempt(VERIFY, "verdict: pass\nnotes: two nits, findings 3 and 4"))
    check(got == "passed", "a note on a line of its own leaves the verdict clear", got)
    # An own file that reads unclear does not bring back the older file's veto; a pending one does.
    veto = older_text("@verify", "verdict: changes_required")
    got = state("@verify", attempt(VERIFY, "verdict: pass (two nits)"), veto)
    check(got == "unclear", "an unclear own file over a negative older file", got)
    got = state("@verify", attempt(VERIFY, "verdict:"), veto)
    check(got == "negative", "a pending own file keeps the older file's veto", got)
    got = state("@verify", attempt(VERIFY, "verdict:"), older_text("@verify", "verdict: pass"))
    check(got == "pending", "a pending own file never borrows the older file's approval", got)
    # A human review: an approval needs the pr: line, in a session and at push; a veto does not.
    link = "pr: https://example.invalid/pull/12\n"
    for verdict, with_link, without in (("pass", "passed", "pending"), ("pass (two nits)", "unclear", "pending"),
                                        ("changes_required", "negative", "negative"), ("blocked", "negative", "negative")):
        for older, older_state in ((None, None), (veto, "negative")):
            body = "reviewer_model: human\nverdict: %s\n" % verdict
            for push in (False, True):
                got = state("@verify", attempt(VERIFY, link + body), older, push=push)
                check(got == with_link, "human review %r with a pr: link (push=%s)" % (verdict, push), got)
                got = state("@verify", attempt(VERIFY, body), older, push=push)
                want = "negative" if without == "pending" and older_state == "negative" else without
                check(got == want, "human review %r without a pr: link, older file %s (push=%s)" % (verdict, older_state, push), got)
    got = state("@verify", attempt(VERIFY, "pr: pending\nreviewer_model: human\nverdict: pass"), push=True)
    check(got == "passed", "pr: pending counts at push", got)
    # The review a turn just wrote is read from its newest attempt only.
    path = folder / VERIFY
    path.write_text(attempt(VERIFY, "verdict: pass") + attempt(VERIFY, "verdict: pass (see notes)", 2))
    got = kit.file_review_state(str(path), None, "@verify", newest=True)
    check(got == "unclear", "the newest attempt alone reads unclear", got)
    path.write_text(attempt(VERIFY, "verdict: pass") + attempt(VERIFY, "verdict:", 2))
    got = kit.file_review_state(str(path), None, "@verify", newest=True)
    check(got == "pending", "the newest attempt alone reads pending", got)


# =====================================================================
# The flows of a packet, with the kit's commands
# =====================================================================
@case
def no_move_back_changes_nothing():
    """Without a move back no review is due: the packet goes on as before."""
    p = PROJECT
    tier = walk(p, "plain-large", "large")
    passes(tier("close"), "a large packet that never went back closes")
    check(all("reviews_seen" not in entry for entry in p.moves("plain-large")), "no move of it records reviews",
          str(p.moves("plain-large")))
    tier = walk(p, "plain-medium", "medium", stop="implementation")
    p.review("plain-medium", VERIFY, PASS)
    passes(tier("close"), "a medium packet whose review was written in implementation closes there")


@case
def unclear_verdict_waits_for_a_new_attempt():
    """An unclear verdict is no approval: the packet waits for a new attempt."""
    p = PROJECT
    task = "noted"
    tier = walk(p, task, "medium", stop="verification")
    p.review(task, VERIFY, "verdict: pass (two nits)")
    refused(tier("advance"), "a forward move on a noted approval", VERIFY + " " + NO_PASS + " (unclear)", "line 3",
            "notes go on other lines", "--to implementation", "--reason TEXT")
    refused(tier("close"), "tier close on a noted approval", "@verify review " + NO_PASS + " (medium tier)", "@verify unclear")
    check(p.reviews(task).get("@verify") == "unclear", "tier report says unclear", str(p.reviews(task)))
    p.add(task, VERIFY, "verdict: pass\nverdict: pass", 2)
    refused(tier("advance"), "two verdict lines", "(unclear)", "lines 7 and 8")
    p.add(task, VERIFY, PASS + "\nnotes: two nits", 3)
    passes(tier("advance"), "attempt 3 with the word alone, the older attempts untouched")
    passes(tier("close"), "tier close after it")


@case
def large_back_from_resolution():
    """A large packet that comes back from resolution needs its reviews again."""
    p = PROJECT
    task = "back-large"
    tier = back_from_resolution(p, task, "large")
    refused(tier("close"), "tier close in implementation after the move back",
            "@verify and @audit reviews have no passing latest attempt (large tier)", "@verify outdated", "@audit outdated",
            "has not been in verification since")
    check(p.reviews(task) == {"@gate": "passed", "@verify": "outdated", "@audit": "outdated"},
          "the gate review survives a move back to implementation", str(p.reviews(task)))
    passes(tier("advance"), "forward to verification")
    seen = p.moves(task)[-1].get("reviews_seen")
    check(isinstance(seen, dict) and list(seen) == ["@verify"] and len(seen["@verify"]) == 1,
          "the move into verification records the one attempt of @verify", str(seen))
    refused(tier("advance"), "forward on the review from before the move back", VERIFY + " " + NO_PASS + " (outdated)",
            "already had on record", "adds a new numbered attempt")
    p.add(task, VERIFY, PASS, 2)
    passes(tier("advance"), "forward on a new @verify attempt")
    refused(tier("advance"), "forward out of cross_review on the old audit", AUDIT + " " + NO_PASS + " (outdated)")
    refused(tier("close"), "tier close on the old audit", "@audit review " + NO_PASS, "@audit outdated")
    p.add(task, AUDIT, PASS, 2)
    passes(tier("advance"), "forward on a new @audit attempt")
    passes(tier("close"), "tier close: the old gate review still counts")


@case
def close_with_the_users_reason_names_what_it_went_past():
    """A close with the user's reason goes past the reviews that are due and names them."""
    p = PROJECT
    task = "back-reason"
    tier = back_from_resolution(p, task, "large")
    passes(tier("close", "--reason", "user: ship it as it is"), "tier close with the user's reason")
    closed = p.record(task)["history"][-1]
    check(closed.get("overrode") == ["@verify", "@audit"], "the close entry names both reviews", str(closed))
    check(p.reviews(task).get("@verify") == "outdated", "the reviews still read outdated after that close", str(p.reviews(task)))
    code, text = p.tier("show", "--task", task, "--pr-line")
    check(code == 0 and "closed without @verify and @audit reviews" in text, "the PR line says what the close went past", text)


@case
def a_reason_holds_for_one_command():
    """The user's reason holds for the command that carries it and for no later one."""
    p = PROJECT
    task = "back-medium"
    tier = back_from_resolution(p, task)
    passes(tier("advance"), "forward to verification")
    refused(tier("advance"), "forward on the old review", "(outdated)")
    passes(tier("advance", "--reason", "user: go on"), "forward with the user's reason")
    check(p.moves(task)[-1].get("overrode") == ["@verify"], "that move names the review it went past", str(p.moves(task)[-1]))
    refused(tier("close"), "the close after it asks again", "@verify outdated")


@case
def a_review_written_during_the_fix_does_not_count():
    """An attempt written before the packet is back in the review's phase is not the new review."""
    p = PROJECT
    task = "early"
    tier = back_from_resolution(p, task)
    p.add(task, VERIFY, PASS, 2)
    refused(tier("close"), "tier close in implementation on an attempt written there", "@verify outdated")
    passes(tier("advance"), "forward to verification")
    refused(tier("advance"), "forward on the attempt written before the packet was back", "already had on record")
    p.add(task, VERIFY, PASS, 3)
    passes(tier("advance"), "forward on an attempt written in verification")
    # The ordinary round: a veto, back, forward, a new approval.
    task = "round"
    tier = walk(p, task, "medium", stop="verification")
    p.review(task, VERIFY, VETO)
    passes(tier("advance", "--to", "implementation"), "back after a veto")
    passes(tier("advance"), "forward again")
    check(p.reviews(task).get("@verify") == "negative", "a veto stays a veto after a move back", str(p.reviews(task)))
    p.add(task, VERIFY, PASS, 2)
    passes(tier("advance"), "forward on the new approval")


@case
def a_plan_gap_asks_for_a_new_gate_review():
    """A large packet that goes back for a gap in its plan needs a new gate review."""
    p = PROJECT
    task = "plan-gap"
    tier = walk(p, task, "large", stop="implementation")
    passes(tier("advance", "--to", "technical_review"), "back to technical_review")
    check(p.reviews(task).get("@gate") == "outdated", "the gate review is due", str(p.reviews(task)))
    refused(tier("advance"), "forward on the old gate review", GATE + " " + NO_PASS + " (outdated)", "already had on record")
    p.review(task, GATE, YES)
    refused(tier("advance"), "the same text written again", "(outdated)")
    p.write(task, GATE, attempt(GATE, YES + "   ").lstrip("\n") + "\n\n")
    refused(tier("advance"), "a change of spaces and blank lines only", "(outdated)")
    refused(tier("advance", "--reason", "user: go on"), "the user's reason on the way into implementation",
            "--reason does not replace it", "--to analysis")
    p.add(task, GATE, YES, 2)
    passes(tier("advance"), "forward on gate attempt 2")


@case
def other_sources_of_an_old_review():
    """An old review does not come back as a new one through another file, a copy, a removed attempt or an
    earlier round's text."""
    p = PROJECT
    # The review sits in the older file; after the move back it is copied to the seat's own file.
    task = "older-file"
    tier = walk(p, task, "medium", stop="verification")
    p.write(task, OLDER, "## Final technical review\n" + attempt(OLDER, PASS, 1, part=True))
    passes(tier("advance"), "forward on a review in the older file")
    passes(tier("advance", "--to", "implementation", "--reason", "user: one more fix"), "the user's decision back")
    passes(tier("advance"), "forward to verification")
    p.write(task, VERIFY, attempt(OLDER, PASS, 1, part=True))
    refused(tier("advance"), "the same attempt copied into the seat's own file", VERIFY + " " + NO_PASS + " (outdated)")
    p.add(task, VERIFY, PASS, 2, part=True)
    passes(tier("advance"), "a second attempt in the seat's own file")
    # The own file taken away, the last attempt removed, an earlier round's text put back.
    task = "put-back"
    tier = back_from_resolution(p, task)
    first = p.file(task, VERIFY).read_text()
    passes(tier("advance"), "forward to verification")
    p.add(task, VERIFY, PASS, 2)
    second = p.file(task, VERIFY).read_text()
    p.write(task, VERIFY, first)
    refused(tier("advance"), "the newest attempt removed again", "(outdated)")
    refused(tier("close"), "tier close on it", "@verify outdated")
    p.write(task, VERIFY, second)
    passes(tier("advance"), "attempt 2 back in place")
    passes(tier("advance", "--to", "implementation", "--reason", "user: round two"), "the user's decision back, round two")
    p.write(task, OLDER, "## Final technical review\n" + attempt(OLDER, PASS, 1, part=True))
    passes(tier("advance"), "forward to verification, round two")
    p.write(task, VERIFY, first)
    refused(tier("advance"), "the file put back to the attempt of round one", "(outdated)")
    p.file(task, VERIFY).unlink()
    refused(tier("advance"), "the own file taken away so that the older file decides",
            OLDER + " (final technical review) " + NO_PASS + " (outdated)")
    refused(tier("close"), "tier close on the older file's attempt", "@verify outdated")
    # No review at all when the packet comes back: the first attempt counts.
    task = "first-review"
    tier = walk(p, task, "medium", stop="verification")
    passes(tier("advance", "--to", "implementation"), "back without any review")
    passes(tier("advance"), "forward to verification")
    check(p.moves(task)[-1].get("reviews_seen") == {"@verify": []}, "an empty list is recorded", str(p.moves(task)[-1]))
    refused(tier("advance"), "forward with no review", VERIFY + " " + NO_PASS + " (absent), so")
    p.review(task, VERIFY, PASS)
    passes(tier("advance"), "forward on the first attempt")


@case
def a_skipped_phase_does_not_renew_a_review():
    """A review written outside its phase, and a tier lowered and raised again, renew no review."""
    p = PROJECT
    task = "skipped"
    tier = back_from_resolution(p, task)
    p.add(task, VERIFY, PASS, 2)
    passes(tier("advance", "--to", "resolution", "--reason", "user: decide"), "to resolution with a reason")
    check(not p.moves(task)[-1].get("overrode"), "a move that checks no review names none", str(p.moves(task)[-1]))
    refused(tier("close"), "tier close without the reason", "@verify outdated")
    passes(tier("advance", "--to", "verification", "--reason", "user: review it"), "the user's decision into verification")
    refused(tier("advance"), "forward on attempt 2", "already had on record")
    p.add(task, VERIFY, PASS, 3)
    passes(tier("advance"), "forward on attempt 3")
    passes(tier("close"), "tier close")
    # Large: the audit written before the packet is back in cross_review.
    task = "early-audit"
    tier = back_from_resolution(p, task, "large")
    passes(tier("advance"), "forward to verification")
    p.add(task, VERIFY, PASS, 2)
    p.add(task, AUDIT, PASS, 2)
    refused(tier("close"), "tier close in verification on an early audit", "@audit review " + NO_PASS, "@audit outdated")
    passes(tier("advance"), "forward to cross_review")
    refused(tier("advance"), "forward on the early audit", AUDIT + " " + NO_PASS + " (outdated)")
    p.add(task, AUDIT, PASS, 3)
    passes(tier("advance"), "forward on audit attempt 3")
    passes(tier("close"), "tier close")
    # The tier lowered, a move back, the tier raised again: the audit from before is due.
    task = "lowered"
    tier = walk(p, task, "large")
    passes(tier("set", "medium", "--reason", "user: smaller"), "tier set medium")
    passes(tier("mode", "standalone"), "the mode again")
    passes(tier("advance", "--to", "implementation", "--reason", "user: one more fix"), "back while the packet is medium")
    passes(tier("set", "large"), "tier set large")
    passes(tier("mode", "standalone"), "the mode once more")
    check(p.reviews(task).get("@audit") == "outdated", "the audit from before the move back is due", str(p.reviews(task)))


@case
def a_record_that_cannot_be_used():
    """A record of a move that holds a bad item renews no review, and its good items stay known."""
    p = PROJECT
    damage = (lambda entry: entry.update(reviews_seen=None), lambda entry: entry.update(reviews_seen="none"),
              lambda entry: entry.update(reviews_seen={"@verify": ["0" * 64, "x"]}),
              lambda entry: entry.update(reviews_seen={"@verify": {"0" * 64: True}}),
              lambda entry: entry.pop("reviews_seen"))
    for number, harm in enumerate(damage):
        task = "damaged-%d" % number
        tier = back_from_resolution(p, task)
        passes(tier("advance"), "forward to verification")
        p.edit(task, "tier.json", lambda data: harm([e for e in data["history"] if e.get("event") == "advance"][-1]))
        p.add(task, VERIFY, PASS, 2)
        refused(tier("advance"), "forward on a new attempt over record damage %d" % number, "(outdated)", "holds no record")
        refused(tier("close"), "tier close over record damage %d" % number, "@verify outdated")
        if number:
            continue
        check(p.reviews(task).get("@verify") == "outdated", "tier report over a damaged record", str(p.reviews(task)))
        p.add(task, VERIFY, "verdict:", 3)
        check(p.reviews(task).get("@verify") == "pending", "no verdict over a damaged record stays pending", str(p.reviews(task)))
        p.add(task, VERIFY, VETO, 4)
        check(p.reviews(task).get("@verify") == "negative", "a veto over a damaged record stays negative", str(p.reviews(task)))
        passes(tier("advance", "--to", "resolution", "--reason", "user: decide"), "to resolution")
        passes(tier("advance", "--to", "verification", "--reason", "user: review it"), "back into verification")
        refused(tier("advance"), "forward on what the new move recorded", "(negative)")
        p.add(task, VERIFY, PASS, 5)
        passes(tier("advance"), "forward on an attempt written after the new move")
    # A bad item beside a good fingerprint in the record of an earlier round: the good one stays known.
    task = "damaged-earlier"
    tier = back_from_resolution(p, task)
    first = p.file(task, VERIFY).read_text()
    passes(tier("advance"), "forward to verification")
    p.review(task, VERIFY, PASS + "\nnotes: another text")
    passes(tier("advance"), "forward on another text")
    p.edit(task, "tier.json", lambda data: [e for e in data["history"] if e.get("reviews_seen")][-1]["reviews_seen"]["@verify"].append(7))
    passes(tier("advance", "--to", "implementation", "--reason", "user: round two"), "the user's decision back, round two")
    passes(tier("advance"), "forward to verification, round two")
    p.write(task, VERIFY, first)
    refused(tier("advance"), "the text only the damaged record of round one holds", "(outdated)", "already had on record")
    p.review(task, VERIFY, PASS + "\nnotes: a third text")
    passes(tier("advance"), "a new attempt still counts")


@case
def a_repair_and_a_phase_set_by_hand():
    """A repair, and a phase that was set by hand, are treated as moves back."""
    p = PROJECT
    task = "repaired"
    tier = walk(p, task, "medium")
    p.edit(task, "state.json", lambda data: data.update(phase="somewhere"))
    passes(tier("advance", "--to", "verification", "--reason", "user: repair"), "the repair of a damaged phase to verification")
    refused(tier("advance"), "forward on the review from before the repair", "(outdated)")
    p.add(task, VERIFY, PASS, 2)
    passes(tier("advance"), "forward on a new attempt")
    task = "by-hand"
    tier = back_from_resolution(p, task)
    p.edit(task, "state.json", lambda data: data.update(phase="verification", seat="@verify"))
    p.add(task, VERIFY, PASS, 2)
    refused(tier("advance"), "forward after the phase was set by hand", "(outdated)", "changed another way",
            "--to implementation")
    refused(tier("close"), "tier close after the phase was set by hand", "@verify outdated")
    passes(tier("advance", "--to", "implementation"), "back with tier advance")
    passes(tier("advance"), "forward with tier advance")
    p.add(task, VERIFY, PASS, 3)
    passes(tier("advance"), "an attempt written after that counts")


@case
def a_large_packet_enters_implementation_on_a_gate_review_that_counts():
    """A large packet enters implementation only on a gate review that counts; a reason does not go past
    it."""
    p = PROJECT
    task = "gate-needed"
    tier = walk(p, task, "large", stop="technical_review")
    refused(tier("advance", "--reason", "user: go on"), "forward without a gate review, with a reason",
            GATE + " " + NO_PASS + " (absent)", "--reason does not replace it")
    p.review(task, GATE, YES + " (see notes)")
    refused(tier("advance", "--reason", "user: go on"), "forward on an unclear gate review, with a reason", "(unclear)",
            "--reason does not replace it")
    passes(tier("advance", "--to", "resolution", "--reason", "user: decide"), "to resolution with a reason")
    refused(tier("advance", "--to", "implementation", "--reason", "user: build it"),
            "the user's decision into implementation", "--reason does not replace it", "--to technical_review --reason TEXT")
    passes(tier("advance", "--to", "technical_review", "--reason", "user: gate it"), "the user's decision into technical_review")
    p.add(task, GATE, YES, 2)
    passes(tier("advance"), "forward on a clear gate approval")
    passes(tier("advance"), "forward to verification")
    p.add(task, GATE, NO, 3)
    refused(tier("advance", "--to", "implementation"), "a return to implementation after a gate veto", "(negative)",
            "--to resolution --reason TEXT")
    p.edit(task, "state.json", lambda data: data.update(phase="somewhere"))
    refused(tier("advance", "--to", "implementation", "--reason", "user: repair"), "a repair to implementation",
            "--reason does not replace it", "--to technical_review --reason TEXT")
    # The ways on, each recorded: lower the tier; a medium packet is not asked.
    task = "gate-lowered"
    tier = walk(p, task, "large", stop="technical_review")
    passes(tier("set", "medium", "--reason", "user: no gate review needed"), "tier set medium")
    passes(tier("mode", "standalone"), "the mode again")
    passes(tier("advance", "--to", "implementation", "--reason", "user: repair after the lowering"),
           "a medium packet enters implementation without a gate review")


# =====================================================================
# A review written while the move into its phase runs
# =====================================================================
def before_phase(path, text, **more):
    """A write to path just before the move writes state.json."""
    return writes("replace", "state.json", [(path, text)], **more)


def gate_reads(project, task, tier, old, label):
    """old: the gate attempt was written before the packet was back, so it must not count."""
    state = project.reviews(task).get("@gate")
    check((state == "outdated") == old, label + ": tier report", "@gate %s" % state)
    if old:
        refused(tier("advance"), label + ": forward to implementation", "(outdated)")
    else:
        passes(tier("advance"), label + ": forward to implementation")


@case
def a_review_written_while_the_move_runs():
    """A review file that changes while a move runs is on record in both texts, so neither counts as new
    later."""
    p = PROJECT
    task = "gap-before"
    tier = walk(p, task, "large", stop="implementation")
    p.add(task, GATE, YES, 2)
    passes(tier("advance", "--to", "technical_review"), "back to technical_review")
    gate_reads(p, task, tier, True, "an attempt appended before the command")

    task = "gap-first-read"
    tier = walk(p, task, "large", stop="implementation")
    passes(p.tool("advance", "--task", task, "--to", "technical_review",
                  faults={"actions": [before_phase(p.file(task, GATE), attempt(GATE, YES, 2))]}),
           "the move back with an attempt appended after its first read")
    gate_reads(p, task, tier, True, "an attempt appended before state.json has the phase")
    p.add(task, GATE, YES, 3)
    passes(tier("advance"), "an attempt written with the packet in technical_review")

    task = "gap-after-phase"
    tier = walk(p, task, "large", stop="implementation")
    passes(p.tool("advance", "--task", task, "--to", "technical_review",
                  faults={"actions": [before_phase(p.file(task, GATE), attempt(GATE, YES, 2), when="after")]}),
           "the move back with an attempt appended right after the phase is written")
    gate_reads(p, task, tier, True, "an attempt appended before the command ended")

    task = "gap-after"
    tier = walk(p, task, "large", stop="implementation")
    passes(tier("advance", "--to", "technical_review"), "back to technical_review")
    p.add(task, GATE, YES, 2)
    gate_reads(p, task, tier, False, "an attempt appended after the command")

    task = "gap-verify"
    tier = back_from_resolution(p, task)
    passes(p.tool("advance", "--task", task, faults={"actions": [before_phase(p.file(task, VERIFY), attempt(VERIFY, PASS, 2))]}),
           "forward to verification with an attempt appended before the phase is written")
    check(p.reviews(task).get("@verify") == "outdated", "that attempt does not count", str(p.reviews(task)))
    refused(tier("advance"), "forward on it", "(outdated)")
    refused(tier("close"), "tier close on it", "@verify outdated")
    p.add(task, VERIFY, PASS, 3)
    passes(tier("advance"), "an attempt written in verification")

    # The file is replaced while the move runs: both texts are on record.
    task = "gap-replaced"
    tier = back_from_resolution(p, task)
    first = attempt(VERIFY, PASS).lstrip("\n")
    other = attempt(VERIFY, PASS + "\nnotes: another text").lstrip("\n")
    p.write(task, VERIFY, first)
    passes(p.tool("advance", "--task", task, faults={"actions": [before_phase(p.file(task, VERIFY), other, mode="w")]}),
           "forward to verification while another text replaces the review")
    refused(tier("advance"), "forward on the text that replaced it", "(outdated)")
    p.write(task, VERIFY, first)
    refused(tier("advance"), "forward on the first text", "(outdated)")
    p.write(task, VERIFY, first + attempt(VERIFY, PASS, 2))
    passes(tier("advance"), "forward on a new attempt")


# =====================================================================
# A move that was cut off
# =====================================================================
LAST_WRITE_FAILS = {"actions": [fails("tier.json", 2)]}
PHASE_WRITE_FAILS = {"actions": [fails("state.json")]}


def marked(project, task):
    """True while the packet's last move carries the mark of a move that is not finished."""
    return project.moves(task)[-1].get("applied") is False


@case
def a_move_cut_off_at_its_last_write_is_unfinished():
    """A move cut off at its last write is unfinished: the packet is in the phase, and that phase's review
    does not count until the move is finished."""
    p = PROJECT
    task = "cut-gate"
    tier = walk(p, task, "large", stop="implementation")
    code, text = p.tool("advance", "--task", task, "--to", "technical_review", faults={"actions": [
        before_phase(p.file(task, GATE), attempt(GATE, YES, 2)), fails("tier.json", 2)]})
    check(code == 0 and "is not finished" in text and "tier advance --task cut-gate --to technical_review" in text
          and "a @gate review does not count" in text, "the move says that its record is not finished", text)
    check(p.state(task)["phase"] == "technical_review" and marked(p, task), "the move happened and keeps its mark")
    check(p.reviews(task).get("@gate") == "outdated", "its review does not count", str(p.reviews(task)))
    code, text = p.tool("report", "--task", task)
    check("is not finished" in text and "tier advance --task cut-gate --to technical_review" in text,
          "tier report names the command that finishes the move", text)
    passes(tier("mode", "standalone"), "tier mode")
    check(marked(p, task), "tier report and tier mode finish nothing")
    refused(tier("advance"), "forward on the attempt written in the gap", "finished the move into technical_review",
            "(outdated)", "already had on record")
    check(not marked(p, task), "the refused tier advance finished the move")
    refused(tier("advance", "--reason", "user: go on"), "the user's reason on it", "--reason does not replace it")
    p.add(task, GATE, YES, 3)
    passes(tier("advance"), "an attempt written after the move was finished")

    task = "cut-close"
    tier = back_from_resolution(p, task)
    passes(p.tool("advance", "--task", task, faults=LAST_WRITE_FAILS), "forward to verification, cut off")
    p.add(task, VERIFY, PASS, 2)
    refused(tier("close"), "tier close on an attempt written while the move was unfinished",
            "finished the move into verification", "@verify outdated")
    check(not marked(p, task), "the refused tier close finished the move")
    refused(tier("advance", "--to", "verification"), "the same request with nothing to finish", "already in verification")
    p.add(task, VERIFY, PASS, 3)
    passes(tier("close"), "tier close on an attempt written after that")

    task = "cut-same"
    tier = back_from_resolution(p, task)
    passes(p.tool("advance", "--task", task, faults=LAST_WRITE_FAILS), "forward to verification, cut off")
    before = len(p.moves(task))
    code, text = tier("advance", "--to", "verification")
    check(code == 0 and "finished the move into verification" in text and "the move into it is finished" in text,
          "tier advance --to the phase the packet is in finishes the move", text)
    check(not marked(p, task) and len(p.moves(task)) == before and p.state(task)["phase"] == "verification",
          "no second move is recorded")
    p.add(task, VERIFY, PASS, 2)
    passes(tier("advance"), "an attempt written after that")


@case
def a_move_whose_phase_write_fails_did_not_happen():
    """A move whose write of state.json fails did not happen; what its entry recorded stays known."""
    p = PROJECT
    task = "stalled"
    tier = walk(p, task, "large", stop="implementation")
    code, text = p.tool("advance", "--task", task, "--to", "technical_review", faults={"actions": [
        before_phase(p.file(task, GATE), attempt(GATE, YES, 2)), fails("state.json")]})
    check(code != 0 and p.state(task)["phase"] == "implementation" and marked(p, task), "the move did not happen", text)
    check(p.reviews(task).get("@gate") == "passed", "a stalled entry makes no review due", str(p.reviews(task)))
    code, text = tier("advance", "--to", "technical_review")
    check(code == 0 and "finishing the move" in text, "the same request finishes the move", text)
    gate_reads(p, task, tier, True, "the attempt written before the packet was back")

    # What the first try recorded stays known when the same request is typed again.
    first = attempt(GATE, YES).lstrip("\n")
    other = attempt(GATE, YES + "\nnotes: another text").lstrip("\n")
    task = "stalled-gate"
    tier = walk(p, task, "large", stop="implementation")
    p.write(task, GATE, first)
    check(p.tool("advance", "--task", task, "--to", "technical_review", faults=PHASE_WRITE_FAILS)[0] != 0, "the write of state.json fails")
    check(len((p.moves(task)[-1].get("reviews_seen") or {}).get("@gate") or []) == 1, "the stalled entry holds the first text",
          str(p.moves(task)[-1]))
    p.write(task, GATE, other)
    passes(tier("advance", "--to", "technical_review"), "the same request with another text in the file")
    p.write(task, GATE, first)
    gate_reads(p, task, tier, True, "the first text put back")
    p.write(task, GATE, first + attempt(GATE, YES, 2))
    passes(tier("advance"), "a new attempt")

    task = "stalled-other"
    tier = walk(p, task, "large", stop="implementation")
    p.write(task, GATE, first)
    check(p.tool("advance", "--task", task, "--to", "technical_review", faults=PHASE_WRITE_FAILS)[0] != 0, "the write of state.json fails")
    p.write(task, GATE, other)
    passes(tier("advance", "--to", "analysis"), "another request after the stalled one")
    passes(tier("advance"), "forward to technical_review")
    p.write(task, GATE, first)
    refused(tier("advance"), "the text the stalled entry holds", "(outdated)")

    task = "stalled-verify"
    tier = back_from_resolution(p, task)
    first = attempt(VERIFY, PASS).lstrip("\n")
    p.write(task, VERIFY, first)
    check(p.tool("advance", "--task", task, faults=PHASE_WRITE_FAILS)[0] != 0, "the write of state.json fails")
    p.write(task, VERIFY, attempt(VERIFY, PASS + "\nnotes: another text").lstrip("\n"))
    passes(tier("advance"), "the same request with another text in the file")
    p.write(task, VERIFY, first)
    refused(tier("advance"), "the first text put back: forward", "(outdated)")
    refused(tier("close"), "the first text put back: tier close", "@verify outdated")


@case
def a_review_file_that_cannot_be_read():
    """A review file that cannot be read passes no review and stops the move that would record it; the user's
    reason still closes the packet."""
    if os.geteuid() == 0:
        return  # permission bits do not stop the superuser
    p = PROJECT
    task = "unreadable"
    tier = back_from_resolution(p, task)
    target = p.file(task, VERIFY)
    lock = {"on": "replace", "file": "state.json", "nth": 1, "do": "chmod", "when": "after", "path": str(target), "to": 0}
    try:
        code, text = p.tool("advance", "--task", task, faults={"actions": [lock]})
        check(code == 0 and "is not finished" in text, "the move says that its record is not finished", text)
        check(p.state(task)["phase"] == "verification" and marked(p, task), "the move happened and keeps its mark")
        refused(tier("advance"), "tier advance while the file cannot be read", "cannot read", VERIFY,
                "is not finished until it can be read")
        refused(tier("close"), "tier close without a reason while the file cannot be read",
                "is not finished, so its review does not count")
        check(marked(p, task), "neither finished the move")
    finally:
        os.chmod(target, 0o644)
    p.add(task, VERIFY, PASS, 2)
    refused(tier("advance"), "readable again: tier advance finishes the move and refuses the attempt written meanwhile",
            "finished the move into verification", "(outdated)")
    p.add(task, VERIFY, PASS, 3)
    passes(tier("advance"), "an attempt written after the move was finished")

    # A packet is never locked: the user's reason closes it, and the move keeps its mark.
    task = "unreadable-close"
    tier = back_from_resolution(p, task)
    target = p.file(task, VERIFY)
    lock = dict(lock, path=str(target))
    try:
        passes(p.tool("advance", "--task", task, faults={"actions": [
            before_phase(target, attempt(VERIFY, PASS, 2)), lock]}), "forward to verification, the record read fails")
        passes(tier("close", "--reason", "user: close it, the file is lost"), "tier close with the user's reason")
    finally:
        os.chmod(target, 0o644)
    closed = p.record(task)["history"][-1]
    check(closed.get("event") == "close" and closed.get("overrode") == ["@verify"], "the close entry names the review", str(closed))
    check(marked(p, task), "the move the close could not finish keeps its mark")
    check(p.reviews(task).get("@verify") == "outdated", "the attempt written in the gap still reads outdated after the close",
          str(p.reviews(task)))

    # At the first read of a move that records, nothing changes.
    task = "unreadable-first"
    tier = back_from_resolution(p, task)
    target = p.file(task, VERIFY)
    os.chmod(target, 0)
    try:
        refused(tier("advance"), "forward into verification while its review cannot be read", "cannot read", VERIFY)
        check(p.state(task)["phase"] == "implementation" and len(p.moves(task)) == len([m for m in p.moves(task) if "applied" not in m]),
              "nothing changed")
    finally:
        os.chmod(target, 0o644)
    passes(tier("advance"), "the same move once the file can be read")


def cut_into(project, task, level, name, phase):
    """A packet at resolution whose first move back goes straight into a
    review's phase and is cut off there: the second read of the review file
    fails once state.json has the phase."""
    tier = walk(project, task, level)
    code, text = project.tool("advance", "--task", task, "--to", phase, "--reason", "user: review it again",
                              faults={"actions": [fails_read(name, 2)]})
    check(code == 0 and "is not finished" in text and marked(project, task) and project.state(task)["phase"] == phase,
          "%s: the move back into %s is cut off after state.json got the phase" % (task, phase), text)
    return tier


def last_close(project, task):
    """The last close entry of the packet's history, or {}."""
    entries = [entry for entry in project.record(task)["history"] if entry.get("event") == "close"]
    return entries[-1] if entries else {}


@case
def a_close_past_a_move_it_cannot_finish():
    """A close with the user's reason past a move it cannot finish keeps that move as one that took place."""
    p = PROJECT
    why = "user: close it, the file is lost"
    for level, seat, name, phase in (("medium", "@verify", VERIFY, "verification"), ("large", "@audit", AUDIT, "cross_review")):
        gone = fails_read(name, "every")
        # The user's reason closes the packet. The move back is the only one,
        # and it stays a move that took place: its review does not count.
        task = "past-" + level
        tier = cut_into(p, task, level, name, phase)
        refused(p.tool("close", "--task", task, faults={"actions": [gone]}), "tier close without a reason while the file cannot be read",
                "is not finished")
        passes(p.tool("close", "--task", task, "--reason", why, faults={"actions": [gone]}), "tier close with the user's reason")
        move = p.moves(task)[-1]
        check(move.get("applied") is False and move.get("reached") is True,
              "the move keeps its mark, and the record says that state.json held its phase", str(move))
        check(last_close(p, task).get("overrode") == [seat] and last_close(p, task).get("reason") == why,
              "the close entry names the review and the reason", str(last_close(p, task)))
        check(p.reviews(task).get(seat) == "outdated", "readable again after the close: the review still reads outdated",
              str(p.reviews(task)))
        code, text = p.tool("show", "--task", task, "--pr-line")
        check(code == 0 and seat in text, "the PR line names the review the close went past", text)

        # The close is cut off after state.json: a second close needs the reason again.
        task = "past-cut-" + level
        tier = cut_into(p, task, level, name, phase)
        code, text = p.tool("close", "--task", task, "--reason", why,
                            faults={"actions": [gone, fails("tier.json", 1, after="state.json")]})
        check(code != 0 and p.state(task)["phase"] == "closed" and p.record(task)["status"] == "open",
              "the last write of the close fails: state.json is closed, the record is open", text)
        refused(tier("close"), "the close again, without a reason", seat + " outdated")
        check(p.record(task)["status"] == "open", "the record stays open")
        code, text = tier("close")
        check("was closed over it" in text and "Move it there" not in text and "Finish it with" not in text,
              "that refusal names no move for a packet whose state is closed", text[-400:])
        passes(tier("close", "--reason", why), "the close again with the user's reason")
        check(last_close(p, task).get("overrode") == [seat] and last_close(p, task).get("reason") == why,
              "the close entry names the review and the reason", str(last_close(p, task)))
        check(p.reviews(task).get(seat) == "outdated", "the review reads outdated after the close", str(p.reviews(task)))

    # Each write of such a close, cut off.
    level, seat, name, phase = "medium", "@verify", VERIFY, "verification"
    gone = fails_read(name, "every")
    task = "past-first-write"
    tier = cut_into(p, task, level, name, phase)
    code, text = p.tool("close", "--task", task, "--reason", why,
                        faults={"actions": [gone, fails("tier.json", 1, before="state.json")]})
    move = p.moves(task)[-1]
    check(code != 0 and p.state(task)["phase"] == phase and p.record(task)["status"] == "open"
          and move.get("applied") is False and "reached" not in move,
          "the write that keeps the move fails: nothing changed", "%s | %s" % (move, text))
    task = "past-state-write"
    tier = cut_into(p, task, level, name, phase)
    code, text = p.tool("close", "--task", task, "--reason", why, faults={"actions": [gone, fails("state.json")]})
    check(code != 0 and p.state(task)["phase"] == phase and p.record(task)["status"] == "open" and marked(p, task),
          "the write of state.json fails: the packet is still in its phase", text)
    code, text = tier("advance", "--to", phase)
    move = p.moves(task)[-1]
    check(code == 0 and "applied" not in move and "reached" not in move, "readable again: tier advance finishes the move",
          "%s | %s" % (move, text))
    refused(tier("close"), "tier close on the review the move recorded", seat + " outdated")

    # A packet with an earlier round: its first move back was recorded and a
    # new attempt counted. The second move back is the one cut off, so the
    # attempt the first round accepted is the one the close goes past.
    task = "past-second-round"
    tier = back_from_resolution(p, task)
    passes(tier("advance"), "the first round: forward to verification, recorded")
    p.add(task, VERIFY, PASS, 2)
    passes(tier("advance"), "the first round: forward on the new attempt")
    check(p.reviews(task).get(seat) == "passed", "the first round ends on a review that counts", str(p.reviews(task)))
    code, text = p.tool("advance", "--task", task, "--to", phase, "--reason", "user: review it again",
                        faults={"actions": [fails_read(name, 2)]})
    check(code == 0 and "is not finished" in text and marked(p, task) and p.state(task)["phase"] == phase,
          "the second move back is cut off after state.json got the phase", text)
    refused(p.tool("close", "--task", task, faults={"actions": [gone]}), "tier close without a reason, second round",
            "is not finished")
    passes(p.tool("close", "--task", task, "--reason", why, faults={"actions": [gone]}),
           "tier close with the user's reason, second round")
    move = p.moves(task)[-1]
    check(move.get("applied") is False and move.get("reached") is True, "the second move back keeps both marks", str(move))
    check(p.reviews(task).get(seat) == "outdated" and last_close(p, task).get("overrode") == [seat],
          "the attempt the first round accepted reads outdated after the close", "%s | %s" % (p.reviews(task), last_close(p, task)))

    # Control: a move back whose phase state.json never got is no move, also after a close.
    task = "past-stalled"
    tier = walk(p, task, level)
    check(p.tool("advance", "--task", task, "--to", phase, "--reason", "user: review it again", faults=PHASE_WRITE_FAILS)[0] != 0,
          "the write of state.json fails")
    passes(tier("close"), "tier close on the passing review, no reason needed")
    check(p.reviews(task).get(seat) == "passed" and "reached" not in p.moves(task)[-1],
          "a move that never took place makes no review due after the close", "%s | %s" % (p.reviews(task), p.moves(task)[-1]))


# =====================================================================
# One read of each review file per command, the older file first
# =====================================================================
PENDING_VERIFY = "## Final technical review\n\n### Attempt 1\n\nverdict:\n"
PENDING_GATE = "## Pre-coding technical review\n\n### Attempt 1\n\nsufficient_for_coding_model:\n"


def veto_then_approval(project, task, own, own_line, older_line, at):
    """Before the first read of the file `at`: a veto goes into the seat's own
    file, then an approval into its part of the older file. The packet never
    held an approval that counted."""
    return {"actions": [writes("open", at, [(project.file(task, own), attempt(own, own_line))]),
                        writes("open", at, [(project.file(task, OLDER), attempt(OLDER, older_line, 2, part=True))])],
            "count": [own, OLDER]}


@case
def two_files_that_change_during_one_command():
    """Two review files that change during one command give no approval that neither of them held."""
    p = PROJECT
    for at in (OLDER, VERIFY):
        task = "both-close-" + at.split("-")[0]
        tier = walk(p, task, "medium", stop="verification")
        p.write(task, OLDER, PENDING_VERIFY)
        code, text = p.tool("close", "--task", task, faults=veto_then_approval(p, task, VERIFY, VETO, PASS, at))
        check(code == 1 and p.record(task)["status"] == "open", "tier close with both files written before its read of " + at, text)
    for at in (OLDER, GATE):
        task = "both-gate-" + at.split("-")[0]
        tier = walk(p, task, "large", stop="technical_review")
        p.write(task, OLDER, PENDING_GATE)
        code, text = p.tool("advance", "--task", task, faults=veto_then_approval(p, task, GATE, NO, YES, at))
        check(code == 1 and p.state(task)["phase"] == "technical_review",
              "the forward move with both files written before its read of " + at, text)
    task = "both-start"
    env = p.coordinator(task)
    walk(p, task, "medium", stop="implementation", env=env, mode="orchestrator")
    passes(p.tier("set", "large", "--task", task, env=env), "tier set large in implementation")
    passes(p.tier("mode", "orchestrator", "--task", task, env=env), "the mode again")
    p.write(task, OLDER, PENDING_GATE)
    code, text, _, _ = p.start(task, "build", env, veto_then_approval(p, task, GATE, NO, YES, OLDER))
    check(code != 0 and "large builds need" in text, "a coordinated @build start with both files written before its read", text)
    # Control: the older file alone decides while the own file has no attempt.
    task = "both-control"
    tier = walk(p, task, "medium", stop="verification")
    p.write(task, OLDER, "## Final technical review\n\n### Attempt 1\n\nverdict: pass\n")
    passes(p.tool("advance", "--task", task, faults={"count": [VERIFY, OLDER]}), "forward on the older file alone")


def counted(result, label, opens, must_pass=True):
    """The command opened each named file for reading exactly that often."""
    code, text = result
    found = {name: reads_of(text, name) for name in opens}
    check(found == opens, label + ": opens of each file", "%s, wanted %s: %s" % (found, opens, text))
    if must_pass:
        check(code == 0, label + " must pass", text)


def own(task, names):
    """The same names (or counts by name) with the record and the state named
    as this packet's, "<task>/tier.json": other packets' files do not count."""
    def named(name):
        """The name a faults spec takes for a file: the record and the state with their packet folder."""
        return task + "/" + name if name in ("tier.json", "state.json") else name
    if isinstance(names, dict):
        return {named(name): count for name, count in names.items()}
    return [named(name) for name in names]


def measured(text):
    """The JSON line of tier measure."""
    return json.loads(next((line for line in text.splitlines() if line.startswith("{")), "{}"))


@case
def reads_per_command():
    """How often each command opens the record, the state and each review file."""
    p = PROJECT
    task = "reads-raised"
    once = own(task, {GATE: 1, VERIFY: 1, AUDIT: 1, OLDER: 1, OLDER_AUDIT: 1, "tier.json": 1, "state.json": 1})
    every = list(once)
    tier = walk(p, task, "medium", stop="implementation")
    (p.root / "src" / "app.ts").write_text("export const a = 2;\nexport const b = 3;\n")
    # The first measure that sees a code change records the start of coding.
    # It loads the record once more under the packet's lock, for that write
    # alone: what it says about the reviews rests on the first read.
    first = own(task, {"tier.json": 2, "state.json": 1})
    counted(p.tool("measure", "--task", task, faults={"count": list(first)}), "the first tier measure after a code change", first)
    passes(tier("set", "large"), "a raise after coding")
    p.review(task, GATE, YES)
    p.review(task, VERIFY, PASS)
    p.review(task, AUDIT, PASS)
    for label, args in (("tier measure", ("measure", "--task", task)),
                        ("tier show --pr-line", ("show", "--task", task, "--pr-line")),
                        ("tier report", ("report", "--task", task))):
        counted(p.tool(*args, faults={"count": every}), label, once)
    # The push check also lists every packet that is still open, this one
    # among them. The order is: the record; then, for the list, the state
    # and the record again; then the state again for the reviews. So the
    # reviews are judged on the first read of the record and the second of
    # the state, and the list rests on the other two.
    counted(p.tool("measure", "--task", task, "--committed", faults={"count": every}), "tier measure --committed",
            dict(once, **own(task, {"tier.json": 2, "state.json": 2})))
    code, text = p.tool("measure", "--task", task)
    result = measured(text)
    check(result.get("raised_after_coding") is True and result.get("missing_reviews") == [] and result.get("pending_reviews") == [],
          "tier measure: raised after coding, and no review is missing", text)
    # A review file that cannot be read once is not read again by the same
    # command: both lists of tier measure rest on the one failed read.
    for name, seats in ((VERIFY, ["@verify"]), (OLDER, ["@gate", "@verify"]), (OLDER_AUDIT, ["@audit"])):
        code, text = p.tool("measure", "--task", task, faults={"actions": [fails_read(name)], "count": [name]})
        result = measured(text)
        check(code == 0 and result.get("missing_reviews") == seats and result.get("pending_reviews") == seats
              and reads_of(text, name) == 1,
              "tier measure with one failed read of %s: both lists name %s, and the file is opened once" % (name, seats), text)
    code, text = p.tool("measure", "--task", task)
    check(measured(text).get("pending_reviews") == [], "the next tier measure reads the files again", text)
    head = run("git", "rev-parse", "HEAD", cwd=p.root)[1].strip()
    counted(p.tool("set", "medium", "--task", task, "--base", head, "--reason", "user: smaller after all",
                   faults={"count": every}), "tier set with a lowering and a new base", once)
    passes(tier("set", "large"), "the raise again")

    task = "reads-gates"
    env = p.coordinator(task)
    walk(p, task, "medium", stop="verification", env=env, mode="orchestrator")
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    p.review(task, VERIFY, PASS)
    both = own(task, {VERIFY: 1, OLDER: 1, "tier.json": 1, "state.json": 1})
    counted(p.tool("advance", "--task", task, env=seat_env, faults={"count": list(both)}), "a seat's own tier advance", both)
    # The end of a turn is two steps under one lock, each with its own read of
    # the record and the state: the run's result, then the move it asked for.
    # Both rest on one read of each review file.
    counted(p.finish(task, run_id, env, faults={"count": list(both)}), "the end of a review turn with its hand-off",
            own(task, {VERIFY: 1, OLDER: 1, "tier.json": 2, "state.json": 2}))
    check(p.state(task)["phase"] == "resolution", "the hand-off took effect", str(p.state(task)))
    counted(p.tool("close", "--task", task, env=env, faults={"count": list(both)}), "tier close", both)

    task = "reads-record"
    tier = back_from_resolution(p, task)
    both = own(task, {VERIFY: 1, OLDER: 1, "tier.json": 1, "state.json": 1})
    counted(p.tool("advance", "--task", task, faults={"count": list(both)}), "a move that records",
            dict(both, **{VERIFY: 2, OLDER: 2}))
    p.add(task, VERIFY, PASS, 2)
    counted(p.tool("advance", "--task", task, faults={"count": list(both)}), "the forward move out of verification", both)

    task = "reads-build"
    gate = own(task, {GATE: 1, OLDER: 1, "tier.json": 1, "state.json": 1})
    env = p.coordinator(task)
    walk(p, task, "large", stop="implementation", env=env, mode="orchestrator")
    counted(p.tool("build-gate", "--task", task, env=env, faults={"count": list(gate)}), "the question a seat start asks", gate)
    code, text, _, said = p.start(task, "build", env, {"count": list(gate)})
    check(code == 0, "a coordinated @build start on a passing gate review", text)
    counted((code, said), "a coordinated @build start", gate)


# =====================================================================
# One failed read opens nothing
# =====================================================================
RECORDS = ["tier.json", "state.json", GATE, VERIFY, AUDIT, OLDER, OLDER_AUDIT]


def sweep(label, task, command, closed):
    """Runs a command once as it is, then once for each read it makes of the
    packet's record, its state and its review files with that one read
    failing (and once more for a read it did not make, as a control).
    command(faults) gives (exit code, output, what the faults helper said);
    closed(code, output) says whether the result opens nothing."""
    names = own(task, RECORDS)
    code, text, said = command({"count": names})
    check(closed(code, text), label + ": as it is", text)
    for name in names:
        for nth in range(1, (reads_of(said, name) or 0) + 2):
            code, text, _ = command({"actions": [fails_read(name, nth)], "count": names})
            check(closed(code, text), "%s with read %d of %s failing" % (label, nth, name), text)


def tool_command(project, *args, env=None):
    """A tier command as a function of a faults spec, in the shape the sweeps take: (exit code, output,
    output)."""
    def command(faults):
        """Runs the command under the faults spec."""
        code, text = project.tool(*args, env=env, faults=faults)
        return code, text, text
    return command


def gate_outdated_in_implementation(project, task, env=None, mode="standalone"):
    """A large packet in implementation whose gate approval predates a move
    back: it went back to technical_review, was lowered, moved on as a medium
    packet with the user's reason, and was raised again."""
    tier = walk(project, task, "large", stop="implementation", env=env, mode=mode)
    for args in (("advance", "--to", "technical_review"), ("set", "medium", "--reason", "user: smaller"), ("mode", mode),
                 ("advance", "--to", "implementation", "--reason", "user: go on"), ("set", "large"), ("mode", mode)):
        code, text = tier(*args)
        assert code == 0, (args, text)
    return tier


class FaultyTier:
    """While open, the project's scripts/agent-tier.py runs under the faults
    helper, so that TIER_FAULTS reaches the tier script a seat script starts."""

    def __init__(self, project):
        """Remembers the installed tier script and the name it has while the helper stands in front of it."""
        self.script = project.root / "scripts" / "agent-tier.py"
        self.real = project.root / "scripts" / "agent-tier.real.py"

    def __enter__(self):
        """Puts the faults helper in front of the installed tier script."""
        os.replace(self.script, self.real)
        self.script.write_text("import os, runpy, sys\n"
                               "sys.argv = [%r, %r] + sys.argv[1:]\n"
                               "runpy.run_path(%r, run_name='__main__')\n" % (str(FAULTS), str(self.real), str(FAULTS)))
        return self

    def __exit__(self, *exc):
        """Puts the tier script back."""
        os.replace(self.real, self.script)


@case
def one_failed_read_opens_nothing():
    """With any one read failing, no command starts a seat, moves or closes a packet, or calls a review
    passed."""
    p = PROJECT
    # A gate review that does not count: no start of @build, whatever read fails.
    task = "sweep-gate"
    tier = gate_outdated_in_implementation(p, task)
    check(p.reviews(task).get("@gate") == "outdated", "the gate review reads outdated", str(p.reviews(task)))
    gate = own(task, {"tier.json": 1, "state.json": 1, GATE: 1, OLDER: 1})
    counted(p.tool("build-gate", "--task", task, faults={"count": list(gate)}),
            "the question a seat start asks, on a review that does not count", gate, must_pass=False)
    sweep("the question a seat start asks", task, tool_command(p, "build-gate", "--task", task),
          lambda code, text: code != 0 and "ok" not in text.split())
    with FaultyTier(p):
        for name in ("tier.json", "state.json", GATE, OLDER):
            for nth in (1, 2, 3):
                env = dict(p.plain, TIER_FAULTS=json.dumps({"actions": [fails_read(name, nth)]}))
                where = " with read %d of %s failing" % (nth, name)
                stopped(p.seats("check", "build", "--host", "codex", "--task", task, env=env), "check build" + where, STOP)
                stopped(p.seats("resolve", "build", "--task", task, env=dict(env, AGENT_SEAT_LAUNCH="manual")),
                        "the launcher's seat check" + where, STOP)
        env = dict(p.plain, TIER_FAULTS=json.dumps({"actions": [fails_read("tier.json", 2)]}))
        code, got, text = p.launcher("@build", "--task", task, env=env)
        check(code != 0 and not got, "the launcher does not start the Codex program with read 2 of tier.json failing",
              "exit %s: %s" % (code, text[-300:]))

    def told(seat):
        """measure, the PR line and the report all say that the seat's review is not passed."""
        def lists(code, text):
            """True when the command was refused, or its output shows the seat's review as pending and no
            review as missing that is not pending."""
            result = measured(text)
            return code != 0 or (seat in result.get("pending_reviews", [])
                                 and set(result.get("missing_reviews", [])) <= set(result.get("pending_reviews", [])))
        sweep("tier measure", task, tool_command(p, "measure", "--task", task), lists)
        sweep("tier measure --committed", task, tool_command(p, "measure", "--task", task, "--committed"), lists)
        sweep("tier show --pr-line", task, tool_command(p, "show", "--task", task, "--pr-line"),
              lambda code, text: code != 0 or (seat in text and "not passed yet" in text))
        sweep("tier report", task, tool_command(p, "report", "--task", task),
              lambda code, text: code != 0 or seat + " passed" not in text)

    told("@gate")
    task = "sweep-start"
    env = p.coordinator(task)
    gate_outdated_in_implementation(p, task, env=env, mode="orchestrator")

    def start(faults):
        """A coordinated start of @build under a faults spec: (exit code, output, what the command warned
        about)."""
        code, text, _, said = p.start(task, "build", env, faults)
        return code, text, said
    sweep("a coordinated @build start", task, start, lambda code, text: code != 0 and not p.runs(task))

    # A review that does not count: no move past it and no close, whatever read fails.
    task = "sweep-verify"
    tier = back_from_resolution(p, task)
    passes(tier("advance"), "forward to verification")
    check(p.reviews(task).get("@verify") == "outdated", "the review reads outdated", str(p.reviews(task)))
    moves = len(p.moves(task))

    def unchanged(code, text):
        """True when the command was refused and the packet's phase, status and moves are as they were."""
        return (code != 0 and p.state(task)["phase"] == "verification" and p.record(task)["status"] == "open"
                and len(p.moves(task)) == moves)
    sweep("the forward move out of verification", task, tool_command(p, "advance", "--task", task), unchanged)
    sweep("tier close", task, tool_command(p, "close", "--task", task), unchanged)
    told("@verify")

    # A move back that was cut off after state.json got the phase: only the
    # state shows that it took place. When the state cannot be read, nothing
    # says that the review counts.
    task = "sweep-cut"
    cut_into(p, task, "medium", VERIFY, "verification")
    check(p.reviews(task).get("@verify") == "outdated", "the review of the unfinished move reads outdated", str(p.reviews(task)))
    told("@verify")
    moves = len(p.moves(task))
    sweep("tier close past an unfinished move", task, tool_command(p, "close", "--task", task), unchanged)


# =====================================================================
# Every start of @build of a large packet asks for the gate review
# =====================================================================
STOP = "STOP. @build of large packet"


def stopped(result, label, *needles):
    """Expects a command result that is refused and whose output holds every needle."""
    code, text = result
    check(code != 0 and all(needle in text for needle in needles), label + " must stop",
          "exit %s, wanted %s: %s" % (code, list(needles), text))


def build_starts(project, task, word, label, host="codex"):
    """Every way the kit itself opens the @build seat outside a coordinator.
    word: None when the start goes through, else what the stop says."""
    manual = dict(project.plain, AGENT_SEAT_LAUNCH="manual")
    by_hand = project.seats("resolve", "build", "--task", task, env=manual)
    own = project.seats("check", "build", "--host", host, "--task", task)
    if word is None:
        passes(by_hand, label + ": the launcher's seat check")
        passes(own, label + ": check build")
    else:
        stopped(by_hand, label + ": the launcher's seat check", STOP, word)
        stopped(own, label + ": check build", STOP, word, "tier report --task " + task)
    if host == "codex":
        code, got, text = project.launcher("@build", "--task", task)
        check(got == (word is None), label + ": the launcher %s the Codex program" % ("starts" if word is None else "does not start"),
              "exit %s: %s" % (code, text[-300:]))


@case
def a_build_start_asks_for_the_gate_review():
    """Every start of @build the kit makes for a large packet asks for a gate review that counts."""
    p = PROJECT
    task = "start-veto"
    tier = walk(p, task, "large", stop="implementation")
    build_starts(p, task, None, "gate review passed")
    passes(p.seats("resolve", "build", "--task", task), "a lookup of the seat")
    p.add(task, GATE, NO, 2)
    build_starts(p, task, "the latest gate review is negative", "gate review vetoed after the approval")
    passes(p.seats("resolve", "build", "--task", task), "a lookup of the seat is not asked")
    passes(p.seats("check", "verify", "--host", "codex", "--task", task), "another seat is not asked")
    code, got, text = p.launcher("run")
    check(not got, "run for the seat the lock file keeps does not start the Codex program", "exit %s: %s" % (code, text[-300:]))
    refused(tier("close"), "tier close", "@gate negative")
    p.add(task, GATE, YES, 3)
    build_starts(p, task, None, "a gate attempt written in implementation, no move back")

    task = "start-raised"
    tier = walk(p, task, "medium", stop="implementation")
    build_starts(p, task, None, "a medium packet")
    passes(tier("set", "large"), "a raise to large in implementation")
    passes(tier("mode", "standalone"), "the mode again")
    build_starts(p, task, "the latest gate review is absent", "raised to large, no gate review")
    p.review(task, GATE, YES)
    build_starts(p, task, None, "a gate review written there")

    task = "start-lowered"
    tier = walk(p, task, "large", stop="verification")
    p.add(task, GATE, YES + " (see notes)", 2)
    refused(tier("advance", "--to", "implementation"), "a return while the gate review is unclear", "(unclear)")
    passes(tier("set", "medium", "--reason", "user: smaller"), "tier set medium")
    passes(tier("mode", "standalone"), "the mode again")
    passes(tier("advance", "--to", "implementation"), "the return as a medium packet")
    passes(tier("set", "large"), "tier set large")
    passes(tier("mode", "standalone"), "the mode once more")
    build_starts(p, task, "the latest gate review is unclear", "lowered, moved and raised")

    task = "start-state"
    tier = walk(p, task, "large", stop="implementation")
    p.edit(task, "state.json", lambda data: data.update(spec_sufficiency={"sufficient_for_coding_model": "no"}))
    build_starts(p, task, "state.json records that the spec is not sufficient", "state.json says no")

    task = "start-claude"
    tier = walk(p, task, "large", stop="implementation")
    p.add(task, GATE, NO, 2)
    passes(p.seats("set", "build", "--host", "claude", "--task", task, "--reason", "user: build on claude"), "@build moved to Claude")
    stopped(p.seats("check", "build", "--host", "claude", "--task", task), "check build on Claude", STOP, "negative")
    code, text = p.seats("check", "build", "--host", "codex", "--task", task)
    check(code == 1 and "sits on" in text and "gate review" not in text, "asked from the other host: today's answer", text)
    code, got, text = p.launcher("@build", "--task", task)
    check(code == 2 and not got and "gate review" not in text, "the Codex launcher exits 2 for a seat on Claude", text[-300:])

    task = "start-unchecked"
    tier = walk(p, task, "large", stop="implementation")
    script, aside = p.root / "scripts" / "agent-tier.py", p.root / "scripts" / "agent-tier.py.aside"
    os.replace(script, aside)
    try:
        stopped(p.seats("check", "build", "--host", "codex", "--task", task), "check build without the tier script", STOP,
                "the gate review could not be checked")
        stopped(p.seats("resolve", "build", "--task", task, env=dict(p.plain, AGENT_SEAT_LAUNCH="manual")),
                "the launcher's seat check without the tier script", STOP, "the gate review could not be checked")
        passes(p.seats("check", "verify", "--host", "codex", "--task", task), "another seat without the tier script")
    finally:
        os.replace(aside, script)
    passes(p.seats("check", "build", "--host", "codex", "--task", task), "check build with the tier script back")


SECOND = []


def second_project():
    """Another project with the kit installed, made once."""
    if not SECOND:
        SECOND.append(Project("hint"))
    return SECOND[0]


@case
def the_session_hint_asks_for_the_gate_review():
    """The session-start hint for a direct session prints the same stop."""
    q = second_project()  # one open packet: the hint names it
    task = "only"
    walk(q, task, "large", stop="implementation")
    code, text = q.seats("session", "--host", "codex")
    check(code == 0 and "STOP" not in text and "@build" in text, "the hint offers @build on a passing gate review", text)
    q.add(task, GATE, NO, 2)
    code, text = q.seats("session", "--host", "codex")
    check(code == 0 and STOP in text and "the latest gate review is negative" in text, "the hint says STOP on a gate veto", text)


@case
def a_start_is_decided_in_the_launchers_own_project():
    """A start is decided on the packets of the launcher's own project, whatever root the environment
    names."""
    p, other = PROJECT, second_project()
    empty = TMP / "empty-root"
    empty.mkdir()
    task = "root-veto"
    walk(p, task, "large", stop="implementation")
    code, got, text = p.launcher("@build", "--task", task)
    check(got, "the launcher starts @build on a passing gate review (and keeps the seat for run)", text[-300:])
    p.add(task, GATE, NO, 2)
    walk(other, task, "large", stop="implementation")  # a packet of the same name there, its gate review passed
    for label, root in (("another project with a packet of that name", other.root), ("an empty folder", empty),
                        ("this project", p.root)):
        env = dict(p.plain, AGENT_SEATS_PROJECT_ROOT=str(root))
        where = " with AGENT_SEATS_PROJECT_ROOT set to " + label
        for words in (("@build", "--task", task), ("run",)):
            code, got, text = p.launcher(*words, env=env)
            check(code != 0 and not got, "the launcher (%s) does not start the Codex program%s" % (" ".join(words), where),
                  "exit %s: %s" % (code, text[-300:]))
        for script in ("scripts/agent-seats.sh", ".codex/agent-seats.sh"):
            stopped(run(script, "check", "build", "--host", "codex", "--task", task, cwd=p.root, env=env),
                    script + " check build" + where, STOP, "the latest gate review is negative")
    # The other way round: this project's packet may start, whatever the other one holds.
    task = "root-pass"
    walk(p, task, "large", stop="implementation")
    walk(other, task, "large", stop="implementation")
    other.add(task, GATE, NO, 2)
    env = dict(p.plain, AGENT_SEATS_PROJECT_ROOT=str(other.root))
    code, got, text = p.launcher("@build", "--task", task, env=env)
    check(got, "the launcher starts @build of this project's packet", "exit %s: %s" % (code, text[-300:]))
    # Everything the launcher asks the seat script, also after the run, is
    # about this project: a root that holds no such packet changes nothing.
    plain = p.launcher("@build", "--task", task)
    check(plain[1] and GATE in p.given and "No packet yet" not in p.given,
          "the seat's first prompt names the packet's latest gate review", p.given[-400:])
    code, got, text = p.launcher("@build", "--task", task, env=dict(p.plain, AGENT_SEATS_PROJECT_ROOT=str(empty)))
    check(got and code == plain[0] and GATE in p.given and "No packet yet" not in p.given,
          "the seat's first prompt names it as well with the variable set to an empty folder",
          "exit %s, without the variable %s: %s" % (code, plain[0], p.given[-400:]))
    passes(p.seats("check", "build", "--host", "codex", "--task", task, env=env), "check build of this project's packet")
    # A lookup for another project keeps working: the variable is that tool's interface.
    code, text = p.seats("show", "--task", task, env=env)
    check(code == 0, "a roster lookup with the variable set", text)


# =====================================================================
# A coordinated review turn
# =====================================================================
def coordinated(project, task, level="medium", stop="verification"):
    """A packet walked to stop by a coordinating conversation: (its environment, its tier command)."""
    env = project.coordinator(task)
    walk(project, task, level, stop=stop, env=env, mode="orchestrator")
    return env, lambda *args: project.tier(*args, "--task", task, env=env)


def last_run(project, task):
    """The status and the recorded review of the packet's last coordinated run."""
    run_ = project.runs(task)[-1]
    return run_.get("status"), run_.get("review")


@case
def a_coordinated_turn_on_a_copied_attempt():
    """A coordinated turn that leaves a copy of an attempt already on record is no new review."""
    p = PROJECT
    task = "turn-copy"
    env, tier = coordinated(p, task)
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    p.review(task, VERIFY, PASS)
    passes(p.tier("advance", "--task", task, "--to", "implementation", env=seat_env), "the seat sends the packet back")
    passes(p.finish(task, run_id, env), "the end of that turn")
    passes(tier("advance"), "the coordinator moves the packet to verification")
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    with open(p.file(task, VERIFY), "a", encoding="utf-8") as handle:
        handle.write("\n" + attempt(VERIFY, PASS).lstrip("\n"))  # the same attempt once more
    refused(p.tier("advance", "--task", task, env=seat_env), "the seat's own tier advance on a copied attempt", "(outdated)",
            "already had on record")
    code, text = p.finish(task, run_id, env)
    check(code != 0 and last_run(p, task) == ("blocked", "outdated"), "the run ends blocked, review=outdated",
          "%s: %s" % (last_run(p, task), text))
    refused(tier("close"), "tier close", "@verify outdated")
    # The packet is still in the seat's phase: another start is the user's call.
    code, text, _, _ = p.start(task, "verify", env)
    check(code != 0 and "already attempted" in text and "tier retry --task %s --run %s --reason TEXT" % (task, run_id) in text,
          "a second start names the retry command", text)
    passes(tier("retry", "--run", run_id, "--reason", "user: review it again"), "the user's retry")
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    p.add(task, VERIFY, PASS, 2)
    code, text = p.tier("advance", "--task", task, env=seat_env)
    check(code == 0 and "Handoff recorded" in text, "the seat's hand-off on a new attempt is stored", text)
    passes(p.finish(task, run_id, env), "the end of the turn")
    check(last_run(p, task) == ("complete", "passed") and p.state(task)["phase"] == "resolution",
          "the run ends complete, review=passed, and the packet moves", str(last_run(p, task)))
    passes(tier("close"), "tier close")


@case
def a_coordinated_turn_that_writes_the_older_file():
    """The result of a coordinated review turn rests on the file the seat wrote, the older shared file
    included."""
    p = PROJECT
    task = "turn-older"
    env, tier = coordinated(p, task)
    p.write(task, OLDER, "## Final technical review\n")
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    p.add(task, OLDER, PASS, 1, part=True)
    code, text = p.tier("advance", "--task", task, env=seat_env)
    check(code == 0 and "Handoff recorded" in text, "the seat's hand-off on an attempt in the older file", text)
    passes(p.finish(task, run_id, env), "the end of the turn")
    check(last_run(p, task) == ("complete", "passed") and p.state(task)["phase"] == "resolution",
          "an attempt appended to the older file is the review of the turn", str(last_run(p, task)))
    passes(tier("close"), "tier close")

    task = "turn-nothing"
    env, tier = coordinated(p, task)
    p.write(task, OLDER, "## Final technical review\n" + attempt(OLDER, PASS, 1, part=True))
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    code, text = p.finish(task, run_id, env)
    check(code != 0 and last_run(p, task) == ("blocked", "stale"), "a turn that adds nothing ends blocked, review=stale",
          str(last_run(p, task)))

    # A turn the released kit started has one count: its end reads the seat's own file only.
    task = "turn-released"
    env, tier = coordinated(p, task)
    p.write(task, OLDER, "## Final technical review\n")
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    p.edit(task, "orchestration.json", lambda runs: runs[-1].pop("prior_older", None))
    p.add(task, OLDER, PASS, 1, part=True)
    code, text = p.finish(task, run_id, env)
    check(code != 0 and last_run(p, task) == ("blocked", "absent"), "the end of a turn without the second count",
          str(last_run(p, task)))

    # The result of a run rests on the file the seat wrote: an older file that
    # cannot be read stops neither the start nor the end of the turn. The
    # packet check reads both files, so the move waits.
    if os.geteuid() == 0:
        return  # permission bits do not stop the superuser
    task = "turn-locked-older"
    env, tier = coordinated(p, task)
    p.write(task, OLDER, "## Final technical review\n")
    older = p.file(task, OLDER)
    os.chmod(older, 0)
    try:
        code, run_id, seat_env, _ = p.start(task, "verify", env)
        check(code == 0, "a start while the older file cannot be read", str(run_id))
        if code == 0:
            check("prior_older" not in p.runs(task)[-1], "the run holds no count of a file it could not read",
                  str(p.runs(task)[-1]))
            p.add(task, VERIFY, PASS, 1)
            passes(p.finish(task, run_id, env), "the end of the turn")
            check(last_run(p, task) == ("complete", "passed"), "the run ends complete, review=passed",
                  str(last_run(p, task)))
            refused(tier("advance"), "the packet check reads both files", "cannot read", OLDER)
    finally:
        os.chmod(older, 0o644)
    passes(tier("advance"), "readable again: the move")

    # One failed read of the older file at the end of a turn: the run's result
    # and the move it asked for rest on that one read.
    task = "turn-older-fails-once"
    env, tier = coordinated(p, task)
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    p.review(task, VERIFY, PASS)
    code, text = p.tier("advance", "--task", task, env=seat_env)
    check(code == 0 and "Handoff recorded" in text, "the seat's hand-off", text)
    code, text = p.finish(task, run_id, env, faults={"actions": [fails_read(OLDER)], "count": [OLDER]})
    check(reads_of(text, OLDER) == 1 and last_run(p, task) == ("complete", "passed")
          and "Handoff not applied" in text and "cannot read" in text and p.state(task)["phase"] == "verification",
          "the older file is opened once: the run stands on the seat's own file, and the move waits",
          "%s | %s" % (last_run(p, task), text))
    passes(tier("advance"), "the next command reads the file again and moves the packet")


@case
def a_reason_inside_a_seats_own_turn():
    """A reason that a seat gives inside its own coordinated turn moves the packet past none of its
    reviews."""
    p = PROJECT
    task = "turn-reason"
    env, tier = coordinated(p, task, "large")
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    p.review(task, VERIFY, VETO)
    refused(p.tier("advance", "--task", task, "--reason", "the findings are small", env=seat_env),
            "a seat's reason past its own veto into the next seat's phase", "(negative)", "inside a seat's own turn",
            "--to resolution --reason TEXT")
    code, text = p.tier("advance", "--task", task, env=seat_env)
    check(code == 1 and "(negative)" in text and "--to resolution --reason TEXT" in text and "move on without it" not in text,
          "without a reason the seat is told the same two ways, and no way that would be refused", text)
    code, text = p.tier("advance", "--task", task, "--to", "resolution", "--reason", "the user should decide", env=seat_env)
    check(code == 0 and "Handoff recorded" in text, "handing the decision to the user stays", text)
    passes(p.finish(task, run_id, env), "the end of the turn")
    check(last_run(p, task) == ("complete", "negative") and p.state(task)["phase"] == "resolution",
          "a veto is a result, and the packet goes to the user", str(last_run(p, task)))

    # The rule is applied again when the hand-off takes effect: a veto written after the request stops it.
    task = "turn-late-veto"
    env, tier = coordinated(p, task, "large")
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    p.review(task, VERIFY, PASS)
    code, text = p.tier("advance", "--task", task, "--reason", "as agreed", env=seat_env)
    check(code == 0 and "Handoff recorded" in text, "a request on a passing review is stored", text)
    p.add(task, VERIFY, VETO, 2)
    code, text = p.finish(task, run_id, env)
    check("Handoff not applied" in text and "inside a seat's own turn" in text and p.state(task)["phase"] == "verification",
          "the hand-off is not applied past the veto", text)

    # On a medium packet the forward move is the move to the user.
    task = "turn-medium"
    env, tier = coordinated(p, task)
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    p.review(task, VERIFY, VETO)
    code, text = p.tier("advance", "--task", task, "--reason", "the user should decide", env=seat_env)
    check(code == 0 and "Handoff recorded" in text, "medium: the forward move with a reason is the move to the user", text)
    passes(p.finish(task, run_id, env), "the end of the turn")
    check(p.moves(task)[-1].get("overrode") == ["@verify"] and p.state(task)["phase"] == "resolution",
          "the move names the review it went past", str(p.moves(task)[-1]))


@case
def a_coordinated_start_finishes_a_move():
    """The start of a coordinated seat finishes a move that was cut off, so the attempt the seat writes
    counts."""
    p = PROJECT
    task = "turn-cut"
    env, tier = coordinated(p, task)
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    p.review(task, VERIFY, VETO)
    passes(p.tier("advance", "--task", task, "--to", "implementation", env=seat_env), "the seat sends the packet back")
    passes(p.finish(task, run_id, env), "the end of that turn")
    passes(p.tool("advance", "--task", task, env=env, faults=LAST_WRITE_FAILS), "the coordinator's move to verification, cut off")
    check(marked(p, task), "the move keeps its mark")
    code, run_id, seat_env, said = p.start(task, "verify", env)
    check(code == 0 and "finished the move into verification" in said and not marked(p, task),
          "the start of the seat finishes the move and says so on standard error", "%s | %s" % (run_id, said))
    p.add(task, VERIFY, PASS, 2)
    code, text = p.tier("advance", "--task", task, env=seat_env)
    check(code == 0 and "Handoff recorded" in text, "the seat's hand-off", text)
    passes(p.finish(task, run_id, env), "the end of the turn")
    check(last_run(p, task) == ("complete", "passed") and p.state(task)["phase"] == "resolution",
          "the attempt the seat wrote counts", str(last_run(p, task)))

    if os.geteuid() == 0:
        return
    task = "turn-unreadable"
    env, tier = coordinated(p, task)
    code, run_id, seat_env, _ = p.start(task, "verify", env)
    assert code == 0, run_id
    p.review(task, VERIFY, VETO)
    passes(p.tier("advance", "--task", task, "--to", "implementation", env=seat_env), "the seat sends the packet back")
    passes(p.finish(task, run_id, env), "the end of that turn")
    target = p.file(task, VERIFY)
    lock = {"on": "replace", "file": "state.json", "nth": 1, "do": "chmod", "when": "after", "path": str(target), "to": 0}
    try:
        passes(p.tool("advance", "--task", task, env=env, faults={"actions": [lock]}), "the move to verification, the record read fails")
        code, text, _, _ = p.start(task, "verify", env)
        check(code != 0 and "is not finished until it can be read" in text and marked(p, task),
              "no seat is started on a move that cannot be finished", text)
    finally:
        os.chmod(target, 0o644)
    code, run_id, _, _ = p.start(task, "verify", env)
    check(code == 0 and not marked(p, task), "readable again: the start finishes the move", run_id)


# =====================================================================
# A record that cannot be looked up, listed or read is not a missing record
# =====================================================================
class FaultProject(Project):
    """A project in which a faults spec reaches both programs: its two copies
    of the tier script run under the faults helper, and its commands find the
    stand-in python3 first, which puts the helper in front of the seat
    script's program. Without a spec both run undisturbed."""

    def __init__(self, name):
        """Installs the project, then puts the faults helper in front of both copies of the tier script and
        the stand-in python3 first on the path."""
        super().__init__(name)
        for folder in ("scripts", ".codex"):
            script = self.root / folder / "agent-tier.py"
            real = script.with_name("agent-tier.real.py")
            os.replace(script, real)
            script.write_text("import runpy, sys\nsys.argv = [%r, %r] + sys.argv[1:]\n"
                              "runpy.run_path(%r, run_name='__main__')\n" % (str(FAULTS), str(real), str(FAULTS)))
        self.tasks = self.root / ".agents" / "tasks"
        self.log = TMP / (name + ".faults.log")
        self.plain.update(PATH=str(SHIM) + os.pathsep + self.plain["PATH"], FAULTS_LOG=str(self.log))

    def tool(self, *args, env=None, data=None, faults=None):
        """The tier script as the launcher calls it; the helper is already in front of it."""
        env = dict(env or self.plain)
        if faults is not None:
            env["TIER_FAULTS"] = json.dumps(faults)
        return run("python3", "-I", "-S", "scripts/agent-tier.py", *args, cwd=self.root, env=env, data=data)

    def trace(self):
        """The spec part that writes down every lookup, listing and read below the task folder."""
        return {"trace": [str(self.tasks), os.path.realpath(str(self.tasks))]}

    def disturbed(self, spec=None, env=None):
        """The environment of one command with a spec for both programs
        ("in" names the one an action is for); empties the log first."""
        self.log.write_text("")
        env = dict(env or self.plain)
        if spec is not None:
            env.update(SEAT_FAULTS=json.dumps(spec), TIER_FAULTS=json.dumps(spec))
        return env

    def said(self):
        """What the faults helper logged for the last command."""
        return self.log.read_text()

    def answer(self, *args, env=None):
        """A seat script command: (exit code, standard output, standard error)."""
        done = subprocess.run(["scripts/agent-seats.sh"] + [str(part) for part in args], cwd=str(self.root),
                              env=env or self.plain, capture_output=True, text=True, timeout=180, input="")
        return done.returncode, done.stdout.strip(), done.stderr.strip()


FAULTY = {}
KINDS = {"open": "read", "stat": "lookup", "list": "listing", "dir": "folder open", "lock": "lock request"}


def fault_project(name):
    """A FaultProject, made once per name; each holds only the packets its cases need."""
    if name not in FAULTY:
        FAULTY[name] = FaultProject(name)
    return FAULTY[name]


def snapshot(folder):
    """Remembers every file below a folder; the function it gives puts them back."""
    held = {path.relative_to(folder): (path.read_bytes(), path.stat().st_mode & 0o777)
            for path in sorted(folder.rglob("*")) if path.is_file() and not path.is_symlink()}

    def restore():
        """Puts every remembered file back and removes the files that were not there."""
        for path in sorted(folder.rglob("*"), reverse=True):
            if path.is_file() and path.relative_to(folder) not in held:
                path.unlink()
        for name, (data, mode) in held.items():
            target = folder / name
            target.parent.mkdir(parents=True, exist_ok=True)
            if target.exists():
                target.chmod(0o644)
            target.write_bytes(data)
            target.chmod(mode)
    return restore


def traced(project, command):
    """Runs a command once with every lookup, listing and read below the
    project's task folder written down: its result and
    {(program and command, kind, name): how often in one process}."""
    result = command(project.disturbed(project.trace()))
    events = {}
    for line in project.said().splitlines():
        label, _, rest = line.partition(": ")
        bits = rest.split()
        if len(bits) == 4 and bits[0] == "trace":
            key = (label, bits[1], bits[2])
            events[key] = max(events.get(key, 0), int(bits[3]))
    return result, events


def sweep_every(label, project, command, closed, restore=lambda: None, then=None):
    """One run for each single lookup, listing or read below the task folder,
    in the seat script's program and in the tier script, with that one event
    failing. command(env) gives a result; closed(result) says that it opened
    nothing that the undisturbed run keeps shut; then(where, result), when
    given, checks what follows such a run before restore() undoes what the
    run changed. The log must show that the fault fired: a run in which
    nothing failed proves nothing."""
    def detail(result):
        """The reason the rule gave, when it gives one, and the end of the command's output."""
        return (getattr(closed, "why", "") + " | " + str(result)[-400:]).lstrip(" |")

    result, events = traced(project, command)
    check(closed(result), label + ": as it is", detail(result))
    check(len(events) > 2, label + ": the helper saw the command touch the task folder", str(sorted(events)))
    restore()
    for (program, kind, name), count in sorted(events.items()):
        for nth in range(1, count + 1):
            fault = {"on": kind, "file": name, "nth": nth, "do": "fail", "in": program}
            result = command(project.disturbed(dict(project.trace(), actions=[fault])))
            said = project.said()
            where = "%s with %s %d of %s failing in %s" % (label, KINDS[kind], nth, name[1:], program)
            check("%s: %s %d of %s fails" % (program, KINDS[kind], nth, name) in said, where + ": the fault fired", said[-300:])
            check(closed(result), where, detail(result))
            if then is not None:
                then(where, result)
            restore()
    return events


def vetoed_large(project, task):
    """A large packet in implementation whose gate approval got a veto afterwards."""
    tier = walk(project, task, "large", stop="implementation")
    project.add(task, GATE, NO, 2)
    return tier


def not_started(result):
    """A start that did not happen: (exit code, output) of the seat script,
    or (exit code, whether the Codex program got the seat, output) of the launcher."""
    return result[0] != 0 and (len(result) == 2 or not result[1])


@case
def a_start_that_cannot_tell_the_open_packet():
    """A start without --task that cannot tell which packet is open stops @build; another seat goes on with a
    note."""
    p = fault_project("choice")
    task = "only"
    vetoed_large(p, task)
    empty = TMP / "no-project"
    empty.mkdir()
    for script in ("scripts/agent-seats.sh", ".codex/agent-seats.sh"):
        code, text = run(script, "open-packet", cwd=p.root, env=dict(p.plain, AGENT_SEATS_PROJECT_ROOT=str(empty)))
        check(code == 0 and text == task, script + " open-packet names this project's packet with another root in the environment", text)
    other = next(seat for seat in ("verify", "gate", "spec", "audit")
                 if p.seats("resolve", seat)[1].splitlines()[3] in ("claude", "codex"))
    host = p.seats("resolve", other)[1].splitlines()[3]
    state = p.file(task, "state.json")
    good = state.read_text()

    def build_stops(label, *needles):
        """Expects that check build stops with the needles and that the launcher starts no @build."""
        stopped(p.seats("check", "build", "--host", "codex"), "check build, " + label, *needles)
        code, got, text = p.launcher("@build")
        check(code != 0 and not got, "the launcher does not start @build, " + label, "exit %s: %s" % (code, text[-300:]))

    build_stops("the only open packet has a gate veto", STOP)
    damages = (("its state file cannot be read", lambda: state.chmod(0)),
               ("its state file is not JSON", lambda: state.write_text("{ not json\n")),
               ("its state file holds null", lambda: state.write_text("null\n")),
               ("its state file holds a list", lambda: state.write_text("[]\n")),
               ("its state file is a link that leads nowhere",
                lambda: (state.unlink(), state.symlink_to(state.with_name("gone.json")))),
               ("its state file is nested too deep", lambda: state.write_text("[" * 200000 + "]" * 200000 + "\n")))

    def mend():
        """Puts the sound state file back, whatever the damage made of it."""
        if state.is_symlink():
            state.unlink()
        else:
            state.chmod(0o644)
        state.write_text(good)

    for label, damage in damages:
        damage()
        build_stops(label, "STOP", task, "--task")
        code, chosen, told = p.answer("open-packet", "--seat", "build")
        check(code != 0 and not chosen and task in told, "open-packet for @build stops, " + label, told)
        for words in (("open-packet",), ("open-packet", "--seat", other)):
            code, chosen, told = p.answer(*words)
            check(code == 0 and not chosen and task in told and "cannot be read" in told,
                  " ".join(words) + " names no packet and says which one it left out, " + label, "%s | %s" % (chosen, told))
        code, text = p.seats("check", other, "--host", host)
        check(code == 0 and "project roster" in text and task in text and "cannot be read" in text,
              "check %s goes on with the project roster and says which packet it left out, %s" % (other, label), text)
        check("Traceback" not in text and "Traceback" not in told, "no command ends in a traceback, " + label, text[-300:])
        mend()
    build_stops("the state file is back", STOP)
    # A packet folder that is a link whose target is gone may be the open one.
    lost = p.tasks / "lost"
    lost.symlink_to(p.tasks / "gone-folder")
    build_stops("a packet folder that is a link that leads nowhere", "STOP", "lost", "--task")
    lost.unlink()

    # One more open packet that can be read: the damaged one may be open as
    # well, so the readable one is not the only open packet.
    side = "side"
    walk(p, side, "medium", stop="implementation")
    state.write_text("{ not json\n")
    build_stops("one readable open packet beside it", "STOP", task, "--task")
    # Two readable ones are several open packets whatever the damaged one
    # is: the project roster, as without it.
    walk(p, "more", "medium", stop="implementation")
    code, text = p.seats("check", "build", "--host", "codex")
    check(code == 0 and "several open packets" in text, "two readable open packets: the project roster, as before", text)
    state.write_text(good)
    for name in (side, "more"):
        passes(p.tier("close", "--task", name, "--reason", "user: not needed"), "close " + name)

    # A packet that its tier record shows closed is not in the way.
    passes(p.tier("close", "--task", task, "--reason", "user: stop here"), "close with the user's reason")
    state.write_text("{ not json\n")
    code, text = p.seats("check", "build", "--host", "codex")
    check(code == 0 and "project roster" in text and "cannot be read" not in text,
          "a closed packet with a damaged state file is not asked about", text)


@case
def one_failed_lookup_listing_or_read_starts_nothing():
    """With any one lookup, listing or read failing, no start of @build goes ahead."""
    p = fault_project("starts")
    task = "only"
    walk(p, task, "large", stop="implementation")
    code, got, text = p.launcher("@build", "--task", task)
    check(got, "the launcher starts @build on a passing gate review and keeps the packet for run", text[-300:])

    def for_this_packet(result):
        """True when the start went nowhere else: no start at all, or @build on this packet."""
        return started_pairs(p.given) in ([], [("@build", task)])

    # While the gate review counts, a start is allowed. A failure may stop
    # it; it must never send the seat to the project roster or elsewhere.
    for label, words in (("run on a gate review that counts", ("run",)),
                         ("@build --task on a gate review that counts", ("@build", "--task", task)),
                         ("@build on a gate review that counts", ("@build",))):
        p.launcher("@build", "--task", task)
        result = p.launcher(*words)
        check(started_pairs(p.given) == [("@build", task)], "the launcher, %s, starts @build on the packet" % label,
              result[2][-300:])
        sweep_every("the launcher, " + label, p, lambda env, words=words: p.launcher(*words, env=env), for_this_packet,
                    lambda: p.launcher("@build", "--task", task))
    p.launcher("@build", "--task", task)
    p.add(task, GATE, NO, 2)
    commands = (
        ("check build", lambda env: p.seats("check", "build", "--host", "codex", env=env)),
        ("check build --task", lambda env: p.seats("check", "build", "--host", "codex", "--task", task, env=env)),
        ("the launcher's seat check",
         lambda env: p.seats("resolve", "build", "--task", task, env=dict(env, AGENT_SEAT_LAUNCH="manual"))),
        ("the launcher, @build", lambda env: p.launcher("@build", env=env)),
        ("the launcher, run", lambda env: p.launcher("run", env=env)),
    )
    for label, command in commands:
        events = sweep_every(label, p, command, not_started)
        programs = {program.split("/")[0] for program, _, _ in events}
        check(programs == {"seats", "tier"}, label + ": the sweep reached both programs", str(sorted(events)))
    # The launcher asks the seat script which packet a run is for; it does
    # not look the kept packet up by itself.
    p.launcher("run", env=p.disturbed(p.trace()))
    check("argv open-packet --seat build --locked " + task in p.said(), "run hands the kept packet to the seat script",
          p.said()[-400:])


@case
def one_failed_lookup_during_a_tier_command_renews_no_review():
    """With any one lookup, listing or read failing during a tier command, no review counts again and no
    record is written anew."""
    p = fault_project("lookups")
    task = "cut-verify"
    cut_into(p, task, "medium", VERIFY, "verification")
    check(p.reviews(task).get("@verify") == "outdated", "the review of the unfinished move reads outdated", str(p.reviews(task)))
    restore = snapshot(p.tasks)

    def holds(result):
        """The review still does not count, and the packet neither closed nor can be closed without a reason."""
        if p.record(task)["status"] != "open" or p.reviews(task).get("@verify") == "passed":
            return False
        return p.tool("close", "--task", task)[0] != 0

    moves = (("tier set", ("set", "medium")), ("tier advance", ("advance",)),
             ("a move back with the user's reason", ("advance", "--to", "implementation", "--reason", "user: again")),
             ("tier close", ("close",)))
    for label, words in moves:
        def command(env, words=words):
            """The tier command of this round on the packet with the unfinished move."""
            return p.tool(words[0], "--task", task, *words[1:], env=env)

        sweep_every(label, p, command, no_more_than_undisturbed(p, task, command, restore, holds), restore)

    task = "cut-gate"
    cut_into(p, task, "large", GATE, "technical_review")
    check(p.tool("build-gate", "--task", task)[0] != 0, "@build of the packet with the unfinished move back does not start")
    restore = snapshot(p.tasks)

    def gate_holds(result):
        """True while the packet is open and the gate question still refuses a start."""
        return p.record(task)["status"] == "open" and p.tool("build-gate", "--task", task)[0] != 0

    for label, words in (("tier set on the large packet", ("set", "large")),
                         ("a repair of the large packet", ("advance", "--to", "implementation", "--reason", "user: go on"))):
        def command(env, words=words):
            """The tier command of this round on the large packet with the unfinished move back."""
            return p.tool(words[0], "--task", task, *words[1:], env=env)

        sweep_every(label, p, command, no_more_than_undisturbed(p, task, command, restore, gate_holds), restore)


def plain_records(project, task):
    """The records of a packet and the pointer to the active task, with the times taken out, for comparing
    what two runs of one command left; a record that is no JSON reads as the word "unreadable"."""
    def timeless(value):
        """The value with every time replaced by one word."""
        if isinstance(value, dict):
            return {key: "a time" if key == "at" or key.endswith("_at") else timeless(item) for key, item in value.items()}
        return [timeless(item) for item in value] if isinstance(value, list) else value

    found = {}
    for name in PACKET_RECORDS:
        record = project.packet(task) / name
        try:
            found[name] = timeless(json.loads(record.read_text())) if record.is_file() else None
        except ValueError:
            found[name] = "unreadable"
    active = project.tasks / "ACTIVE"
    found["ACTIVE"] = active.read_text() if active.is_file() else None
    return found


def decided(project, task):
    """What a packet's records say that a tier command decides: tier, status, mode and phase, how many moves
    took place, the seats, the run history and the active task. A record that is no JSON reads as "unreadable"."""
    def loaded(name):
        """The record of that name as a value, None when it is not there."""
        record = project.packet(task) / name
        try:
            return json.loads(record.read_text()) if record.is_file() else None
        except ValueError:
            return "unreadable"

    tier, state = loaded("tier.json"), loaded("state.json")
    active = project.tasks / "ACTIVE"
    found = {"seats": loaded("seats.json"), "runs": loaded("orchestration.json"),
             "active": active.read_text() if active.is_file() else None,
             "phase": state.get("phase") if isinstance(state, dict) else state}
    if isinstance(tier, dict):
        history = [entry for entry in tier.get("history") or [] if isinstance(entry, dict)]
        found.update(tier=tier.get("tier"), status=tier.get("status"), mode=tier.get("mode"),
                     moves=sum(1 for entry in history if entry.get("event") == "advance" and entry.get("applied") is not False),
                     closes=sum(1 for entry in history if entry.get("event") == "close"))
    else:
        found["tier"] = tier
    return found


def made_but_unfinished(project, task, result, phase):
    """True for a move that was made and is said to be unfinished: state.json holds the phase the undisturbed
    run reaches, the last move carries the mark of a cut-off move, and the command says that the move is done
    and its record is not finished, without saying that nothing was written. That is how a move ends whose
    last write of the record fails, for any reason: the look at the packet folder before that write is one."""
    try:
        history = json.loads((project.packet(task) / "tier.json").read_text())["history"]
    except (OSError, ValueError, KeyError, TypeError):
        return False
    moves = [entry for entry in history if isinstance(entry, dict) and entry.get("event") == "advance"]
    return ("the move is done, but its record" in result[1] and "nothing was written" not in result[1]
            and decided(project, task)["phase"] == phase and bool(moves) and moves[-1].get("applied") is False)


def folder_not_confirmed(result):
    """True for a refusal that says the packet folder is no longer the one the command locked, with the
    advice that fits: a command that has written by then tells the user to look at the packet before running
    it again, and one that has not says that nothing was written. A command that did its whole job and
    cannot confirm its folder on leaving the lock still reports failure: what it cannot confirm it does not
    report as done."""
    text = result[1]
    return "no longer the folder this command locked" in text and (
        "before you run the command again" in text or "nothing was written there" in text)


def wrote_nothing(text):
    """The programs that say, in the output of one tier command, that they wrote nothing: "tier" for the
    command itself, and "seats" for the seat script it asks for the packet's seats line. The seat script's
    words come inside the warning that the seats are not shown, and are about the packet's seats file."""
    return {"seats" if "the packet's seats are not shown" in line else "tier"
            for line in text.splitlines() if "nothing was written there" in line}


def no_more_than_undisturbed(project, task, command, restore, also=lambda result: True):
    """The rule for one command run with a fault, as a function of its result. The command is first run
    undisturbed, from the state restore() gives. A run with a fault then decides no more than that run:
    - it succeeds only where the undisturbed run succeeds, and then leaves the same records, or a move that
      is made and said to be unfinished;
    - when it fails, each thing a tier command decides (tier, status, mode, phase, moves, seats, run history,
      active task) is as before or as the undisturbed run leaves it; a count may lie between the two, as
      when the record of a cut-off move was finished and the next move was not made;
    - a run that could not confirm its folder says "nothing was written" only when the records are as
      they were, and else tells the user to look at the packet before running the command again (a message);
      the seat script, which the command asks for the packet's seats line, says it of the seats file alone;
    - it gives no traceback, and also(result) holds.
    The function carries the undisturbed result (clean), what that run left (wanted, after) and, after a
    call that gave False, the reason (why)."""
    before, untouched = decided(project, task), plain_records(project, task)
    clean = command(project.disturbed())
    wanted, after = plain_records(project, task), decided(project, task)
    restore()

    def rule(result):
        """True when the run with the fault kept to the rule above."""
        now, left = decided(project, task), plain_records(project, task)

        def on_the_way(key):
            """True for a decided value that is as before, as the undisturbed run leaves it, or a count between."""
            value, low, high = now.get(key), before.get(key), after.get(key)
            if value == low or value == high:
                return True
            return all(type(item) is int for item in (value, low, high)) and min(low, high) <= value <= max(low, high)

        apart = sorted(key for key in set(now) | set(before) | set(after) if not on_the_way(key))
        if "Traceback" in result[1]:
            rule.why = "a traceback"
        elif result[0] != 0 and apart:
            rule.why = "it failed and decided neither what was there nor what the undisturbed run decides: " + ", ".join(apart)
        elif "tier" in wrote_nothing(result[1]) and left != untouched:
            rule.why = "(message) it says that nothing was written, and the packet's records changed"
        elif "seats" in wrote_nothing(result[1]) and left.get("seats.json") != untouched.get("seats.json"):
            rule.why = "(message) the seat script says that nothing was written, and the packet's seats changed"
        elif result[0] != 0 and "no longer the folder this command locked" in result[1] and not folder_not_confirmed(result):
            rule.why = "(message) it could not confirm its folder and does not say to look at the packet before running again"
        elif result[0] == 0 and clean[0] != 0:
            rule.why = "it succeeded where the undisturbed run fails"
        elif result[0] == 0 and left != wanted and not made_but_unfinished(project, task, result, after["phase"]):
            rule.why = "it succeeded and left other records than the undisturbed run: " + ", ".join(
                sorted(name for name in left if left[name] != wanted.get(name)))
        elif not also(result):
            rule.why = "it opened what the undisturbed run keeps shut"
        else:
            rule.why = ""
        return not rule.why
    rule.clean, rule.wanted, rule.after, rule.why = clean, wanted, after, ""
    return rule


@case
def a_tier_command_that_reports_success_did_all_of_it():
    """With any one lookup, listing or read failing during a tier command that the packet allows, the command
    fails, or it leaves exactly what it leaves undisturbed: no success that left out a part of the job."""
    p = fault_project("whole")
    task, large = "moves", "moves-large"
    assert p.tier("set", "medium", "--task", task)[0] == 0 and p.tier("mode", "standalone", "--task", task)[0] == 0
    walk(p, large, "large", stop="technical_review")
    p.review(large, GATE, YES)
    restore = snapshot(p.tasks)
    for label, name, words in (("tier advance", task, ("advance",)), ("tier set", task, ("set", "medium")),
                               ("tier close with the user's reason", task, ("close", "--reason", "user: stop here")),
                               ("tier advance of a large packet into implementation", large, ("advance",))):
        def command(env, name=name, words=words):
            """The tier command of this round on its packet."""
            return p.tool(words[0], "--task", name, *words[1:], env=env)

        whole = no_more_than_undisturbed(p, name, command, restore)
        passes(whole.clean, label + " on a packet that allows it")
        wanted, after = whole.wanted, whole.after
        check(plain_records(p, name) != wanted, label + " changes the packet's records")

        def goes_through(where, result, name=name, wanted=wanted, after=after, command=command):
            """After a run that the fault made fail, the same command with nothing failing does its whole job;
            a move that was left unfinished is finished by the command its note names."""
            if result[0] != 0 and plain_records(p, name) == wanted:
                return  # the whole job is done; the command only could not confirm its folder
            if result[0] != 0:
                passes(command(p.disturbed()), where + ": the command goes through once nothing fails")
            elif plain_records(p, name) != wanted:
                passes(p.tool("advance", "--task", name, "--to", after["phase"]),
                       where + ": the move that was left unfinished is finished by the command its note names")
            else:
                return
            check(decided(p, name) == after, where + ": and decides what the undisturbed run decides", str(decided(p, name)))

        sweep_every(label + " on a packet that allows it", p, command, whole, restore, goes_through)


@case
def a_move_while_a_start_asks_for_the_gate_review():
    """A move made while a start asks gives the start the answer from before the move or the one from after
    it."""
    p = fault_project("between")
    wait = {"HARNESS_KIT_TEST_HOOKS": "1", "AGENT_GUARD_TEST_TIER_LOCK_SECONDS": "1"}
    schedules = (("back to technical_review, with a new approval in before the move records the review", "technical_review", True),
                 ("back to analysis, with a new approval in afterwards", "analysis", False))
    for number, (label, target, during) in enumerate(schedules, 1):
        for route in ("launcher", "check"):
            task = "between-%d-%s" % (number, route)
            vetoed_large(p, task)
            approval = [(p.file(task, GATE), attempt(GATE, YES, 3))]
            inner = dict(wait)
            if during:
                inner["TIER_FAULTS"] = json.dumps({"actions": [writes("open", task + "/" + GATE, approval, nth=2)]})
            at = {"on": "open", "file": task + "/state.json", "nth": 1, "in": "tier/build-gate"}
            actions = [dict(at, do="run", label="the move", cwd=str(p.root), env=inner,
                            command=["python3", "-I", "-S", "scripts/agent-tier.py", "advance", "--task", task, "--to", target,
                                     "--reason", "user: back"])]
            if not during:
                actions.append(dict(writes("open", task + "/state.json", approval), **{"in": "tier/build-gate"}))
            env = p.disturbed({"actions": actions})
            if route == "launcher":
                result = p.launcher("@build", "--task", task, env=env)
            else:
                result = p.seats("check", "build", "--host", "codex", "--task", task, env=env)
            said = p.said()
            where = "%s, %s" % (label, route)
            check("ran the move" in said, where + ": another terminal's move was tried while the start asked", said[-300:])
            # Before the move the review had a veto. Afterwards the question,
            # asked alone, has one answer. The start gives one of the two.
            alone = p.tool("build-gate", "--task", task)[0] == 0
            check(not_started(result) or alone, where + ": no start on a gate review that counted at no moment",
                  "%s | %s" % (str(result)[-300:], said[-300:]))
            check("still holds" in said, where + ": the move waits until the question is answered", said[-300:])


@case
def a_record_that_says_nothing_is_not_a_missing_record():
    """A record or a state that holds null, a value the tier script does not write, or no phase is not a
    missing one: nothing starts, moves or closes on it, and nothing is written over it."""
    p = fault_project("lookups")
    task = "null-record"
    vetoed_large(p, task)
    record = p.file(task, "tier.json")
    good = record.read_text()
    record.write_text("null\n")
    code, text = p.tool("build-gate", "--task", task)
    check(code != 0 and "ok" not in text.split(), "the question a seat start asks, on a tier record that holds null", text)
    code, text = p.tier("set", "large", "--task", task)
    check(code != 0 and record.read_text() == "null\n", "tier set writes no new record over one that holds null", text)
    code, text = p.tier("close", "--task", task)
    check(code != 0 and p.state(task)["status"] != "closed", "tier close does not close past a record that holds null", text)
    stopped(p.seats("check", "build", "--host", "codex", "--task", task), "check build on a record that holds null")
    record.write_text(good)
    manual = dict(p.plain, AGENT_SEAT_LAUNCH="manual")
    for key, value in (("declared", "larg"), ("status", "opn"), ("mode", "orchestratr")):
        p.edit(task, "tier.json", lambda data, key=key, value=value: data.__setitem__(key, value))
        where = " with %s %s in the tier record" % (key, value)
        stopped(p.seats("check", "build", "--host", "codex", "--task", task), "check build" + where, "tier.json")
        for seat in ("build", "verify"):
            stopped(p.seats("resolve", seat, "--task", task, env=manual), "the launcher's seat check for @%s%s" % (seat, where))
        code, got, text = p.launcher("@build", "--task", task)
        check(code != 0 and not got, "the launcher does not start @build" + where, "exit %s: %s" % (code, text[-300:]))
        record.write_text(good)

    # A state file that names no phase after a move that was cut off: whether
    # the move took place is not known, so no review counts.
    task = "no-phase"
    cut_into(p, task, "large", GATE, "technical_review")
    state = p.file(task, "state.json")
    good = state.read_text()
    changes = (("a number as its phase", lambda data: data.__setitem__("phase", 7)),
               ("no phase", lambda data: data.pop("phase")))
    for label, change in changes:
        p.edit(task, "state.json", change)
        code, text = p.tool("build-gate", "--task", task)
        check(code != 0 and "ok" not in text.split(), "the question a seat start asks, on a state file with " + label, text)
        check(p.reviews(task).get("@gate") != "passed", "tier report does not call the gate review passed, " + label,
              str(p.reviews(task)))
        code, text = p.tier("close", "--task", task)
        check(code != 0 and p.record(task)["status"] == "open", "tier close is refused, " + label, text)
        code, text = p.seats("check", "build", "--host", "codex", "--task", task)
        check(code != 0 and "names no phase" in text and "review file cannot be read" not in text,
              "the stop says that the state file names no phase, " + label, text)
        state.write_text(good)
    state.write_text("null\n")
    code, text = p.tool("build-gate", "--task", task)
    check(code != 0 and "ok" not in text.split(), "the question a seat start asks, on a state file that holds null", text)
    # tier set reads the state before it writes anything: one that is there
    # and cannot be used refuses the command, and the record stays as it is.
    kept = p.file(task, "tier.json").read_bytes()
    for label, content in (("holds null", "null\n"), ("holds a list", "[]\n"), ("is not JSON", "{ not json\n")):
        state.write_text(content)
        code, text = p.tier("set", "large", "--task", task)
        check(code != 0 and state.read_text() == content and p.file(task, "tier.json").read_bytes() == kept,
              "tier set is refused and writes nothing while the state file " + label, text)
    state.write_text(good)
    # The ways out stay open. The repair the kit names for a damaged phase
    # moves the packet, and the review it makes due counts with a new attempt.
    p.edit(task, "state.json", lambda data: data.pop("phase"))
    passes(p.tier("advance", "--task", task, "--to", "technical_review", "--reason", "user: repair the phase"),
           "the repair of a state that names no phase")
    check(p.reviews(task).get("@gate") == "outdated" and p.tool("build-gate", "--task", task)[0] != 0,
          "after the repair the gate review is due", str(p.reviews(task)))
    p.add(task, GATE, YES, 2)
    passes(p.tier("advance", "--task", task), "the forward move on a new gate attempt")
    check(p.tool("build-gate", "--task", task)[0] == 0, "and @build of the packet may start")

    # A command that takes the packet on from a state without a phase must
    # not settle the open question in the packet's favour: the move back that
    # may have taken place stays one that did, and its review stays due.
    task = "no-phase-on"
    cut_into(p, task, "large", GATE, "technical_review")
    p.edit(task, "state.json", lambda data: data.pop("phase"))
    code, text = p.tier("advance", "--task", task, "--to", "implementation", "--reason", "user: go on")
    check(code != 0 and "phase" not in p.state(task),
          "a repair straight into implementation is refused while the move back is in doubt", text)
    passes(p.tier("advance", "--task", task, "--to", "verification", "--reason", "user: repair the phase"),
           "a repair that takes the packet past the phase of the move back")
    check(p.reviews(task).get("@gate") == "outdated", "the gate review of the move back is still due after the repair",
          str(p.reviews(task)))
    check(p.tool("build-gate", "--task", task)[0] != 0, "and @build of the packet does not start")
    code, text = p.tier("advance", "--task", task, "--to", "implementation")
    check(code != 0 and p.state(task)["phase"] == "verification", "nor does the packet go back into implementation", text)

    task = "no-phase-shut"
    cut_into(p, task, "large", GATE, "technical_review")
    p.edit(task, "state.json", lambda data: data.pop("phase"))
    passes(p.tier("close", "--task", task, "--reason", "user: stop here"), "a close with the user's reason")
    check(p.reviews(task).get("@gate") == "outdated", "tier report does not call the gate review passed after that close",
          str(p.reviews(task)))


@case
def a_link_that_leads_nowhere_is_not_a_missing_record():
    """A record, a state, a review file or a packet folder that is a link whose target is gone is not a
    missing one."""
    p = fault_project("lookups")
    task = "link-record"
    vetoed_large(p, task)
    record = p.file(task, "tier.json")
    good = record.read_bytes()
    record.unlink()
    record.symlink_to(record.with_name("gone.json"))
    code, text = p.tool("build-gate", "--task", task)
    check(code != 0 and "ok" not in text.split(), "the question a seat start asks, on a tier record that is such a link", text)
    stopped(p.seats("check", "build", "--host", "codex", "--task", task), "check build on a tier record that is such a link")
    code, text = p.tier("set", "large", "--task", task)
    check(code != 0 and record.is_symlink(), "tier set writes no new record over the link", text)
    code, text = p.tier("close", "--task", task)
    check(code != 0 and p.state(task)["status"] != "closed", "tier close does not close the packet as one without a record", text)
    record.unlink()
    record.write_bytes(good)

    task = "link-state"
    cut_into(p, task, "large", GATE, "technical_review")
    state = p.file(task, "state.json")
    good = state.read_bytes()
    state.unlink()
    state.symlink_to(state.with_name("gone.json"))
    code, text = p.tool("build-gate", "--task", task)
    check(code != 0 and "ok" not in text.split(), "the question a seat start asks, on a state file that is such a link", text)
    for label, words in (("tier advance", ("advance", "--task", task)),
                         ("tier close with a reason", ("close", "--task", task, "--reason", "user: stop here"))):
        code, text = p.tier(*words)
        check(code != 0 and state.is_symlink() and p.record(task)["status"] == "open",
              label + " writes no new state over the link", text)
    state.unlink()
    state.write_bytes(good)

    # A review file that is such a link: a move back records what the seat's
    # files hold, so it waits. Recorded as empty, the old attempt would count
    # as a new one once the target is back.
    task = "link-review"
    walk(p, task, "large")
    review = p.file(task, GATE)
    held = review.read_bytes()
    review.unlink()
    review.symlink_to(review.with_name("gone.md"))
    code, text = p.tier("advance", "--task", task, "--to", "technical_review", "--reason", "user: review it again")
    check(code != 0 and p.state(task)["phase"] == "resolution",
          "a move back does not record a review file that is such a link as an empty one", text)
    check(p.reviews(task).get("@gate") != "passed", "tier report does not call a review passed whose file is such a link",
          str(p.reviews(task)))
    review.unlink()
    review.write_bytes(held)

    # A packet folder that is such a link holds records that nobody can reach.
    lost = p.packet("link-folder")
    lost.symlink_to(p.tasks / "gone-folder")
    code, text = p.tool("build-gate", "--task", "link-folder")
    check(code != 0 and "ok" not in text.split(), "the question a seat start asks, on a packet folder that is such a link", text)
    lost.unlink()


@case
def a_roster_that_cannot_be_read_is_not_written_anew():
    """A packet roster that could not be looked up or read is never put aside and written anew."""
    p = fault_project("lookups")
    task = "roster"
    walk(p, task, "medium", stop="implementation")
    seats = p.file(task, "seats.json")
    before = seats.read_bytes()
    restore = snapshot(p.tasks)

    def kept(result):
        """The packet's roster is the file it was, with none put aside as broken;
        and a run in which a lookup, a listing or a read failed changed nothing."""
        aside = sorted(path.name for path in p.packet(task).glob("seats.json.broken-*"))
        failed = " fails" in p.said()
        return seats.read_bytes() == before and not aside and (result[0] != 0) == failed

    sweep_every("use project on a sound packet roster", p,
                lambda env: p.seats("use", "project", "--task", task, "--reason", "user: the project roster", env=env),
                kept, restore)
    # The repair itself stays: a roster that is not JSON is put aside and written anew.
    seats.write_text("{ not json\n")
    passes(p.seats("use", "project", "--task", task, "--reason", "user: repair it"), "use project on a broken roster")
    check(json.loads(seats.read_text()).get("task") == task and any(p.packet(task).glob("seats.json.broken-*")),
          "the broken roster is kept aside and a new one is written")


@case
def a_packet_folder_that_cannot_be_opened_gives_no_unlocked_answer():
    """The gate question gives no answer when the packet folder cannot be opened for its lock."""
    p = fault_project("lookups")
    task = "no-lock"
    walk(p, task, "large", stop="implementation")
    check(p.tool("build-gate", "--task", task)[0] == 0, "the gate question on a passing gate review says ok")
    fault = {"on": "dir", "file": "@" + task, "nth": 1, "do": "fail", "in": "tier/build-gate"}
    env = p.disturbed(dict(p.trace(), actions=[fault]))
    code, text = p.tool("build-gate", "--task", task, env=env)
    check("folder open 1 of @%s fails" % task in p.said(), "the packet folder could not be opened for the lock", p.said()[-300:])
    check(code != 0 and "ok" not in text.split(), "the gate question gives no answer it read without the lock", text)
    env = p.disturbed(dict(p.trace(), actions=[fault]))
    stopped(p.seats("check", "build", "--host", "codex", "--task", task, env=env),
            "check build when the packet folder cannot be opened for the lock", "STOP", "could not be checked")


# =====================================================================
# The packet's lock, the records a command read, and the saved start
# =====================================================================
WAIT = {"HARNESS_KIT_TEST_HOOKS": "1", "AGENT_GUARD_TEST_TIER_LOCK_SECONDS": "0.4"}
HOLDER = ("import fcntl, os, sys, time\nfd = os.open(sys.argv[1], os.O_RDONLY)\nfcntl.flock(fd, fcntl.LOCK_EX)\n"
          "print('held', flush=True)\ntime.sleep(120)\n")
# The records of a packet that the two programs replace as a whole.
PACKET_RECORDS = ("tier.json", "state.json", "seats.json", "orchestration.json")


def lock_fault(kind, task, program):
    """The faults action for one way a packet's lock is not obtained in one
    command of one program; none for the kinds that need no stand-in."""
    if kind == "the folder cannot be opened":
        return [{"on": "dir", "file": "tasks/" + task, "nth": 1, "do": "fail", "in": program}]
    if kind.startswith("the lock request fails with "):
        return [{"on": "lock", "file": "tasks/" + task, "nth": 1, "do": "fail", "errno": kind.split()[-1], "in": program}]
    return []


def held_records(folder):
    """The bytes of each record file of a packet folder; None for one that is not there."""
    return {name: (folder / name).read_bytes() if (folder / name).is_file() else None for name in PACKET_RECORDS}


def without_the_lock(project, task, kind, program, command):
    """Runs command(env) while the packet's lock cannot be obtained in the
    given way: (its result, what the faults helper logged). A folder without
    the read bit keeps its files reachable by name; a second process holds
    the lock for the busy kind."""
    folder = project.packet(task)
    env = project.disturbed({"actions": lock_fault(kind, task, program)})
    env.update(WAIT)
    holder = None
    if kind == "the folder has no read bit":
        folder.chmod(0o311)
    if kind == "another command holds the lock":
        holder = subprocess.Popen([shutil.which("python3", path=BASE["PATH"]), "-I", "-S", "-c", HOLDER, str(folder)],
                                  stdout=subprocess.PIPE, text=True)
        assert holder.stdout.readline().strip() == "held"
    try:
        result = command(env)
    finally:
        folder.chmod(0o755)
        if holder is not None:
            holder.kill()
            holder.wait()
            holder.stdout.close()
    return result, project.said()


# A lock that is not obtained refuses the command, whatever kept it away. The
# error of a failed request only chooses the words. Three errors say that the
# file system gives no file locks for a folder, and the refusal then names
# the way out. Every other error is a request that went wrong: no locks to
# give just now, not for this kind of object or of descriptor, an I/O error,
# a handle that went stale. None of them lets a command go on without the lock.
REQUEST_ERRORS = ("EIO", "ESTALE", "ENOLCK", "EINVAL", "EBADF")
NO_LOCKS_ERRORS = tuple(name for name in ("ENOTSUP", "EOPNOTSUPP", "ENOSYS") if hasattr(errno, name))
NOT_OBTAINED = (("the folder cannot be opened", "the folder has no read bit")
                + tuple("the lock request fails with " + name for name in REQUEST_ERRORS)
                + ("another command holds the lock",))
NO_LOCKS_HERE = tuple("the lock request fails with " + name for name in NO_LOCKS_ERRORS)
WAY_OUT = "a disk that has file locks"


def told_apart(kind, text):
    """True when a refusal names a file system without file locks, with the
    way out, exactly for the errors that say so."""
    return ("no file locks" in text and WAY_OUT in text) == (kind.split()[-1] in NO_LOCKS_ERRORS)


def names_the_lock(text):
    """True when a refusal says that the lock is what kept the command away: the user then knows that the
    packet's records are not the reason, and that the command may be run again."""
    return any(phrase in text for phrase in ("cannot lock", "for locking", "still holds", "no file locks"))


def fired(kind, said):
    """True when the stand-in failure of that kind shows in the log (the two kinds without a stand-in need none)."""
    return not lock_fault(kind, "x", "y") or " fails" in said


@case
def a_command_that_decides_needs_the_packets_lock():
    """A command that decides on a packet's records, or writes them, goes on only with the packet's lock: a
    folder that cannot be opened, a lock request that fails, a file system without file locks and a lock that
    stays busy each refuse it, and nothing is written."""
    p = fault_project("locks")
    small, large = "moves", "asks"
    assert p.tier("set", "medium", "--task", small)[0] == 0 and p.tier("mode", "standalone", "--task", small)[0] == 0
    walk(p, large, "large", stop="implementation")
    restore = snapshot(p.tasks)
    commands = (
        ("tier advance", small, "tier/advance", lambda env: p.tool("advance", "--task", small, env=env),
         lambda entries: p.state(small)["phase"] == "implementation" and p.moves(small)[-1].get("to") == "implementation"),
        ("tier set", small, "tier/set", lambda env: p.tool("set", "medium", "--task", small, env=env),
         lambda entries: p.record(small)["history"][-1].get("event") == "set" and len(p.record(small)["history"]) == entries + 1),
        ("tier close with the user's reason", small, "tier/close",
         lambda env: p.tool("close", "--task", small, "--reason", "user: stop here", env=env),
         lambda entries: p.record(small)["status"] == "closed" and p.state(small)["status"] == "closed"),
        ("tier mode", small, "tier/mode", lambda env: p.tool("mode", "standalone", "--task", small, env=env),
         lambda entries: p.record(small)["history"][-1].get("event") == "mode" and len(p.record(small)["history"]) == entries + 1),
        ("the gate question", large, "tier/build-gate", lambda env: p.tool("build-gate", "--task", large, env=env), None),
        ("a change of the packet's seats", small, "seats/use",
         lambda env: p.seats("use", "codex", "--task", small, "--reason", "user: all on codex", env=env),
         lambda entries: p.file(small, "seats.json").is_file()),
    )
    for label, task, program, command, done in commands:
        before = held_records(p.packet(task))
        entries = len(p.record(task)["history"])
        # With the lock the command is one the packet allows: the control.
        result = command(p.disturbed())
        passes(result, label + ", with the packet's lock")
        if done is None:
            check(result[1].split()[:1] == ["ok"], label + " says ok on a gate review that counts", result[1])
            check(held_records(p.packet(task)) == before, label + " writes nothing")
        else:
            check(done(entries) and held_records(p.packet(task)) != before, label + " did what it was asked", str(result)[-300:])
        restore()
        for kind in NOT_OBTAINED + NO_LOCKS_HERE:
            (code, text), said = without_the_lock(p, task, kind, program, command)
            where = "%s when %s" % (label, kind)
            check(fired(kind, said), where + ": the fault fired", said[-300:])
            check(code != 0 and "Traceback" not in text, where + " is refused", "exit %s: %s" % (code, text[-300:]))
            check("ok" not in text.split(), where + " gives no answer", text[-300:])
            check(held_records(p.packet(task)) == before, where + ": no record of the packet changed", text[-300:])
            check(names_the_lock(text), where + ": the refusal names the lock (message)", text[-300:])
            check(told_apart(kind, text), where + ": only an error that says so is told as a file system without file locks",
                  text[-300:])
            restore()
        # The way back: with the lock, the same command goes through again.
        passes(command(p.disturbed()), label + ", with the packet's lock again")
        restore()


@case
def a_change_of_the_project_roster_needs_its_lock():
    """A command that writes the project roster goes on only with the lock of the roster's folder: a lock
    request that fails refuses it, on a file system without file locks too, and nothing is written."""
    p = fault_project("roster-lock")
    roster = p.root / "docs" / "agent-configs" / "seats.json"
    guide = p.root / "AGENTS.md"
    before = (roster.read_bytes(), guide.read_bytes())

    def change(env):
        """Moves one seat of the project roster to the other host."""
        return p.seats("set", "verify", "--host", "claude", env=env)

    def put_back():
        """The roster and its rendered copy as they were."""
        roster.write_bytes(before[0])
        guide.write_bytes(before[1])

    def failing(errno_name):
        """The environment in which the lock request on the roster's folder fails with that error."""
        return p.disturbed({"actions": [{"on": "lock", "file": "agent-configs", "nth": 1, "do": "fail",
                                         "errno": errno_name, "in": "seats/set"}]})

    # With the lock the change is one the roster allows: the control.
    passes(change(p.disturbed()), "a change of the project roster, with the lock")
    check(roster.read_bytes() != before[0], "the change of the project roster was written")
    put_back()
    for errno_name in REQUEST_ERRORS + NO_LOCKS_ERRORS:
        code, text = change(failing(errno_name))
        where = "a change of the project roster when the lock request fails with " + errno_name
        check(" fails" in p.said(), where + ": the fault fired", p.said()[-300:])
        check(code != 0 and "Traceback" not in text, where + " is refused", "exit %s: %s" % (code, text[-300:]))
        check(("lock request failed" in text) == (errno_name in REQUEST_ERRORS) and told_apart(errno_name, text),
              where + ": the refusal says which of the two it is", text[-300:])
        check((roster.read_bytes(), guide.read_bytes()) == before, where + ": nothing was written", text[-300:])
        put_back()
    passes(change(p.disturbed()), "a change of the project roster, with the lock again")
    put_back()


@case
def a_start_of_build_needs_the_packets_lock_whatever_the_error():
    """A start of @build that the gate review allows is refused when the gate question cannot get the packet's
    lock, whatever error the lock request gives: without the lock the question reads no record of the packet."""
    p = fault_project("between")
    task = "start-nolock"
    walk(p, task, "large", stop="implementation")
    read = re.compile(r"tier/build-gate: trace open @%s/" % re.escape(task))
    routes = (("the launcher", lambda env: p.launcher("@build", "--task", task, env=env)),
              ("check build", lambda env: p.seats("check", "build", "--host", "codex", "--task", task, env=env)))
    for route, start in routes:
        result = start(p.disturbed(p.trace()))
        check(result[0] == 0 and (len(result) == 2 or result[1]), route + ": with the lock, the start goes through",
              str(result)[-300:])
        check(len(read.findall(p.said())) >= 2, route + ": with the lock, the gate question reads the packet's records",
              p.said()[-300:])
        for name in REQUEST_ERRORS + NO_LOCKS_ERRORS:
            kind = "the lock request fails with " + name
            result = start(p.disturbed(dict(p.trace(), actions=lock_fault(kind, task, "tier/build-gate"))))
            said = p.said()
            where = "%s when %s" % (route, kind)
            check("lock request 1 of tasks/%s fails" % task in said, where + ": the fault fired", said[-300:])
            check(not_started(result), where + ": no start without the packet's lock", "%s | %s" % (str(result)[-300:], said[-300:]))
            check(not read.search(said), where + ": the question read no record of the packet", said[-400:])
    passes(p.tool("build-gate", "--task", task), "asked alone afterwards, the gate question")


def lost_note(project, task):
    """The spec that lets a move back run to its end just before a command
    replaces the packet's tier record: what another terminal does between a
    note's read of the record and its write."""
    return {"on": "replace", "file": task + "/tier.json", "nth": 1, "do": "run", "when": "before", "label": "the move",
            "cwd": str(project.root), "env": dict(WAIT, AGENT_GUARD_TEST_TIER_LOCK_SECONDS="1"),
            "command": ["python3", "-I", "-S", "scripts/agent-tier.py", "advance", "--task", task, "--to", "technical_review",
                        "--reason", "user asks another review"]}


@case
def a_packet_record_is_written_only_under_the_packets_lock():
    """The tier script's one writer refuses a record of a packet whose lock the command does not hold, and
    writes it once the lock is held: a command that forgets the lock fails at its first write."""
    p = PROJECT
    task = "guarded-write"
    assert p.tier("set", "medium", "--task", task)[0] == 0
    kit = kit_module()
    kit.configure(str(p.root))
    for name in ("tier.json", "state.json", "orchestration.json"):
        record = p.packet(task) / name
        before = record.read_bytes() if record.is_file() else None
        try:
            kit.write_text(str(record), "{}\n")
            refusal = None
        except kit.TierError as exc:
            refusal = str(exc)
        now = record.read_bytes() if record.is_file() else None
        check(refusal is not None and "does not hold the packet's lock" in refusal and now == before,
              "without the packet's lock the writer refuses " + name, str(refusal))
        with kit.packet_lock(str(p.packet(task))):
            kit.write_text(str(record), "{}\n")
        check(record.read_bytes() == b"{}\n", "with the packet's lock the writer writes " + name)
        if before is None:
            record.unlink()
        else:
            record.write_bytes(before)
    # A file of the packet that is no record is not held back: seats and reviewers write those.
    note = p.packet(task) / "notes.txt"
    kit.write_text(str(note), "x\n")
    check(note.read_text() == "x\n", "a file of the packet that is no record is written without the lock")


@case
def a_note_is_written_only_under_the_packets_lock():
    """tier suggest, tier measure and tier show add their note to the record only while they hold the
    packet's lock. Without it they still print their result and end with exit 0, say in one fixed line that
    the note was not recorded, and write nothing: a note never replaces a record that another command changed
    meanwhile. A move whose own lock request fails while the note is written is refused, so the note's write
    has nothing of it to replace."""
    p = fault_project("notes")
    source = p.root / "src" / "app.ts"
    plain = source.read_text()
    notes = (
        ("tier suggest", "tier/suggest", ("suggest", "--lines", "20"), "Suggested: ", "tier suggest: not recorded (",
         lambda record: record.get("suggested") is not None and record["history"][-1].get("event") == "suggest"),
        ("the first tier measure after a code change", "tier/measure", ("measure",), '"counted_lines"',
         "tier measure: not recorded (",
         lambda record: record.get("coding_started_tier") == "large"),
        ("the first tier show after a code change", "tier/show", ("show",), "task: ", "tier show: not recorded (",
         lambda record: record.get("coding_started_tier") == "large"),
    )
    for number, (label, program, words, result_text, left_out, noted) in enumerate(notes):
        task = "note-%d" % number
        walk(p, task, "large", stop="implementation")
        # A record as it is before any code changed: no coding start on it.
        p.edit(task, "tier.json", lambda record: record.update(coding_started_tier=None, coding_started_at=None))
        source.write_text("export const a = 2;\n")
        restore = snapshot(p.packet(task))
        moves = len(p.moves(task))

        def command(env, words=words, task=task):
            """The note command for the task."""
            return p.tool(words[0], "--task", task, *words[1:], env=env)

        try:
            # With the lock: the note is written, and a move that another
            # terminal tries meanwhile waits and loses nothing.
            code, text = command(dict(p.disturbed({"actions": [lost_note(p, task)]}), **WAIT))
            said = p.said()
            check(code == 0 and result_text in text and noted(p.record(task)), label + " with the lock writes its note",
                  "exit %s: %s" % (code, text[-300:]))
            check("ran the move: exit 1" in said and "still holds" in said,
                  label + ": a move tried during the write waits for the lock", said[-300:])
            check(len(p.moves(task)) == moves, label + ": the record keeps its moves")
            restore()
            # The other way round: this command holds the lock and the
            # move's own lock request gets an error. The move is refused like
            # every command without the lock.
            for name in ("ENOLCK", "EINVAL", NO_LOCKS_ERRORS[0]):
                unlocked = lost_note(p, task)
                every = {"on": "lock", "file": "tasks/" + task, "nth": "every", "do": "fail", "errno": name}
                unlocked["env"] = dict(unlocked["env"], TIER_FAULTS=json.dumps({"actions": [every]}))
                code, text = command(dict(p.disturbed({"actions": [unlocked]}), **WAIT))
                said = p.said()
                where = "%s while a move's lock request fails with %s" % (label, name)
                check("tier/advance: lock request every of tasks/%s fails" % task in said, where + ": the fault fired", said[-300:])
                check(code == 0 and noted(p.record(task)), where + ": the note is written", "exit %s: %s" % (code, text[-300:]))
                check("ran the move: exit 1" in said, where + ": the move is refused", said[-300:])
                check(len(p.moves(task)) == moves, where + ": the record keeps its moves", str(p.moves(task)[-1:]))
                restore()
            for kind in NOT_OBTAINED + NO_LOCKS_HERE:
                before = held_records(p.packet(task))
                (code, text), said = without_the_lock(
                    p, task, kind, program,
                    lambda env: command(dict(env, TIER_FAULTS=json.dumps(
                        {"actions": lock_fault(kind, task, program) + [lost_note(p, task)]}))))
                where = "%s when %s" % (label, kind)
                check(fired(kind, said), where + ": the fault fired", said[-300:])
                check(code == 0 and result_text in text and "Traceback" not in text, where + " still prints its result",
                      "exit %s: %s" % (code, text[-300:]))
                check(left_out in text, where + " says in its fixed line that the note was not recorded", text[-300:])
                check(held_records(p.packet(task)) == before and "ran the move" not in said,
                      where + ": nothing was written, so nothing another command wrote can be lost", said[-300:])
                # The move back that the old note undid: made now, it stays.
                passes(p.tool("advance", "--task", task, "--to", "technical_review", "--reason", "user asks another review"),
                       where + ": the move back afterwards")
                check(len(p.moves(task)) == moves + 1 and p.reviews(task).get("@gate") == "outdated"
                      and p.tool("build-gate", "--task", task)[0] != 0,
                      where + ": the move back is on record and the gate review is due", str(p.reviews(task)))
                restore()
        finally:
            source.write_text(plain)


@case
def a_move_back_is_not_replaced_by_a_command_without_the_lock():
    """Two commands whose lock requests fail never write one over the other. A move back that reported success
    stays on record, its gate review stays due, and @build does not start on the review from before the move."""
    p = fault_project("locks")
    task = "unlocked"
    walk(p, task, "large", stop="implementation")
    moves = len(p.moves(task))
    restore = snapshot(p.tasks)
    back = ("advance", "--task", task, "--to", "technical_review", "--reason", "user asks another review")
    for name in REQUEST_ERRORS[2:] + NO_LOCKS_ERRORS:
        every = {"on": "lock", "file": "tasks/" + task, "nth": "every", "do": "fail", "errno": name}
        # The move back runs where the first command would be between its
        # read of the record and its write. Its own lock request fails alike.
        meanwhile = {"on": "replace", "file": task + "/tier.json", "nth": 1, "when": "before", "do": "run", "in": "tier/set",
                     "label": "the move", "cwd": str(p.root), "env": dict(WAIT, TIER_FAULTS=json.dumps({"actions": [every]})),
                     "command": ["python3", "-I", "-S", "scripts/agent-tier.py"] + list(back)}
        code, text = p.tool("set", "large", "--task", task, env=p.disturbed({"actions": [dict(every, **{"in": "tier/set"}), meanwhile]}))
        said = p.said()
        where = "tier set while every lock request fails with " + name
        check("tier/set: lock request every of tasks/%s fails" % task in said, where + ": the fault fired", said[-300:])
        check(code != 0 and "Traceback" not in text, where + " is refused", "exit %s: %s" % (code, text[-300:]))
        moved = "ran the move: exit 0" in said
        check(not moved or len(p.moves(task)) == moves + 1, where + ": a move back that reported success is on record",
              str(p.moves(task)[-1:]))
        code, got, text = p.launcher("@build", "--task", task)
        check(not (moved and got), where + ": no start of @build after a move back that went through", text[-300:])
        restore()
        code, text = p.tool(*back, env=p.disturbed({"actions": [every]}))
        check(" fails" in p.said() and code != 0 and len(p.moves(task)) == moves,
              "the move back alone is refused when its lock request fails with " + name, "exit %s: %s" % (code, text[-300:]))
        restore()
    passes(p.tool(*back), "with the lock, the move back")
    check(len(p.moves(task)) == moves + 1 and p.reviews(task).get("@gate") == "outdated"
          and p.tool("build-gate", "--task", task)[0] != 0, "the move back is on record and the gate review is due",
          str(p.reviews(task)))
    code, got, text = p.launcher("@build", "--task", task)
    check(not got, "and @build does not start until a new gate review counts", text[-300:])


def saved_start(project):
    """The launcher's saved start as its lines, without the time."""
    lock = project.root / ".codex-mode-lock"
    return [line for line in lock.read_text().splitlines() if not line.startswith("updated_at=")]


def started_pairs(given):
    """(seat, packet or None) of every start the stand-in Codex program got."""
    return [(seat, task or None) for seat, task in
            re.findall(r"SEAT LOCK: (@\w+) · phase \w+(?: · packet ([a-z0-9-]+))?", given)]


@case
def a_saved_start_is_read_once_and_whole():
    """run reads the saved seat and packet in one read. A read that fails, or a file that cannot be used,
    stops it; another start that saves its own choice meanwhile never gives run the seat of one start with
    the packet of the other."""
    p = fault_project("saved")
    lock = p.root / ".codex-mode-lock"
    first, second = "kept", "other"
    walk(p, first, "large", stop="implementation")
    code, got, text = p.launcher("@build", "--task", first)
    check(got and saved_start(p)[-2:] == ["seat=build", "task=" + first], "the start saves its seat and packet", str(saved_start(p)))
    saved = lock.read_text()
    p.add(first, GATE, NO, 2)
    walk(p, second, "large", stop="implementation")

    # A stand-in sed: the released launcher read the packet with one, in a
    # read of its own. It fails that read, or lets another start run first.
    shim = TMP / "sed-shim"
    shim.mkdir(exist_ok=True)
    seen = TMP / "sed.log"
    (shim / "sed").write_text(
        '#!/bin/bash\n'
        'if [[ "${2:-}" == \'s/^task=//p\' && -n "${SED_PLAN:-}" ]]; then\n'
        '  echo "the read of the saved packet" >> "$SED_LOG"\n'
        '  if [[ "$SED_PLAN" == fail ]]; then exit 1; fi\n'
        '  ( eval "$SED_PLAN" ) >> "$SED_LOG" 2>&1\n'
        'fi\n'
        'exec /usr/bin/sed "$@"\n')
    (shim / "sed").chmod(0o755)
    other_start = [".codex/codex-mode.sh", "@verify", "--task", second]
    stub_env = {"PATH": str(STUB) + os.pathsep + p.plain["PATH"], "STUB_LOG": str(TMP / "codex.log"), "CODEX_SKIP_CLOSEOUT": "1"}

    def launch(label, plan=None, faults=None, words=("run",)):
        """One launcher run with a plan for the stand-in sed and, or, a faults
        spec for the seat script's program: (exit code, the starts it made,
        output, whether a disturbance was reached)."""
        seen.write_text("")
        env = p.disturbed(faults)
        env.update(PATH=str(shim) + os.pathsep + env["PATH"], SED_LOG=str(seen))
        if plan:
            env["SED_PLAN"] = plan
        code, got, text = p.launcher(*words, env=env)
        said = p.said()
        reached = "the read of the saved packet" in seen.read_text() or " fails" in said or "ran the other start" in said
        return code, started_pairs(p.given), text, reached

    read_fails = {"actions": [{"on": "open", "file": ".codex-mode-lock", "nth": 1, "do": "fail"}]}
    swap = {"actions": [{"on": "open", "file": ".codex-mode-lock", "nth": 1, "do": "run", "label": "the other start",
                         "cwd": str(p.root), "timeout": 120, "env": stub_env, "command": other_start}]}
    swap_plan = "cd %s && env -u SED_PLAN %s" % (shlex.quote(str(p.root)), " ".join(other_start))

    # The other packet's gate review is passed: a start of @build for it is
    # one the kit would make, and still not the one that was saved.
    code, pairs, text, reached = launch("undisturbed")
    check(code != 0 and not pairs and STOP in text and first in text, "run asks for the saved packet's gate review", text[-300:])
    # One read is the rule itself: a second one, whoever makes it, could see
    # another start's choice. Every program the run starts reports its reads.
    launch("the reads are counted", faults={"count": [".codex-mode-lock"]})
    reads = [int(count) for count in re.findall(r"reads of \.codex-mode-lock: (\d+)", p.said())]
    check(sum(reads) == 1, "one run reads the saved start once", "%s | %s" % (reads, p.said()[-300:]))
    code, pairs, text, reached = launch("another start meanwhile", plan=swap_plan, faults=swap)
    check(reached, "another start saved its choice while run read the saved start", text[-300:])
    check(("@build", second) not in pairs and ("@build", None) not in pairs,
          "run never starts the saved seat with another start's packet", "%s | %s" % (pairs, text[-300:]))
    check(saved_start(p)[-2:] == ["seat=verify", "task=" + second], "the other start's choice is the saved one", str(saved_start(p)))
    lock.write_text(saved)

    # Both gate reviews vetoed: nothing may start @build, whatever is read.
    p.add(second, GATE, NO, 2)
    for label, words in (("run", ("run",)), ("run --task", ("run", "--task", first))):
        code, pairs, text, reached = launch(label, plan="fail", faults=read_fails, words=words)
        check(reached, label + ": the read of the saved start failed", text[-300:])
        check(code != 0 and not pairs, label + " starts nothing when the saved start cannot be read", "%s | %s" % (pairs, text[-300:]))
    code, pairs, text, reached = launch("the read fails", faults=read_fails)
    check(code != 0 and not pairs and ".codex-mode-lock" in text and "codex-mode.sh @" in text and STOP not in text,
          "run says that the saved start could not be read and how to go on", text[-300:])

    def state(label, make, undo, stops=True):
        """One state of the saved start, the run on it, and the file put back."""
        make()
        try:
            code, pairs, text, reached = launch(label)
        finally:
            undo()
        if stops:
            # It stops because of the saved start, and says so: not because
            # the packet it happened to choose has a veto.
            check(code != 0 and not pairs and "Traceback" not in text and ".codex-mode-lock" in text and STOP not in text,
                  "run stops when " + label, "%s | %s" % (pairs, text[-300:]))
        return code, pairs, text

    def rewrite(text):
        """A function that writes the saved start anew with this text."""
        return lambda: lock.write_text(text)

    def away():
        """Removes whatever sits at the saved start's path."""
        if lock.is_dir() and not lock.is_symlink():
            lock.rmdir()
        else:
            lock.unlink()

    back = rewrite(saved)
    state("the saved start cannot be read", lambda: lock.chmod(0), lambda: lock.chmod(0o644))
    state("the saved start names a packet id that is none", rewrite(saved.replace("task=" + first, "task=../" + first)), back)
    state("the saved start names a seat that is none", rewrite(saved.replace("seat=build", "seat=boss")), back)
    state("the saved start names the user's own seat", rewrite(saved.replace("seat=build", "seat=owner")), back)
    state("the saved start names a flow that is none", rewrite(saved.replace("flow=full_flow", "flow=sideways")), back)
    state("the saved start holds no seat and no mode", rewrite("flow=full_flow\n"), back)
    state("the saved start is empty", rewrite(""), back)
    state("the saved start is not text", lambda: lock.write_bytes(b"seat=build\n\xff\xfe\n"), back)
    state("the saved start is a folder", lambda: (away(), lock.mkdir()), lambda: (away(), back()))
    state("the saved start is a link that leads nowhere", lambda: (away(), lock.symlink_to(p.root / "gone-lock")),
          lambda: (away(), back()))
    # Kept as before: no saved start gives the default seat, and a saved
    # start that names no packet lets the seat script choose one.
    code, pairs, text = state("there is no saved start", away, back, stops=False)
    check(code == 0 and pairs == [("@gate", None)], "without a saved start run opens the default seat", "%s | %s" % (pairs, text[-300:]))
    older = "".join(line + "\n" for line in saved.splitlines() if not line.startswith("task="))
    code, pairs, text = state("an older saved start names no packet", rewrite(older), back, stops=False)
    check(code == 0 and pairs == [("@build", None)] and "several open packets" in text,
          "a saved start without a packet follows the seat script's choice, as before", "%s | %s" % (pairs, text[-300:]))
    code, pairs, text = state("a saved start from before seats", rewrite("mode=coding\nflow=full_flow\n"), back, stops=False)
    check(code == 0 and pairs == [("@build", None)], "a saved start that holds only a mode names its seat, as before",
          "%s | %s" % (pairs, text[-300:]))
    code, pairs, text, reached = launch("the saved start is back")
    check(code != 0 and not pairs and STOP in text, "with the saved start back, run asks for its packet's gate review", text[-300:])
    # A saved packet whose path holds something that is no folder is not "no
    # saved packet": run does not go on to a packet the seat script would
    # choose. The saved seat is @verify, which no gate review stops: with a
    # sound saved packet run starts it.
    for_verify = saved.replace("seat=build", "seat=verify")
    code, pairs, text = state("the saved start names @verify and a sound packet",
                              rewrite(for_verify.replace("task=" + first, "task=" + second)), back, stops=False)
    check(code == 0 and pairs == [("@verify", second)], "run starts the saved @verify for its sound saved packet",
          "%s | %s" % (pairs, text[-300:]))
    odd = p.tasks / "wrong-kind"
    code, pairs, text = state("the saved packet's path holds a file",
                              lambda: (odd.write_text("a file where a packet folder belongs\n"),
                                       lock.write_text(for_verify.replace("task=" + first, "task=" + odd.name))),
                              lambda: (odd.unlink(), back()), stops=False)
    check(code != 0 and not pairs and "Traceback" not in text, "run starts nothing when the saved packet's path holds a file",
          "%s | %s" % (pairs, text[-300:]))

    # A start replaces the saved start in one step: a reader that opened it
    # before still reads one whole saved start, never a part of the new one.
    with open(lock, encoding="utf-8") as handle:
        p.launcher("@verify", "--task", second)
        check(handle.read() == saved, "a reader that opened the saved start before another start reads the old one whole")
    check(saved_start(p)[-2:] == ["seat=verify", "task=" + second], "and the new start is saved", str(saved_start(p)))
    code, got, text = p.launcher("status")
    check("Locked seat: @verify" in text and "Locked packet: " + second in text, "status shows the saved start", text[-300:])


@case
def a_phase_the_kit_does_not_write_names_no_phase():
    """A state whose phase is an empty text, blank, or a name the kit does not write cannot say whether a
    move that was cut off took place: no review counts, no start and no close go on without the user's
    reason, and the packet can still be taken on."""
    p = fault_project("phases")
    task = "cut-large"
    walk(p, task, "large")
    code, text = p.tool("advance", "--task", task, "--to", "technical_review", "--reason", "user: review it again",
                        faults=LAST_WRITE_FAILS)
    check(code == 0 and marked(p, task) and p.state(task)["phase"] == "technical_review",
          "the move back is cut off after state.json got the phase", text)
    restore = snapshot(p.packet(task))

    def with_phase(value):
        """The packet as it was after the cut, with this phase in its state."""
        restore()
        p.edit(task, "state.json", lambda state: state.update(phase=value))

    def last():
        """The packet's last advance entry."""
        return p.moves(task)[-1]

    for value in ("", " ", "\t", "not-a-phase", "Technical_Review", "technical_review ", "closed "):
        where = "phase %r" % value
        with_phase(value)
        code, text = p.tool("build-gate", "--task", task)
        check(code == 1 and text.split()[:1] == ["phase"], where + ": the gate question says that the phase is not known", text)
        stopped(p.seats("check", "build", "--host", "codex", "--task", task), where + ": check build", STOP)
        code, got, text = p.launcher("@build", "--task", task)
        check(code != 0 and not got, where + ": the launcher does not start @build", text[-300:])
        check(p.reviews(task).get("@gate") != "passed", where + ": the report does not call the gate review passed", str(p.reviews(task)))
        before = held_records(p.packet(task))
        for label, words in (("tier advance", ("advance",)),
                             ("a repair into implementation with a reason", ("advance", "--to", "implementation", "--reason", "user: go on")),
                             ("tier close without a reason", ("close",))):
            code, text = p.tool(words[0], "--task", task, *words[1:])
            check(code != 0 and held_records(p.packet(task)) == before, "%s: %s is refused and writes nothing" % (where, label),
                  "exit %s: %s" % (code, text[-300:]))
        # Two ways on, and each keeps on record that the move may have taken place.
        passes(p.tool("advance", "--task", task, "--to", "technical_review", "--reason", "user: review again"),
               where + ": a repair into the review's phase")
        check(p.state(task)["phase"] == "technical_review" and p.moves(task)[-2].get("reached") is True
              and p.reviews(task).get("@gate") == "outdated",
              where + ": the repair records that the move in doubt took place, and the review stays due", str(p.moves(task)[-2:]))
        with_phase(value)
        passes(p.tool("close", "--task", task, "--reason", "user: stop here"), where + ": a close with the user's reason")
        check(last().get("reached") is True and p.reviews(task).get("@gate") == "outdated",
              where + ": the close records that the move in doubt took place, and the review stays outdated", str(last()))
    # The phase the move gave is a phase: the move took place and is unfinished.
    with_phase("technical_review")
    code, text = p.tool("build-gate", "--task", task)
    check(code == 1 and text.split()[:1] == ["outdated"], "with the move's own phase the gate review reads outdated", text)
    # A phase of another tier's path is a phase the kit writes: a packet that
    # was lowered while it sat in a large packet's phase is not in doubt.
    lowered = "cut-lowered"
    walk(p, lowered, "large")
    passes(p.tool("advance", "--task", lowered, "--to", "technical_review", "--reason", "user: review it again"), "a move back")
    passes(p.tier("set", "medium", "--task", lowered, "--reason", "user: smaller after all"), "the tier lowered in technical_review")
    check(p.state(lowered)["phase"] == "technical_review", "the packet sits in a phase that is not on its tier's path")
    passes(p.tool("advance", "--task", lowered, "--to", "implementation", "--reason", "user: go on"),
           "a packet in a phase off its tier's path is repaired as before")
    passes(p.tool("close", "--task", lowered, "--reason", "user: stop here"), "and closed as before")


@case
def something_else_at_a_packets_path_is_not_a_missing_packet():
    """A file, or a link that leads nowhere, where a packet folder or the task folder belongs is not "no
    packet": the gate question, the seat check and the launcher stop on it. A task that has no packet yet
    is still asked about nothing."""
    p = fault_project("kinds")
    task = "real"
    vetoed_large(p, task)
    tasks = p.tasks

    def all_stop(label, name, launcher_words):
        """Expects that the gate question, check build and the launcher refuse."""
        code, text = p.tool("build-gate", "--task", name)
        check(code != 0 and "ok" not in text.split(), label + ": the gate question gives no ok", "exit %s: %s" % (code, text[-300:]))
        code, text = p.seats("check", "build", "--host", "codex", "--task", name)
        check(code != 0 and "ok: @build" not in text and "Traceback" not in text, label + ": check build --task stops", text[-300:])
        code, got, text = p.launcher(*launcher_words)
        check(code != 0 and not got and "Traceback" not in text, label + ": the launcher starts no @build", text[-300:])

    # A task that has no packet yet: nothing to ask, as before.
    code, text = p.tool("build-gate", "--task", "new-one")
    check(code == 0 and text.split()[:1] == ["ok"], "a task without a packet folder is not asked about", text)
    code, text = p.seats("check", "build", "--host", "codex", "--task", "new-one")
    check(code == 0 and "no packet new-one yet" in text, "check build for a task without a packet follows the project roster", text)
    # Side files in the task folder are not packets and are left out, as before.
    (tasks / "notes").write_text("not a packet\n")
    stopped(p.seats("check", "build", "--host", "codex"), "check build beside a side file still finds the only open packet", STOP)
    (tasks / "notes").unlink()

    odd = tasks / "odd"
    odd.write_text("a file where a packet folder belongs\n")
    all_stop("a file at a packet's path", "odd", ("@build", "--task", "odd"))
    odd.unlink()
    odd.symlink_to(tasks / "gone-folder")
    all_stop("a link that leads nowhere at a packet's path", "odd", ("@build", "--task", "odd"))
    odd.unlink()

    aside = tasks.with_name("tasks.aside")
    os.replace(tasks, aside)
    try:
        for label, make in (("a file where the task folder belongs", lambda: tasks.write_text("not a folder\n")),
                            ("a link that leads nowhere where the task folder belongs",
                             lambda: tasks.symlink_to(tasks.with_name("gone-tasks")))):
            make()
            try:
                all_stop(label, task, ("@build", "--task", task))
                code, text = p.seats("check", "build", "--host", "codex")
                check(code != 0 and "ok: @build" not in text and "Traceback" not in text, label + ": check build stops", text[-300:])
                code, got, text = p.launcher("@build")
                check(code != 0 and not got, label + ": the launcher starts no @build without a task", text[-300:])
            finally:
                tasks.unlink()
    finally:
        os.replace(aside, tasks)
    stopped(p.seats("check", "build", "--host", "codex", "--task", task), "with the task folder back, the veto stops the start", STOP)
    # The task folder turns out to be no folder at the listing, after the
    # lookup found one: that is not "no packets" either.
    odd_listing = {"actions": [{"on": "list", "file": ".agents/tasks", "nth": 1, "do": "fail", "errno": "ENOTDIR",
                                "in": "seats/check"}]}
    code, text = p.seats("check", "build", "--host", "codex", env=p.disturbed(odd_listing))
    check(" fails" in p.said(), "the listing of the task folder says that it is no folder", p.said()[-300:])
    check(code != 0 and "ok: @build" not in text and "Traceback" not in text,
          "a task folder that is no folder at the listing stops check build", text[-300:])


@case
def no_yes_or_no_lookup_is_left_in_the_two_programs():
    # A lookup that answers yes or no reads every failure as "not there".
    # Both programs ask what sits at a path through their one lookup function.
    """Neither program holds a lookup that answers yes or no."""
    pattern = re.compile(r"os\.path\.(exists|lexists|isfile|isdir|islink)\b|\.(exists|is_dir|is_file|is_symlink)\(")
    tier = (ROOT / "agent-bootstrap" / "agent-tier.py").read_text()
    seats = (ROOT / "agent-bootstrap" / "agent-seats.sh").read_text()
    begin = seats.index("SEATS_PY <<'PY'")
    for name, text, first in (("agent-tier.py", tier, 1),
                              ("the program of agent-seats.sh", seats[begin:seats.index("\nPY\n", begin)],
                               seats[:begin].count("\n") + 1)):
        found = [str(number) for number, line in enumerate(text.splitlines(), first) if pattern.search(line)]
        check(not found, name + " has no yes-or-no lookup", "%d lines: %s" % (len(found), ", ".join(found)))


@case
def a_seat_change_on_a_packet_that_may_be_closed():
    """A seat change stops on a packet whose record or state cannot be read: it may be the closed one."""
    p = fault_project("lookups")
    task = "shut"
    walk(p, task, "medium", stop="implementation")
    passes(p.tier("close", "--task", task, "--reason", "user: stop here"), "close with the user's reason")
    # Only the tier record says closed, as after a close that was cut off.
    p.edit(task, "state.json", lambda data: data.update(status="open", phase="implementation"))
    seats = p.file(task, "seats.json")

    def held():
        """The bytes of the packet's roster, or None when it has none."""
        return seats.read_bytes() if seats.exists() else None

    before = held()
    restore = snapshot(p.tasks)
    change = ("set", "build", "--host", "claude", "--task", task, "--reason", "user: move it")
    sweep_every("a seat change on a closed packet", p, lambda env: p.seats(*change, env=env),
                lambda result: result[0] != 0 and held() == before, restore)


@case
def a_start_is_not_announced_before_its_hints_are_gathered():
    """check prints ok only once a start's hints are gathered; a lookup or a listing that fails stops it
    first."""
    p = fault_project("lookups")
    task = "hints"
    walk(p, task, "large", stop="implementation")

    def ask(env):
        """check build for the packet under the given environment."""
        return p.seats("check", "build", "--host", "codex", "--task", task, env=env)

    (code, text), events = traced(p, ask)
    check(code == 0 and "ok: @build" in text, "check build on a passing gate review says ok", text[-300:])
    hints = sorted(key for key in events if key[0] == "seats/check" and key[1] == "stat" and key[2].endswith(".md"))
    check(bool(hints), "the hints of a start look the packet's files up", str(sorted(events)))
    listings = sorted(key for key in events if key[0] == "seats/check" and key[1] == "list" and key[2] == "@" + task)
    check(bool(listings), "the hints of a start list the packet folder", str(sorted(events)))
    hints += listings
    for program, kind, name in hints:
        for nth in range(1, events[(program, kind, name)] + 1):
            fault = {"on": kind, "file": name, "nth": nth, "do": "fail", "in": program}
            code, text = ask(p.disturbed(dict(p.trace(), actions=[fault])))
            check(code != 0 and "ok: @build" not in text and "Traceback" not in text,
                  "no ok when %s %d of %s for the hints fails" % (KINDS[kind], nth, name[1:]), text[-300:])


@case
def the_push_check_says_how_many_open_packets_it_could_not_read():
    """The lists of open packets say how many records they left out."""
    p = PROJECT
    task = "push-list"
    walk(p, task, "medium", stop="implementation")

    def listed(text):
        """The task ids in the list of open packets of a measure output."""
        return [item.get("task") for item in measured(text).get("open_related") or []]

    code, text = p.tool("measure", "--task", task, "--committed")
    check(code == 0 and task in listed(text), "the push check lists the open packet of the pushed branch", text[-400:])
    # The list of open packets is a second read of each record. One that
    # fails leaves the packet out of the list, and the check says so.
    code, text = p.tool("measure", "--task", task, "--committed",
                        faults={"actions": [fails_read(task + "/tier.json", 2)]})
    check(code == 0 and task not in listed(text), "a record that cannot be read for the list is left out of it", text[-400:])
    check("1 record skipped (not readable)" in text, "and the push check says that it left one out", text[-400:])
    # An older packet has a state file and no tier record. When that one file
    # cannot be read the packet is gone from the lists, and they say so.
    old = p.packet("old-one")
    old.mkdir()
    (old / "state.json").write_text(json.dumps({"task_id": "old-one", "status": "open", "phase": "analysis"}) + "\n")
    code, text = p.tool("list")
    check(code == 0 and "old-one" in text, "tier list names an older packet without a tier record", text[-400:])
    gone = {"actions": [fails_read("old-one/state.json", "every")]}
    for label, words in (("tier list", ("list",)), ("the push check", ("measure", "--task", task, "--committed")),
                         ("tier stats", ("stats", "--json"))):
        code, text = p.tool(*words, faults=gone)
        check(code == 0 and "1 record skipped (not readable)" in text,
              label + " says that it left out the older packet whose state cannot be read", text[-400:])
    (old / "state.json").unlink()
    old.rmdir()


# =====================================================================
# The record
# =====================================================================
@case
def the_schema_describes_the_record():
    """The schema describes the record the tier script writes."""
    schema = json.loads((ROOT / "agent-bootstrap" / "schemas" / "harness-tier-v1.schema.json").read_text())
    entry = schema["properties"]["history"]["items"]
    seen = entry["properties"].get("reviews_seen")
    check(isinstance(seen, dict), "the schema knows reviews_seen", str(sorted(entry["properties"])))
    if not isinstance(seen, dict):
        return
    check(seen.get("type") == "object" and seen.get("additionalProperties") is False
          and sorted(seen.get("properties", {})) == ["@audit", "@gate", "@verify"], "only the three review seats are keys", str(seen))
    for name, value in seen.get("properties", {}).items():
        check(value.get("type") == "array" and value.get("items", {}).get("type") == "string"
              and value["items"].get("pattern") == "^[0-9a-f]{64}$", "%s holds a list of fingerprints" % name, str(value))
    check(entry.get("additionalProperties") is False, "an unknown key of an entry is still rejected")
    p = PROJECT
    task = "schema"
    tier = back_from_resolution(p, task)
    passes(tier("advance"), "forward to verification")
    for item in p.record(task)["history"]:
        check(set(item) <= set(entry["properties"]), "every key the kit writes is in the schema", str(sorted(item)))


@case
def without_the_lock_a_cut_off_move_is_neither_finished_nor_closed():
    """A command that would finish a cut-off move, or close the packet past it, is refused when its lock
    request fails, on a file system without file locks too: it reads and writes no record of the packet, and
    goes through once the lock is there."""
    p = fault_project("locks")
    commands = (("tier advance", "tier/advance", ("advance", "--to", "implementation", "--reason", "user: go on")),
                ("tier close with the user's reason", "tier/close", ("close", "--reason", "user: stop here")))
    for number, (label, program, words) in enumerate(commands, 1):
        task = "unlocked-cut-%d" % number
        cut_into(p, task, "medium", VERIFY, "verification")
        before = held_records(p.packet(task))
        for name in (NO_LOCKS_ERRORS[0], "ENOLCK"):
            fault = {"on": "lock", "file": "tasks/" + task, "nth": 1, "do": "fail", "errno": name, "in": program}
            code, text = p.tool(words[0], "--task", task, *words[1:], env=p.disturbed(dict(p.trace(), actions=[fault])))
            said = p.said()
            where = "%s when the lock request fails with %s" % (label, name)
            check(" fails" in said, where + ": the fault fired", said[-300:])
            check(code != 0 and "Traceback" not in text and told_apart(name, text), where + " is refused, and says why",
                  "exit %s: %s" % (code, text[-300:]))
            check(not re.search(r"trace open @%s/" % re.escape(task), said), where + ": it read no record of the packet", said[-400:])
            check(held_records(p.packet(task)) == before and marked(p, task), where + ": the packet is as it was")
        passes(p.tool(words[0], "--task", task, *words[1:]), label + ", with the lock")
        check(held_records(p.packet(task)) != before and (p.record(task)["status"] == "closed" or not marked(p, task)),
              label + ": with the lock, the cut-off move is settled", str(p.moves(task)[-1:]))


@case
def a_state_that_is_gone_cannot_say_that_a_move_never_took_place():
    """After a move that was cut off, a packet whose state.json is gone cannot tell whether the move took
    place: the reviews that move made due do not count again, no start and no close without the user's reason
    go on, the next move keeps the cut-off move as one that took place, and a new attempt counts after it."""
    p = fault_project("phases")
    task = "cut-gone"
    walk(p, task, "large")
    code, text = p.tool("advance", "--task", task, "--to", "technical_review", "--reason", "user: review it again",
                        faults=LAST_WRITE_FAILS)
    check(code == 0 and marked(p, task) and p.state(task)["phase"] == "technical_review",
          "the move back is cut off after state.json got the phase", text)
    p.file(task, "state.json").unlink()
    restore = snapshot(p.packet(task))
    code, text = p.tool("build-gate", "--task", task)
    check(code == 1 and "ok" not in text.split(), "without a state the gate question gives no ok", text)
    code, text = p.seats("check", "build", "--host", "codex", "--task", task)
    check(code != 0 and "ok: @build" not in text and "Traceback" not in text, "without a state check build stops", text[-300:])
    code, got, text = p.launcher("@build", "--task", task)
    check(code != 0 and not got, "without a state the launcher does not start @build", text[-300:])
    check(p.reviews(task).get("@gate") != "passed", "without a state the report does not call the gate review passed",
          str(p.reviews(task)))
    before = held_records(p.packet(task))
    code, text = p.tool("close", "--task", task)
    check(code != 0 and held_records(p.packet(task)) == before, "tier close without a reason is refused and writes nothing",
          "exit %s: %s" % (code, text[-300:]))
    # The next move writes a new state, and keeps on record that the cut-off
    # move may have taken place.
    passes(p.tool("advance", "--task", task), "an advance writes a new state")
    check(p.state(task)["phase"] == "technical_review" and p.moves(task)[-2].get("reached") is True,
          "the advance records that the move in doubt took place", str(p.moves(task)[-2:]))
    check(p.reviews(task).get("@gate") != "passed", "the gate review from before that move does not count", str(p.reviews(task)))
    code, text = p.tool("advance", "--task", task)
    check(code != 0 and p.state(task)["phase"] == "technical_review", "the packet does not enter implementation on it",
          "exit %s: %s" % (code, text[-300:]))
    p.add(task, GATE, YES, 2)
    code, text = p.tool("build-gate", "--task", task)
    check(code == 0 and text.split()[:1] == ["ok"], "an attempt written after that advance is a new review", text)
    restore()
    passes(p.tool("close", "--task", task, "--reason", "user: stop here"), "without a state, a close with the user's reason")
    check(p.moves(task)[-1].get("reached") is True and p.reviews(task).get("@gate") != "passed",
          "the close records that the move in doubt took place", str(p.moves(task)[-1]))
    # The same for a medium packet: its @verify review from before the move
    # closes nothing.
    medium = "cut-gone-medium"
    cut_into(p, medium, "medium", VERIFY, "verification")
    p.file(medium, "state.json").unlink()
    before = held_records(p.packet(medium))
    code, text = p.tool("close", "--task", medium)
    check(code != 0 and held_records(p.packet(medium)) == before,
          "a medium packet without a state is not closed on the review from before the move", "exit %s: %s" % (code, text[-300:]))
    # A repair into the review's phase from a state that names no phase lets
    # a new attempt count as well.
    word = "cut-word"
    walk(p, word, "large")
    code, text = p.tool("advance", "--task", word, "--to", "technical_review", "--reason", "user: review it again",
                        faults=LAST_WRITE_FAILS)
    assert code == 0 and marked(p, word), text
    p.edit(word, "state.json", lambda state: state.update(phase="not-a-phase"))
    passes(p.tool("advance", "--task", word, "--to", "technical_review", "--reason", "user: review again"),
           "a repair into the review's phase")
    p.add(word, GATE, YES, 2)
    code, text = p.tool("build-gate", "--task", word)
    check(code == 0 and text.split()[:1] == ["ok"], "an attempt written after the repair is a new review", text)


@case
def a_tier_set_that_writes_a_new_state_keeps_the_move_in_doubt():
    """tier set writes a new state for a packet whose state.json is gone. After a move that was cut off it
    keeps on record that the move may have taken place, as tier advance does: the reviews that move made due
    do not count again, no start goes on, and the packet leaves the review's phase only on a new attempt."""
    p = fault_project("phases")
    task = "cut-set"
    walk(p, task, "large")
    code, text = p.tool("advance", "--task", task, "--to", "technical_review", "--reason", "user: review it again",
                        faults=LAST_WRITE_FAILS)
    check(code == 0 and marked(p, task) and p.state(task)["phase"] == "technical_review",
          "the move back is cut off after state.json got the phase", text)
    p.file(task, "state.json").unlink()
    code, text = p.tool("build-gate", "--task", task)
    check(code == 1 and "ok" not in text.split(), "before the set, without a state, the gate question gives no ok", text)
    passes(p.tier("set", "large", "--task", task), "tier set at the same tier, on the packet without a state")
    check(p.file(task, "state.json").is_file() and p.state(task).get("phase") == "analysis",
          "the set writes a new state at analysis", str(sorted(path.name for path in p.packet(task).glob("*.json"))))
    check(p.moves(task)[-1].get("reached") is True, "the set records that the move in doubt took place", str(p.moves(task)[-1]))
    code, text = p.tool("build-gate", "--task", task)
    check(code == 1 and "ok" not in text.split(), "after the set the gate question still gives no ok", text)
    check(p.reviews(task).get("@gate") != "passed", "the gate review from before that move does not count after the set",
          str(p.reviews(task)))
    code, text = p.seats("check", "build", "--host", "codex", "--task", task)
    check(code != 0 and "ok: @build" not in text and "Traceback" not in text, "check build stops after the set", text[-300:])
    code, got, text = p.launcher("@build", "--task", task)
    check(code != 0 and not got, "the launcher does not start @build after the set", text[-300:])
    # The packet is at analysis now, not in the phase of the move that is
    # kept as made. A command that may write does not finish that move
    # there, so an attempt written at analysis is no review of that phase.
    code, text = p.tool("advance", "--task", task, "--to", "implementation")
    check(code != 0 and p.state(task)["phase"] == "analysis", "a move the new state does not allow is refused",
          "exit %s: %s" % (code, text[-300:]))
    kept = p.moves(task)[-1]
    check(kept.get("applied") is False and kept.get("reached") is True,
          "the refused move does not finish the move that is kept as made", str(kept))
    p.add(task, GATE, YES, 2)
    code, text = p.tool("build-gate", "--task", task)
    check(code == 1 and "ok" not in text.split(), "an attempt written while the packet is at analysis gives no ok", text)
    check(p.reviews(task).get("@gate") != "passed", "and the gate review does not read passed", str(p.reviews(task)))
    code, got, text = p.launcher("@build", "--task", task)
    check(code != 0 and not got, "and the launcher still does not start @build", text[-300:])
    passes(p.tool("advance", "--task", task), "the packet moves on from the new state")
    check(p.state(task)["phase"] == "technical_review", "into technical_review", p.state(task)["phase"])
    code, text = p.tool("advance", "--task", task)
    check(code != 0 and p.state(task)["phase"] == "technical_review", "it does not enter implementation on the old review",
          "exit %s: %s" % (code, text[-300:]))
    p.add(task, GATE, YES, 3)
    passes(p.tool("advance", "--task", task), "a new attempt lets it enter implementation")
    # The same for a medium packet: after the set, its @verify review from
    # before the move closes nothing.
    medium = "cut-set-medium"
    cut_into(p, medium, "medium", VERIFY, "verification")
    p.file(medium, "state.json").unlink()
    passes(p.tier("set", "medium", "--task", medium), "tier set on the medium packet without a state")
    check(p.moves(medium)[-1].get("reached") is True, "that set records the move in doubt as well", str(p.moves(medium)[-1]))
    code, text = p.tool("close", "--task", medium)
    check(code != 0 and p.record(medium)["status"] == "open",
          "after the set, the medium packet is not closed on the review from before the move", "exit %s: %s" % (code, text[-300:]))
    kept = p.moves(medium)[-1]
    check(kept.get("applied") is False and kept.get("reached") is True,
          "the refused close does not finish the move that is kept as made", str(kept))
    p.add(medium, VERIFY, PASS, 2)
    code, text = p.tool("close", "--task", medium)
    check(code != 0 and p.record(medium)["status"] == "open",
          "an attempt written while the packet is at analysis does not close it", "exit %s: %s" % (code, text[-300:]))
    check("Finish it with" not in text and "does not show the packet in verification now" in text,
          "and the refusal says that the packet has to go there again, not that a move waits to be finished", text[-400:])
    # The way on: the packet goes to the review's phase again, and the
    # reviewer adds an attempt there.
    passes(p.tool("advance", "--task", medium), "the medium packet moves on from the new state")
    passes(p.tool("advance", "--task", medium), "and on into verification")
    check(p.state(medium)["phase"] == "verification", "it is in verification", p.state(medium)["phase"])
    code, text = p.tool("close", "--task", medium)
    check(code != 0, "the attempts from before that move still close nothing", "exit %s: %s" % (code, text[-300:]))
    p.add(medium, VERIFY, PASS, 3)
    passes(p.tool("close", "--task", medium), "a new attempt in verification closes the packet")
    # The kept move is no longer the last entry, and state.json is put into
    # the review's phase another way: the refusal does not say that the
    # packet is somewhere else, and it names the way that works.
    hand = "cut-set-by-hand"
    cut_into(p, hand, "medium", VERIFY, "verification")
    p.file(hand, "state.json").unlink()
    passes(p.tier("set", "medium", "--task", hand), "tier set on a third packet without a state")
    before = len(p.moves(hand))
    code, text = p.tool("advance", "--task", hand, faults=PHASE_WRITE_FAILS)
    check(code != 0 and p.state(hand)["phase"] == "analysis" and len(p.moves(hand)) == before + 1 and marked(p, hand),
          "a move whose write of state.json fails leaves an entry after the kept move",
          "exit %s, %s moves before, %s now: %s" % (code, before, len(p.moves(hand)), text[-300:]))
    p.edit(hand, "state.json", lambda state: state.update(phase="verification"))
    p.add(hand, VERIFY, PASS, 2)
    code, text = p.tool("close", "--task", hand)
    check(code != 0 and p.record(hand)["status"] == "open", "the review still does not count there",
          "exit %s: %s" % (code, text[-300:]))
    check("does not show the packet in verification" not in text and "Go back with --to implementation and forward again" in text,
          "and the refusal names the way back and forward, not a move into the phase it is in", text[-400:])
    # A move that is kept as made took place. A later move with the same
    # start and target is a move of its own, not the old one done again.
    first = "cut-set-first"
    walk(p, first, "large", stop="analysis")
    code, text = p.tool("advance", "--task", first, faults=LAST_WRITE_FAILS)
    check(code == 0 and marked(p, first) and p.state(first)["phase"] == "technical_review",
          "the first move of a large packet is cut off after state.json got the phase", text)
    p.file(first, "state.json").unlink()
    passes(p.tier("set", "large", "--task", first), "tier set on that packet without a state")
    before = len(p.moves(first))
    code, text = p.tool("advance", "--task", first)
    check(code == 0 and len(p.moves(first)) == before + 1 and "finishing the move" not in text
          and "state.json never got" not in text, "the same move again is recorded as a move of its own",
          "exit %s, %s moves before, %s now: %s" % (code, before, len(p.moves(first)), text[-300:]))
    kept = p.moves(first)[-2] if len(p.moves(first)) > 1 else {}
    check(kept.get("applied") is False and kept.get("reached") is True, "and the move that was kept stays as it was", str(kept))


@case
def a_move_kept_as_made_counts_as_a_revision_round():
    """A return to implementation that was cut off and is kept as one that took place counts as a revision
    round like any other return: after the second one the user decides on another pass."""
    p = fault_project("phases")
    task = "cut-rounds"
    tier = walk(p, task, "medium", stop="verification")
    passes(tier("advance", "--to", "implementation"), "a first return to implementation")
    passes(tier("advance"), "forward to verification again")
    code, text = p.tool("advance", "--task", task, "--to", "implementation", faults=LAST_WRITE_FAILS)
    check(code == 0 and marked(p, task) and p.state(task).get("revision_rounds") == 2,
          "the second return is cut off after state.json got the phase and the count", text)
    p.file(task, "state.json").unlink()
    passes(p.tool("advance", "--task", task), "an advance writes a new state")
    check(p.moves(task)[-2].get("reached") is True, "the return in doubt is kept as one that took place", str(p.moves(task)[-2:]))
    check(p.state(task).get("revision_rounds") == 2, "and the new state counts it as the second revision round",
          str(p.state(task).get("revision_rounds")))
    passes(p.tool("advance", "--task", task, "--to", "verification"), "forward to verification")
    code, text = p.tool("advance", "--task", task, "--to", "implementation")
    check(code != 0 and "revision rounds are used" in text and p.state(task)["phase"] == "verification",
          "a third return waits for the user's decision", "exit %s: %s" % (code, text[-300:]))


@case
def a_suggestion_without_facts_does_not_put_older_facts_back():
    """tier suggest without facts keeps the facts of the last suggestion. When another suggestion is recorded
    while it runs, that one stays, and the command says that its own was not recorded."""
    p = fault_project("notes")
    task = "refacts"
    assert p.tier("set", "medium", "--task", task)[0] == 0
    passes(p.tool("suggest", "--task", task, "--lines", "10"), "a first suggestion with facts")
    check(p.record(task)["suggestion_inputs"]["lines"] == 10, "its facts are recorded", str(p.record(task)["suggestion_inputs"]))
    passes(p.tool("suggest", "--task", task), "a suggestion without facts, undisturbed")
    check(p.record(task)["suggestion_inputs"]["lines"] == 10 and p.record(task)["history"][-1].get("event") == "suggest",
          "undisturbed, it keeps the recorded facts and is recorded itself", str(p.record(task)["history"][-1]))
    other = {"on": "dir", "file": "tasks/" + task, "nth": 1, "do": "run", "label": "the other suggestion",
             "cwd": str(p.root), "in": "tier/suggest",
             "command": ["python3", "-I", "-S", "scripts/agent-tier.py", "suggest", "--task", task, "--lines", "700"]}
    code, text = p.tool("suggest", "--task", task, env=p.disturbed({"actions": [other]}))
    check("ran the other suggestion: exit 0" in p.said(), "another suggestion was recorded while the command ran", p.said()[-300:])
    check(code == 0 and "Suggested:" in text, "the suggestion itself is given", "exit %s: %s" % (code, text[-300:]))
    check(p.record(task)["suggestion_inputs"]["lines"] == 700, "the facts the other suggestion recorded stay",
          str(p.record(task)["suggestion_inputs"]))
    check("not recorded" in text, "and the command says that its own suggestion was not recorded", text[-300:])
    # The same when no facts were on record before: the facts another
    # suggestion records meanwhile are not replaced by a suggestion without any.
    bare = "nofacts"
    assert p.tier("set", "medium", "--task", bare)[0] == 0
    check("suggestion_inputs" not in p.record(bare) or not p.record(bare)["suggestion_inputs"],
          "the second task starts without recorded facts", str(p.record(bare).get("suggestion_inputs")))
    other = dict(other, file="tasks/" + bare,
                 command=["python3", "-I", "-S", "scripts/agent-tier.py", "suggest", "--task", bare, "--lines", "700"])
    code, text = p.tool("suggest", "--task", bare, env=p.disturbed({"actions": [other]}))
    check("ran the other suggestion: exit 0" in p.said(), "another suggestion with facts was recorded while the command ran",
          p.said()[-300:])
    check(code == 0 and "Suggested:" in text, "the suggestion without facts is still given", "exit %s: %s" % (code, text[-300:]))
    record = p.record(bare)
    suggested = [entry for entry in record["history"] if entry.get("event") == "suggest"]
    check((record.get("suggestion_inputs") or {}).get("lines") == 700 and len(suggested) == 1
          and record.get("suggested") == suggested[-1].get("tier"),
          "the facts and the tier of the other suggestion stay", "%s | %s" % (record.get("suggestion_inputs"), record.get("suggested")))
    check("not recorded" in text, "and the command without facts says that it was not recorded", text[-300:])


@case
def a_start_that_cannot_save_its_choice_starts_nothing():
    """A start whose saved start cannot be written starts nothing and leaves the saved start as it was. A saved
    start that is a link keeps its target, one that leads to a folder is refused, and a new saved start has the
    mode bits of a file the shell makes."""
    p = fault_project("saving")
    lock = p.root / ".codex-mode-lock"
    code, got, text = p.launcher("@gate")
    check(code == 0 and got and saved_start(p)[-1:] == ["seat=gate"], "a start without a packet saves its seat",
          "%s | %s" % (lock.read_text() if lock.is_file() else None, text[-300:]))
    saved = lock.read_text()
    mask = os.umask(0)
    os.umask(mask)
    check(stat.S_IMODE(lock.stat().st_mode) == 0o666 & ~mask, "a new saved start has the mode bits of a file the shell makes",
          oct(stat.S_IMODE(lock.stat().st_mode)))
    # The shell's own printf cannot be made to fail from outside, so a
    # function of that name stands in for it: it fails the one call that
    # writes the saved start. Both ways bash versions take a function from
    # the environment are set.
    stand_in = '() { local word; for word in "$@"; do case "$word" in mode=*) return 1 ;; esac; done; builtin printf "$@"\n}'
    env = dict(p.plain)
    env.update({"BASH_FUNC_printf%%": stand_in, "__BASH_FUNC<printf>()": stand_in})
    probe = subprocess.run(["bash", "-c", "printf 'mode=x\\n'"], env=env, capture_output=True, text=True)
    if probe.returncode == 0:
        print("review-freshness-test: note: this bash takes no function from the environment; "
              "the failing write of a saved start is not tried")
    else:
        code, got, text = p.launcher("@verify", env=env)
        check(code != 0 and not got, "a start whose saved start cannot be written starts nothing", text[-300:])
        check(lock.read_text() == saved, "and the saved start is as it was", lock.read_text())
        check(not list(p.root.glob(".codex-mode-lock.bak.*")), "and no temporary file is left behind",
              str(list(p.root.glob(".codex-mode-lock.bak.*"))))
    # A saved start that is a link: the file it leads to gets the new start.
    elsewhere = TMP / "saving-elsewhere"
    elsewhere.write_text(saved)
    lock.unlink()
    lock.symlink_to(elsewhere)
    code, got, text = p.launcher("@verify")
    check(code == 0 and got and lock.is_symlink() and "seat=verify" in elsewhere.read_text().splitlines(),
          "a saved start that is a link is written through the link", "%s | %s" % (elsewhere.read_text(), text[-300:]))
    folder = TMP / "saving-folder"
    folder.mkdir()
    lock.unlink()
    lock.symlink_to(folder)
    code, got, text = p.launcher("@gate")
    check(code != 0 and not got and not list(folder.iterdir()),
          "a saved start that leads to a folder is refused, and nothing is put into the folder",
          "%s | %s" % (list(folder.iterdir()), text[-300:]))
    lock.unlink()


@case
def a_roster_that_cannot_be_read_names_no_owner():
    """A command that writes who owns a packet's phase reads the roster for it. When that read fails, the
    command fails before it writes anything: it does not write the default owner."""
    p = fault_project("owners")
    task = "owned"
    fails_here = {"actions": [{"on": "open", "file": "agent-configs/seats.json", "nth": "every", "do": "fail", "in": "tier/set"}]}
    code, text = p.tool("set", "medium", "--task", task, env=p.disturbed(fails_here))
    check(" fails" in p.said(), "the read of the project roster failed during a first tier set", p.said()[-300:])
    check(code != 0 and "Traceback" not in text, "a first tier set stops when the project roster cannot be read",
          "exit %s: %s" % (code, text[-300:]))
    check(not p.file(task, "tier.json").exists() and not p.file(task, "state.json").exists(),
          "and it makes no record", str(sorted(path.name for path in p.packet(task).glob("*")) if p.packet(task).is_dir() else None))
    passes(p.tool("set", "medium", "--task", task), "the same set, undisturbed")
    check(p.state(task).get("owner") in ("claude", "codex", "user", "agent"), "the first state names its owner", str(p.state(task).get("owner")))
    # A roster that is a link whose target is gone is there and cannot be
    # read: the same stop, and no default owner.
    roster = p.root / "docs" / "agent-configs" / "seats.json"
    kept = roster.with_name("seats.json.kept")
    os.replace(str(roster), str(kept))
    roster.symlink_to(TMP / "no-such-roster.json")
    try:
        linked = "owned-link"
        code, text = p.tool("set", "medium", "--task", linked)
        check(code != 0 and "Traceback" not in text, "a first tier set stops when the project roster is a link that leads nowhere",
              "exit %s: %s" % (code, text[-300:]))
        check(not p.file(linked, "tier.json").exists() and not p.file(linked, "state.json").exists(),
              "and it makes no record", str(sorted(path.name for path in p.packet(linked).glob("*")) if p.packet(linked).is_dir() else None))
    finally:
        roster.unlink()
        os.replace(str(kept), str(roster))
    # A close writes no phase owner that a seat acts on, so it does not wait
    # for the roster: a packet whose state is gone can still be closed with
    # the user's reason while the roster cannot be read.
    gone = "owned-gone"
    assert p.tier("set", "medium", "--task", gone)[0] == 0 and p.tier("mode", "standalone", "--task", gone)[0] == 0
    p.file(gone, "state.json").unlink()
    # The packet has seats of its own by now: every read of a roster fails,
    # the packet's and the project's.
    every_read = {"on": "open", "file": "seats.json", "nth": "every", "do": "fail"}
    for command in ("set", "advance"):
        before = held_records(p.packet(gone))
        words = ("set", "medium") if command == "set" else ("advance",)
        code, text = p.tool(*words, "--task", gone, env=p.disturbed({"actions": [dict(every_read, **{"in": "tier/" + command})]}))
        check(" fails" in p.said() and code != 0 and held_records(p.packet(gone)) == before,
              "without a state, tier %s still stops when the roster cannot be read, and writes nothing" % command,
              "exit %s: %s" % (code, text[-300:]))
    check(not p.file(gone, "state.json").exists(), "the packet is still without a state", str(sorted(
        path.name for path in p.packet(gone).glob("*.json"))))
    code, text = p.tool("close", "--task", gone, "--reason", "user: stop here",
                        env=p.disturbed({"actions": [dict(every_read, **{"in": "tier/close"})]}))
    check(" fails" in p.said(), "the read of the roster failed during the close", p.said()[-300:])
    check(code == 0 and "Traceback" not in text, "a close with the user's reason goes through while the roster cannot be read",
          "exit %s: %s" % (code, text[-300:]))
    check(p.record(gone)["status"] == "closed" and p.file(gone, "state.json").is_file() and p.state(gone).get("status") == "closed",
          "and the packet is closed in both records", str(p.record(gone)["status"]))


@case
def a_seat_change_never_lands_after_the_close():
    """A change of a packet's seats is decided and written under the packet's lock. Without the lock it is
    refused, whatever error the lock request gives, so it is never written after another command closed the
    packet meanwhile. That holds for the repair of seats that are no JSON as well: the broken file stays where
    it is."""
    p = fault_project("locks")
    changes = (("use claude", ("use", "claude"), False), ("set build --host claude", ("set", "build", "--host", "claude"), False),
               ("use project over seats that are no JSON", ("use", "project"), True))
    for number, (label, words, broken) in enumerate(changes, 1):
        task = "seats-close-%d" % number
        walk(p, task, "large", stop="implementation")
        seats = p.file(task, "seats.json")
        if broken:
            seats.write_text("{ not json\n")
        restore = snapshot(p.packet(task))
        program = "seats/" + words[0]

        def change(env, words=words, task=task):
            """The seat change under test."""
            return p.seats(*words, "--task", task, "--reason", "user: another seat", env=env)

        def aside(task=task):
            """The names of the files put aside as broken."""
            return sorted(path.name for path in p.packet(task).glob("seats.json.broken-*"))

        # The close another terminal tries at the seat command's first read
        # of the packet's seats.
        meanwhile = {"on": "open", "file": task + "/seats.json", "nth": 1, "do": "run", "in": program, "label": "the close",
                     "cwd": str(p.root), "env": WAIT,
                     "command": ["python3", "-I", "-S", "scripts/agent-tier.py", "close", "--task", task, "--reason", "user: stop here"]}
        before = held_records(p.packet(task))
        code, text = change(p.disturbed({"actions": [meanwhile]}))
        said = p.said()
        check(code == 0 and seats.read_bytes() != before["seats.json"] and json.loads(seats.read_text()).get("task") == task,
              label + ", with the lock, is written", "exit %s: %s" % (code, text[-300:]))
        check("ran the close: exit 1" in said and "still holds" in said, label + ": a close tried meanwhile waits for the lock",
              said[-300:])
        check(p.record(task)["status"] == "open" and len(aside()) == (1 if broken else 0),
              label + ": the packet stays open, and only seats that are no JSON are put aside, once", str(aside()))
        restore()
        for name in REQUEST_ERRORS + NO_LOCKS_ERRORS:
            fault = {"on": "lock", "file": "tasks/" + task, "nth": 1, "do": "fail", "errno": name, "in": program}
            code, text = change(p.disturbed({"actions": [fault, meanwhile]}))
            said = p.said()
            where = "%s when the lock request fails with %s" % (label, name)
            check("lock request 1 of tasks/%s fails" % task in said, where + ": the fault fired", said[-300:])
            check(code != 0 and "Traceback" not in text and told_apart(name, text), where + " is refused, and says why",
                  "exit %s: %s" % (code, text[-300:]))
            closed = p.record(task)["status"] == "closed"
            check(not closed or seats.read_bytes() == before["seats.json"],
                  where + ": nothing is written to the seats of a packet that was closed meanwhile", said[-300:])
            check("ran the close" not in said and held_records(p.packet(task)) == before and not aside(),
                  where + ": it read and wrote no record of the packet", "%s | aside %s" % (said[-300:], aside()))
            restore()


# =====================================================================
# A second terminal, a folder that is replaced, a state that is gone, a
# save that is cut short
# =====================================================================
SEQUENCE_SOURCE = r'''
import json, os, subprocess, sys
for label, argv, extra in json.loads(sys.argv[1]):
    env = {key: value for key, value in os.environ.items() if key not in ("TIER_FAULTS", "SEAT_FAULTS")}
    env.update(extra)
    try:
        done = subprocess.run(argv, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              universal_newlines=True, timeout=90)
        print("[%s=exit %d]" % (label, done.returncode))
    except subprocess.TimeoutExpired:
        print("[%s=no end in time]" % label)
'''
SWAP_SOURCE = r'''
import os, shutil, sys
folder, aside = sys.argv[1].rstrip("/"), sys.argv[2]
shutil.copytree(folder, folder + ".fresh", symlinks=True)
os.makedirs(os.path.dirname(aside), exist_ok=True)
os.rename(folder, aside)
os.rename(folder + ".fresh", folder)
'''
TIER_SCRIPT = ["python3", "-I", "-S", "scripts/agent-tier.py"]


def second_terminal(steps):
    """The command that runs the steps one after the other, each to its end, as a second terminal would. A
    step is [label, argv, environment to add]; the faults log then holds "[label=exit N]" for each."""
    return ["python3", "-I", "-S", str(SEQUENCE), json.dumps(steps)]


def replaced_by_a_copy(project, task, then):
    """The steps that put a copy of the packet folder in the folder's place, as a restore from a copy does,
    and then run the given steps on the copy. The folder that was there keeps its content and goes to a place
    outside the task folder; whoever holds it open still holds that one."""
    aside = TMP / "aside" / ("%s-%d" % (task, len(list((TMP / "aside").glob(task + "-*"))) if (TMP / "aside").is_dir() else 0))
    return [["swap", ["python3", "-I", "-S", str(SWAP), str(project.packet(task)), str(aside)], {}]] + then


def move_back(task, approval=None):
    """The step that moves a packet back to the gate review; approval: the path of the gate review file, to
    which a third attempt that approves is added while that move records the reviews."""
    extra = dict(WAIT, AGENT_GUARD_TEST_TIER_LOCK_SECONDS="1")
    if approval is not None:
        extra["TIER_FAULTS"] = json.dumps({"actions": [writes("open", task + "/" + GATE, [(approval, attempt(GATE, YES, 3))], nth=2)]})
    return ["move", TIER_SCRIPT + ["advance", "--task", task, "--to", "technical_review", "--reason", "user: review again"], extra]


@case
def a_packet_folder_replaced_under_a_command_gives_nothing_from_two_folders():
    """A command holds the lock of the folder it opened. When a copy takes that folder's place meanwhile and
    the packet moves on in the copy, the command keeps to the folder it holds or stops. The gate question
    gives no answer made of one folder's history and the other's state and review, and a command that writes
    reports no success and takes nothing away from the folder that is now at the path."""
    p = fault_project("replaced")
    ran = lambda said, *labels: all("[%s=exit 0]" % label in said for label in labels)
    # The gate question. Before: a veto. In the copy: a move back, and a third attempt that approves.
    for route in ("check build", "the launcher"):
        task = "swap-ask-" + route.split()[-1]
        vetoed_large(p, task)

        def start(env=None, task=task, route=route):
            """One start of @build for the task on this route."""
            if route == "check build":
                return p.seats("check", "build", "--host", "codex", "--task", task, env=env)
            return p.launcher("@build", "--task", task, env=env)

        check(not_started(start()), route + ": before, the veto stops the start")
        steps = replaced_by_a_copy(p, task, [move_back(task, p.file(task, GATE))])
        other = {"on": "open", "file": task + "/state.json", "nth": 1, "do": "run", "in": "tier/build-gate",
                 "label": "the other terminal", "cwd": str(p.root), "timeout": 120, "command": second_terminal(steps)}
        result = start(p.disturbed({"actions": [other]}))
        said = p.said()
        check(ran(said, "swap", "move"), route + ": the folder was replaced and the packet moved back in the copy", said[-400:])
        check(not_started(result), route + ": no start on an answer made of two folders", str(result)[-300:])
        check(p.state(task)["phase"] == "technical_review" and p.tool("build-gate", "--task", task)[0] != 0 and not_started(start()),
              route + ": afterwards the packet at the path is back in review, and the start waits for it")
    # The same start goes through where nothing is replaced and the review counts.
    walk(p, "swap-none", "large", stop="implementation")
    code, got, text = p.launcher("@build", "--task", "swap-none")
    check(code == 0 and got, "a start on a gate review that counts, with no folder replaced, goes through", text[-300:])
    # A command that writes the record. In the copy the packet moves back.
    points = (("before it reads the state", "open", "state.json"), ("before it replaces the record", "replace", "tier.json"))
    for number, (at, kind, name) in enumerate(points, 1):
        task = "swap-set-%d" % number
        walk(p, task, "large", stop="implementation")
        moves = len(p.moves(task))
        other = {"on": kind, "file": task + "/" + name, "nth": 1, "do": "run", "in": "tier/set", "label": "the other terminal",
                 "cwd": str(p.root), "timeout": 120, "command": second_terminal(replaced_by_a_copy(p, task, [move_back(task)]))}
        if kind == "replace":
            other["when"] = "before"
        code, text = p.tool("set", "large", "--task", task, env=p.disturbed({"actions": [other]}))
        said = p.said()
        where = "tier set whose folder is replaced " + at
        check(ran(said, "swap", "move"), where + ": the folder was replaced and the packet moved back in the copy", said[-400:])
        check(code != 0 and "Traceback" not in text, where + " reports no success", "exit %s: %s" % (code, text[-300:]))
        check(len(p.moves(task)) == moves + 1 and p.state(task)["phase"] == "technical_review",
              where + ": the move back stays on record in the folder at the path", str(p.moves(task)[-1:]))
        check(p.reviews(task).get("@gate") == "outdated" and p.tool("build-gate", "--task", task)[0] != 0,
              where + ": the gate review stays due", str(p.reviews(task)))
        code, got, text = p.launcher("@build", "--task", task)
        check(not got, where + ": @build does not start", text[-300:])
    # A change of the packet's seats. In the copy the packet is closed.
    task = "swap-seats"
    walk(p, task, "large", stop="implementation")
    seats = p.file(task, "seats.json")
    before = seats.read_bytes()
    close = ["close", TIER_SCRIPT + ["close", "--task", task, "--reason", "user: stop here"], WAIT]
    other = {"on": "replace", "file": task + "/seats.json", "nth": 1, "when": "before", "do": "run", "in": "seats/use",
             "label": "the other terminal", "cwd": str(p.root), "timeout": 120,
             "command": second_terminal(replaced_by_a_copy(p, task, [close]))}
    code, text = p.seats("use", "claude", "--task", task, "--reason", "user: all on claude", env=p.disturbed({"actions": [other]}))
    said = p.said()
    check(ran(said, "swap", "close"), "a seat change: the folder was replaced and the packet closed in the copy", said[-400:])
    check(code != 0 and "Traceback" not in text, "a seat change whose folder is replaced reports no success",
          "exit %s: %s" % (code, text[-300:]))
    check(p.record(task)["status"] == "closed" and seats.read_bytes() == before,
          "the seats of the closed packet at the path are as they were")


@case
def a_packet_whose_cut_off_move_lost_its_state_is_not_passed_over():
    """A start of @build that names no task does not pass over an open packet whose last move was cut off and
    whose state.json is gone: which packet the start is for cannot be told, so nothing starts. The same holds
    for a folder whose tier record is no JSON object, does not say whether the packet is open, or holds a
    history that cannot be read. A folder that holds a tier record and never moved, and one whose record says
    closed, are passed over as before."""
    p = Project("lost-state")
    lock = p.root / ".codex-mode-lock"
    tasks = p.root / ".agents" / "tasks"
    task = "lost"
    cannot_tell = "Cannot tell which packet @build is for"

    def bare_starts():
        """Every start of @build that names no task: (label, whether it went through, output)."""
        code, text = p.seats("check", "build", "--host", "codex")
        found = [("check build", code == 0, text)]
        code, got, text = p.launcher("@build")
        found.append(("the launcher", got, text))
        lock.write_text("mode=coding\nflow=full_flow\nseat=build\nupdated_at=2026-12-01T00:00:00Z\n")
        code, got, text = p.launcher("run")
        found.append(("run on a saved start that names no task", got, text))
        return found

    for others in (False, True):
        for mark in ("cut off", "cut off and kept as one that took place", "never moved"):
            for entry in (list(tasks.iterdir()) if tasks.is_dir() else []):
                shutil.rmtree(entry) if entry.is_dir() else entry.unlink()
            if lock.exists():
                lock.unlink()
            where = "%s, %s: " % (mark, "one other open packet" if others else "no other packet")
            if others:
                walk(p, "other-open", "medium", stop="implementation")
            if mark == "never moved":
                assert p.tier("set", "large", "--task", task)[0] == 0
            else:
                walk(p, task, "large")
                code, text = p.tool("advance", "--task", task, "--to", "technical_review", "--reason", "user: gate again",
                                    faults=LAST_WRITE_FAILS)
                check(code == 0 and marked(p, task), where + "the move back is cut off after state.json got the phase", text[-300:])
            p.file(task, "state.json").unlink()
            if mark == "cut off and kept as one that took place":
                passes(p.tier("set", "large", "--task", task), where + "tier set writes a new state")
                check(p.moves(task)[-1].get("reached") is True, where + "the move is kept as one that took place", str(p.moves(task)[-1:]))
                p.file(task, "state.json").unlink()
            for label, went, text in bare_starts():
                if mark == "never moved":
                    check(went, where + label + " goes through as before", text[-300:])
                else:
                    check(not went and cannot_tell in text and "--task" in text, where + label + " starts nothing and says why",
                          text[-300:])
            if mark != "never moved":
                # With the task named the packet itself answers, and with a
                # state written anew it is chosen again.
                stopped(p.seats("check", "build", "--host", "codex", "--task", task), where + "check build for the task", STOP)
                passes(p.tier("set", "large", "--task", task), where + "the way back: tier set writes a new state")
                if not others:
                    code, text = p.seats("check", "build", "--host", "codex")
                    check(code != 0 and cannot_tell not in text and STOP in text and task in text,
                          where + "with a state again, the packet is chosen and its gate review is asked", text[-300:])

    def without_state(change):
        """The one packet folder of the project: no state.json, and a tier record changed by hand."""
        for entry in (list(tasks.iterdir()) if tasks.is_dir() else []):
            shutil.rmtree(entry) if entry.is_dir() else entry.unlink()
        if lock.exists():
            lock.unlink()
        assert p.tier("set", "large", "--task", task)[0] == 0
        p.file(task, "state.json").unlink()
        p.edit(task, "tier.json", change)

    # A tier record that does not say whether the packet is open, or whose
    # history cannot be read, tells nothing about the packet: with the state
    # gone, its folder is not passed over either.
    unusable = (
        ("a status that is neither open nor closed", lambda record: record.update(status="paused")),
        ("no status", lambda record: record.pop("status")),
        ("a history entry that is no object", lambda record: record["history"].append("x")),
        ("a history that is no list", lambda record: record.update(history={})),
    )
    for label, change in unusable:
        without_state(change)
        where = "state gone and a tier record with %s: " % label
        code, text = p.tool("show", "--task", task)
        check(code != 0 and "not a valid tier record" in text, where + "the tier commands refuse the record", text[-300:])
        for name, went, text in bare_starts():
            check(not went and cannot_tell in text and "--task" in text, where + name + " starts nothing and says why", text[-300:])
            check("only state.json is missing" in text,
                  where + name + " names tier set as the way back for a missing state.json only (message)", text[-300:])
        code, got, text = p.launcher("@build", "--task", task)
        check(not got and "Traceback" not in text, where + "the launcher with the task named starts nothing", text[-300:])
    # A tier record that is no JSON object, or no JSON at all, says nothing
    # about the packet either: with the state gone, its folder is not passed
    # over.
    for label, text in (("that holds a list", "[]\n"), ("that holds null", "null\n"), ("that is no JSON", "{\n")):
        without_state(lambda record: None)
        p.file(task, "tier.json").write_text(text)
        where = "state gone and a tier record %s: " % label
        for name, went, said in bare_starts():
            check(not went and cannot_tell in said and "--task" in said, where + name + " starts nothing and says why",
                  said[-300:])
    # What the rule reads is the status and the moves. A record that says
    # open and holds no move is passed over as before, also when another
    # field of it is one the tier commands refuse.
    without_state(lambda record: record.pop("schema"))
    for name, went, text in bare_starts():
        check(went, "state gone and an open tier record without a move and without its schema: " + name + " goes through as before",
              text[-300:])
    # A record that says closed is passed over as before.
    without_state(lambda record: record.update(status="closed"))
    for name, went, text in bare_starts():
        check(went, "state gone and a tier record that says closed: " + name + " goes through as before", text[-300:])


SHORT_WRITE = r'''
printf() {
  local word out
  for word in "$@"; do
    case "$word" in
      mode=*)
        out="$(builtin printf "$@")"
        builtin printf '%s\n' "$out" | head -n 3
        return 1 ;;
    esac
  done
  builtin printf "$@"
}
export -f printf
exec "$@"
'''


@case
def a_save_that_is_cut_short_keeps_the_saved_start_whole():
    """A start whose saved start is written only in part starts nothing and leaves the saved start whole, as
    it was: for a plain file and for a link, also when no temporary file can be made. The next run then asks
    the gate review of the task the saved start names."""
    probe = subprocess.run(["bash", "-c", SHORT_WRITE, "_", "bash", "-c", "printf 'mode=x\\n'"], env=BASE, capture_output=True, text=True)
    if probe.returncode == 0:
        print("review-freshness-test: note: this bash hands no function to the shell it starts; "
              "the save that is cut short is not tried")
        return
    p = Project("cut-save")
    first, second = "saved-first", "saved-second"
    walk(p, first, "large", stop="implementation")
    walk(p, second, "large", stop="implementation")
    lock = p.root / ".codex-mode-lock"
    no_temp = TMP / "no-mktemp"
    no_temp.mkdir()
    (no_temp / "mktemp").write_text('#!/bin/bash\ncase "$*" in *codex-mode-lock*|*saved-start*) exit 1 ;; esac\nexec %s "$@"\n'
                                    % shlex.quote(shutil.which("mktemp", path=BASE["PATH"])))
    (no_temp / "mktemp").chmod(0o755)
    number = 1
    for kind in ("a plain file", "a plain file, and no temporary file can be made", "a link",
                 "a link, and no temporary file can be made"):
        if lock.is_symlink() or lock.exists():
            lock.unlink()
        target = lock
        if kind.startswith("a link"):
            target = p.root / ".codex" / "saved-start"
            if target.exists():
                target.unlink()
            lock.symlink_to(target)
        code, got, text = p.launcher("@build", "--task", first)
        check(code == 0 and got and "task=" + first in target.read_text().splitlines(), kind + ": a first start saves its seat and task",
              text[-300:])
        saved = target.read_bytes()
        env = dict(p.plain)
        if "no temporary file" in kind:
            env["PATH"] = str(no_temp) + os.pathsep + env["PATH"]
        log = TMP / "codex.log"
        log.write_text("")
        env.update(PATH=str(STUB) + os.pathsep + env["PATH"], STUB_LOG=str(log), CODEX_SKIP_CLOSEOUT="1")
        code, text = run("bash", "-c", SHORT_WRITE, "_", ".codex/codex-mode.sh", "@build", "--task", second, cwd=p.root, env=env,
                         timeout=300)
        check(code != 0 and "stand-in codex:" not in log.read_text(), kind + ": a start whose save is cut short starts nothing",
              "exit %s: %s" % (code, text[-300:]))
        check(target.read_bytes() == saved, kind + ": the saved start is whole, as it was", target.read_text())
        check(lock.is_symlink() == kind.startswith("a link"), kind + ": the saved start is still what it was, a file or a link")
        left = sorted(path.name for folder in {lock.parent, target.parent} for path in folder.glob(".codex-mode-lock*")
                      if path != lock) + sorted(path.name for path in target.parent.glob("saved-start.*"))
        check(not left, kind + ": no temporary file is left behind", str(left))
        # The next run reads the start that was saved whole: @build of the first task.
        number += 1
        p.add(first, GATE, NO, number)
        code, got, text = p.launcher("run")
        check(not got and STOP in text and first in text, kind + ": the next run asks the gate review of the saved task", text[-300:])
        number += 1
        p.add(first, GATE, YES, number)


@case
def the_session_hint_does_not_wait_for_a_busy_packet():
    """The session-start hint asks the gate question with one try for the packet's lock. While another command
    holds the lock it does not wait: it says that the gate review was not checked and goes on to the lines for
    resuming, and that is no word about a review that counts. A real start still waits and is refused."""
    q = Project("hint-busy")
    task = "only"
    walk(q, task, "large", stop="implementation")
    q.add(task, GATE, NO, 2)
    code, text = q.seats("session", "--host", "codex")
    check(code == 0 and STOP in text and "the latest gate review is negative" in text, "undisturbed, the hint says STOP on the veto", text)
    holder = subprocess.Popen([shutil.which("python3", path=BASE["PATH"]), "-I", "-S", "-c", HOLDER, str(q.packet(task))],
                              stdout=subprocess.PIPE, text=True)
    try:
        assert holder.stdout.readline().strip() == "held"
        began = time.monotonic()
        # No test wait is set: a hint that waited would take the full wait of a tier command.
        code, text = q.seats("session", "--host", "codex")
        took = time.monotonic() - began
        check(code == 0 and took < 6, "the hint does not wait for the busy packet", "%.1f s: %s" % (took, text[-300:]))
        check("was not checked" in text and task in text and "tier report --task " + task in text,
              "the hint says that the gate review was not checked, and how to read it", text)
        check("If resuming " + task in text, "the hint goes on to the lines for resuming", text)
        check("STOP. @build" not in text and "gate review is" not in text, "the hint gives no verdict it did not read", text)
        stopped(q.seats("check", "build", "--host", "codex", "--task", task, env=dict(q.plain, **WAIT)),
                "a real start while the packet is busy", STOP, "could not be checked")
    finally:
        holder.kill()
        holder.wait()
        holder.stdout.close()
    stopped(q.seats("check", "build", "--host", "codex", "--task", task), "a real start once the lock is free", STOP, "negative")


def rounds_used_up(project, task):
    """A medium packet in resolution whose two revision rounds are used."""
    tier = walk(project, task, "medium", stop="verification")
    for _ in range(2):
        passes(tier("advance", "--to", "implementation"), "a return to implementation")
        passes(tier("advance"), "forward to verification again")
    refused(tier("advance", "--to", "implementation"), "a third return", "revision rounds are used")
    passes(tier("advance", "--to", "resolution", "--reason", "the rounds are used"), "to resolution")
    check(project.state(task).get("revision_rounds") == 2, "both rounds are used", str(project.state(task).get("revision_rounds")))
    return tier


@case
def a_decision_on_another_pass_resets_the_rounds_once():
    """The user's decision to leave resolution, with their reason, gives the packet its revision rounds again:
    once for one decision. A decision that was cut off before or after state.json got the phase is finished by
    the same request and gives no second set of rounds, and neither does a repeat of the request afterwards."""
    p = fault_project("rounds")
    decision = ("--to", "implementation", "--reason", "user: one more pass")
    for cut, faults in (("before", PHASE_WRITE_FAILS), ("after", LAST_WRITE_FAILS)):
        task = "decided-" + cut
        tier = rounds_used_up(p, task)
        where = "a decision cut off %s state.json got the phase: " % cut
        code, text = p.tool("advance", "--task", task, *decision, faults=faults)
        state = p.state(task)
        if cut == "before":
            check(code != 0 and state["phase"] == "resolution" and state["revision_rounds"] == 2 and marked(p, task),
                  where + "the packet is still in resolution with its rounds used", "exit %s: %s" % (code, text[-300:]))
        else:
            check(code == 0 and state["phase"] == "implementation" and state["revision_rounds"] == 0 and marked(p, task),
                  where + "the packet is in implementation with its rounds given again", "exit %s: %s" % (code, text[-300:]))
        passes(p.tool("advance", "--task", task, *decision), where + "the same request again")
        left = [entry for entry in p.moves(task) if entry.get("from") == "resolution"]
        check(len(left) == 1 and not marked(p, task) and p.state(task)["phase"] == "implementation"
              and p.state(task)["revision_rounds"] == 0, where + "one move out of resolution is on record, finished",
              str(left))
        passes(tier("advance"), where + "forward to verification")
        passes(tier("advance", "--to", "implementation"), where + "a first return")
        code, text = p.tool("advance", "--task", task, *decision)
        check(code != 0 and p.state(task)["revision_rounds"] == 1, where + "a repeat of the decision gives no rounds again",
              "exit %s: %s" % (code, text[-300:]))
        passes(tier("advance"), where + "forward to verification again")
        passes(tier("advance", "--to", "implementation"), where + "a second return")
        passes(tier("advance"), where + "forward to verification a third time")
        refused(tier("advance", "--to", "implementation"), where + "a third return", "revision rounds are used")
        # A state written anew counts the same: the two returns since the decision.
        p.file(task, "state.json").unlink()
        passes(p.tool("advance", "--task", task), where + "an advance writes a new state")
        check(p.state(task).get("revision_rounds") == 2, where + "the new state counts the two returns since the decision",
              str(p.state(task).get("revision_rounds")))
    # A move out of resolution that carries no reason of the user is no decision on another pass.
    task = "decided-none"
    rounds_used_up(p, task)
    passes(p.tool("advance", "--task", task, *decision), "a decision on another pass")

    def without_reason(record):
        """Takes the user's reason off the move out of resolution, as a record changed by hand would have it."""
        for entry in record["history"]:
            if entry.get("from") == "resolution":
                entry.pop("reason", None)

    p.edit(task, "tier.json", without_reason)
    p.file(task, "state.json").unlink()
    passes(p.tool("advance", "--task", task), "an advance writes a new state")
    check(p.state(task).get("revision_rounds") == 2, "a move out of resolution without the user's reason gives no rounds again",
          str(p.state(task).get("revision_rounds")))


@case
def a_council_journal_is_written_only_under_its_lock():
    """A council journal is written only while the command holds the lock of the journals' folder: without it
    the write is refused, whatever error the lock request gives, and the journal stays as it was. Reading a
    journal needs no lock. A contribution that reported success is in the journal afterwards."""
    p = fault_project("council")
    code, text = p.seats("council", "--user-requested", "--question", "Which way", "--profile", "hybrid", "--level", "light",
                         "--rounds", "1", "--format", "shared", "--start", "--json")
    check(code == 0, "a council journal is started", text[-300:])
    cid = json.loads(text.splitlines()[-1])["id"]
    folder = p.root / ".agents" / "state" / "councils"
    journal = folder / (cid + ".json")

    def submit(seat, env=None):
        """One contribution to the journal."""
        return p.seats("council", "--user-requested", "--id", cid, "--submit", seat, "--finding", "finding of " + seat,
                       "--evidence", "notes of " + seat, env=env)

    def seats_in():
        """The seats whose contributions the journal holds."""
        return sorted(item["seat"] for item in json.loads(journal.read_text())["findings"])

    for name in REQUEST_ERRORS + NO_LOCKS_ERRORS:
        fault = {"on": "lock", "file": "state/councils", "nth": 1, "do": "fail", "errno": name, "in": "seats/council"}
        before = journal.read_bytes()
        code, text = submit("A", p.disturbed({"actions": [fault]}))
        where = "a contribution when the lock request fails with " + name
        check(" fails" in p.said(), where + ": the fault fired", p.said()[-300:])
        check(code != 0 and "Traceback" not in text and told_apart(name, text), where + " is refused, and says why",
              "exit %s: %s" % (code, text[-300:]))
        check(journal.read_bytes() == before, where + ": the journal is as it was")
        code, text = p.seats("council", "--user-requested", "--id", cid, env=p.disturbed({"actions": [fault]}))
        check(code == 0 and cid in text and " fails" not in p.said(), "reading the journal asks for no lock (%s)" % name, text[-300:])
    holder = subprocess.Popen([shutil.which("python3", path=BASE["PATH"]), "-I", "-S", "-c", HOLDER, str(folder)],
                              stdout=subprocess.PIPE, text=True)
    try:
        assert holder.stdout.readline().strip() == "held"
        began = time.monotonic()
        code, text = p.seats("council", "--user-requested", "--id", cid)
        check(code == 0 and cid in text and time.monotonic() - began < 6, "reading the journal does not wait for a writer", text[-300:])
    finally:
        holder.kill()
        holder.wait()
        holder.stdout.close()
    # Two writers. The second runs where the first is between its read of
    # the journal and its write, and its own lock request fails.
    unlocked = {"on": "lock", "file": "state/councils", "nth": "every", "do": "fail", "errno": NO_LOCKS_ERRORS[0]}
    second = {"on": "replace", "file": "councils/" + cid + ".json", "nth": 1, "when": "before", "do": "run", "in": "seats/council",
              "label": "the second writer", "cwd": str(p.root), "env": {"SEAT_FAULTS": json.dumps({"actions": [unlocked]})},
              "command": ["scripts/agent-seats.sh", "council", "--user-requested", "--id", cid, "--submit", "B", "--finding",
                          "finding of B", "--evidence", "notes of B"]}
    code, text = submit("A", p.disturbed({"actions": [second]}))
    said = p.said()
    check(code == 0 and "ran the second writer: exit" in said, "a second writer ran while the first one wrote", said[-300:])
    went = "ran the second writer: exit 0" in said
    check(seats_in() == (["A", "B"] if went else ["A"]), "every contribution that reported success is in the journal",
          "%s | %s" % (seats_in(), said[-300:]))
    check(not went, "the second writer, without the lock, is refused", said[-300:])
    passes(submit("B"), "the second contribution, with the lock")
    check(seats_in() == ["A", "B"], "both contributions are in the journal", str(seats_in()))


@case
def a_lookup_or_read_that_fails_is_no_answer_for_a_tier_command():
    """A tier command that cannot look up or read what its decision rests on is refused and writes nothing:
    a path whose parts cannot be checked for links, a review file whose kind cannot be told, a seat script
    that cannot be looked up when the mode is chosen, a packet roster that cannot be looked up before a move,
    and a state that cannot be read before a tier is set. In each the same command on the same packet does
    its job when nothing fails."""
    p = fault_project("answers")

    def every_one(label, task, command, kind, name, allowed, folder=None, until=None):
        """Runs command(env) once undisturbed with its events written down, then once for each event of that
        kind on that name with that one event failing. allowed: whether the undisturbed command goes
        through. Each disturbed run must be refused with every record of the packet as it was. until: the
        record whose first write ends the part of the command that decides; an event after it only serves
        what the command prints, and is left alone."""
        restore = snapshot(p.tasks)
        spec = {"trace": p.trace()["trace"] + ([str(folder), os.path.realpath(str(folder))] if folder else [])}
        result = command(p.disturbed(spec))
        events = {}
        for line in p.said().splitlines():
            program, _, rest = line.partition(": ")
            bits = rest.split()
            if until is not None and rest == "replaced " + until:
                break
            if program.startswith("tier/") and len(bits) == 4 and bits[:3] == ["trace", kind, name]:
                events[program] = max(events.get(program, 0), int(bits[3]))
        after = held_records(p.packet(task))
        restore()
        before = held_records(p.packet(task))
        active = (p.tasks / "ACTIVE").read_bytes() if (p.tasks / "ACTIVE").is_file() else None
        check((result[0] == 0) == allowed and (after != before) == allowed,
              label + (": undisturbed, the command does its job" if allowed else ": undisturbed, the command is refused"),
              "exit %s: %s" % (result[0], result[1][-300:]))
        check(events, label + ": the command makes that %s" % KINDS[kind], p.said()[-300:])
        for program, nth in ((program, nth) for program, count in sorted(events.items()) for nth in range(1, count + 1)):
            fault = {"on": kind, "file": name, "nth": nth, "do": "fail", "in": program}
            code, text = command(p.disturbed(dict(spec, actions=[fault])))
            where = "%s with %s %d of %s failing" % (label, KINDS[kind], nth, name.lstrip("@"))
            check("%s: %s %d of %s fails" % (program, KINDS[kind], nth, name) in p.said(), where + ": the fault fired",
                  p.said()[-300:])
            check(code != 0 and "Traceback" not in text, where + " is refused", "exit %s: %s" % (code, text[-300:]))
            now = (p.tasks / "ACTIVE").read_bytes() if (p.tasks / "ACTIVE").is_file() else None
            check(held_records(p.packet(task)) == before and now == active, where + ": every record is as it was", text[-300:])
            restore()
        return restore

    # The parts of a packet's path, and the kind of its review files, before a mode is written.
    task = "mode-paths"
    assert p.tier("set", "medium", "--task", task)[0] == 0 and p.tier("mode", "standalone", "--task", task)[0] == 0
    asking = dict(p.coordinator(task), PATH=p.plain["PATH"], FAULTS_LOG=str(p.log))

    def choose(env):
        """tier mode orchestrator, asked by the conversation that would coordinate the packet."""
        merged = dict(asking)
        merged.update({key: env[key] for key in ("TIER_FAULTS", "SEAT_FAULTS") if key in env})
        return p.tool("mode", "orchestrator", "--task", task, env=merged)

    for name in ("state.json", "seats.json", "orchestration.json", "codex-exec", GATE, VERIFY):
        every_one("tier mode", task, choose, "stat", "@%s/%s" % (task, name), True)
    p.file(task, GATE).mkdir()
    every_one("tier mode with a folder where a review file belongs", task, choose, "stat", "@%s/%s" % (task, GATE), False)
    p.file(task, GATE).rmdir()
    passes(choose(p.disturbed()), "tier mode, with nothing failing")
    check(p.record(task).get("mode") == "orchestrator", "the mode is written", str(p.record(task).get("mode")))

    # The seat script, when a change of tier asks for the mode again.
    task = "mode-again"
    assert p.tier("set", "medium", "--task", task)[0] == 0 and p.tier("mode", "standalone", "--task", task)[0] == 0
    scripts = p.root / "scripts"
    every_one("tier set to another tier", task, lambda env: p.tool("set", "large", "--task", task, env=env), "stat",
              "@agent-seats.sh", True, folder=scripts, until="@%s/tier.json" % task)
    passes(p.tool("set", "large", "--task", task), "tier set to another tier, with nothing failing")
    check(p.record(task).get("mode") == "pending", "the packet waits for the choice of a mode", str(p.record(task).get("mode")))

    # The packet roster, before a move into a phase whose seat it must name.
    task = "roster-gap"
    assert p.tier("set", "medium", "--task", task)[0] == 0 and p.tier("mode", "standalone", "--task", task)[0] == 0
    passes(p.seats("use", "codex", "--task", task, "--reason", "user: all on codex"), "seats of the packet's own")
    whole = p.file(task, "seats.json").read_bytes()
    p.edit(task, "seats.json", lambda doc: doc["seats"]["build"].update(host=""))
    forward = lambda env: p.tool("advance", "--task", task, env=env)
    every_one("tier advance toward a seat the packet roster does not name", task, forward, "stat", "@%s/seats.json" % task, False)
    check("names no host" in forward(p.disturbed())[1], "undisturbed, the refusal names the gap in the roster")
    p.file(task, "seats.json").write_bytes(whole)
    every_one("tier advance toward a seat the packet roster names", task, forward, "stat", "@%s/seats.json" % task, True)
    passes(forward(p.disturbed()), "tier advance, with nothing failing")
    check(p.state(task)["phase"] == "implementation", "the packet moved", p.state(task)["phase"])

    # The state, before a tier is set on a packet that moved.
    task = "state-read"
    walk(p, task, "medium", stop="verification")
    again = lambda env: p.tool("set", "medium", "--task", task, env=env)
    every_one("tier set on a packet in verification", task, again, "open", "@%s/state.json" % task, True)
    passes(again(p.disturbed()), "tier set, with nothing failing")
    check(p.state(task)["phase"] == "verification", "the packet is still in verification", p.state(task)["phase"])


# =====================================================================
# What a command could not lock or write is said, and its answer stands
# =====================================================================
def own_lines(text):
    """The non-empty lines of a command's standard error that the faults helper did not write."""
    return [line for line in text.splitlines() if line.strip() and not line.startswith("faults:")]


@case
def a_report_without_the_ledgers_lock_still_shows_the_reviews():
    """tier report reads the resource ledger under the file lock of the ledger's folder (.agents/state), which
    is not the packet's lock. On a file system that gives no file locks there, the report says in the ledger's
    line that the resource figures are not available, gives no figure, makes and writes no ledger, and still
    prints its whole review part and ends with exit 0: the veto that keeps @build away stays readable. A lock
    request that fails for another reason and a damaged ledger stay errors, and the commands that write the
    ledger keep needing its lock."""
    p = fault_project("ledger")
    task = "ledger-lock"
    walk(p, task, "large", stop="implementation")
    p.add(task, GATE, NO, 2)
    folder = p.root / ".agents" / "state"
    ledger = folder / "resources.json"
    assert not folder.exists(), "a fresh project has no state folder"
    passes(p.tool("budget", "--task", task, "--tokens", "20000", "--reason", "the owner sets a budget"), "tier budget")
    starts = {"no state folder": None, "no ledger": None, "a ledger": ledger.read_bytes(), "a ledger that is no JSON": b"{\n"}

    def start(name):
        """Puts the state folder and the ledger file in the named starting state."""
        if ledger.exists():
            ledger.unlink()
        if name == "no state folder":
            if folder.exists():
                folder.rmdir()
            return
        folder.mkdir(exist_ok=True)
        if starts[name] is not None:
            ledger.write_bytes(starts[name])

    def kept():
        """What a report must leave alone: the packet's records and the ledger file (None: there is none)."""
        return held_records(p.packet(task)), ledger.read_bytes() if ledger.is_file() else None

    def refuses(error, packet=False):
        """The faults spec in which every request for the file lock of the ledger's folder fails with that
        error; packet: of the packet folder instead."""
        name = "tasks/" + task if packet else ".agents/state"
        return {"actions": [{"on": "lock", "file": name, "nth": "every", "do": "fail", "errno": error}]}

    def report(spec=None):
        """tier report for the task: (exit code, standard output, standard error)."""
        return p.apart("report", "--task", task, env=p.disturbed(spec))

    def whole(out):
        """True when the report has its review part, with the veto in it."""
        return (any(line.startswith("Recorded reviews") and "@gate negative" in line for line in out.splitlines())
                and "Exit 0 is not a review verdict" in out)

    def figures(out):
        """The lines of a report that give figures of the ledger."""
        return [line for line in out.splitlines() if line.startswith("Budget ") and "=" in line]

    asked = "lock request every of .agents/state fails"
    # Nothing refused: the ledger's line with its figures, and the review part.
    for name in ("no state folder", "no ledger", "a ledger"):
        start(name)
        before = kept()
        code, out, err = report()
        check(code == 0 and len(figures(out)) == 1 and whole(out) and kept() == before and not own_lines(err),
              "tier report with %s gives the ledger's figures and its whole review part" % name,
              "exit %s: %s" % (code, (out + err)[-300:]))
    # No file locks for the ledger's folder: its figures are not available, and the rest of the report stands.
    for name in starts:
        for error in NO_LOCKS_ERRORS:
            start(name)
            before = kept()
            code, out, err = report(refuses(error))
            where = "tier report with %s when the lock request of the ledger's folder fails with %s" % (name, error)
            check(asked in p.said(), where + ": the fault fired", p.said()[-300:])
            check(code == 0 and whole(out) and not own_lines(err),
                  where + " still prints its whole review part and ends with exit 0", "exit %s: %s" % (code, (out + err)[-300:]))
            gap = [line for line in out.splitlines() if line.startswith("Budget %s: not available" % task)]
            check(len(gap) == 1 and "no file locks" in gap[0] and not figures(out),
                  where + " says in the ledger's line that the resource figures are not available, and gives none", out[-400:])
            check(kept() == before, where + " makes and writes no ledger and leaves the packet's records as they were")
    # A lock request that fails for another reason is an error, as before.
    for error in ("EIO", "ENOLCK", "EINVAL"):
        start("a ledger")
        before = kept()
        code, out, err = report(refuses(error))
        where = "tier report when the lock request of the ledger's folder fails with %s" % error
        check(asked in p.said(), where + ": the fault fired", p.said()[-300:])
        check(code == 1 and "not available" not in out + err and "Traceback" not in err and kept() == before,
              where + " is an error, not figures that are not available", "exit %s: %s" % (code, (out + err)[-300:]))
    # A damaged ledger is an error, as before.
    for name, damaged in (("no JSON", b"{\n"), ("a list", b"[]\n")):
        start("a ledger")
        ledger.write_bytes(damaged)
        code, out, err = report()
        check(code == 1 and "resource accounting" in err and "not available" not in out + err and ledger.read_bytes() == damaged,
              "tier report with a ledger that is %s is an error" % name, "exit %s: %s" % (code, (out + err)[-300:]))
    # The packet's lock is another lock. The report does not ask for it, and the gate question gets it while
    # the ledger's folder gives none.
    start("a ledger")
    code, out, err = report(refuses(NO_LOCKS_ERRORS[0], packet=True))
    check(code == 0 and len(figures(out)) == 1 and whole(out) and "lock request" not in p.said(),
          "tier report does not ask for the packet's lock", "exit %s: %s | %s" % (code, (out + err)[-300:], p.said()[-200:]))
    code, text = p.tool("build-gate", "--task", task, env=p.disturbed(refuses(NO_LOCKS_ERRORS[0])))
    check(code == 1 and "negative" in text and not names_the_lock(text) and asked not in p.said(),
          "the gate question is answered by the veto while the ledger's folder gives no lock", "exit %s: %s" % (code, text[-300:]))
    # The commands that write the ledger keep needing its lock.
    for name in ("no state folder", "a ledger"):
        for words in (("budget", "--tokens", "30000", "--reason", "a new limit"),
                      ("usage", "--host", "codex", "--request", "r-1", "--input", "5", "--output", "1")):
            start(name)
            before = kept()
            code, text = p.tool(words[0], "--task", task, *words[1:], env=p.disturbed(refuses(NO_LOCKS_ERRORS[0])))
            where = "tier %s with %s when the ledger's folder gives no lock" % (words[0], name)
            check(asked in p.said(), where + ": the fault fired", p.said()[-300:])
            check(code == 1 and "Traceback" not in text and kept() == before, where + " is refused and writes nothing",
                  "exit %s: %s" % (code, text[-300:]))


@case
def a_note_that_a_read_only_packet_refuses_is_said_to_be_left_out():
    """tier measure and tier show owe the record the coding start, the first time they see a source file
    changed; tier suggest owes it its suggestion. When the packet folder is read-only, or the write fails
    with an error of a read-only place, each keeps its result and exit 0, leaves the record as it was, and
    says once on standard error, in the fixed line with its own name, that the note was not recorded.
    Nothing is said when no note is owed, and a write that fails for another reason stays an error."""
    p = fault_project("notes")
    source = p.root / "src" / "app.ts"
    plain = source.read_text()
    task = "read-only-note"
    walk(p, task, "medium", stop="implementation")
    # A record as it is before any code changed: no coding start on it.
    p.edit(task, "tier.json", lambda record: record.update(coding_started_tier=None, coding_started_at=None))
    folder = p.packet(task)
    restore = snapshot(folder)
    # Permission bits do not hold root back: there the stand-in failures of the write stand for them.
    bits = os.geteuid() != 0
    left_out = ("tier %s: not recorded (packet is read-only). The result of this command is calculated and stands; %s is "
                "not saved, and the packet's record is as it was")
    start = "the coding start of task " + task
    notes = (("measure", ("measure",), '"counted_lines"', start, lambda record: record.get("coding_started_tier") == "medium"),
             ("show", ("show",), "task: ", start, lambda record: record.get("coding_started_tier") == "medium"),
             ("suggest", ("suggest", "--lines", "20"), "Suggested: ", "the suggestion",
              lambda record: record.get("suggested") is not None))

    def tried(words, spec=None, read_only=False):
        """Runs one note command, on a packet folder without its write bits when read_only: (exit code,
        standard output, its own lines on standard error)."""
        if read_only:
            folder.chmod(0o555)
        try:
            code, out, err = p.apart(words[0], "--task", task, *words[1:], env=p.disturbed(spec))
        finally:
            folder.chmod(0o755)
        return code, out, own_lines(err)

    try:
        source.write_text("export const a = 2;\n")
        for name, words, result_text, what, noted in notes:
            ways = [("the write of the record fails with " + error, {"actions": [fails(task + "/tier.json", errno=error)]}, False)
                    for error in ("EACCES", "EPERM", "EROFS")]
            if bits:
                ways.insert(0, ("the packet folder is read-only", None, True))
            for way, spec, read_only in ways:
                before = held_records(folder)
                code, out, said = tried(words, spec, read_only)
                where = "tier %s when %s" % (name, way)
                if spec is not None:
                    check("write 1 of %s/tier.json fails" % task in p.said(), where + ": the fault fired", p.said()[-300:])
                check(code == 0 and result_text in out, where + " keeps its result and ends with exit 0",
                      "exit %s: %s" % (code, out[-300:]))
                check(said == [left_out % (name, what)],
                      where + " says once, in the fixed line with its own name, that the note was not recorded",
                      " | ".join(said) or "(nothing on standard error)")
                check(held_records(folder) == before, where + " leaves the record as it was")
                restore()
            # A write that fails for another reason is an error.
            before = held_records(folder)
            code, out, said = tried(words, {"actions": [fails(task + "/tier.json")]})
            where = "tier %s when the write of the record fails with EIO" % name
            check("write 1 of %s/tier.json fails" % task in p.said(), where + ": the fault fired", p.said()[-300:])
            check(code == 1 and not any("not recorded" in line for line in said) and held_records(folder) == before,
                  where + " is an error, not a note that was left out", "exit %s: %s" % (code, " | ".join(said)[-300:]))
            restore()
            # The write goes through: the note is on record, and nothing is said.
            code, out, said = tried(words)
            check(code == 0 and result_text in out and noted(p.record(task)) and not said,
                  "tier %s on a packet that can be written records its note and says nothing" % name,
                  "exit %s: %s" % (code, " | ".join(said)[-300:]))
            restore()
        # No note is owed: nothing is said. A fault project keeps the real tier script beside its stand-in, as
        # a file git does not know: that copy is kept out of the change here, or a file would always have
        # changed.
        exclude = p.root / ".git" / "info" / "exclude"
        listed = exclude.read_text()
        try:
            exclude.write_text(listed + ("" if listed.endswith("\n") else "\n") + "scripts/agent-tier.real.py\n")
            for name, words, result_text, what, noted in notes[:2]:
                source.write_text(plain)
                assert json.loads(p.apart("measure", "--task", task)[1])["files"] == [], "no file of the project changed"
                before = held_records(folder)
                code, out, said = tried(words, read_only=bits)
                check(code == 0 and result_text in out and not said and held_records(folder) == before,
                      "tier %s on a read-only packet says nothing while no source file changed: no note is owed" % name,
                      "exit %s: %s" % (code, " | ".join(said)[-300:]))
                source.write_text("export const a = 2;\n")
                assert json.loads(p.apart("measure", "--task", task)[1])["files"] != [], "a source file changed"
                restore()
                p.edit(task, "tier.json", lambda record: record.update(coding_started_tier="medium",
                                                                       coding_started_at="2026-01-01T00:00:00Z"))
                before = held_records(folder)
                code, out, said = tried(words, read_only=bits)
                check(code == 0 and result_text in out and not said and held_records(folder) == before,
                      "tier %s on a read-only packet says nothing when the coding start is on record: no note is owed" % name,
                      "exit %s: %s" % (code, " | ".join(said)[-300:]))
                restore()
        finally:
            exclude.write_text(listed)
    finally:
        folder.chmod(0o755)
        source.write_text(plain)


def names_defined_twice():
    """The top-level names this file defines more than once. The later definition would replace the earlier
    one for every case that uses it, without a word."""
    import ast
    seen, twice = set(), []
    for node in ast.parse(Path(__file__).read_text(encoding="utf-8")).body:
        if isinstance(node, (ast.FunctionDef, ast.ClassDef)):
            found = [node.name]
        elif isinstance(node, ast.Assign):
            found = [target.id for target in node.targets if isinstance(target, ast.Name)]
        else:
            found = []
        for name in found:
            if name in seen:
                twice.append(name)
            seen.add(name)
    return twice


def main():
    """Builds the stand-ins, then runs the cases (TEST_ONLY names some) and reports the failed
    expectations."""
    twice = names_defined_twice()
    if twice:
        raise SystemExit("review-freshness-test: defined twice in this file: " + ", ".join(twice))
    HOME.mkdir()
    (HOME / ".codex").mkdir()
    STUB.mkdir()
    (STUB / "codex").write_text('#!/bin/bash\nprintf "%s\\n" "stand-in codex: $*" >> "${STUB_LOG:-/dev/null}"\nexit 0\n')
    (STUB / "codex").chmod(0o755)
    FAULTS.write_text(FAULTS_SOURCE)
    SEQUENCE.write_text(SEQUENCE_SOURCE)
    SWAP.write_text(SWAP_SOURCE)
    # The stand-in python3: it puts the faults helper in front of the seat
    # script's program when SEAT_FAULTS is set, and is the real one otherwise.
    SHIM.mkdir()
    real = shutil.which("python3", path=BASE["PATH"])
    front = "exec(compile(open(%r).read(), %r, 'exec'), {'__name__': 'seat_faults'})\n" % (str(FAULTS), str(FAULTS))
    (SHIM / "front.py").write_text(
        "import os, sys\n"
        "args = sys.argv[1:]\n"
        "if os.environ.get('SEAT_FAULTS') and '-c' in args:\n"
        "    at = args.index('-c') + 1\n"
        "    if at < len(args) and 'class SeatsError' in args[at]:\n"
        "        args[at] = %r + args[at]\n"
        "os.execv(%r, [%r] + args)\n" % (front, real, real))
    (SHIM / "python3").write_text('#!/bin/bash\nexec %s -I -S %s "$@"\n' % (shlex.quote(real), shlex.quote(str(SHIM / "front.py"))))
    (SHIM / "python3").chmod(0o755)
    names = [function.__name__ for function in CASES]
    unknown = [name for name in ONLY if name not in names]
    if unknown:
        raise SystemExit("unknown case: " + ", ".join(unknown))
    global PROJECT
    PROJECT = Project("flows")
    for function in CASES:
        if ONLY and function.__name__ not in ONLY:
            continue
        try:
            function()
        except SystemExit:
            raise
        except Exception as exc:  # noqa: BLE001 - a step that cannot be set up ends its case, not the list
            check(False, "%s stopped" % function.__name__, "%s: %s" % (type(exc).__name__, exc))
    if FAILURES:
        raise SystemExit("review-freshness-test: %d failed expectation(s)" % len(FAILURES))
    print("review-freshness-test: OK")


PROJECT = None
if __name__ == "__main__":
    try:
        main()
    finally:
        for folder, _, files in os.walk(TMP):
            for name in files:
                with_bits = os.path.join(folder, name)
                if not os.path.islink(with_bits):
                    os.chmod(with_bits, stat.S_IRUSR | stat.S_IWUSR | (os.stat(with_bits).st_mode & stat.S_IXUSR))
        shutil.rmtree(TMP, ignore_errors=True)
