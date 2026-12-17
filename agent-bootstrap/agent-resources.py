"""Local verification evidence and packet accounting. Loaded by isolated Python."""
import contextlib
import fcntl
import fnmatch
import hashlib
import itertools
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import time


def digest(data):
    return hashlib.sha256(data).hexdigest()


def file_digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(131072), b""):
            result.update(block)
    return result.hexdigest()


def local(root, *parts):
    path = root
    for part in parts:
        path = path / part
        if path.is_symlink():
            raise ValueError("linked packet or resource path")
    return path


def save(path, data):
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as stream:
        tmp = Path(stream.name)
        try:
            json.dump(data, stream, sort_keys=True)
            stream.write("\n")
            stream.close()
            os.replace(tmp, path)
        finally:
            if tmp.exists():
                tmp.unlink()


class Busy(ValueError):
    """Another process verifies this checkout: unverified, not an error."""


def lock_wait():
    if os.environ.get("HARNESS_KIT_TEST_HOOKS") == "1":
        with contextlib.suppress(ValueError):
            return float(os.environ.get("AGENT_GUARD_TEST_VERIFY_LOCK_SECONDS", 30))
    return 30


def valid_task(task):
    return isinstance(task, str) and re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", task)


def packet_state(root, task):
    if not valid_task(task):
        return None
    path = local(root, ".agents", "tasks", task, "state.json")
    if path.is_file():
        try:
            state = json.loads(path.read_text())
        except (OSError, ValueError, RecursionError):
            # One damaged packet must not block every close-out.
            return None
        if isinstance(state, dict) and state.get("task_id") == task:
            return state
    return None


def active_task(root):
    """A Stop hook cannot choose between two open tasks."""
    tasks = local(root, ".agents", "tasks")
    names = []
    for p in tasks.glob("*/state.json"):
        state = packet_state(root, p.parent.name)
        if state and state.get("status") == "open":
            names.append(p.parent.name)
    return names[0] if len(names) == 1 else None


def git(root, *args):
    return subprocess.run(["git", "--no-optional-locks", *args], cwd=root, timeout=30,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True).stdout


def names(raw):
    return {os.fsdecode(p) for p in raw.split(b"\0") if p}


def valid_patterns(patterns):
    return isinstance(patterns, list) and patterns and all(
        isinstance(p, str) and p.strip() and not p.startswith("/") and ".." not in p.split("/")
        for p in patterns)


def _variants(pattern):
    # Each "**/" may also stand for no folder at all.
    parts = re.split(r"(?:(?<=/)|^)\*\*/", pattern)
    if len(parts) > 5:
        yield pattern
        yield "".join(parts)
        return
    for keep in itertools.product((True, False), repeat=len(parts) - 1):
        yield parts[0] + "".join(("**/" if flag else "") + part for flag, part in zip(keep, parts[1:]))


def path_matches(name, pattern):
    """Over-match on purpose: a wrong match runs one more check, a miss skips one.
    A pattern counts as written and without its outer spaces (" src/a" may be
    a real name)."""
    return any(_path_matches(name, p) for p in {pattern, pattern.strip()})


def _path_matches(name, pattern):
    pattern = re.sub(r"^(?:\./)+", "", pattern)
    stem = pattern.rstrip("/")
    if stem in ("", ".") or pattern.count("**/") > 4:
        # The whole project, or too many "**/" to expand: run the check.
        return True
    if not any(c in stem for c in "*?["):
        return name == stem or name.startswith(stem + "/")
    return any(fnmatch.fnmatchcase(name, v) or fnmatch.fnmatchcase(name, v.rstrip("/") + "/*")
               for v in _variants(pattern))


class Verification:
    """Serialize packet checks. Reuse only stable, labelled fast passes with intact logs."""

    def __init__(self, root, task, report, scope, refresh):
        self.root = root
        self.report = report
        self.scope = scope
        self.task = task or active_task(root)
        self.label = os.environ.get("AGENT_VERIFY_ENVIRONMENT", "").strip()
        self.refresh = refresh
        self.changed = None
        self.cache = {}
        self.key = None
        self.path = None
        self.started = None
        self.raw = None
        state = packet_state(root, self.task)
        if not state:
            return
        self.base = state.get("base_commit")
        self.packet = root / ".agents/tasks" / self.task
        # A process holds this descriptor through the final report rename.
        self.lock = os.open(root, os.O_RDONLY)
        deadline = time.monotonic() + lock_wait()
        while True:
            try:
                fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    os.close(self.lock)
                    raise Busy("verification busy in this checkout: another seat is verifying")
                time.sleep(0.1)
        folder = local(root, ".agents", "state", "evidence")
        folder.mkdir(parents=True, exist_ok=True)
        self.path = local(folder, self.task + ".json")
        if scope == "fast":
            self.key = self.snapshot()
            if self.key and self.path.is_file() and not refresh:
                try:
                    data = json.loads(self.path.read_text())
                    if data.get("key") == self.key and isinstance(data.get("passes"), dict):
                        self.cache = data["passes"]
                except (ValueError, AttributeError, OSError):
                    pass
        # A failed, killed or forced verification must never leave an older pass eligible.
        if self.path.exists():
            self.path.unlink()

    def snapshot(self):
        try:
            if not isinstance(self.base, str) or not re.fullmatch("[a-f0-9]{40,64}", self.base):
                return None
            # --no-relative: names from the Git root even under diff.relative=true.
            tracked = names(git(self.root, "diff", "--no-relative", "--name-only", "--no-renames", "-z", self.base, "--"))
            new = names(git(self.root, "ls-files", "--others", "--exclude-standard", "-z"))
            staged = names(git(self.root, "diff", "--no-relative", "--cached", "--name-only", "--no-renames", "-z",
                               self.base, "--"))
            # git diff names files from the Git root, ls-files from the project and
            # check paths are project-relative: drop the project's prefix once.
            # Only Git's line end goes: a folder name may start or end with a space.
            prefix = os.fsdecode(git(self.root, "rev-parse", "--show-prefix")).rstrip("\n")
            self.changed = {name[len(prefix):] if prefix and name.startswith(prefix) else name
                            for name in tracked | staged} | new
            if not self.label or self.root.resolve() != self.root:
                return None
            state = packet_state(self.root, self.task)
            if not state or state.get("base_commit") != self.base:
                return None
            # The base identifies unchanged files. Hash changed worktree content and
            # index entries separately. A commit-message edit preserves this key.
            parts = [self.task, self.base, self.label, os.environ["DETECTOR_JSON"],
                     file_digest(Path(os.environ["CONTRACT_PATH"])),
                     digest(git(self.root, "ls-files", "--stage", "-z"))]
            for name in ("task.md", "user-decision.md"):
                path = local(self.packet, name)
                parts.append(file_digest(path) if path.is_file() else None)
            for name in sorted(self.changed):
                if name.startswith(".agents/"):
                    continue
                path = self.root / name
                try:
                    mode = path.lstat().st_mode
                except FileNotFoundError:
                    parts.append((name, "deleted"))
                    continue
                if not stat.S_ISREG(mode) or path.resolve() != path:
                    return None
                parts.append((name, mode, file_digest(path)))
            return digest(json.dumps(parts).encode())
        except (OSError, ValueError, subprocess.SubprocessError):
            self.changed = None
            return None

    def affected(self, patterns):
        return not self.changed or not valid_patterns(patterns) or any(
            path_matches(name, pattern) for name in self.changed for pattern in patterns)

    def lookup(self, command, klass):
        prior = self.cache.get(command)
        if (not isinstance(prior, dict) or prior.get("class") != klass or prior.get("status") != "pass"
                or prior.get("exit_code") != 0 or prior.get("command") != command):
            return None
        try:
            path = self.root / prior["log_path"]
            if (path.parent != Path(os.environ["VERIFY_LOG_DIR"]) or path.is_symlink()
                    or not path.is_file() or file_digest(path) != prior["log_sha256"]):
                return None
        except (OSError, KeyError, TypeError):
            return None
        return dict(prior, reused=True, duration_ms=0)

    def start(self):
        if self.path and self.started is None:
            with Ledger(self.root, self.task) as ledger:
                ledger.charge("checks")
            self.started = time.monotonic()

    def finish(self, status, results):
        if not self.path:
            return status
        if self.started is not None and not os.environ.get("AGENT_ORCH_PARENT"):
            with Ledger(self.root, self.task) as ledger:
                ledger.add_duration(self.started)
        if status != "pass" or not self.key:
            return status
        if self.key != self.snapshot():
            if any(row.get("reused") for row in results):
                raise ValueError("verification inputs changed during reuse")
            return status
        passes = {}
        for item in results:
            if item.get("status") == "pass":
                if not item.get("reused"):
                    item["log_sha256"] = file_digest(self.root / item["log_path"])
                passes[item["command"]] = item
        save(self.path, dict(key=self.key, passes=passes, report=self.report.name))
        return status


LIMITS = ("tokens", "requests", "dispatches", "checks", "retries", "seconds")


def usage(host, inputs, cached, created, output, requests=1):
    """Normalize provider conventions exactly once at ingestion."""
    if (host not in ("codex", "claude") or any(type(x) is not int or x < 0
            for x in (inputs, cached, created, output, requests)) or not requests):
        raise ValueError("invalid usage counters")
    if host == "codex" and (created or cached > inputs):
        raise ValueError("Codex input already includes cached tokens")
    total_input = inputs if host == "codex" else inputs + cached + created
    return dict(host=host, tokens=total_input + output, requests=requests, cached=cached,
                created=created, output=output, input=total_input - cached - created)


class Ledger:
    """Serialize short read/modify/write transactions. Never hold across a model or test."""

    def __init__(self, root, task):
        if not valid_task(task):
            raise ValueError("invalid task")
        self.task = task
        self.directory = local(Path(root), ".agents", "state")
        self.path = local(self.directory, "resources.json")

    def __enter__(self):
        self.directory.mkdir(parents=True, exist_ok=True)
        self.fd = os.open(self.directory, os.O_RDONLY)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX)
            self.data = json.loads(self.path.read_text()) if self.path.exists() else {}
            self.group = self.find(self.task)
            self.pool = self.data[self.group]
            self.original = json.dumps(self.data, sort_keys=True)
            return self
        except BaseException:
            os.close(self.fd)
            raise

    def __exit__(self, exc, *_):
        try:
            if exc is None and json.dumps(self.data, sort_keys=True) != self.original:
                save(self.path, self.data)
        finally:
            os.close(self.fd)

    def find(self, task):
        for name, pool in self.data.items():
            if task in pool["members"]:
                return name
        self.data[task] = dict(members=[task], limits={}, events={}, totals={}, decisions=[])
        return task

    def configure(self, reason, share, limits, acknowledge):
        if not reason.strip() or any(k not in LIMITS or type(v) is not int or v <= 0 for k, v in limits.items()):
            raise ValueError("provide a decision and positive budget limits")
        if share:
            target = self.find(share)
            if target == self.group or self.pool["limits"] or limits:
                raise ValueError("choose another pool and link a task without its own limits")
            source = self.data.pop(self.group)
            self.group = target
            self.pool = self.data[target]
            self.pool["members"].extend(source["members"])
            self.pool["decisions"].extend(source["decisions"])
            for key, row in source["events"].items():
                self.record(key, row)
            self.add(**source["totals"])
        if acknowledge:
            total = self.pool["totals"].get("unknown", 0)
            if not total or self.pool.get("accepted", 0) >= total:
                raise ValueError("no missing usage awaiting a decision")
            self.pool["accepted"] = total
        if not share and not limits and not acknowledge:
            raise ValueError("choose a limit or share a budget")
        self.pool["limits"].update(limits)
        self.pool["decisions"].append(dict(task=self.task, reason=reason, limits=limits, share=share, accepted=self.pool.get("accepted", 0)))

    def add(self, **changes):
        totals = self.pool["totals"]
        for key, value in changes.items():
            totals[key] = totals.get(key, 0) + value

    def add_duration(self, started):
        self.add(seconds=round(max(0, time.monotonic()-started), 3))

    def record(self, key, row):
        previous = self.pool["events"].setdefault(key, row)
        if previous != row:
            raise ValueError("request already has different usage")

    def counters(self):
        totals = dict(self.pool["totals"])
        for row in self.pool["events"].values():
            for key, value in row.items():
                if key != "host":
                    totals[key] = totals.get(key, 0) + value
            host = row["host"]
            totals[host] = totals.get(host, 0) + row["tokens"]
        return totals

    def stopped(self):
        totals = self.counters()
        return [key for key, cap in self.pool["limits"].items() if
                totals.get(key, 0) >= cap or (key in ("requests", "tokens") and
                totals.get("unknown", 0) > self.pool.get("accepted", 0))]

    def charge(self, kind, retry=False):
        stopped = self.stopped()
        if kind == "checks" and os.environ.get("AGENT_ORCH_PARENT"):
            # A reserved worker must still complete its own mandatory close-out.
            stopped = [k for k in stopped if k not in ("dispatches", "retries")]
        if stopped:
            raise ValueError("budget paused (" + ", ".join(stopped) + "). Ask the user before continuing")
        self.add(**{kind: 1})
        if retry:
            self.add(retries=1)

    def summary(self):
        counters = self.counters()
        metrics = LIMITS + ("input", "cached", "created", "output", "claude", "codex", "unknown")
        line = " ".join(f"{key}={round(counters.get(key,0),3)}" for key in metrics)
        limits = " ".join(f"{k}<={v}" for k,v in sorted(self.pool["limits"].items())) or "unset"
        return f"Budget {self.group} {'paused' if self.stopped() else 'open'} (observed) {line} limits {limits}"
