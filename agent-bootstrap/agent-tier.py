#!/usr/bin/env python3
"""Change tiers for a harness-kit project.

Generated projects get this file as scripts/agent-tier.py. Run it through
`scripts/agent-guard.sh tier ...`. One evaluator holds the tier rules, so
`tier suggest` and pre-final judge a change the same way. Only this program
writes .agents/tasks/<id>/tier.json. Stdlib only; Python 3.8 or newer.

Exit codes: 0 done; 1 bad input, policy or file; 70 a bug in this program.
"""
import argparse
import contextlib
import contextvars
import datetime
import errno
import fnmatch
import hashlib
import json
import os
import posixpath
import re
import secrets
import stat
import statistics
import subprocess
import sys
import tempfile
import time


class TierError(Exception):
    """Bad input, policy or file: exit 1. Anything else is a bug: exit 70."""


class ReadFailed(TierError):
    """A file that is there could not be read: the system refused the read
    or failed it. It is not a file that says nothing usable, so a caller
    that falls back to a default for such a file lets this error pass."""


class FolderReplaced(TierError):
    """Another folder sits at the path of the packet folder this command
    locked, or the path can no longer be looked up. It is no review file
    that cannot be read: a handler that goes on after one of those lets this
    error pass."""


_warned = set()


def warn(message):
    if message not in _warned:
        _warned.add(message)
        print(f"agent-guard: warn: {message}", file=sys.stderr)


# Set by configure() from --root.
ROOT = TASKS_DIR = ACTIVE_PATH = SEATS_PATH = ""


def configure(root):
    """Point the script at a project root, which must be a folder that can be looked up."""
    global ROOT, TASKS_DIR, ACTIVE_PATH, SEATS_PATH
    if entry_kind(root) != "dir":
        raise TierError(f"--root is not a directory: {root}")
    ROOT = root
    TASKS_DIR = os.path.join(root, ".agents", "tasks")
    ACTIVE_PATH = os.path.join(TASKS_DIR, "ACTIVE")
    SEATS_PATH = os.path.join(root, "docs", "agent-configs", "seats.json")


def display(path):
    """A path inside the project, relative to it; any other path as is."""
    path = str(path)
    if ROOT:
        relative = os.path.relpath(path, ROOT)
        if relative != ".." and not relative.startswith("../"):
            return relative
    return path


def entry_kind(path, follow=True):
    """What sits at a path of the kit's own records: None when the system
    says that nothing is there (no such file, or a part of the path is not a
    folder), else "dir", "file", "link" (only when follow is false) or
    "other". Every other failure of the lookup is a TierError: a record
    that cannot be looked up must never read as a record that is missing.
    That holds for a link whose target is gone as well: with follow, the
    system reports it like a missing file, but something sits at the path
    and what it stands for cannot be reached."""
    fd, name = held_in(path)
    try:
        if fd is None:
            mode = (os.stat(path) if follow else os.lstat(path)).st_mode
        else:
            mode = os.stat(name, dir_fd=fd, follow_symlinks=follow).st_mode
    except (FileNotFoundError, NotADirectoryError):
        if follow and entry_kind(path, follow=False) == "link":
            raise TierError(f"cannot look up {display(path)}: it is a link that leads nowhere")
        return None
    except (OSError, ValueError) as exc:
        raise TierError(f"cannot look up {display(path)}: {getattr(exc, 'strerror', None) or exc}")
    if stat.S_ISDIR(mode):
        return "dir"
    if stat.S_ISREG(mode):
        return "file"
    return "link" if stat.S_ISLNK(mode) else "other"


def loose_kind(path, follow=True):
    """The same for a path that a command only measures or reports (the
    user's working tree, the event log): a lookup that fails counts as
    nothing there. Never for a packet's record, state, roster or reviews."""
    try:
        return entry_kind(path, follow)
    except TierError:
        return None


_MISSING = object()
# The records of a packet that a tier command replaces as a whole.
RECORD_FILES = ("tier.json", "state.json", "orchestration.json")
# The packet folders whose lock this command holds, by absolute path, each
# with the descriptor the lock is on (see packet_lock).
HELD = {}
# The descriptors among them through which this command has written a file.
WROTE = set()


def held_in(path):
    """(descriptor, name below it) for a path inside a packet folder whose
    lock this command holds, else (None, path). The command reaches such a
    file through the descriptor: it is the file of the folder that is
    locked, whatever sits at the folder's path by now."""
    if HELD:
        full = os.path.abspath(path)
        for folder, fd in HELD.items():
            if full.startswith(folder + os.sep):
                return fd, full[len(folder) + 1:]
    return None, path


def open_text(path, **how):
    """Opens a file for reading as text. A file in a packet folder whose lock
    this command holds is opened below the folder's descriptor (see held_in)."""
    fd, name = held_in(path)
    if fd is None:
        return open(path, **how)
    return open(path, opener=lambda _path, flags: os.open(name, flags, dir_fd=fd), **how)


def entry_size(path):
    """The size in bytes of the file at a path of the kit's own records (see held_in)."""
    fd, name = held_in(path)
    return (os.stat(path) if fd is None else os.stat(name, dir_fd=fd)).st_size


def still_there(packet, fd):
    """Stops the command when the folder at the packet's path is no longer
    the one whose lock the descriptor holds: a copy took its place, it was
    moved away, or the path cannot be looked up. The lock then guards a
    folder that no other command reaches, so nothing this command read there
    decides anything, and nothing more is written there. The error says
    whether the command had written by then: what it wrote is in the folder
    it locked, and the user looks at the packet before running it again."""
    try:
        same = os.path.samestat(os.fstat(fd), os.stat(packet))
    except OSError:
        same = False
    if not same:
        done = ("what this command wrote went into the folder it locked, and nothing more is written there: check "
                "the packet with tier show before you run the command again" if fd in WROTE
                else "nothing was written there. Run the command again")
        raise FolderReplaced(f"{display(packet)} is no longer the folder this command locked (it was replaced or "
                             f"cannot be looked up); {done}")


def read_json(path, missing=_MISSING):
    """The parsed file. A missing file gives `missing` when it is passed. Any
    other failure (unreadable, not JSON, nested too deep) is a TierError, and
    so is a file that holds null: it exists and says nothing, which is not
    the same as a file that is missing. Missing means that nothing sits at
    the path; a link whose target is gone is there and cannot be read. A
    read the system refused or failed is the TierError ReadFailed, and so is
    such a link, or a path that cannot be looked up after the read found
    nothing: the file may be there, and what it says is not known."""
    try:
        with open_text(path, encoding="utf-8") as handle:
            text = handle.read()
        data = json.loads(text)
    except (FileNotFoundError, NotADirectoryError):
        try:
            there = entry_kind(path, follow=False) is not None
        except TierError as exc:
            raise ReadFailed(str(exc))
        if there:
            raise ReadFailed(f"cannot read {display(path)}: it is a link that leads nowhere")
        if missing is _MISSING:
            raise TierError(f"cannot read {display(path)}: the file is missing")
        return missing
    except OSError as exc:
        raise ReadFailed(f"cannot read {display(path)}: {exc}")
    except (ValueError, RecursionError) as exc:
        raise TierError(f"cannot read {display(path)}: {exc}")
    if data is None:
        raise TierError(f"cannot read {display(path)}: it holds null, not a JSON object or list")
    return data


def plural(count, word):
    return f"{count} {word}" + ("" if count == 1 else "s")


def shown(path):
    return path.replace("\n", "\\n").replace("\r", "\\r")


def string_list(value):
    return isinstance(value, list) and all(isinstance(item, str) and item for item in value)


def whole_number(value):
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


# ---- rules: kit lists from the context policy, plus the project's own ----
def load_rules(policy_path, contract_path):
    """The rules a change is measured against: the kit's limits and lists from
    the context policy, plus the project's own lists from its tech-stack
    contract. A contract that is missing or is not valid JSON adds nothing."""
    policy = read_json(policy_path)
    if not isinstance(policy, dict):
        raise TierError(f"{display(policy_path)} is not a JSON object")

    def bad(key):
        return TierError(f"context policy {key} is missing or not valid; update the kit, then run scripts/verify-ai-deps.sh")

    tier_rules = policy.get("tier_rules")
    limits = {}
    for name in ("small", "medium"):
        entry = tier_rules.get(name) if isinstance(tier_rules, dict) else None
        if not (isinstance(entry, dict) and whole_number(entry.get("max_files")) and whole_number(entry.get("max_lines"))):
            raise bad("tier_rules")
        limits[name] = {"max_files": entry["max_files"], "max_lines": entry["max_lines"]}
    lists = {}
    for key in ("risk_tokens", "risk_paths", "dependency_manifests", "dependency_locks"):
        if not string_list(policy.get(key)):
            raise bad(key)
        lists[key] = list(policy[key])
    # Optional: an older policy without it keeps every binary at medium.
    assets = policy.get("binary_asset_extensions", [])
    if not (string_list(assets) and all(ASSET_EXTENSION.fullmatch(name) for name in assets)):
        raise bad("binary_asset_extensions")
    test_patterns = policy.get("test_patterns")
    if not (isinstance(test_patterns, dict) and string_list(test_patterns.get("dirs"))
            and string_list(test_patterns.get("names"))):
        raise bad("test_patterns")

    project = {"risk_paths": [], "generated_files": [], "binary_asset_extensions": []}
    if loose_kind(contract_path) == "file":
        try:
            contract = read_json(contract_path)
        except TierError:
            # Unreadable, not JSON or nested too deep: bad user JSON, ignored.
            contract = None
            warn("project-tech-stack.json is not valid JSON; its risk_paths, generated_files and "
                 "binary_asset_extensions are ignored")
        if isinstance(contract, dict):
            for key in project:
                if key not in contract:
                    continue
                if string_list(contract[key]):
                    project[key] = list(contract[key])
                else:
                    what = "extensions" if key == "binary_asset_extensions" else "paths"
                    warn(f"project-tech-stack.json {key} is not a list of {what}; it is ignored")

    # An entry like "." or "*.psd" would match nothing or every file with no
    # extension: warned about and left out.
    project_assets = [name for name in project["binary_asset_extensions"] if ASSET_EXTENSION.fullmatch(name)]
    for name in project["binary_asset_extensions"]:
        if not ASSET_EXTENSION.fullmatch(name):
            warn(f"project-tech-stack.json binary_asset_extensions: {shown(name)} is not an extension like png; it is ignored")
    return {
        "limits": limits,
        "risk_tokens": {token.lower() for token in lists["risk_tokens"]},
        "risk_paths": list(dict.fromkeys(lists["risk_paths"] + project["risk_paths"])),
        "manifests": lists["dependency_manifests"],
        "locks": set(lists["dependency_locks"]),
        "test_dirs": {name.lower() for name in test_patterns["dirs"]},
        # A name pattern with a capital ("*Test.kt") matches case-sensitively,
        # so "Latest.kt" is not a test; the others ignore case.
        "test_names": [(name, name != name.lower()) for name in test_patterns["names"]],
        "generated": project["generated_files"],
        "assets": {name.lower().lstrip(".") for name in assets + project_assets},
    }


# ---- path matching: gitignore-style ----
# "**/" is zero or more directories; "dir/**" is everything under dir;
# "*", "?" and "[...]" stay inside one segment; a pattern with no "/" matches
# a file or folder name in any directory. As in .gitignore, a pattern that
# matches a folder covers what is in it. A pattern that does not compile is
# skipped.
_regex_cache = {}


def _translate(pattern):
    out = []
    i, n = 0, len(pattern)
    while i < n:
        segment_start = i == 0 or pattern[i - 1] == "/"
        if segment_start and pattern.startswith("**", i) and (i + 2 == n or pattern[i + 2] == "/"):
            if i + 2 == n:
                out.append(".*")
                i += 2
            else:
                out.append("(?:[^/]+/)*")
                i += 3
            continue
        char = pattern[i]
        if char == "*":
            while i < n and pattern[i] == "*":
                i += 1
            out.append("[^/]*")
            continue
        if char == "?":
            out.append("[^/]")
            i += 1
            continue
        if char == "[":
            j = i + 1
            if j < n and pattern[j] in "!^":
                j += 1
            if j < n and pattern[j] == "]":
                j += 1
            while j < n and pattern[j] != "]":
                j += 1
            if j < n:
                body = pattern[i + 1:j]
                negate = body[:1] in ("!", "^")
                if negate:
                    body = body[1:]
                body = "".join("\\" + c if c in "\\[]&~|^" else c for c in body)
                out.append("(?!/)[" + ("^" if negate else "") + body + "]")
                i = j + 1
                continue
        out.append(re.escape(char))
        i += 1
    return "".join(out)


def bad_pattern(pattern, exc):
    warn(f"pattern {pattern!r} is not valid ({exc}); it is skipped")


def path_match(pattern, path, icase=False):
    original = pattern
    if pattern.endswith("/"):
        stem = pattern.rstrip("/")
        pattern = (stem if "/" in stem else "**/" + stem) + "/**"
    anchored = "/" in pattern
    if anchored:
        pattern = pattern.lstrip("/")
    key = (pattern, icase)
    if key not in _regex_cache:
        try:
            _regex_cache[key] = re.compile(_translate(pattern), re.IGNORECASE if icase else 0)
        except re.error as exc:
            bad_pattern(original, exc)
            _regex_cache[key] = None
    regex = _regex_cache[key]
    if regex is None:
        return False
    # As in .gitignore, a pattern that matches a folder also matches what is
    # in it: app/ledger matches app/ledger/post.py.
    parts = path.split("/")
    for end in range(len(parts), 0, -1):
        subject = "/".join(parts[:end]) if anchored else parts[end - 1]
        if regex.fullmatch(subject) is not None:
            return True
    return False


def name_match(name, pattern, exact=True):
    try:
        if exact:
            return fnmatch.fnmatchcase(name, pattern)
        return fnmatch.fnmatchcase(name.lower(), pattern.lower())
    except re.error as exc:
        bad_pattern(pattern, exc)
        return False


_WORD = re.compile(r"[A-Z]+(?=[A-Z][a-z])|[A-Z]?[a-z]+|[A-Z]+|[0-9]+")


def name_words(name):
    # "AuthService.swift" -> auth, service, swift; "useAuth.ts" -> use, auth, ts.
    # Each pair of neighbouring words joined is added too: "signIn" -> signin.
    words = []
    for part in re.split(r"[-_.]+", name):
        words.extend(word.lower() for word in _WORD.findall(part))
    return words + [first + second for first, second in zip(words, words[1:])]


def risk_of(path, rules):
    """Returns {"path", "kind", "match"} when the path is risky, else None."""
    if path.lower().endswith((".md", ".mdx")):
        return None
    for pattern in rules["risk_paths"]:
        if path_match(pattern, path, icase=True):
            return {"path": path, "kind": "pattern", "match": pattern}
    for segment in path.split("/"):
        for word in name_words(segment):
            if word in rules["risk_tokens"]:
                return {"path": path, "kind": "token", "match": word}
    return None


def is_test(path, rules):
    parts = path.split("/")
    if any(part.lower() in rules["test_dirs"] for part in parts[:-1]):
        return True
    return any(name_match(parts[-1], pattern, exact) for pattern, exact in rules["test_names"])


def is_lock(path, rules):
    return posixpath.basename(path) in rules["locks"]


def is_generated(path, rules):
    return any(path_match(pattern, path) for pattern in rules["generated"])


def is_manifest(path, rules):
    name = posixpath.basename(path)
    return any(name_match(name, pattern) for pattern in rules["manifests"])


def normalize(raw):
    if not isinstance(raw, str) or not raw:
        raise TierError("a path is empty")
    path = raw
    if path.startswith("/"):
        # Resolve the directory like pre-edit does, so /var/... matches a
        # /private/var/... root; the file itself need not exist.
        real_root = os.path.realpath(ROOT)
        real = os.path.join(os.path.realpath(os.path.dirname(path)), os.path.basename(path))
        if not real.startswith(real_root.rstrip("/") + "/"):
            raise TierError(f"path is outside the project: {shown(raw)}")
        path = real[len(real_root.rstrip("/")) + 1:]
    path = posixpath.normpath(path)
    if path in (".", "..") or path.startswith("../"):
        raise TierError(f"path is outside the project: {shown(raw)}")
    return path


# ---- classify ----
# Request: {"files": [{"path", "old_path"?, "lines"?, "binary"?, "submodule"?}],
#           "lines"?: int|null, "data"?, "access"?, "dependency"?, "unclear"?: bool}
#   A rename is one entry: risk checks both path and old_path. Per-file lines
#   are summed for counted files only; a top-level "lines" (tier suggest)
#   replaces that sum. No files means "files unknown".
# Result:  {"tier", "reasons": [str], "counted_files": int,
#           "counted_lines": int|null, "excluded": {"tests", "locks",
#           "generated", "lines": int}, "risky": [{"path", "kind", "match"}]}
FLAG_REASONS = {
    "data": "--data: changes stored or sent data",
    "access": "--access: changes who may do what",
    "dependency": "--dependency: adds or upgrades a library",
    "unclear": "--unclear: the request is not clear yet",
    "handoff": "--handoff: the work passes between agents (one plans, another codes)",
}
REQUEST_KEYS = {"files", "lines"} | set(FLAG_REASONS)
FILE_KEYS = {"path", "old_path", "lines", "binary", "submodule", "moved_from"}
MAX_RISKY_LINES = 5


def item_paths(item):
    """Every path a file entry had in the measured snapshots: its path, the
    rename source and the paths a move absorbed (spec rule 2)."""
    return [name for name in [item["path"], item.get("old_path")] + list(item.get("moved_from") or []) if name]


def read_files(raw_files):
    if not isinstance(raw_files, list):
        raise TierError("tier request files must be a list")
    files, seen = [], set()
    for entry in raw_files:
        if not isinstance(entry, dict) or "path" not in entry:
            raise TierError("each tier request file needs a path")
        unknown = sorted(set(entry) - FILE_KEYS)
        if unknown:
            raise TierError(f"tier request file has unknown keys: {', '.join(unknown)}")
        item = {"path": normalize(entry["path"])}
        if entry.get("old_path") is not None:
            item["old_path"] = normalize(entry["old_path"])
        if entry.get("moved_from") is not None:
            # Other paths the file had in the measured snapshots (spec rule 2).
            if not string_list(entry["moved_from"]):
                raise TierError("file moved_from must be a list of paths")
            item["moved_from"] = list(dict.fromkeys(normalize(name) for name in entry["moved_from"]))
        if "lines" in entry:
            if not whole_number(entry["lines"]):
                raise TierError("file lines must be a whole number, 0 or more")
            item["lines"] = entry["lines"]
        for key in ("binary", "submodule"):
            if not isinstance(entry.get(key, False), bool):
                raise TierError(f"file {key} must be true or false")
            item[key] = entry.get(key, False)
        if item["path"] not in seen:
            seen.add(item["path"])
            files.append(item)
    return files


ASSET_EXTENSION = re.compile(r"\.?[A-Za-z0-9][A-Za-z0-9_+-]*")


def is_asset(path, rules):
    """A binary that counts like any other file: an image, font, audio,
    video or PDF by its last extension (tier tidy-up rule 2)."""
    return posixpath.splitext(path)[1][1:].lower() in rules["assets"]


def is_pure_move(item):
    """A file only moved: an old path, 0 counted lines, not binary (tier
    tidy-up rule 3). A suggest path has no lines, so it is never one."""
    return (bool(item.get("old_path") or item.get("moved_from")) and "lines" in item and item["lines"] == 0
            and not item["binary"] and not item["submodule"])


def classify(request, rules):
    if not isinstance(request, dict):
        raise TierError("tier request must be a JSON object")
    unknown = sorted(set(request) - REQUEST_KEYS)
    if unknown:
        raise TierError(f"tier request has unknown keys: {', '.join(unknown)}")
    files = read_files(request.get("files") or [])
    total_lines = request.get("lines")
    if total_lines is not None and not whole_number(total_lines):
        raise TierError("lines must be a whole number, 0 or more")
    flags = {}
    for key in FLAG_REASONS:
        if not isinstance(request.get(key, False), bool):
            raise TierError(f"tier request {key} must be true or false")
        flags[key] = request.get(key, False)

    excluded = {"tests": 0, "locks": 0, "generated": 0, "lines": 0}
    counted, counted_sum, moves = 0, 0, 0
    risky, manifests, locks, binaries, submodules = [], [], [], [], []
    for item in files:
        names = item_paths(item)
        risk = next((r for r in (risk_of(name, rules) for name in names) if r), None)
        if risk:
            risky.append(risk)
        manifest = next((name for name in names if is_manifest(name, rules)), None)
        if manifest:
            manifests.append(manifest)
        lock = next((name for name in names if is_lock(name, rules)), None)
        if lock:
            locks.append(lock)
        if item["binary"] and not all(is_asset(name, rules) for name in names):
            binaries.append(item["path"])
        if item["submodule"]:
            submodules.append(item["path"])
        lines = item.get("lines", 0)
        path = item["path"]
        if is_test(path, rules):
            excluded["tests"] += 1
        elif is_lock(path, rules):
            excluded["locks"] += 1
        elif is_generated(path, rules):
            excluded["generated"] += 1
        else:
            counted += 1
            counted_sum += lines
            moves += is_pure_move(item)
            continue
        excluded["lines"] += lines

    if total_lines is not None:
        counted_lines = total_lines
    elif any("lines" in item for item in files):
        counted_lines = counted_sum
    else:
        counted_lines = None

    small, medium = rules["limits"]["small"], rules["limits"]["medium"]
    line_count = counted_lines or 0
    large_reasons = [f"risky path: {shown(r['path'])} ({r['kind']} {r['match']})" for r in risky[:MAX_RISKY_LINES]]
    if len(risky) > MAX_RISKY_LINES:
        large_reasons.append(f"… and {len(risky) - MAX_RISKY_LINES} more risky paths")
    medium_reasons = []
    # Pure moves count for medium, never for large (tier tidy-up rule 3).
    edited = counted - moves
    if edited > medium["max_files"]:
        large_reasons.append(f"{plural(edited, 'changed file')}, plus {moves} only moved (medium allows {medium['max_files']})"
                             if moves else f"{plural(counted, 'counted file')} (medium allows {medium['max_files']})")
    elif counted > small["max_files"]:
        moved = f", {moves} only moved" if moves else ""
        medium_reasons.append(f"{plural(counted, 'counted file')}{moved} (small allows {small['max_files']})")
    if line_count > medium["max_lines"]:
        large_reasons.append(f"{plural(line_count, 'counted line')} (medium allows {medium['max_lines']})")
    elif line_count > small["max_lines"]:
        medium_reasons.append(f"{plural(line_count, 'counted line')} (small allows {small['max_lines']})")
    for key in ("data", "access", "handoff"):
        if flags[key]:
            large_reasons.append(FLAG_REASONS[key])
    medium_reasons.extend(f"dependency manifest changed: {shown(path)}" for path in manifests)
    medium_reasons.extend(f"dependency lock changed: {shown(path)}" for path in locks)
    if flags["dependency"]:
        medium_reasons.append(FLAG_REASONS["dependency"])
    medium_reasons.extend(f"binary file changed: {shown(path)}" for path in binaries)
    medium_reasons.extend(f"submodule changed: {shown(path)}" for path in submodules)
    if flags["unclear"]:
        medium_reasons.append(FLAG_REASONS["unclear"])
    if not files:
        medium_reasons.append("files unknown")

    notes = []
    for key, word in (("tests", "test file"), ("locks", "lock file"), ("generated", "generated file")):
        if excluded[key]:
            notes.append(f"{plural(excluded[key], word)} not counted")

    tier = "large" if large_reasons else "medium" if medium_reasons else "small"
    return {
        "tier": tier,
        "reasons": large_reasons + medium_reasons + notes,
        "counted_files": counted,
        "counted_lines": counted_lines,
        "excluded": excluded,
        "risky": risky,
    }


# ---- task records: .agents/tasks/<id>/tier.json, state.json and ACTIVE ----
TIERS = ("small", "medium", "large")
TASK_ID = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")
# "active" would clash with .agents/tasks/ACTIVE on a case-insensitive disk.
RESERVED_IDS = {"active"}
SEAT = re.compile(r"^(user|@[a-z][a-z0-9-]*)$")
ANSWERS = ("keep", "switch", "scope")
EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
TIER_SCHEMA = "harness-tier/v1"
READ_ONLY = (errno.EACCES, errno.EPERM, errno.EROFS)
LOCK_SECONDS = 10
STALE_TMP_SECONDS = 3600
# requested_action of a state.json this program writes, by tier. While the
# phase is still analysis, a later set refreshes a text that is one of these.
ACTIONS = {
    "small": "implement, then run pre-final (small: no @gate, task.md optional)",
    "medium": "write task.md, answer the tier check, then implement; @verify reviews",
    "large": "prepare spec for @gate",
}


def now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# A caller's repository settings (a hook sets some) must not point git away
# from the project.
GIT_ENV_DROP = ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR")
STATS_GIT = contextvars.ContextVar("stats_git", default=False)


def git_env():
    env = {key: value for key, value in os.environ.items() if key not in GIT_ENV_DROP}
    env["GIT_OPTIONAL_LOCKS"] = "0"
    if STATS_GIT.get():
        # Also block transports on Git versions that ignore GIT_NO_LAZY_FETCH.
        env.update(GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="")
    return env


def git(*args, raw=False):
    """stdout as text (bytes with raw=True), or None on failure.
    Stats must distinguish failed object checks from evidence of staleness."""
    try:
        result = subprocess.run(
            ["git", "-C", ROOT, *args],
            env=git_env(),
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=60,
        )
    except (OSError, subprocess.SubprocessError):
        result = None
    if result is None or result.returncode:
        if STATS_GIT.get() and args[0] in ("cat-file", "for-each-ref"):
            raise TierError("cannot read Git data locally")
        return None
    return result.stdout if raw else result.stdout.decode("utf-8", "surrogateescape")


def git_run(*args):
    """(exit code, stdout text) of a git command; (None, "") when git cannot run."""
    try:
        result = subprocess.run(["git", "-C", ROOT, *args], env=git_env(), stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, timeout=60)
    except (OSError, subprocess.SubprocessError):
        return None, ""
    return result.returncode, result.stdout.decode("utf-8", "surrogateescape")


def merge_base(one, other):
    """The merge-base of two commits, or None when they share no history.
    Any other git failure is an error, not a partial measure (spec rule 4)."""
    code, out = git_run("merge-base", one, other)
    if code == 0 and out.strip():
        return out.strip()
    if code == 1:
        return None
    raise TierError("cannot read the history from git")


def repo_state():
    """(branch, or None when detached; HEAD, or the empty tree with no commit)."""
    if git("rev-parse", "--git-dir") is None:
        raise TierError("tier needs a Git repository at the project root")
    branch = (git("symbolic-ref", "-q", "--short", "HEAD") or "").strip() or None
    head = (git("rev-parse", "--verify", "-q", "HEAD^{commit}") or "").strip() or EMPTY_TREE
    return branch, head


BASE_REF_PREFIXES = ("refs/heads/", "refs/remotes/", "refs/tags/")


def commit_of(name):
    return (git("rev-parse", "--verify", "-q", name + "^{commit}") or "").strip() or None


def check_base(base, branch):
    """What tier.json stores for --base: the full refname of a branch or tag,
    or a full commit id. A position like HEAD~1 moves with HEAD: refused."""
    if not base.strip() or base.startswith("-") or "\n" in base:
        raise TierError(f"--base is not a branch or commit: {shown(base)}")
    commit = commit_of(base)
    if commit is None:
        raise TierError(f"--base does not name a commit here: {shown(base)}")
    if OBJECT_ID.fullmatch(base.lower()):
        return commit
    full = (git("rev-parse", "--symbolic-full-name", base) or "").strip()
    if full == "HEAD" or (branch is not None and full == "refs/heads/" + branch):
        raise TierError(f"--base is the current branch ({branch or 'HEAD'}); give the branch this work starts from")
    upstream = (git("rev-parse", "--symbolic-full-name", "@{u}") or "").strip() if branch is not None else ""
    if upstream.startswith("refs/remotes/") and full == upstream:
        raise TierError(f"--base is the upstream of the current branch ({shown(upstream)}); it moves with each push. "
                        "Give the branch this work starts from")
    if not full.startswith(BASE_REF_PREFIXES) or "\n" in full or commit_of(full) != commit:
        raise TierError(f"--base must name a branch or tag (like main or origin/main) or a full commit id; "
                        f"a position like HEAD~1 moves with HEAD (got: {shown(base)})")
    return full


# ---- measure: the change since the task's base ----
# The change since the base: commits on the branch, staged, unstaged and
# untracked files (only the commits for a push). .agents/ is left out. Paths
# are relative to the project, also when it is a subdirectory of the Git top
# level (--relative).
# Result of measure(): the classify result plus
#   {"files": [classify file entries], "base": {"sha", "subject",
#    "commits_since", "kind": merge-base|start|head|empty, "ref"},
#    "status": open|stale|none, "stale_reason", "partial": bool,
#    "partial_reason", "task", "default_ref", "default_name"}.
# partial: the full scope cannot be known; partial_reason names the cause
# (spec rule 4). A partial or stale result is never a reason to fail
# pre-final.
SCOPE = ("--", ".", ":(exclude).agents")
# --ignore-submodules=dirty: config or .gitmodules cannot hide a gitlink
# change, and a dirty submodule checkout is not a change.
PATCH_FLAGS = ("--relative", "--no-ext-diff", "--no-textconv", "--no-color", "--ignore-submodules=dirty")
DIFF_FLAGS = PATCH_FLAGS + ("--no-abbrev", "-z")
HASH_CHUNK = 100
TEXT_CHUNK = 200
C_ESCAPES = {"a": 7, "b": 8, "t": 9, "n": 10, "v": 11, "f": 12, "r": 13, '"': 34, "\\": 92}
GITLINK = "160000"
SNIFF_BYTES = 8192
OBJECT_ID = re.compile(r"[0-9a-f]{40}(?:[0-9a-f]{24})?")
NO_TIER = "no tier declared"
START_REWRITTEN = "the start commit is no longer in this branch's history, after a rebase or reset"
STACK_MIXED = "the branch took in default-branch commits that its --base does not have"
DEFAULT_UNKNOWN = ("the default branch is unknown (no origin/HEAD, main or master), so measured since tier set; "
                   "git remote set-head origin --auto sets it")
MERGED_BEFORE = "commits from before the task were merged with pulled commits"
BASE_MISSING = "the base commit is not here, so uncommitted changes only"


# Set by configure_base() from tier_base in project-tech-stack.json: the
# branch work branches start from, when that is not the default branch.
PROJECT_BASE = None
_project_base = _MISSING


def configure_base(contract_path):
    """Reads the optional tier_base of the project contract. A value that is
    not a one-line name is ignored with a warning."""
    global PROJECT_BASE, _project_base
    PROJECT_BASE, _project_base = None, _MISSING
    try:
        contract = read_json(contract_path, missing=None)
    except TierError:
        return  # load_rules warns about a contract that is not valid JSON
    value = contract.get("tier_base") if isinstance(contract, dict) else None
    if value is None:
        return
    if isinstance(value, str) and value.strip() and "\n" not in value and not value.strip().startswith("-"):
        PROJECT_BASE = value.strip()
    else:
        warn("project-tech-stack.json tier_base is not a branch name; it is ignored")


def project_base():
    """default_branch()'s answer when tier_base names a branch here: (full
    refname, ref like origin/develop, name like develop). The name is looked
    up as a local branch, then as a remote one (origin/develop), then on
    origin; a slash in it (release/next) changes nothing. A full refname is
    taken as it is. None when tier_base is not set or names no branch; that
    warns once."""
    global _project_base
    if _project_base is not _MISSING:
        return _project_base
    _project_base = None
    if not PROJECT_BASE:
        return None
    local, remote = "refs/heads/", "refs/remotes/"
    if PROJECT_BASE.startswith((local, remote)):
        candidates = (PROJECT_BASE,)
    else:
        candidates = (local + PROJECT_BASE, remote + PROJECT_BASE, remote + "origin/" + PROJECT_BASE)
    # for-each-ref also lists refs under a name: only an exact name counts.
    found = set((git("for-each-ref", "--format=%(refname)", *candidates) or "").splitlines())
    for full in candidates:
        if full not in found:
            continue
        if full.startswith(local):
            short = full[len(local):]
            _project_base = (full, short, short)
        else:
            short = full[len(remote):]
            _project_base = (full, short, short.split("/", 1)[-1])
        return _project_base
    warn(f"project-tech-stack.json tier_base ({shown(PROJECT_BASE)}) names no branch here; the default branch is used")
    return None


def default_branch():
    """(full refname for merge-base, default_ref like origin/main, default_name
    like main to compare with the current branch); all None when none. The
    project's tier_base, when it names a branch here, takes this place."""
    project = project_base()
    if project is not None:
        return project
    origin_head = "refs/remotes/origin/HEAD"
    candidates = ("refs/remotes/origin/main", "refs/remotes/origin/master", "refs/heads/main", "refs/heads/master")
    out = git("for-each-ref", "--format=%(refname)%00%(symref)", origin_head, *candidates) or ""
    refs = dict(line.partition("\0")[::2] for line in out.splitlines())
    target = refs.get(origin_head, "")
    if target.startswith("refs/remotes/origin/"):
        return target, target[len("refs/remotes/"):], target[len("refs/remotes/origin/"):]
    for full in candidates:
        if full in refs:
            ref = full.split("/", 2)[2]
            return full, ref, ref.split("/", 1)[-1]
    return None, None, None


def short_ref(full):
    for prefix in ("refs/remotes/", "refs/heads/", "refs/tags/"):
        if full.startswith(prefix):
            return full[len(prefix):]
    return full


def is_ancestor(older, newer):
    code, _ = git_run("merge-base", "--is-ancestor", older, newer)
    if code in (0, 1):
        return code == 0
    raise TierError("cannot read the history from git")


def needs_base_hint(record, branch):
    """The --base hint only when the task started with commits the default
    branch does not hold (it came from another branch, or work came before
    tier set), or when the default branch is unknown (tier tidy-up rule 1).
    A task moved from the default branch (spec rule 5) keeps its start there,
    so it gets no hint: git cannot tell its own commits after the branch
    point from another branch's."""
    if not record or record.get("base_ref") or branch is None:
        return False
    default_full, _, default_name = default_branch()
    if branch == default_name:
        return False
    start = record.get("start_commit") or ""
    if start == EMPTY_TREE:
        return False
    if default_full is None or not OBJECT_ID.fullmatch(start):
        return True
    try:
        return not is_ancestor(start, default_full)
    except TierError:
        return True  # a start commit git cannot read: cannot tell


def start_base(start, branch, head, default_full, default_name):
    """The base of a task measured from its start commit (on the default
    branch, or with no default branch): (sha, kind, ref, partial cause)."""
    if not OBJECT_ID.fullmatch(start) or start == EMPTY_TREE or git("cat-file", "-e", start + "^{commit}") is None:
        return start, "start", None, None  # collect reports a missing start as stale
    remote = branch is not None and branch == default_name and (default_full or "").startswith("refs/remotes/")
    shared = (merge_base("HEAD", default_full) or "") if remote else ""
    if not is_ancestor(start, "HEAD"):
        # Rebased or reset: the task's own commits cannot be told apart any
        # more. Measured from the remote branch, pulled commits still never count.
        if shared:
            return shared, "merge-base", default_full, START_REWRITTEN
        common = merge_base("HEAD", start)
        return (common, "merge-base", None, START_REWRITTEN) if common else (head, "head", None, START_REWRITTEN)
    if shared and shared != start and not is_ancestor(shared, start):
        if is_ancestor(start, shared):
            # Teammates' commits pulled since the start are not this task's:
            # measure from the newest commit shared with the remote branch.
            # Commits already pushed there are left out too; the pre-push
            # hook, when installed, measured them as they were pushed.
            return shared, "merge-base", default_full, None
        # A merge pull on top of commits made before the task.
        return shared, "merge-base", default_full, MERGED_BEFORE
    return start, "start", None, None


def choose_base(record, branch, head, default_full, default_name):
    """(sha, kind, ref, partial cause or None) for a task with a declared
    tier, or for the no-tier rule when record is None or has no declared
    tier. A cause means the measure is partial (spec rule 4)."""
    has_tier = record is not None and record["declared"] is not None
    if head == EMPTY_TREE:
        return EMPTY_TREE, "empty", None, None if has_tier else NO_TIER
    target = (record.get("base_ref") if has_tier else None) or default_full
    if target is not None and target.startswith("-"):
        target = None
    if (branch is not None and branch == default_name) or target is None:
        if not has_tier:
            return head, "head", None, NO_TIER
        sha, kind, ref, cause = start_base(record["start_commit"], branch, head, default_full, default_name)
        if default_full is None:
            # Pulled commits cannot be told apart without a default branch.
            cause = cause or DEFAULT_UNKNOWN
        return sha, kind, ref, cause
    if has_tier and record.get("base_ref") and commit_of(target) is None:
        # A --base that no longer resolves (a merged parent branch after
        # git fetch --prune): only the work since tier set can be measured.
        gone = target[:12] if OBJECT_ID.fullmatch(target) else short_ref(target)
        return record["start_commit"], "start", None, f"the --base {gone} is gone, so measured since tier set"
    found = merge_base("HEAD", target)
    if found and has_tier and record.get("base_ref") and default_full and default_full != target:
        # A stacked branch: once the default branch holds the parent's work
        # (rebased onto it, or merged with it), only the branch's own work
        # counts. Commits from both sides that neither holds: partial.
        newer = merge_base("HEAD", default_full)
        if newer and newer != found:
            if is_ancestor(found, newer):
                return newer, "merge-base", default_full, None
            if not is_ancestor(newer, found):
                return found, "merge-base", target, STACK_MIXED
    if found:
        return found, "merge-base", target, None if has_tier else NO_TIER
    if not has_tier:
        return head, "head", target, NO_TIER
    return head, "head", target, f"no shared history with {short_ref(target)}, so uncommitted changes only"


def read_diff(out):
    """Parses `git diff --raw [--numstat] -z`: raw records, then numstat ones.
    Gives ({path: raw entry}, {path: counted lines, None when binary})."""
    tokens = out.split("\0")
    raw, counts, index = {}, {}, 0
    try:
        while index < len(tokens):
            head = tokens[index]
            index += 1
            if not head:
                continue
            if head.startswith(":"):
                old_mode, new_mode, old_sha, new_sha, status = head[1:].split()[:5]
                old_path = None
                if status[:1] in ("R", "C"):
                    old_path = tokens[index]
                    index += 1
                path = tokens[index]
                index += 1
                raw[path] = {"status": status[:1], "old_path": old_path, "old_sha": old_sha,
                             "new_sha": new_sha, "submodule": GITLINK in (old_mode, new_mode)}
            else:
                added, deleted, path = head.split("\t", 2)
                if not path:  # a rename: the old and new paths follow
                    path = tokens[index + 1]
                    index += 2
                counts[path] = None if "-" in (added, deleted) else max(int(added), int(deleted))
    except (IndexError, ValueError):
        raise TierError("cannot read the git diff output")
    return raw, counts


def file_facts(path):
    """(lines, binary) of an untracked file: its newlines, plus one for a last
    line with no newline. Binary when the first 8 KB hold a NUL byte."""
    full = os.path.join(ROOT, path)
    lines, last = 0, b""
    try:
        if loose_kind(full, follow=False) == "link":
            return 1, False
        with open(full, "rb") as handle:
            chunk = handle.read(SNIFF_BYTES)
            if b"\0" in chunk:
                return 0, True
            while chunk:
                lines += chunk.count(b"\n")
                last = chunk[-1:]
                chunk = handle.read(1 << 20)
    except OSError:
        return 0, False
    return lines + (1 if last not in (b"", b"\n") else 0), False


def file_entry(path, lines=0, old_path=None, binary=False, submodule=False, moved_from=()):
    """A classify file entry. moved_from: the other paths the file had in the
    measured snapshots, kept for the risk check (spec rule 2); left out when
    there are none."""
    entry = {"path": path, "old_path": old_path, "lines": lines, "binary": binary, "submodule": submodule}
    others = [name for name in dict.fromkeys(moved_from) if name and name not in (path, old_path)]
    if others:
        entry["moved_from"] = others
    return entry


def moved_files(gone, untracked):
    """An unstaged mv: {untracked path: gone path} for each untracked file
    whose content equals a blob of a tracked file that is missing from the
    working tree (gone: {path: [blob ids]})."""
    blobs = {}
    for path, shas in gone.items():
        for sha in shas:
            if sha and sha.strip("0") and path not in blobs.get(sha, []):
                blobs.setdefault(sha, []).append(path)
    if not blobs or not untracked:
        return {}
    moved, used = {}, set()
    for path, sha in hash_files(untracked).items():
        old = next((name for name in blobs.get(sha, []) if name not in used and name != path), None)
        if old is not None:
            used.add(old)
            moved[path] = old
    return moved


def hash_files(paths):
    """{path: blob id} from git hash-object, names passed as arguments so no
    name needs quoting. A file it cannot read is left out."""
    hashes = {}
    for start in range(0, len(paths), HASH_CHUNK):
        chunk = paths[start:start + HASH_CHUNK]
        out = (git("hash-object", "--", *chunk) or "").split()
        if len(out) == len(chunk):
            hashes.update(zip(chunk, out))
            continue
        for path in chunk:  # one unreadable file: hash the rest one by one
            one = (git("hash-object", "--", path) or "").split()
            if len(one) == 1:
                hashes[path] = one[0]
    return hashes


def has_nul(path):
    """A NUL byte in the first 8 KB of a working-tree file (not a symlink)."""
    full = os.path.join(ROOT, path)
    try:
        if loose_kind(full, follow=False) == "link":
            return False
        with open(full, "rb") as handle:
            return b"\0" in handle.read(SNIFF_BYTES)
    except OSError:
        return False


def blob_heads(shas):
    """{blob id: its first 8 KB}, from one git cat-file --batch. A blob git
    cannot read is left out."""
    wanted = sorted({sha for sha in shas if sha and sha.strip("0")})
    heads = {}
    if not wanted:
        return heads
    with tempfile.TemporaryFile() as listing:
        listing.write("".join(sha + "\n" for sha in wanted).encode("ascii"))
        listing.seek(0)
        try:
            proc = subprocess.Popen(["git", "-C", ROOT, "cat-file", "--batch"], stdin=listing,
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=git_env())
        except OSError:
            return heads
        with proc:
            for _ in wanted:
                header = proc.stdout.readline().split()
                if len(header) == 2 and header[1] == b"missing":
                    continue
                if len(header) != 3 or not header[2].isdigit():
                    break
                size = int(header[2])
                head = proc.stdout.read(min(size, SNIFF_BYTES))
                left = size - len(head)
                while left > 0:  # read past the rest of a big blob
                    chunk = proc.stdout.read(min(left, 1 << 20))
                    if not chunk:
                        break
                    left -= len(chunk)
                proc.stdout.read(1)
                heads[header[0].decode("ascii")] = head
    return heads


def patch_name(text):
    """The file name on a ---/+++ line: a/ or b/ removed, C quotes undone.
    None for /dev/null."""
    if text.startswith('"'):
        data, index = bytearray(), 1
        while index < len(text) and text[index] != '"':
            char = text[index]
            if char == "\\" and index + 1 < len(text):
                code = text[index + 1]
                if code in C_ESCAPES:
                    data.append(C_ESCAPES[code])
                    index += 2
                    continue
                if text[index + 1:index + 4].isdigit():
                    data.append(int(text[index + 1:index + 4], 8) & 0xFF)
                    index += 4
                    continue
            data.extend(char.encode("utf-8", "surrogateescape"))
            index += 1
        name = data.decode("utf-8", "surrogateescape")
    else:
        name = text[:-1] if text.endswith("\t") else text  # git adds a tab after a name with a space
        if name == "/dev/null":
            return None
    return name[2:] if name.startswith(("a/", "b/")) else name


def patch_counts(out):
    """{path: max(added, deleted)} from a -U0 patch, split at each diff --git
    header. The ---/+++ header lines name the file and are not counted."""
    counts = {}
    old = new = None
    added = deleted = 0
    in_hunk = False
    for line in out.split("\n") + ["diff --git "]:
        if line.startswith("diff --git "):
            name = new or old
            if name is not None:
                counts[name] = max(added, deleted)
            old = new = None
            added = deleted = 0
            in_hunk = False
        elif in_hunk:
            if line.startswith("+"):
                added += 1
            elif line.startswith("-"):
                deleted += 1
        elif line.startswith("--- "):
            old = patch_name(line[4:])
        elif line.startswith("+++ "):
            new = patch_name(line[4:])
        elif line.startswith("@@"):
            in_hunk = True
    return counts


def text_lines(args, entries):
    """{path: counted lines} for text files that numstat calls binary (a -diff
    or binary attribute). numstat ignores --text, so this counts a --text
    patch of the same side (args, see SIDES), one git diff per TEXT_CHUNK
    files."""
    counted = {}
    for start in range(0, len(entries), TEXT_CHUNK):
        chunk = entries[start:start + TEXT_CHUNK]
        names = [name for entry in chunk for name in (entry["path"], entry["old_path"]) if name]
        out = git("-c", "core.quotePath=false", "diff", "--text", "-U0", "-M", "--src-prefix=a/", "--dst-prefix=b/",
                  *PATCH_FLAGS, *args, "--", *(":(literal)" + name for name in names))
        if out is None:
            continue
        found = patch_counts(out)
        for entry in chunk:
            counted[entry["path"]] = found.get(entry["path"], 0)
    return counted


# The sides of a change since base, as git diff arguments: the commits, the
# index and the working tree. A file staged and then undone in the working
# tree, or committed and then undone, still counts: it is pushed.
SIDES = {"head": lambda base: (base, "HEAD"), "index": lambda base: ("--cached", base), "worktree": lambda base: (base,)}


def diff_side(base, side):
    """One side of the change: ({path: raw entry}, {path: counted lines, None
    when binary})."""
    args = SIDES[side](base)
    out = git("diff", "--raw", "--numstat", "-M", *DIFF_FLAGS, *args, *SCOPE)
    if out is None:
        raise TierError("cannot read the change from git")
    raw, counts = read_diff(out)
    # numstat "-": binary when either side has a NUL in its first 8 KB, as in
    # git; otherwise a text file with a -diff or binary attribute.
    pending = {path: entry for path, entry in raw.items() if counts.get(path, 0) is None and not entry["submodule"]}
    if pending:
        heads = blob_heads(entry["old_sha"] for entry in pending.values())

        def binary_blob(sha):
            return bool(sha.strip("0")) and (sha not in heads or b"\0" in heads[sha])

        # The new side only where the old one is text. A working-tree file
        # has no blob id in the raw diff (all zeros): its file is read.
        texts = {path: entry for path, entry in pending.items() if not binary_blob(entry["old_sha"])}
        heads.update(blob_heads(entry["new_sha"] for entry in texts.values()))
        texts = [{"path": path, "old_path": entry["old_path"]} for path, entry in texts.items()
                 if not (binary_blob(entry["new_sha"]) if entry["new_sha"].strip("0") else has_nul(path))]
        counts.update(text_lines(args, texts))
    return raw, counts


def diff_files(base, committed=False, has_head=True):
    """The changed files against base, as classify file entries, each with the
    largest count any side shows and binary when any side is. committed: the
    commits alone (what a push sends); otherwise also the index, the working
    tree and untracked files."""
    sides = [side for side in ("head", "index", "worktree")
             if (side != "head" or has_head) and (side == "head" or not committed)]
    found = {}
    for side in sides:
        if side == "index" and "head" in found and git("diff", "--cached", "--quiet", PATCH_FLAGS[-1], "HEAD",
                                                       *SCOPE) is not None:
            found[side] = found["head"]  # nothing staged: the index side is the commits side
        else:
            found[side] = diff_side(base, side)
    files = {}
    for side in sides:
        raw, counts = found[side]
        for path, entry in raw.items():
            item = files.setdefault(path, file_entry(path))
            if item["old_path"] is None:
                item["old_path"] = entry["old_path"]
            elif entry["old_path"] not in (None, item["old_path"]):
                # Another side renamed it from somewhere else: keep that path too.
                item["moved_from"] = list(dict.fromkeys(item.get("moved_from", []) + [entry["old_path"]]))
            lines = counts.get(path, 0)
            if entry["submodule"]:
                item["submodule"] = True
            elif lines is None:
                item["binary"] = True
            else:
                item["lines"] = max(item["lines"], lines)
    linked, staged_new = set(), set()
    if not committed and has_head:
        # A staged git mv (or an mv then git add) of a file the commits have:
        # git's rename from the commits to the index links the two paths, so
        # the file counts once, with the larger count (spec rule 2).
        staged = git("diff", "--cached", "--raw", "-M", "--diff-filter=AR", *DIFF_FLAGS, "HEAD", *SCOPE)
        if staged is None:
            raise TierError("cannot read the change from git")
        for path, entry in read_diff(staged)[0].items():
            if entry["status"] == "A":
                staged_new.add(path)  # new since HEAD: the move hint's new side
                continue
            old = entry["old_path"]
            if old and old != path and old in files and path in files:
                gone, item = files.pop(old), files[path]
                linked.add(old)
                item["lines"] = max(item["lines"], gone["lines"])
                item["binary"] = item["binary"] or gone["binary"]
                item["submodule"] = item["submodule"] or gone["submodule"]
                item["moved_from"] = list(dict.fromkeys(
                    item.get("moved_from", []) + [old, gone["old_path"]] + gone.get("moved_from", [])))
    for item in files.values():
        if item["submodule"]:  # a gitlink has no lines of its own
            item.update(lines=0, binary=False)
        if "moved_from" in item:
            item["moved_from"] = [name for name in item["moved_from"]
                                  if name and name not in (item["path"], item["old_path"])]
            if not item["moved_from"]:
                del item["moved_from"]
    if committed:
        return [files[path] for path in sorted(files)], False
    others = git("ls-files", "--others", "--exclude-standard", "-z", *SCOPE)
    if others is None:
        raise TierError("cannot read the change from git")
    raw, index_raw = found["worktree"][0], found["index"][0]
    untracked = [path for path in others.split("\0") if path]
    deleted = {path: entry for path, entry in raw.items() if entry["status"] == "D" and not entry["submodule"]}
    # What an unstaged mv may have moved away: a deleted base file (its base
    # or index blob), or a file added or renamed on the branch that is gone
    # from the working tree; the base lacks it, so no D shows for it.
    # Branch paths come first: after a pure rename both have the same blob,
    # and the move continues the rename.
    away = {}
    for side in ("index", "head"):
        for path, entry in found.get(side, ({}, {}))[0].items():
            if (path not in away and path not in deleted and path not in linked and entry["status"] != "D"
                    and not entry["submodule"] and loose_kind(os.path.join(ROOT, path), follow=False) is None):
                away[path] = [entry["new_sha"]]
    away.update((path, [entry["old_sha"], index_raw.get(path, {}).get("new_sha")]) for path, entry in deleted.items())
    moved = moved_files(away, [path for path in untracked if not path.endswith("/")]) if away else {}
    for path in untracked:
        if path.endswith("/"):  # a nested repository
            files[path.rstrip("/")] = file_entry(path.rstrip("/"), submodule=True)
        elif path in moved:
            # An unstaged mv changes no line. Binary stays binary, and every
            # path the file had stays for the risk check (spec rule 2).
            old = moved[path]
            item = files.pop(old, None) or file_entry(old)
            binary = item["binary"] or has_nul(path)
            paths = [old, item["old_path"]] + item.get("moved_from", [])
            if old in deleted:
                # A base file: the commits and the index may have changed it.
                kept = [found[side][1].get(old) for side in ("head", "index") if old in found.get(side, ({}, {}))[0]]
                lines, origin = max([count for count in kept if count is not None], default=0), old
            else:
                # Added or renamed on the branch: that change, under the new name.
                lines, origin = item["lines"], item["old_path"]
                if origin in deleted:  # the rename's source is the same deletion
                    source = files.pop(origin, None) or file_entry(origin)
                    binary = source["binary"] or binary
                    paths += [source["old_path"]] + source.get("moved_from", [])
            files[path] = file_entry(path, lines, old_path=origin, binary=binary, moved_from=paths)
        else:
            lines, binary = file_facts(path)
            gone = files.get(path) if path in deleted else None
            if gone:  # deleted, then made again: the larger total, both facts
                lines, binary = max(lines, gone["lines"]), binary or gone["binary"]
            files[path] = file_entry(path, lines, binary=binary, moved_from=(gone or {}).get("moved_from", []))
    # A plain mv with edits is not paired; git add pairs it (git's rename
    # detection). The hint says so when a file gone from the working tree and
    # a new file are both left unpaired.
    # New files: untracked, or added to the index since HEAD (with no commit
    # yet, the whole index side is new).
    staged_new = staged_new if has_head else {path for path, entry in index_raw.items() if entry["status"] == "A"}
    fresh = set(untracked) | staged_new
    hint = any(path in files for path in away) and any(
        path in fresh and path not in deleted and item.get("old_path") is None for path, item in files.items())
    return [files[path] for path in sorted(files)], hint


def base_facts(sha, kind, ref, head):
    subject = None
    if head == EMPTY_TREE:
        since = "0"
    elif sha == EMPTY_TREE:
        since = git("rev-list", "--count", "HEAD", "--")
    else:
        subject = (git("log", "-1", "--no-show-signature", "--format=%s", sha, "--") or "").strip() or None
        since = git("rev-list", "--count", sha + "..HEAD", "--")
    since = (since or "0").strip()
    return {"sha": sha, "subject": subject, "commits_since": int(since) if since.isdigit() else 0,
            "kind": kind, "ref": ref}


def branch_name(branch):
    return shown(branch) if branch is not None else "a detached HEAD"


def local_branch_exists(branch):
    if not isinstance(branch, str) or not branch or "\0" in branch:
        raise TierError("invalid task branch")
    code, _ = git_run("rev-parse", "--verify", "-q", "refs/heads/" + branch)
    if code not in (0, 1):
        raise TierError(f"cannot check the task branch {shown(branch)}")
    return code == 0


def follows_branch(record, branch, head, default_full, default_name):
    """Whether tier set can move the task and, if it cannot, why."""
    start, old = record.get("start_commit") or "", record.get("branch")
    if old == branch:
        return False, None
    if old is None:
        return False, "The task started on a detached HEAD."
    if branch is None:
        return False, "The current checkout has a detached HEAD."
    if branch == default_name:
        return False, "The current branch is the default branch."
    if head == EMPTY_TREE:
        return False, f"The current branch {shown(branch)} has no commit yet."
    if start == EMPTY_TREE:
        # There is no start commit to prove ancestry or a rename. Only
        # the recorded default branch can supply the shared history.
        if not default_name or not default_full:
            return False, "The default branch is unknown."
        if old != default_name:
            return False, f"The task began before the first commit and {shown(old)} is not the default branch."
        if merge_base(head, default_full) is None:
            default = shown(short_ref(default_full))
            return False, f"The current branch {shown(branch)} has no shared history with {default}."
        return True, None
    if old != default_name and local_branch_exists(old):
        return False, f"The task branch {shown(old)} still exists."
    if not OBJECT_ID.fullmatch(start) or git("cat-file", "-e", start + "^{commit}") is None:
        return False, "The start commit is not available here."
    if not is_ancestor(start, head):
        return False, f"The current branch {shown(branch)} does not contain the start commit."
    return True, None


def collect(record, branch, head, committed=False):
    """The change since the base without the rules: files, base, status
    (open, stale or none) and partial. record None means no task.
    committed: count the commits alone (see diff_files)."""
    default_full, default_ref, default_name = default_branch()
    sha, kind, ref, cause = choose_base(record, branch, head, default_full, default_name)
    has_tier = record is not None and record["declared"] is not None
    stale = None
    if record is not None and record["status"] == "closed":
        stale = "the task is closed"
    elif has_tier and branch != record.get("branch"):
        stale = f"on {branch_name(branch)}, not the task branch {branch_name(record.get('branch'))}"
        can_move, _ = follows_branch(record, branch, head, default_full, default_name)
        if can_move:
            stale += "; run tier set on this branch to move the task"
    if kind == "start" and (not OBJECT_ID.fullmatch(sha) or git("cat-file", "-e", sha + "^{tree}") is None):
        stale = stale or f"the base commit {shown(sha[:12])} is not here (shallow clone or gc)"
        sha, kind, cause = head, "head", BASE_MISSING
    files, move_hint = diff_files(sha, committed, head != EMPTY_TREE)
    return {
        "files": files,
        "move_hint": move_hint,
        "base": base_facts(sha, kind, ref, head),
        # For the no-tier warning: how old the commit is that the count starts from.
        "base_date": day((git("log", "-1", "--no-show-signature", "--format=%cs", sha, "--") or "").strip())
        if kind == "merge-base" else None,
        "status": "stale" if stale else "open" if has_tier else "none",
        "stale_reason": stale,
        "partial": cause is not None,
        "partial_reason": cause,
        "task": record["task_id"] if record is not None else None,
        "default_ref": default_ref,
        "default_name": default_name,
    }


def judge(found, rules):
    """classify on the collected files, plus what collect found."""
    result = classify({"files": found["files"]}, rules)
    if not found["files"]:
        # No change is small; classify reads no files as "files unknown".
        result.update(tier="small", reasons=[], counted_lines=0)
    result.update(found)
    return result


def measure(record, rules):
    """The change since the base of record (None: no task), judged by rules."""
    branch, head = repo_state()
    return judge(collect(record, branch, head), rules)


def packet_record(path):
    """True for the path of a record that a tier command replaces as a whole: tier.json, state.json or
    orchestration.json directly in a packet folder."""
    folder, name = os.path.split(os.path.abspath(path))
    return name in RECORD_FILES and os.path.dirname(folder) == os.path.abspath(TASKS_DIR)


def write_text(path, text):
    """Atomic: a temp file in the same directory, fsync, os.replace, then
    fsync the directory. Our own temp files older than an hour are removed.
    A packet's record is written only while this command holds the packet's
    lock, and then through the descriptor the lock is on (see write_held):
    a write decided without the lock would replace what another command
    wrote meanwhile."""
    fd, name = held_in(path)
    if fd is not None and os.sep not in name:
        write_held(fd, name, path, text)
        return
    if packet_record(path):
        raise TierError(f"cannot write {display(path)}: this command does not hold the packet's lock")
    directory, name = os.path.split(path)
    prefix = "." + name + "."
    cutoff = time.time() - STALE_TMP_SECONDS
    with contextlib.suppress(OSError):
        for entry in os.listdir(directory):
            if entry.startswith(prefix) and entry.endswith(".tmp"):
                stale = os.path.join(directory, entry)
                with contextlib.suppress(OSError):
                    if os.lstat(stale).st_mtime < cutoff:
                        os.unlink(stale)
    try:
        fd, tmp = tempfile.mkstemp(dir=directory, prefix=prefix, suffix=".tmp")
    except OSError as exc:
        raise OSError(exc.errno, exc.strerror, path) from None
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        # A replaced file keeps its mode; a new one stays private (0600).
        with contextlib.suppress(OSError):
            os.chmod(tmp, stat.S_IMODE(os.stat(path).st_mode))
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp)
        raise
    with contextlib.suppress(OSError):
        dir_fd = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)


def write_held(folder_fd, name, path, text):
    """write_text for a file directly in a packet folder whose lock this
    command holds. Every step goes through the folder's descriptor, so the
    file lands in the folder that is locked and nowhere else. Refused once
    another folder sits at the packet's path: the write would go where no
    other command looks. path: the file's path, for messages."""
    still_there(os.path.dirname(path), folder_fd)
    prefix = "." + name + "."
    cutoff = time.time() - STALE_TMP_SECONDS
    with contextlib.suppress(OSError):
        for entry in os.listdir(folder_fd):
            if entry.startswith(prefix) and entry.endswith(".tmp"):
                with contextlib.suppress(OSError):
                    if os.lstat(entry, dir_fd=folder_fd).st_mtime < cutoff:
                        os.unlink(entry, dir_fd=folder_fd)
    tmp = prefix + secrets.token_hex(8) + ".tmp"
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=folder_fd)
    except OSError as exc:
        raise OSError(exc.errno, exc.strerror, path) from None
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            # A replaced file keeps its mode; a new one stays private (0600).
            with contextlib.suppress(OSError):
                os.fchmod(handle.fileno(), stat.S_IMODE(os.stat(name, dir_fd=folder_fd).st_mode))
            os.fsync(handle.fileno())
        os.replace(tmp, name, src_dir_fd=folder_fd, dst_dir_fd=folder_fd)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp, dir_fd=folder_fd)
        raise
    WROTE.add(folder_fd)
    with contextlib.suppress(OSError):
        os.fsync(folder_fd)


def write_json(path, data):
    text = json.dumps(data, indent=2, ensure_ascii=False)
    try:
        text.encode("utf-8")
    except UnicodeEncodeError:
        # A path or branch that is not valid UTF-8: escape it, keep valid JSON.
        text = json.dumps(data, indent=2)
    write_text(path, text + "\n")


def lock_seconds():
    if os.environ.get("HARNESS_KIT_TEST_HOOKS") == "1":
        with contextlib.suppress(ValueError):
            return float(os.environ.get("AGENT_GUARD_TEST_TIER_LOCK_SECONDS", LOCK_SECONDS))
    return LOCK_SECONDS


# The errors of a lock request that say that the file system has no file
# locks. They only choose what the refusal says and how to get out of it: no
# error of a lock request lets a command go on without the lock. An error
# that has other causes as well (no locks left to give, a kind of object or
# of descriptor the request does not take, an I/O error, a stale handle) is
# a request that failed, and is reported as that.
NO_FILE_LOCKS = tuple(getattr(errno, name) for name in ("ENOTSUP", "EOPNOTSUPP", "ENOSYS") if hasattr(errno, name))
NO_LOCKS_WAY_OUT = ("a tier command that decides on a packet or writes its records needs the packet's lock; commands "
                    "that only read or report still work. Keep the project on a disk that has file locks")


class LockNotHeld(TierError):
    """The packet's lock was not obtained. kind says why, and the four are
    never taken for one another: "none" (the file system says that it has no
    file locks, or this Python has no flock), "open" (the packet folder
    cannot be opened), "failed" (the lock request failed with any other
    error) and "busy" (another command held the lock for the whole wait).
    Whatever the kind, the command that asked does not have the lock."""

    def __init__(self, kind, message):
        """Keeps the kind beside the message."""
        super().__init__(message)
        self.kind = kind


def take_lock(packet, *, poll=0.05, turn_deadline=None, wait=None):
    """Opens the packet folder and takes its exclusive lock, waiting up to
    LOCK_SECONDS for another command (wait: that many seconds instead; 0 is
    one try). Returns the open descriptor, which holds the lock until it is
    closed. Raises LockNotHeld otherwise, and TurnExpired when turn_deadline
    passes while the lock is busy."""
    try:
        import fcntl
    except ImportError as exc:
        raise LockNotHeld("none", f"this Python has no file locks; {NO_LOCKS_WAY_OUT}") from exc
    try:
        fd = os.open(packet, os.O_RDONLY)
    except OSError as exc:
        raise LockNotHeld("open", f"cannot lock {display(packet)}: {exc.strerror or exc}") from exc
    try:
        if wait is None:
            wait = lock_seconds()
        deadline = time.monotonic() + wait
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return fd
            except OSError as exc:
                if exc.errno in NO_FILE_LOCKS:
                    raise LockNotHeld("none", f"cannot lock {display(packet)}: this file system has no file locks "
                                              f"({exc.strerror}); {NO_LOCKS_WAY_OUT}") from exc
                if exc.errno not in (errno.EAGAIN, errno.EWOULDBLOCK, errno.EACCES):
                    raise LockNotHeld("failed", f"cannot lock {display(packet)}: the lock request failed "
                                                f"({exc.strerror or exc})") from exc
                if turn_deadline is not None and turn_clock() >= turn_deadline:
                    raise TurnExpired("turns folder stayed locked")
                if time.monotonic() >= deadline:
                    raise LockNotHeld("busy", f"another tier command still holds {display(packet)} after {wait:g} s; "
                                              "try again")
                time.sleep(poll)
    except BaseException:
        os.close(fd)
        raise


@contextlib.contextmanager
def packet_lock(packet, *, poll=0.05, turn_deadline=None, wait=None, records=True):
    """One tier command per packet at a time, for every command that decides
    on the packet's records or writes them. Without the lock the command
    decides nothing and writes nothing, whatever kept the lock away: a
    folder that cannot be opened, a lock request that fails, a lock that
    stays busy or a file system without file locks. Each is a TierError that
    says which one it was. While the lock is held the command reaches the
    packet's files through the folder it locked (see held_in), and it stops
    when another folder sits at the packet's path: right after the lock is
    taken, before each write, and when it leaves the lock to answer. The
    commands of a coordinator and the turn queue get the same refusals.
    wait: see take_lock. records false: the folder is no packet folder (the
    turn queue), and only its lock is taken."""
    fd = take_lock(packet, poll=poll, turn_deadline=turn_deadline, wait=wait)
    key = os.path.abspath(packet)
    try:
        if records:
            HELD[key] = fd
            still_there(packet, fd)
        yield fd
        if records:
            still_there(packet, fd)
    finally:
        if records:
            HELD.pop(key, None)
        WROTE.discard(fd)
        os.close(fd)


@contextlib.contextmanager
def note_lock(packet):
    """The packet's lock for a command that only adds a note to the record (a
    suggestion, the coding start). Yields None while the lock is held, and
    else the reason it is not: the caller then leaves its note out and says
    so. A note is never written without the lock, whatever kept the lock
    away: it replaces the whole record, and would take with it what a command
    that moved the packet meanwhile wrote there. A packet folder that was
    replaced before the lock was taken counts as a lock that is not held."""
    try:
        fd = take_lock(packet)
    except LockNotHeld as exc:
        yield str(exc)
        return
    key = os.path.abspath(packet)
    HELD[key] = fd
    try:
        try:
            still_there(packet, fd)
        except FolderReplaced as exc:
            yield str(exc)
            return
        yield None
    finally:
        HELD.pop(key, None)
        WROTE.discard(fd)
        os.close(fd)


def not_recorded(command, why, what):
    """Says on standard error that a command which prints its answer left a
    note (what) out of the packet's record: one line that starts with
    "tier <command>: not recorded (", the same for every such command, so
    that a program which needs the note on record can look for it. The
    command still exits 0: what it printed is calculated and stands. Nothing
    writes the note later on its own."""
    print(f"tier {command}: not recorded ({why}). The result of this command is calculated and stands; {what} is "
          "not saved, and the packet's record is as it was", file=sys.stderr)


def packet_paths(task):
    packet = os.path.join(TASKS_DIR, task)
    return packet, os.path.join(packet, "tier.json"), os.path.join(packet, "state.json")


def load_tier(path, task):
    record = read_json(path, missing=None)
    if record is None:
        return None
    if not (isinstance(record, dict) and record.get("schema") == TIER_SCHEMA
            and record.get("task_id") == task and record.get("status") in ("open", "closed")
            and isinstance(record.get("start_commit"), str)
            and record.get("declared") in TIERS + (None,) and record.get("suggested") in TIERS + (None,)
            and record.get("mode", "standalone") in ("standalone", "pending", "orchestrator")
            and isinstance(record.get("history"), list)
            and all(isinstance(entry, dict) for entry in record["history"])):
        raise TierError(f"{display(path)} is not a valid tier record; only the tier commands may write it")
    return record


def new_record(task, branch, head):
    return {
        "schema": TIER_SCHEMA, "task_id": task, "branch": branch, "base_ref": None,
        "start_commit": head, "declared": None, "suggested": None, "suggestion_inputs": {},
        "reason": None, "coding_started_tier": None, "coding_started_at": None,
        "status": "open", "closed_at": None, "closed_by": None, "history": [],
    }


def host_name():
    """Where this command runs: codex, claude or terminal (a plain shell). The
    same variables name the conversation in coordinator()."""
    env = os.environ
    if env.get("CODEX_THREAD_ID") or env.get("CODEX_HARNESS_SESSION") == "1":
        return "codex"
    if env.get("CLAUDECODE") == "1" or env.get("CLAUDE_CODE_SESSION_ID"):
        return "claude"
    return "terminal"


def history_entry(event, tier, printed_by, recorded_by=None, answer=None, reason=None, base=None, overrode=()):
    entry = {
        "at": now(), "event": event, "tier": tier, "printed_by": printed_by,
        "recorded_by": recorded_by or printed_by,
        # printed_by is who decided; host is where the command ran.
        "host": host_name(),
        "host_session": os.environ.get("AGENT_HOST_SESSION_ID") or None,
        "answer": answer, "reason": reason,
    }
    if base is not None:
        entry["base"] = base  # the --base this set gave
    if overrode:
        entry["overrode"] = list(overrode)  # the reviews this set, move or close went past
    return entry


def seat_host(task, seat):
    """The host of a seat's occupant in the packet's seats.json, else in
    docs/agent-configs/seats.json; None when no roster is there or the one
    that is there names none. A roster that is there and could not be read
    is an error (ReadFailed): who owns a phase is not written from a guess."""
    try:
        packet = read_json(os.path.join(TASKS_DIR, task, "seats.json"), missing=None)
        if packet is not None:
            host = packet["seats"][seat]["host"]
        else:
            host = read_json(SEATS_PATH)["seats"][seat]["occupant"]["host"]
    except ReadFailed:
        raise
    except (TierError, KeyError, TypeError):
        return None
    return host if isinstance(host, str) and host else None


def seat_owner(task, seat):
    """state.json owner and occupant for the phase of a seat: the host class
    of the seat's occupant; claude when unknown."""
    host = seat_host(task, seat)
    if host is None:
        return "claude", None
    if host in ("claude", "codex"):
        return host, None
    if host == "human":
        return "user", None
    return "agent", {"host": host}


def spec_owner(task):
    return seat_owner(task, "spec")


def seats_line(*argv):
    """One line from agent-seats.sh next to this file (the packet's seats), or
    None: no script, no seats.json or a failure (both warned, never fatal)."""
    script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "agent-seats.sh")
    try:
        if entry_kind(script) != "file":
            return None  # the infra preset has no seats
        roster = entry_kind(SEATS_PATH) == "file"
    except TierError as exc:
        warn(f"the packet's seats are not shown ({exc})")
        return None
    if not roster:
        warn("docs/agent-configs/seats.json is missing, so the packet keeps no seats of its own; "
             "run scripts/agent-seats.sh init")
        return None
    env = dict(os.environ, AGENT_SEATS_PROJECT_ROOT=os.path.realpath(ROOT), AGENT_SEATS_FILE=SEATS_PATH,
               AGENT_SEATS_AGENTS_MD=os.path.join(ROOT, "AGENTS.md"),
               AGENT_SEATS_LEGACY_PROFILES=os.path.join(ROOT, "docs", "agent-configs", "model-profiles.json"))
    try:
        done = subprocess.run(["bash", script, *argv], capture_output=True, text=True, env=env,
                              stdin=subprocess.DEVNULL, timeout=60)
    except (OSError, subprocess.SubprocessError) as exc:
        warn(f"the packet's seats are not shown ({exc})")
        return None
    if done.returncode != 0:
        detail = (done.stderr.strip().splitlines() or ["no detail"])[-1]
        warn(f"the packet's seats are not shown: {detail}")
        return None
    return done.stdout.strip() or None


def minimal_state(task, tier, base_commit, closing=False):
    """The handoff schema's initial state, with base_commit = start_commit.
    closing: the state is made only to be closed. No seat acts on a closed
    packet, so a roster that cannot be read does not stop the close: the
    state then names the user, who closes the packet."""
    try:
        owner, occupant = spec_owner(task)
    except ReadFailed:
        if not closing:
            raise
        owner, occupant = "user", None
    state = {
        "protocol_version": "claude-codex-collaboration/v1", "task_id": task,
        "status": "open", "phase": "analysis", "seat": "@spec", "owner": owner,
    }
    if occupant:
        state["occupant"] = occupant
    state.update({
        "requested_action": ACTIONS[tier], "base_commit": base_commit,
        "source_task": None, "blocks": [], "revision_rounds": 0,
        "spec_sufficiency": {"verdict": "not_reviewed", "sufficient_for_coding_model": "not_reviewed"},
        "escalation_reason": None,
        "verification": {"runner": "none", "status": "not_run", "reason": None, "report": None},
        "updated_at": now(),
    })
    return state


def state_for_set(state_path, task, tier, start_commit, state, fresh=None):
    """Writes the minimal state when the packet has none (state: the
    document tier set read before it wrote the record; None when there is no
    file; fresh: that minimal state, when the caller worked it out before it
    wrote). Otherwise fills a null base_commit with start_commit (a state
    without the key stays as it is), and refreshes requested_action while
    phase is analysis and the text is still a kit one."""
    if state is None:
        write_json(state_path, fresh or minimal_state(task, tier, start_commit))
        return
    changed = False
    if "base_commit" in state and not state["base_commit"]:
        state["base_commit"] = start_commit  # the handoff schema: tier set fills a null one
        changed = True
    action = state.get("requested_action")
    if state.get("phase") == "analysis" and action in ACTIONS.values() and action != ACTIONS[tier]:
        state["requested_action"] = ACTIONS[tier]
        changed = True
    if changed:
        state["updated_at"] = now()
        write_json(state_path, state)


def read_active():
    try:
        with open(ACTIVE_PATH, encoding="utf-8") as handle:
            return handle.read().strip() or None
    except FileNotFoundError:
        return None
    except ValueError as exc:
        raise TierError(f"cannot read .agents/tasks/ACTIVE: {exc}")


def needs_reason(record, tier):
    """A tier below the last suggestion needs --reason. Re-confirming the same
    lowered tier does not, while a reason is stored and no suggestion came
    after the last set."""
    suggested = record["suggested"]
    if not suggested or TIERS.index(tier) >= TIERS.index(suggested):
        return False
    if tier == record["declared"] and record.get("reason"):
        last_suggest = max((i for i, entry in enumerate(record["history"])
                            if entry.get("event") == "suggest"), default=-1)
        if last_set_index(record) > last_suggest:
            return False
    return True


# ---- review files ----
# The review files of a packet, in the formats of the handoff schema. Only the
# latest attempt of each counts: lowering needs a reason while one is negative,
# and a raise after coding needs the new tier's reviews to pass.
# seat: (file, key, negative values, passing values, what to fix)
REVIEWS = {
    "@gate": ("gate-review.md", "sufficient_for_coding_model", ("no",), ("yes",), "fix the spec"),
    "@verify": ("verify-review.md", "verdict", ("changes_required", "blocked"), ("pass",), "fix the change"),
    "@audit": ("audit-review.md", "verdict", ("changes_required",), ("pass",), "fix what it found"),
}
# Older packets: codex-review.md holds the @gate and @verify attempts in two
# sections, claude-review.md the @audit ones. seat: (file, section or None)
LEGACY_REVIEWS = {
    "@gate": ("codex-review.md", "pre-coding technical review"),
    "@verify": ("codex-review.md", "final technical review"),
    "@audit": ("claude-review.md", None),
}
# The reviews a tier needs when it was raised after coding started.
RAISE_NEEDS = {"small": (), "medium": ("@verify",), "large": ("@gate", "@verify", "@audit")}
ATTEMPT_HEADER = re.compile(r" {0,3}#{2,6}[ \t]+attempt[ \t]+[0-9]+\b.*", re.I)
CROSS_ATTEMPT_HEADER = re.compile(r" {0,3}#{2,6}[ \t]+cross-review[ \t]+attempt[ \t]+[0-9]+\b.*", re.I)
HEADING = re.compile(r" {0,3}(#{1,6})(?:[ \t].*)?")
FENCE = re.compile(r" {0,3}(`{3,}|~{3,})(.*)")
COMMENT = re.compile(r"<!--.*?-->")
# key: value, also as a list item (- * +) or with a bold key (**key:** or **key**:).
KEY_LINE = re.compile(r"[ \t]*(?:[-*+][ \t]+)?(?:\*\*|__)?([A-Za-z][A-Za-z0-9_-]*)(?:\*\*|__)?[ \t]*:"
                      r"(?:\*\*|__)?[ \t]*(.*?)[ \t]*")
# The verdict word a value starts with. A note may follow a veto ("no (2
# blockers)"); an approval is the word alone (clear_approval).
REVIEW_WORD = re.compile(r"(pass|changes_required|blocked|yes|no)(?![a-z0-9])")
HUMAN = re.compile(r"human(?![a-z0-9])")
# A pr: value that names a pull request: a link anywhere in it, or a number
# at its start ("12", "#12", "PR #12", "o/r#12"). "TBD" and "0" do not.
PR_URL = re.compile(r"https?://[^\s>)\]]+")
PR_NUMBER = re.compile(r"\[?(?:pr[ \t]*)?(?:[\w.-]+/[\w.-]+)?#?[1-9][0-9]*(?![0-9A-Za-z])", re.I)
CROSS_REVIEW_FILES = ("audit-review.md", "claude-review.md")


# One attempt's fingerprint, as a tier advance entry keeps it in reviews_seen.
PRINT = re.compile(r"[0-9a-f]{64}")
# The phase in which each seat writes its review.
REVIEW_PHASE = {"@gate": "technical_review", "@verify": "verification", "@audit": "cross_review"}
# The review files the running command has read: path -> lines, None for a
# missing file, or the error of a read that failed. main() opens the scope, so
# one command reads each review file once and all it decides rests on that one
# read, a failed one included. Without a scope (the module imported by a
# test) every call reads the file.
_review_reads = None


def review_lines(path, fresh=False):
    """The lines of a review file, or None when it is missing; a link whose
    target is gone is not missing, it is a file that cannot be read. Within
    one command the first read is kept and given again; a read that failed is
    kept as well and fails again for every later caller, so no second try
    gives the same command another answer. fresh: read the file now and
    leave what is kept alone (the second read of a move, which records what
    the file holds once state.json has the phase)."""
    key = os.path.abspath(path)
    keeps = _review_reads is not None and not fresh
    if keeps and key in _review_reads:
        found = _review_reads[key]
    else:
        try:
            with open_text(path, encoding="utf-8-sig", errors="replace") as handle:
                found = handle.read().splitlines()
        except (FileNotFoundError, NotADirectoryError):
            try:
                found = (None if entry_kind(path, follow=False) is None else
                         TierError(f"cannot read {display(path)}: it is a link that leads nowhere"))
            except TierError as exc:
                found = exc
        except OSError as exc:
            found = TierError(f"cannot read {display(path)}: {exc.strerror or exc}")
        if keeps:
            _review_reads[key] = found
    if isinstance(found, TierError):
        raise found
    return found


class Attempt:
    """One attempt section of a review file."""

    def __init__(self, heading):
        """An attempt that starts at its heading line; the lines after it
        are added as the review file is read."""
        self.pairs = []        # (key, value) of its key lines, the keys in lower case
        self.at = []           # the line number of each pair, counted from 1
        self.text = [heading]  # every line of the section, its heading first

    def fingerprint(self):
        """What tells this attempt from every other one: SHA-256 of its
        lines, each without the white space at its end, without the blank
        lines after the last one. The file's name is not part of it, so a
        copy in the seat's other file is the same attempt."""
        lines = [line.rstrip() for line in self.text]
        while lines and not lines[-1]:
            lines.pop()
        return hashlib.sha256("\n".join(lines).encode("utf-8", "replace")).hexdigest()


def attempt_sections(path, part=None, fresh=False):
    """The attempt sections of a review file, oldest first; None when the
    file is missing. audit-review.md and claude-review.md have `## Cross-review
    attempt <n>` sections, the others `### Attempt <n>`. A section ends at the
    next attempt or at a heading of its level or higher. part: only attempts
    under the `## <part>` heading (any case). Key lines in code fences and
    HTML comments are skipped; the text of a section keeps every line.
    fresh: see review_lines."""
    header = CROSS_ATTEMPT_HEADER if os.path.basename(path) in CROSS_REVIEW_FILES else ATTEMPT_HEADER
    lines = review_lines(path, fresh)
    if lines is None:
        return None
    in_part = part is None
    sections, level, inside, fence, comment = [], 0, False, None, False
    for number, raw in enumerate(lines, 1):
        line = raw
        if fence is not None:
            # A fence ends with the same character, at least as long, and nothing after it.
            mark = FENCE.fullmatch(line)
            if mark and mark.group(1)[0] == fence[0] and len(mark.group(1)) >= len(fence) and not mark.group(2).strip():
                fence = None
            if inside:
                sections[-1].text.append(raw)
            continue
        if comment:
            end = line.find("-->")
            if end < 0:
                if inside:
                    sections[-1].text.append(raw)
                continue
            line, comment = line[end + 3:], False
        else:
            mark = FENCE.fullmatch(line)
            if mark and not (mark.group(1)[0] == "`" and "`" in mark.group(2)):
                fence = mark.group(1)
                if inside:
                    sections[-1].text.append(raw)
                continue
        line = COMMENT.sub("", line)
        if "<!--" in line:
            line, comment = line[:line.index("<!--")], True
        heading = HEADING.fullmatch(line)
        if heading:
            if part is not None and len(heading.group(1)) <= 2:
                in_part = " ".join(line.strip().lstrip("#").split()).lower() == part
            if in_part and header.fullmatch(line):
                sections.append(Attempt(raw))
                level, inside = len(heading.group(1)), True
                continue
            if len(heading.group(1)) <= level:
                inside = False
        if inside:
            sections[-1].text.append(raw)
            pair = None if heading else KEY_LINE.fullmatch(line)
            if pair:
                sections[-1].pairs.append((pair.group(1).lower(), pair.group(2)))
                sections[-1].at.append(number)
    return sections


def review_word(value):
    """The verdict word a value starts with, or None. Case, backticks and *
    around it do not matter; spaces and hyphens count as _. A template with
    choices ("pass | changes_required") is not a verdict."""
    text = re.sub(r"[\s-]+", "_", value.strip("`* \t").lower())
    word = None if "|" in text else REVIEW_WORD.match(text)
    return word.group(1) if word else None


def verify_human_ok(pairs, push=False):
    """A human @verify review counts only with a pr: line that names the pull
    request (a link or a number). At push, pr: pending counts too: the PR
    needs the push (spec rule 3)."""
    human = any(HUMAN.match(value.strip("`* \t").lower()) for name, value in pairs if name == "reviewer_model")
    return not human or any(PR_URL.search(value) or PR_NUMBER.match(value.strip("`*<> \t"))
                            or (push and value.strip("`*<> \t").lower() == "pending")
                            for name, value in pairs if name == "pr")


def clear_approval(values, passing):
    """True when the decision lines of an attempt are one line that holds the
    approving word alone. Case, spaces and emphasis marks around the word (*
    and backticks, in pairs) do not matter; a note on the line, or a second
    decision line, does."""
    if len(values) != 1:
        return False
    value = values[0].strip(" \t")
    return (value.strip("`* \t").lower() in passing
            and value.count("*") % 2 == 0 and value.count("`") % 2 == 0)


def attempts_state(sections, seat, push=False, newest=False):
    """(state, decision lines) for the attempts of one review file: absent,
    pending, negative, unclear or passed. absent: no file, or no attempt in
    it. The latest attempt with a verdict for the seat's key decides:
    negative, or an approval when it is also the newest attempt; anything
    else is pending. A value that is not a verdict word (a note in the
    findings, a template line) is no verdict. An approval is passed when it
    is one decision line with the word alone, else unclear; the numbers of
    its decision lines are then returned for the refusal. A veto may carry a
    note. newest: only the newest attempt counts, so an attempt left without
    a verdict is pending whatever an older one said (the review a turn just
    wrote)."""
    _, key, negative, passing, _ = REVIEWS[seat]
    if not sections:
        return "absent", []
    last = sections[-1]
    found = next((attempt for attempt in reversed(sections)
                  if any(name == key and review_word(value) for name, value in attempt.pairs)), None)
    if found is None or (newest and found is not last):
        return "pending", []
    values = [value for name, value in found.pairs if name == key]
    words = [word for word in map(review_word, values) if word]
    if any(word in negative for word in words):
        return "negative", []
    # An approval counts only from the very last attempt: a newer attempt
    # with no verdict yet (a re-review under way) makes it pending.
    if not (found is last and all(word in passing for word in words)
            and (seat != "@verify" or verify_human_ok(found.pairs, push))):
        return "pending", []
    if clear_approval(values, passing):
        return "passed", []
    return "unclear", [number for (name, _), number in zip(found.pairs, found.at) if name == key]


def file_review_state(path, part, seat, push=False, newest=False):
    """The state of one review file for a seat (see attempts_state)."""
    return attempts_state(attempt_sections(path, part), seat, push, newest)[0]


def is_print(item):
    """True for a well-formed fingerprint of an attempt."""
    return isinstance(item, str) and PRINT.fullmatch(item) is not None


def seen_by(entry, seat):
    """The fingerprints a move recorded for the seat, or None when it holds
    no usable record: no reviews_seen at all (kit 2026.12.23.2 made the
    move), or a value that is not a list of fingerprints only."""
    held = entry.get("reviews_seen")
    items = held.get(seat) if isinstance(held, dict) else None
    return items if isinstance(items, list) and all(is_print(item) for item in items) else None


def add_seen(entry, seat, prints):
    """Adds fingerprints to what a tier advance entry holds for the seat. A
    record is only added to: what an earlier try of the move recorded stays,
    and only items that are no fingerprints are dropped."""
    held, kept = entry.get("reviews_seen"), {}
    if isinstance(held, dict):
        for name, items in held.items():
            if name in REVIEWS and isinstance(items, list):
                kept[name] = [item for item in items if is_print(item)]
    merged = kept.setdefault(seat, [])
    for item in prints:
        if item not in merged:
            merged.append(item)
    entry["reviews_seen"] = kept


def known_phase(value):
    """The phase a state document names when it is one the kit writes: a
    phase of the large path (every tier's path is part of it) or closed.
    Anything else is None: no text, an empty or blank text, another word,
    other letter case. Such a state does not say where the packet is, so it
    cannot tell whether a move that was cut off took place. Every reader of
    the history goes through this one reading."""
    return value if isinstance(value, str) and (value in PATHS["large"] or value == "closed") else None


class Trail:
    """The moves of a packet as every reader of a review sees them. A command
    builds it once, from the record and the state it loaded; no reader loads
    them a second time. A tier advance entry took place when it carries no
    "applied": false. One that carries the mark took place all the same when
    it is the last entry and state.json is at its target, or when the entry
    says so itself ("reached": true, which a command writes before it takes
    the packet out of that phase, or on a move in doubt, see below). Such a
    move is not complete: the record of what the review files held is
    missing, so the review of that phase does not count through it.
    unfinished is the last entry when it is such a move and state.json is at
    its target: the one the next command that may write finishes. A move
    that is kept by "reached" while the packet is in another phase is never
    finished: what the review files hold now says nothing about the time the
    packet was there, and an attempt written afterwards would count as a
    review of a phase the packet is not in. Its review counts again after a
    new move into that phase.

    unread: the error that kept state.json from being read, or the one that
    says that it is missing or names no phase the kit writes (see
    known_phase). Whether a last entry that carries the mark took place is
    then not known, so no review can be said to count: wait() raises that
    error. doubted is that entry. A command that takes the packet on from
    there writes "reached": true on it first: a later entry must not turn
    the open question into "never took place" and bring back a review the
    move made due."""

    def __init__(self, history, phase, unread=None):
        """Sorts the record's moves into those that took place, the one that
        is unfinished and the one in doubt (see the class text)."""
        self.history = history
        self.phase = known_phase(phase)
        entries = [entry for entry in history if isinstance(entry, dict) and entry.get("event") == "advance"]
        last = entries[-1] if entries else None

        def at_target(entry):
            """True when state.json holds the phase this move went to."""
            return self.phase is not None and entry.get("to") == self.phase

        def took_place(entry):
            """True when the packet made this move (see the class text)."""
            if entry.get("applied") is not False or entry.get("reached") is True:
                return True
            return entry is last and at_target(entry)

        marked = last is not None and last.get("applied") is False
        self.unfinished = last if marked and at_target(last) else None
        self.unknown = unread if marked and not took_place(last) else None
        self.doubted = last if self.unknown is not None else None
        self.moves = [entry for entry in entries if took_place(entry)]

    def due_since(self, seat, moves=None):
        """The index of the last move back that made the seat's review due,
        or None. A move back goes to an earlier phase, or starts from what is
        no phase (a repair); it makes due every review whose phase is its
        target or comes after it. moves: another list than the packet's own
        (the moves with one more that is about to be made)."""
        order = PATHS["large"]
        mine, found = order.index(REVIEW_PHASE[seat]), None
        for index, entry in enumerate(self.moves if moves is None else moves):
            origin, target = entry.get("from"), entry.get("to")
            if not isinstance(target, str) or target not in order:
                continue
            back = not isinstance(origin, str) or origin not in order or order.index(target) < order.index(origin)
            if back and order.index(target) <= mine:
                found = index
        return found

    def known(self, seat):
        """Every well-formed fingerprint that any tier advance entry holds
        for the seat, item by item: also beside a bad item in the same list,
        and also in the entry of a move that never took place."""
        found = set()
        for entry in self.history:
            held = entry.get("reviews_seen") if isinstance(entry, dict) and entry.get("event") == "advance" else None
            items = held.get(seat) if isinstance(held, dict) else None
            if isinstance(items, list):
                found.update(item for item in items if is_print(item))
        return found

    def wait(self, seat, deciding):
        """Why a review that reads passed or unclear does not count, or None
        when it counts. deciding: the fingerprint of the attempt that decides
        it. The answer is (reason, move). away and by_hand: no tier advance
        brought the packet into the review's phase since the move back (the
        move given); by_hand when state.json holds that phase all the same.
        unfinished, left, closed, unrecorded and recorded speak of the move
        that did bring it there: it is not finished; it was cut off and
        state.json does not show the packet in that phase now, so no command
        finishes it (closed: the packet was closed over it); it holds no
        usable record; or its record or another one already holds the
        attempt. A move that was cut off and is not finished, with state.json
        in the review's phase all the same, reads by_hand. A trail whose
        phase could not be read (unknown) gives no answer: it raises."""
        if self.unknown is not None:
            raise self.unknown
        since = self.due_since(seat)
        if since is None:
            return None
        phase = REVIEW_PHASE[seat]
        entered = next((entry for entry in reversed(self.moves[since:]) if entry.get("to") == phase), None)
        if entered is None:
            return ("by_hand" if self.phase == phase else "away"), self.moves[since]
        if entered.get("applied") is False:
            if entered is self.unfinished:
                return "unfinished", entered
            # Kept as one that took place and finished by no command (see the
            # class text). In the phase all the same: the state was put
            # there another way.
            if self.phase == phase:
                return "by_hand", self.moves[since]
            return ("closed" if self.phase == "closed" else "left"), entered
        if seen_by(entered, seat) is None:
            return "unrecorded", entered
        if deciding in self.known(seat):
            return "recorded", entered
        return None


def state_trail(record, state, state_path):
    """The trail for a command that holds the packet's state document.
    state: None when state.json does not exist. A state that is missing, or
    that names no phase the kit writes (see known_phase), cannot tell
    whether a move that was cut off took place, so the phase stays unknown,
    as with a state that cannot be read (see Trail)."""
    if state is None:
        return Trail(record["history"], None, unread=TierError(
            f"{display(state_path)} is missing, so whether the packet's last move took place is not known; "
            "restore it, or let tier advance write a new one"))
    phase = state.get("phase") if isinstance(state, dict) else None
    if known_phase(phase) is None:
        said = f" (it says {shown(phase)[:40]!r})" if isinstance(phase, str) else ""
        return Trail(record["history"], None, unread=TierError(
            f"{display(state_path)} names no phase the kit writes{said}, so whether the packet's last move took "
            "place is not known; restore its phase"))
    return Trail(record["history"], phase)


def record_trail(record, state_path):
    """The trail for a command that holds the packet's record and reads its
    state for nothing else: state.json is read here, once. A state that
    cannot be read, is missing, or names no phase the kit writes leaves the
    phase unknown (see Trail)."""
    try:
        state = read_json(state_path, missing=None)
    except TierError as exc:
        return Trail(record["history"], None, unread=exc)
    return state_trail(record, state, state_path)


class Review:
    """One seat's review as the running command read it."""

    def __init__(self, seat, state="absent"):
        """A seat's review in the given state, before anything is known
        about its attempts."""
        self.seat = seat
        self.state = state              # absent, pending, negative, unclear, outdated or passed
        self.source = REVIEWS[seat][0]  # the file that decides, as a refusal names it
        self.lines = []                 # unclear: the numbers of the decision lines
        self.why = None                 # outdated: (reason, move), see Trail.wait
        self.deciding = None            # the fingerprint of the newest attempt of the file that decides


def older_attempts(packet, seat, fresh=False):
    """The attempts in the seat's part of its older review file."""
    name, part = LEGACY_REVIEWS[seat]
    return attempt_sections(os.path.join(packet, name), part, fresh) or []


def seat_attempts(packet, seat, fresh=False):
    """(older, own): the attempts in the seat's part of its older file and in
    its own file. The older file is read first. The seat's own file decides
    once it has an attempt, so it is the later read: a state that no moment
    held (an approval in the older file beside a veto that was already in the
    seat's own file) cannot be put together from the two reads."""
    older = older_attempts(packet, seat, fresh)
    own = attempt_sections(os.path.join(packet, REVIEWS[seat][0]), None, fresh) or []
    return older, own


def review_prints(packet, seat, fresh=False):
    """The fingerprint of every attempt of the seat's review, the older
    file's first: what a move into the review's phase records."""
    older, own = seat_attempts(packet, seat, fresh)
    return [attempt.fingerprint() for attempt in older + own]


def read_review(packet, seat, push=False):
    """One seat's review as its two files read, whatever the packet's moves:
    absent, pending, negative, unclear or passed. The seat's own file decides
    once it has an attempt, else its older file (LEGACY_REVIEWS). A pending
    own file keeps the older file's negative for lowering, and never borrows
    its approval; an own file that reads unclear does not bring the older
    veto back."""
    older, own = seat_attempts(packet, seat)
    review = Review(seat)
    if own:
        review.state, review.lines = attempts_state(own, seat, push)
        if review.state == "pending" and attempts_state(older, seat, push)[0] == "negative":
            review.state = "negative"
    else:
        review.state, review.lines = attempts_state(older, seat, push)
        if older:
            name, part = LEGACY_REVIEWS[seat]
            review.source = name + (f" ({part})" if part else "")
    if own or older:
        review.deciding = (own or older)[-1].fingerprint()
    return review


def seat_review(packet, seat, trail, push=False):
    """One seat's review for a packet: the one reader every gate uses. A
    review that reads passed or unclear (read_review) is outdated when the
    packet's moves say that it does not count (Trail.wait): a veto, a review
    without a verdict and a missing one stay what they are. trail: the
    packet's moves, from the record and the state the command loaded. A
    reader never loads them itself: a second read could fail, or differ, and
    give the same command another answer."""
    review = read_review(packet, seat, push)
    if review.state in ("passed", "unclear"):
        review.why = trail.wait(seat, review.deciding)
        if review.why:
            review.state, review.lines = "outdated", []
    return review


def review_state(packet, seat, trail, push=False):
    """absent, pending, negative, unclear, outdated or passed for one review
    (see seat_review). Only passed opens a gate."""
    return seat_review(packet, seat, trail, push).state


def review_reason(review, task):
    """The sentences of a refusal that say why an unclear or outdated review
    is not passed and who does what next; "" for the other states, whose
    word says it. No review text is quoted: a model wrote it, and it is not
    echoed into another seat's terminal."""
    seat, phase = review.seat, REVIEW_PHASE[review.seat]
    if review.state == "unclear":
        _, key, _, passing, _ = REVIEWS[seat]
        numbers = [str(number) for number in review.lines]
        found = (f"the verdict line of its newest attempt (line {numbers[0]}) is not the word alone"
                 if len(numbers) == 1 else
                 f"its newest attempt has {len(numbers)} verdict lines (lines {joined_seats(numbers)})")
        return (f'{found}. An approval is one line, "{key}: {passing[0]}"; notes go on other lines. '
                "The reviewer adds a new attempt written that way.")
    if review.state != "outdated" or not review.why:
        return ""
    reason, move = review.why
    at = move.get("at")
    when = f" on {at[:10]}" if isinstance(at, str) and len(at) >= 10 else ""
    if reason in ("away", "by_hand"):
        went = f"the packet went back to {move.get('to')}{when} and "
        if reason == "away":
            return (f"{went}has not been in {phase} since. Move it there with tier advance; the reviewer then "
                    "adds an attempt.")
        back = "analysis" if phase == "technical_review" else "implementation"
        return (f"{went}no tier advance has brought it to {phase} since (its phase was changed another way). "
                f"Go back with --to {back} and forward again; the reviewer then adds an attempt.")
    if reason == "recorded":
        return (f"its newest attempt is one the kit already had on record when the move back to {phase}{when} "
                "was finished. The reviewer adds a new numbered attempt after reviewing the change.")
    brought = f"the move that brought the packet back to {phase}{when} "
    if reason == "left":
        return (f"{brought}was cut off before its record was complete, and state.json does not show the packet in "
                f"{phase} now. Move it there with tier advance; the reviewer then adds an attempt.")
    if reason == "closed":
        return (f"{brought}was cut off before its record was complete, and the packet was closed over it, so the "
                "review does not count.")
    if reason == "unrecorded":
        return (f"{brought}holds no record of the review (kit 2026.12.23.2 made it, or the record is damaged). "
                f"Send the packet to resolution and back to {phase} with the user's reason; the reviewer then "
                "adds an attempt.")
    return (f"{brought}is not finished. Finish it with tier advance --task {task} --to {phase}; the reviewer "
            "then adds an attempt.")


def waiting(review, task, move):
    """The start of a refusal, which tests and users know by its first
    words: "<file> has no passing latest attempt (<state>), so <move> waits",
    with the reason in between for a state that needs one."""
    head = f"{review.source} has no passing latest attempt ({review.state})"
    why = review_reason(review, task)
    return f"{head}: {why} So {move} waits" if why else f"{head}, so {move} waits"


def negative_reviews(packet):
    """The seats whose latest review attempt is negative. A veto is a veto
    whatever the packet's moves, so the review files alone are read."""
    return [seat for seat in REVIEWS if read_review(packet, seat).state == "negative"]


def joined_seats(seats):
    return seats[0] if len(seats) == 1 else ", ".join(seats[:-1]) + " and " + seats[-1]


def review_override(packet, action, reason):
    """Spec rule 1: a lowering while a latest review is negative needs
    --reason; it then warns, and the PR line shows it. Returns the negative
    seats and the warning to print once the set is written ([] and None when
    no review is negative)."""
    negative = negative_reviews(packet)
    if not negative:
        return [], None
    names = joined_seats(negative)
    review = "review is" if len(negative) == 1 else "reviews are"
    if reason is None:
        fix = REVIEWS[negative[0]][4] if len(negative) == 1 else "fix what they found"
        raise TierError(f"latest {names} {review} negative; {fix}, or give --reason TEXT for {action} anyway")
    return negative, f"{action} although the latest {names} {review} negative (reason: {one_line(reason)})"


def open_reviews(packet, tier, trail, push=False):
    """The reviews the tier needs that are not passed, in the order of the
    path, each as the command read it. A review file that cannot be read
    does not pass, and neither does a review whose packet moves cannot be
    told (a state.json that cannot be read)."""
    found = []
    for seat in RAISE_NEEDS[tier]:
        try:
            review = seat_review(packet, seat, trail, push)
        except TierError as exc:
            warn(f"{exc}; it counts as not passed")
            review = Review(seat, "unreadable")
        if review.state != "passed":
            found.append(review)
    return found


def missing_reviews(packet, tier, trail, push=False):
    """The seats of the reviews the tier needs that are not passed."""
    return [review.seat for review in open_reviews(packet, tier, trail, push)]


def build_gate(packet, state, trail):
    """What stands in the way of a start of @build of a large packet, or
    None. It is one fixed word, so that no review text reaches another seat:
    state (state.json records that the spec is not sufficient), phase
    (state.json names no phase, so whether the packet's last move took place
    is not known), unreadable (a gate review file cannot be read), or the
    state of the gate review when it is not passed. Every start of that seat
    the kit makes asks this one condition, with the trail of the record and
    the state it loaded."""
    decision = state.get("spec_sufficiency", {}) if isinstance(state, dict) else None
    if not isinstance(decision, dict) or decision.get("sufficient_for_coding_model") == "no":
        return "state"
    if trail.unknown is not None:
        return "phase"
    try:
        verdict = review_state(packet, "@gate", trail)
    except TierError:
        return "unreadable"
    return None if verdict == "passed" else verdict


def finish_move(task, record, phase):
    """Finishes the packet's last move when it was cut off after state.json
    got its phase: adds what the review files of that phase hold now to the
    move's record (when the review is due), clears the mark and writes the
    record. Every attempt written until now so counts as written before the
    move. Returns what to say, or None when no move was unfinished. A review
    file that cannot be read (TierError) or a record that cannot be written
    (OSError) leaves the move as it was."""
    packet, tier_path, _ = packet_paths(task)
    trail = Trail(record["history"], phase)
    entry = trail.unfinished
    if entry is None:
        return None
    # The move's own target, which state.json holds (see Trail).
    target = entry.get("to")
    seat = PHASE_REVIEW.get(target)
    due = seat is not None and trail.due_since(seat) is not None
    if due:
        add_seen(entry, seat, review_prints(packet, seat))
    marks = {name: entry.pop(name) for name in ("applied", "reached") if name in entry}
    try:
        write_json(tier_path, record)
    except (OSError, TierError):
        entry.update(marks)
        raise
    said = f"finished the move into {target} that the history recorded at {entry.get('at')} (its last write was missing)"
    if due:
        said += (f"; every {seat} attempt written until now counts as written before the move, so the review "
                 "needs a new attempt")
    return said


def turn_review(packet, seat, run, trail):
    """The review a coordinated turn left behind, as its run records it. The
    file the packet's own check decides on is read: the seat's own file once
    it has an attempt, else the seat's part of its older file. absent: no
    attempt there. stale: the turn added none, by the counts the run took
    when it started (a run that kit 2026.12.23.2 started has no count for
    the older file, and only the seat's own file is read for it). Else the
    state of the newest attempt, the one this turn added, and outdated when
    the packet's moves say that it does not count."""
    try:
        older, unread = older_attempts(packet, seat), None
    except TierError as exc:
        older, unread = [], exc
    own = attempt_sections(os.path.join(packet, REVIEWS[seat][0])) or []
    if own:
        # The seat wrote its own file: an older file that cannot be read
        # does not change the result of its run. The packet check reads both.
        sections, before = own, run["prior_attempts"]
    elif unread:
        raise unread
    elif older and type(run.get("prior_older")) is int:
        sections, before = older, run["prior_older"]
    else:
        return "absent"
    if len(sections) <= before:
        return "stale"
    state = attempts_state(sections, seat, newest=True)[0]
    if state in ("passed", "unclear") and trail.wait(seat, sections[-1].fingerprint()):
        return "outdated"
    return state


def stored_request(task, record=_MISSING):
    """The facts of the task's last suggestion as a classify request, or
    None. record: the task's record, when the caller holds it."""
    if record is _MISSING:
        record = load_tier(packet_paths(task)[1], task)
    inputs = (record or {}).get("suggestion_inputs")
    if not isinstance(inputs, dict):
        return None
    paths = inputs.get("paths") if string_list(inputs.get("paths")) else []
    flags = inputs.get("flags") if string_list(inputs.get("flags")) else []
    lines = inputs.get("lines") if whole_number(inputs.get("lines")) else None
    if not (paths or flags or lines is not None):
        return None
    request = {"files": [{"path": path} for path in paths], "lines": lines}
    request.update({flag: flag in flags for flag in FLAG_REASONS})
    return request


def op_suggest(args):
    """Suggest a tier from the facts given and, with --task, note it in the
    task's record. The suggestion is printed first; the note is written under
    the packet's lock and left out when the lock is not obtained. The
    command then still exits 0 and says so in the line of not_recorded."""
    request = {"files": [{"path": path} for path in args.paths], "lines": args.lines}
    request.update({flag: getattr(args, flag) for flag in FLAG_REASONS})
    reused, without_facts = None, False
    if args.task is not None and not args.paths and args.lines is None and not any(request[f] for f in FLAG_REASONS):
        # A call with no facts (a checkpoint that forgot them) keeps the
        # facts already known instead of wiping them.
        without_facts = True
        reused = stored_request(args.task)
        request = reused or request
    result = classify(request, load_rules(args.policy, args.tech_stack))
    print(f"Suggested: {result['tier']}")
    if reused:
        print("- facts from the last suggestion (none were given)")
    for reason in result["reasons"]:
        print(f"- {reason}")
    sys.stdout.flush()
    if args.task is None:
        return
    packet, tier_path, _ = packet_paths(args.task)
    try:
        os.makedirs(packet, exist_ok=True)
        with note_lock(packet) as unheld:
            if unheld:
                # The suggestion above stands; only its note is left out.
                not_recorded("suggest", unheld, "the suggestion")
                return
            record = load_tier(tier_path, args.task)
            if without_facts and stored_request(args.task, record) != reused:
                # The facts on record, or that there were none, were read
                # before the lock. Another suggestion was recorded since: its
                # facts stay, and neither older facts nor none replace them.
                not_recorded("suggest", "another suggestion was recorded meanwhile; run it again", "the suggestion")
                return
            if record is None:
                record = new_record(args.task, *repo_state())
            elif record["status"] == "closed":
                not_recorded("suggest", f"task {args.task} is closed", "the suggestion")
                return
            record["suggested"] = result["tier"]
            record["suggestion_inputs"] = {
                "paths": [item["path"] for item in read_files(request["files"])],
                "lines": request["lines"],
                "flags": [flag for flag in FLAG_REASONS if request[flag]],
            }
            record["history"].append(history_entry("suggest", result["tier"], args.by))
            write_json(tier_path, record)
    except FolderReplaced as exc:
        not_recorded("suggest", exc, "the suggestion")
    except OSError as exc:
        if exc.errno not in READ_ONLY:
            raise
        not_recorded("suggest", "packet is read-only", "the suggestion")


# A prompt is never persisted. Each host gets a separate turn marker, including
# when the two clients happen to choose the same session id.
def session_key(host, session):
    if not isinstance(session, str) or not session:
        raise TierError("a host session is required")
    return host + "-" + hashlib.sha256(session.encode()).hexdigest()


def coordinator():
    if os.environ.get("CODEX_HARNESS_SESSION") == "1" or os.environ.get("AGENT_ORCH_PARENT"):
        raise TierError("a worker cannot coordinate another seat")
    if os.environ.get("CODEX_THREAD_ID"):
        return session_key("codex", os.environ["CODEX_THREAD_ID"])
    sid = os.environ.get("CLAUDE_CODE_SESSION_ID")
    if not sid and os.environ.get("CLAUDECODE") == "1":
        sid = os.environ.get("AGENT_HOST_SESSION_ID")
    if not sid:
        raise TierError("select orchestrator in the coordinating Claude Code or Codex conversation")
    return session_key("claude", sid)


def local_path(*parts):
    """Join parts below the project root. A part that is a link is refused, and
    so is a part that cannot be looked up."""
    here = ROOT
    for part in parts:
        here = os.path.join(here, part)
        if entry_kind(here, follow=False) == "link":
            raise TierError("refusing linked workflow path " + display(here))
    return here


def turn_path(key):
    if not re.fullmatch(r"(?:claude|codex)-[a-f0-9]{64}", key):
        raise TierError("invalid conversation key")
    return local_path(".agents", "state", "turns", key + ".json")


def turn_state(key):
    state = read_json(turn_path(key), missing={})
    if not isinstance(state, dict):
        raise TierError("invalid conversation marker")
    return state


def check_parent():
    parent = os.environ.get("AGENT_ORCH_PARENT")
    if parent:
        state = turn_state(parent)
        if state.get("paused") or state.get("generation", "") != os.environ.get("AGENT_ORCH_GENERATION", ""):
            raise TierError("context changed during this seat. Stop at a safe point and return control to the coordinator")


def op_context(args):
    try:
        payload = json.load(sys.stdin)
    except (ValueError, RecursionError) as exc:
        raise TierError("invalid context event") from exc
    if not isinstance(payload, dict):
        raise TierError("invalid context event")
    event = payload.get("hook_event_name")
    if event in ("Stop", "StopFailure", "Interrupt", "SessionEnd", "SessionStart"):
        # These events cannot hold work back, and Codex repeats a blocked Stop.
        try:
            context_event(args, payload, event)
        except (TierError, OSError, ValueError, RecursionError) as exc:
            warn(f"turn state not recorded: {exc}. Check the turns folder before continuing.")
        return
    context_event(args, payload, event)


# One write per ticket. The offset, never the pid or clock, gives the
# order. Each ticket has its own delimiters: a short write or a crashed
# publisher cannot hide the next ticket. Retire it by changing + to -.
TURN_SLOT = re.compile(rb"^\+([0-9]{1,10}) ([0-9]{1,20}) ((?:claude|codex)-[0-9a-f]{64})$", re.M)
TURN_WAIT_NS = 1_100_000_000  # one ps timeout plus scheduling and local I/O
TURN_POLL = 0.002
QUEUE = ".turn-queue"
DRAINING = QUEUE + ".old"
MAX_QUEUE_BYTES = 1024 * 1024


class TurnExpired(TierError):
    """The event lost its place in the queue."""


def turn_clock():
    # A common origin even on versions of Python where monotonic() on
    # macOS measures time since this interpreter started.
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC)


def pending_turns(fd, size):
    # A corrupt (possibly sparse) file must not dictate a pread allocation.
    if size > MAX_QUEUE_BYTES:
        raise TierError("turn queue too large")
    data = os.pread(fd, size, 0)
    if len(data) != size:
        raise TierError("incomplete turn queue")
    now = turn_clock()
    for match in TURN_SLOT.finditer(data):
        pid, expires = int(match[1]), int(match[2])
        if pid and now < expires <= now + TURN_WAIT_NS:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                continue
            except (OSError, OverflowError):
                pass  # unknown pid visibility: the deadline still applies
            yield match[3]


def private_queue(info):
    return (stat.S_ISREG(info.st_mode) and info.st_nlink == 1
            and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o600
            and info.st_size <= MAX_QUEUE_BYTES)


@contextlib.contextmanager
def queue_file(name, *, directory=None, append=False):
    # Avoid even opening a planted device. Recheck the actual fd below.
    with contextlib.suppress(FileNotFoundError):
        if not private_queue(os.lstat(name, dir_fd=directory)):
            raise TierError(f"{os.path.basename(name)} is not a private, writable queue")
    flags = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
    if append:
        flags |= os.O_CREAT | os.O_APPEND
    fd = os.open(name, flags, 0o600, dir_fd=directory)
    try:
        info = os.fstat(fd)
        if append and not info.st_nlink:
            yield None  # retired between open and fstat
        elif not private_queue(info):
            raise TierError("expected a private, writable turn queue")
        else:
            yield fd
    finally:
        # A failed close must never replace a decision (or its error).
        with contextlib.suppress(OSError):
            os.close(fd)


def heal_queues(directory):
    """Only under the turns lock. Operate on entries relative to that open
    directory, never on link targets or the contents of an unexpected dir."""
    for name in (QUEUE, DRAINING):
        with contextlib.suppress(OSError, TierError):
            info = os.lstat(name, dir_fd=directory)
            if private_queue(info):
                try:
                    with queue_file(name, directory=directory):
                        continue
                except PermissionError:
                    pass
            if stat.S_ISDIR(info.st_mode):
                os.rename(name, ".displaced-" + secrets.token_hex(12),
                          src_dir_fd=directory, dst_dir_fd=directory)
            else:
                os.unlink(name, dir_fd=directory)


class TurnTicket:
    """While the directory is locked, the old batch precedes the current
    batch. Within each batch, one O_APPEND write assigns the place in line.
    Keep that place across process discovery, never the directory lock."""

    def __init__(self, folder, key, event):
        self.folder = folder
        self.key = key.encode()
        self.event = event
        self.started = turn_clock()
        self.expires = self.started + TURN_WAIT_NS
        self.error = None

    @contextlib.contextmanager
    def register(self):
        """No locks before admission. An append to a file that was retired
        during publication is provisional: withdraw it and retry immediately."""
        import fcntl
        if not os.access(self.folder, os.W_OK):
            raise TierError("turns folder is read-only")
        path = os.path.join(self.folder, QUEUE)
        record = b"\n+%d %d %s\n" % (os.getpid(), self.expires, self.key)
        while turn_clock() < self.expires:
            with queue_file(path, append=True) as fd:
                if fd is None:
                    continue
                if os.write(fd, record) != len(record):
                    raise TierError("short turn queue write")
                # File position belongs to this open description. Clear
                # O_APPEND because Linux applies it even to pwrite.
                self.fd = fd
                self.record = record
                self.offset = os.lseek(fd, 0, os.SEEK_CUR) - len(record)
                fcntl.fcntl(fd, fcntl.F_SETFL, fcntl.fcntl(fd, fcntl.F_GETFL) & ~os.O_APPEND)
                try:
                    current = os.path.samestat(os.fstat(fd), os.lstat(path))
                except FileNotFoundError:
                    current = False
                try:
                    if current:
                        yield
                        return
                finally:
                    with contextlib.suppress(OSError, TierError):
                        self.validate()
                        os.pwrite(fd, b"-", self.offset + 1)
                    if current:
                        # Never wait on exit. The next hook can reap us too.
                        with contextlib.suppress(OSError, TierError):
                            with packet_lock(self.folder, turn_deadline=0, records=False) as directory:
                                self.retire(directory)
        raise TurnExpired("turn queue kept rotating")

    def validate(self):
        info = os.fstat(self.fd)
        if (not private_queue(info) or self.offset < 0
                or os.pread(self.fd, len(self.record), self.offset) != self.record):
            raise TierError("turn ticket was damaged")
        return info

    def retire(self, directory):
        """Rename BEFORE checking for the last publisher. A confirmed append
        racing cleanup stays visible in old. Never replace a live batch."""
        for name in (DRAINING, QUEUE):
            with contextlib.suppress(FileNotFoundError):
                with queue_file(name, directory=directory) as fd:
                    if name == QUEUE:
                        # Reuse short runs of completed tool tickets. A new
                        # append can only make us postpone cleanup here.
                        size = os.fstat(fd).st_size
                        if (self.event == "PreToolUse" and size < 4096
                                and b"+" not in os.pread(fd, size, 0)):
                            return
                        os.rename(name, DRAINING, src_dir_fd=directory, dst_dir_fd=directory)
                    if any(pending_turns(fd, os.fstat(fd).st_size)):
                        return
                    os.unlink(DRAINING, dir_fd=directory)

    def first(self, directory):
        info = self.validate()
        with contextlib.suppress(FileNotFoundError):
            with queue_file(DRAINING, directory=directory) as previous:
                old = os.fstat(previous)
                if os.path.samestat(old, info):
                    return self.key not in pending_turns(self.fd, self.offset)
                if self.key in pending_turns(previous, old.st_size):
                    return False
        if not os.path.samestat(info, os.lstat(QUEUE, dir_fd=directory)):
            raise TierError("turn queue was replaced")
        return self.key not in pending_turns(self.fd, self.offset)

    @contextlib.contextmanager
    def lock(self):
        """Check eligibility under the same lock as the state change.
        The deadline that lets others skip us also fences us out on wakeup."""
        while True:
            with packet_lock(self.folder, turn_deadline=self.expires, poll=TURN_POLL,
                             records=False) as directory:
                if turn_clock() >= self.expires:
                    raise TurnExpired("turn ticket expired")
                if self.first(directory):
                    yield
                    return
            time.sleep(TURN_POLL)

    @contextlib.contextmanager
    def decision(self):
        """Catch only admission failures. Never replay a state change, or
        swallow an actual tool refusal, when the queue is unavailable."""
        with contextlib.ExitStack() as stack:
            if self.error is None:
                try:
                    stack.enter_context(self.lock())
                except (OSError, TierError) as exc:
                    self.error = exc
                else:
                    yield True
                    return

            expired = isinstance(self.error, TurnExpired)
            advice = ("Wait for other hooks to finish before sending more input." if expired else
                      "If this repeats, check space and permissions in .agents/state/turns.")
            warn(f"Processing {self.event} without turn ordering ({self.error}). {advice}")
            if self.event == "PreToolUse":
                if not expired:
                    with contextlib.suppress(OSError, TierError):
                        with packet_lock(self.folder, turn_deadline=0, records=False) as directory:
                            heal_queues(directory)
                yield False  # the original read-only check needs no lock
                return

            # Count queue time against the short host timeouts, especially
            # Codex Interrupt (3 s). Other events use the plain packet wait.
            deadline = None
            if self.event in ("Interrupt", "SessionEnd"):
                budget = 2_400_000_000 if self.key.startswith(b"codex-") else 4_400_000_000
                deadline = self.started + budget
            with packet_lock(self.folder, turn_deadline=deadline, records=False) as directory:
                heal_queues(directory)
                yield False


def check_tool(key):
    check_parent()
    if turn_state(key).get("paused"):
        raise TierError("paused for the user's MERGE or REPLACE decision. Do not retry")


def context_event(args, payload, event):
    """Handle one host hook event of a session. Events of one turn are put in
    order first; then a tool call is checked, a prompt is recorded, or the
    turn is ended."""
    key = session_key(args.host, payload.get("session_id"))
    path = turn_path(key)
    folder = os.path.dirname(path)
    if event not in ("PreToolUse", "UserPromptSubmit", "Stop", "StopFailure", "Interrupt", "SessionEnd", "SessionStart"):
        raise TierError("unknown context event")
    if event == "PreToolUse":
        try:
            there = entry_kind(folder) is not None
        except TierError:
            there = False  # as with no folder: the turn marker alone decides, and reading it still refuses
        if not there:
            return check_tool(key)
    else:
        os.makedirs(folder, exist_ok=True)

    # Sample before the ticket clock starts. A pause before this read
    # delays arrival without spending the ticket's ordering budget.
    admission_token = None
    if event in ("Stop", "StopFailure") and not payload.get("turn_id"):
        with contextlib.suppress(OSError, TierError):
            admission_token = turn_token(turn_state(key))

    ticket = TurnTicket(folder, key, event)
    with contextlib.ExitStack() as stack:
        try:
            stack.enter_context(ticket.register())
        except (OSError, TierError) as exc:
            ticket.error = exc
        if event == "PreToolUse":
            with ticket.decision():
                check_tool(key)
        elif event == "UserPromptSubmit":
            with ticket.decision() as ordered:
                token = prompt_event(path, key, payload, event, args.host)
            if token and ordered:
                record_owner(path, key, token, ticket)
        else:
            terminal_event(args, payload, event, path, key, ticket, admission_token)


def terminal_event(args, payload, event, path, key, ticket, admission_token):
    turn = payload.get("turn_id") or ""

    def finish(state, *, stale=False):
        if (stale or state.get("paused")) and event == "Stop" and args.host == "claude":
            print("paused")  # Claude defers verification to the next Stop

    # Revalidate the lookup separately. An earlier queued prompt can
    # legitimately change this token before our first ordered decision.
    seen = turn_token(turn_state(key))
    lookup = False
    rows = None
    while True:
        with ticket.decision() as ordered:
            state = turn_state(key)
            token = turn_token(state)
            if (not ordered and not turn and event in ("Stop", "StopFailure")
                    and (not admission_token or admission_token != token)):
                finish(state, stale=bool(state.get("active")))
                return
            if (lookup or not ordered) and token != seen:
                finish(state, stale=bool(token))
                return
            if event == "SessionStart":
                # Resume is a new feature. On fallback leave the marker
                # alone, just as on hosts without the resume hook.
                applies = ordered and payload.get("source") != "compact"
            else:
                applies = not turn or not state.get("turn") or turn == state["turn"]
            own = args.host == "codex" and event != "SessionStart" and turn and turn == state.get("turn")
            if not state.get("active") or not applies:
                finish(state)
                return
            if not ordered or own or lookup or not valid_owner(state.get("owner")):
                # On fallback, Claude Esc and exit (no hook before this
                # release) still keep a turn another live window may own.
                forced = own or (not ordered and not (args.host == "claude" and event in ("Interrupt", "SessionEnd")))
                if forced or not turn_kept(state, event, rows):
                    state["active"] = False
                    write_turn(path, state)
                finish(state)
                return
            seen = token
        # Keep the ticket, never the lock, across process discovery.
        lookup = True
        try:
            rows = process_table(ticket.expires)
        except Exception:  # noqa: BLE001 - a lookup never blocks a hook
            rows = None


def turn_token(state):
    token = state.get("token")
    return token if isinstance(token, str) else None


def write_turn(path, state):
    """If only the original marker fits, keep the decision. write_json
    publishes atomically, so retrying the write cannot replay the event."""
    try:
        write_json(path, state)
    except OSError as exc:
        if (exc.errno not in (errno.EFBIG, errno.ENOSPC, errno.EDQUOT)
                or not state.keys() & {"token", "owner", "prompts"}):
            raise
        state.pop("owner", None)
        state.pop("token", None)
        state.pop("prompts", None)
        write_json(path, state)
        warn("Saved the turn without window tracking. Check free space and file limits.")


# Claude Code tells the agent that a background command or agent ended by
# sending a prompt, also in the middle of a turn. Only whole notices count:
# blocks made of parts (<task-id> first, with <status> and <summary>, each
# given once and holding text), and no text between the parts or outside
# the blocks.
# Anything else is the user's message. So is a notice whose prompt id this
# conversation has not seen: sent_before() below.
NOTICE_OPEN, NOTICE_CLOSE = "<task-notification>", "</task-notification>"
NOTICE_PART = re.compile(r"\s*<([a-z][a-z-]*)>(.*?)</\1>", re.S)
NOTICE_NEEDS = {"task-id", "status", "summary"}
PROMPT_IDS = 64  # how many prompt ids a conversation keeps


def host_notice(host, prompt):
    """One pass over the text: a hook must stay fast on any paste."""
    if host != "claude" or not isinstance(prompt, str):
        return False
    blocks = prompt.split(NOTICE_CLOSE)
    if len(blocks) < 2 or blocks.pop().strip():
        return False
    for block in blocks:
        block = block.lstrip()
        if not block.startswith(NOTICE_OPEN):
            return False
        body, names, filled, at = block[len(NOTICE_OPEN):], [], set(), 0
        while True:
            part = NOTICE_PART.match(body, at)
            if not part:
                break
            names.append(part.group(1))
            if part.group(2).strip():
                filled.add(part.group(1))
            at = part.end()
        if (body[at:].strip() or names[:1] != ["task-id"]
                or any(names.count(name) != 1 or name not in filled for name in NOTICE_NEEDS)):
            return False
    return True


def prompt_id(payload):
    """The id Claude Code gives a prompt, when it is a short text."""
    value = payload.get("prompt_id")
    return value if isinstance(value, str) and 0 < len(value) <= 128 else None


def sent_before(state, payload):
    """False only for an id this conversation has not kept: a message the
    user types has an id of its own, while a notice carries the id of a
    prompt the host sent before (seen on Claude Code 2.1.357, for a command
    that ended in the turn that started it). The id is a hint, not proof.
    When the prompt or the turn record has no id, the shape alone decides."""
    incoming, known = prompt_id(payload), state.get("prompts")
    return incoming is None or not string_list(known) or not known or incoming in known


def keep_prompt_id(state, host, payload):
    """Keeps the id of a prompt of the user, never its text."""
    incoming = prompt_id(payload) if host == "claude" else None
    if incoming:
        known = state.get("prompts")
        known = [item for item in known if item != incoming] if string_list(known) else []
        state["prompts"] = (known + [incoming])[-PROMPT_IDS:]


def prompt_event(path, key, payload, event, host=None):
    """Decide a prompt under the lock. Return a token only if a new turn
    was accepted and its window can be tracked."""
    state = turn_state(key)
    turn = payload.get("turn_id") or ""
    if ((state.get("active") or state.get("paused")) and host_notice(host, payload.get("prompt"))
            and sent_before(state, payload)):
        # Not the user's input: it never pauses the turn and is never held
        # back. A pause the user has not answered yet stays.
        if state.get("paused"):
            print(json.dumps({"hookSpecificOutput": {"hookEventName": event, "additionalContext":
                  "A background command ended. The conversation is still paused for the user's "
                  "MERGE or REPLACE answer: start nothing new, and say so in one line."}}))
        return
    if state.get("active") or state.get("paused"):
        prompt = payload.get("prompt") or ""
        match = re.match(r"^\s*(MERGE|GỘP|REPLACE|NẠP CHỒNG)\s*:\s*(?=\S)", prompt, re.I)
        if not state.get("paused") or not match:
            state["paused"] = True
            if not host_notice(host, prompt):
                # Held back, yet a prompt the host sent: a later notice may
                # carry its id. A notice with an unknown id is not kept.
                keep_prompt_id(state, host, payload)
            write_turn(path, state)
            print(json.dumps({"decision": "block", "reason":
                  "Tạm dừng. Gửi lại yêu cầu mới với MERGE: để gộp hoặc REPLACE: để dừng phạm vi cũ "
                  "tại điểm an toàn và thay bằng phạm vi mới. Không lưu nội dung tin nhắn."}, ensure_ascii=False))
            return
        state["generation"] = secrets.token_hex(12)
        if match[1].upper() in ("REPLACE", "NẠP CHỒNG"):
            state["scope"] = state["generation"]
            note = ("REPLACE. Stop prior scope at a safe point. Preserve work and evidence. "
                    "Confirm the new packet scope and tier before any dispatch.")
        else:
            note = ("MERGE. Incorporate this addition into the current scope. Recheck tier, "
                    "affected evidence and any in-flight work before continuing.")
        print(json.dumps({"hookSpecificOutput": {"hookEventName": event,
                          "additionalContext": note + " Never repeat a running seat."}}))
    else:
        prompt = payload.get("prompt")
        if isinstance(prompt, str) and len(prompt) >= 4096:
            fingerprint = hashlib.sha256((key + prompt).encode()).hexdigest()
            recent = state.get("recent")
            if not string_list(recent):
                recent = []
            if fingerprint in recent:
                print(json.dumps({"hookSpecificOutput": {"hookEventName": event,
                    "additionalContext": "Duplicate large input. Compare scope and prior evidence before "
                                         "repeating work or dispatching a seat."}}))
            state["recent"] = (recent + [fingerprint])[-4:]
    token = secrets.token_hex(8)
    state.update(active=True, paused=False, turn=turn, owner=None, token=token)
    keep_prompt_id(state, host, payload)
    write_turn(path, state)
    return turn_token(state)


def record_owner(path, key, token, ticket):
    """Record the window (host process) that runs the turn TOKEN started.
    Never fails the prompt: without it the owner stays unknown."""
    try:
        owner = recorded_owner(process_table(ticket.expires))
        if not owner:
            return
        with ticket.lock():
            state = turn_state(key)
            if turn_token(state) == token and state.get("owner") is None:
                state["owner"] = owner
                write_json(path, state)
    except Exception:  # noqa: BLE001 - the decision is already made
        return


def codex_dispatch(task, seat):
    """A sandboxed Mac session cannot start another Seatbelt sandbox."""
    launcher = f".codex/codex-mode.sh @{seat} --task {task} --exec"
    if not os.environ.get("CODEX_THREAD_ID"):
        return launcher
    tool = f"dispatch_seat(task={task}, seat=@{seat})"
    if sys.platform == "darwin" and os.environ.get("CODEX_SANDBOX"):
        return (f"{tool} if available. Otherwise stop and ask the user to resume from the host terminal "
                f"with .codex/codex-mode.sh coordinate --task {task} --resume <thread-uuid>")
    return f"{tool} if available, else {launcher}"


def print_mode(record):
    if not record.get("declared"):
        return
    mode = record.get("mode", "standalone")
    print(f"mode: {mode}")
    if mode == "pending":
        print("Ask the user to choose standalone or orchestrator before continuing. "
              f"Record with scripts/agent-guard.sh tier mode <choice> --task {record['task_id']}")
    elif mode == "orchestrator":
        print("Coordinate one seat at a time in this conversation. For the current Codex seat use "
              f"{codex_dispatch(record['task_id'], '<seat>')}. "
              f"Summarize scripts/agent-guard.sh tier report --task {record['task_id']}. "
              "No native subagents. Stop on failure. Hand off independent Claude reviews.")


def read_runs(packet):
    runs = read_json(os.path.join(packet, "orchestration.json"), missing=[])
    if not isinstance(runs, list) or any(
            not isinstance(r, dict) or not re.fullmatch("[a-f0-9]{24}", str(r.get("id")))
            or r.get("seat") not in PHASES or type(r.get("pid")) is not int or r["pid"] <= 0
            or not all(k in r for k in ("coordinator", "generation", "revision", "model", "effort", "start_time"))
            or r.get("status") not in ("running", "complete", "blocked", "interrupted") for r in runs):
        raise TierError("invalid orchestration history")
    return runs


def ps_output(*args, expires=None):
    """Even a killed ps may not exit. Neither run() nor Popen.__exit__
    bounds that last wait, so own the pipe and the reap deadline here."""
    timeout = 1 if expires is None else min(1, (expires - turn_clock()) / 1e9 - 0.05)
    if timeout <= 0:
        return None
    try:
        proc = subprocess.Popen(["ps", *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True, errors="replace", env=dict(os.environ, LC_ALL="C"))
        try:
            output, _ = proc.communicate(timeout=timeout)
            return output if proc.returncode == 0 else None
        finally:
            proc.stdout.close()
            if proc.returncode is None:
                with contextlib.suppress(OSError):
                    proc.kill()
                with contextlib.suppress(OSError, subprocess.TimeoutExpired):
                    proc.wait(timeout=0.1)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def process_table(expires=None):
    """All processes as {pid: (ppid, age in seconds, command name, zombie)},
    from one bounded ps call. None when ps fails."""
    output = ps_output("-A", "-o", "pid=,ppid=,etime=,stat=,comm=", expires=expires)
    if not output:
        return None
    rows = {}
    for line in output.splitlines():
        parts = line.split(None, 4)
        match = len(parts) == 5 and re.fullmatch(r"(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+)", parts[2])
        if match and parts[0].isdigit() and parts[1].isdigit():
            days, hours, minutes, seconds = (int(part or 0) for part in match.groups())
            rows[int(parts[0])] = (int(parts[1]), ((days * 24 + hours) * 60 + minutes) * 60 + seconds,
                                   os.path.basename(parts[4].strip()).lstrip("-"), parts[3].startswith("Z"))
    return rows or None


WRAPPERS = ("sh", "bash", "zsh", "dash", "ksh", "mksh", "ash", "fish", "tcsh", "csh", "nu", "xonsh",
            "pwsh", "busybox", "env", "timeout", "nice", "nohup", "uv", "uvx")


def host_process(rows):
    """The host running this hook, as {"pid", "start"}: the nearest ancestor
    that is not a shell, Python or a launcher wrapper; None when ps cannot
    tell."""
    pid = os.getppid()
    for _ in range(16):
        if not rows or pid not in rows:
            return None
        parent, age, name, _ = rows[pid]
        if name not in WRAPPERS and not name.startswith("python"):
            return {"pid": pid, "start": round(time.time() - age)}
        pid = parent
    return None


def valid_owner(owner):
    """An owner record this kit wrote: a positive integer pid and a finite
    start time. Anything else is an unknown owner."""
    return (isinstance(owner, dict) and type(owner.get("pid")) is int and 0 < owner["pid"] <= 2**31 - 1
            and type(owner.get("start")) in (int, float) and 0 <= owner["start"] <= sys.float_info.max)


def process_alive(owner, rows):
    """True: that process still runs (same pid, start within 10 seconds).
    False: it ended (a zombie too), or its pid now belongs to a later process.
    None: unknown."""
    if not valid_owner(owner):
        return None
    try:
        os.kill(owner["pid"], 0)
    except ProcessLookupError:
        return False
    except OSError:
        pass
    if not rows or owner["pid"] not in rows:
        return None
    if rows[owner["pid"]][3]:
        return False
    return abs(time.time() - rows[owner["pid"]][1] - owner["start"]) <= 10


def turn_kept(state, event, rows):
    """Whether this event leaves the active turn open because another window
    of the same conversation may run it. A resume, Esc or exit keeps it
    unless its owner is known to be gone (or is this window): when in doubt
    the next prompt asks for MERGE or REPLACE. Stop ends it unless another
    live window is known to own it (Stop always ended a turn)."""
    try:
        me = host_process(rows)
        owner = state.get("owner")
        if valid_owner(owner) and me and owner["pid"] == me["pid"]:
            return False
        alive = process_alive(owner, rows)
    except Exception:  # noqa: BLE001 - a lookup never blocks a hook
        me, alive = None, None
    if event in ("SessionStart", "Interrupt", "SessionEnd"):
        return alive is not False
    return alive is True and me is not None


def recorded_owner(rows):
    try:
        return host_process(rows)
    except Exception:  # noqa: BLE001 - a lookup never blocks a prompt
        return None


def launcher_alive(run):
    """True: the launcher of a running record still runs (its pid exists and
    started no later than the record). False: it ended (a zombie too), or the
    pid was reused (that process started after the record). None: the age is
    unknown."""
    pid = run.get("pid")
    if type(pid) is not int or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except OSError:
        pass
    started = run.get("start_time")
    if not isinstance(started, (int, float)):
        return None
    output = ps_output("-o", "etime=,stat=", "-p", str(pid))
    if not output:
        return None
    out = output.split()
    match = out and re.fullmatch(r"(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+)", out[0])
    if not match:
        return None
    if len(out) > 1 and out[1].startswith("Z"):
        return False
    days, hours, minutes, seconds = (int(part or 0) for part in match.groups())
    # A minute of slack absorbs clock corrections between the two readings.
    return time.time() - (((days * 24 + hours) * 60 + minutes) * 60 + seconds) <= started + 60

def ensure_idle(runs):
    if any(r["status"] == "running" for r in runs):
        raise TierError("a seat is still running or interrupted. Inspect tier report before retrying")


def mode_packet(task):
    """The packet folder of a task, for the commands of a coordinated packet.
    Refuses a linked workflow path, a review file that is not a regular file,
    and a task that has no packet folder yet."""
    packet = local_path(".agents", "tasks", task)
    for name in ("state.json", "tier.json", "seats.json", "orchestration.json", "codex-exec"):
        local_path(".agents", "tasks", task, name)
    for name, *_ in (*REVIEWS.values(), *LEGACY_REVIEWS.values()):
        path = local_path(".agents", "tasks", task, name)
        if entry_kind(path) not in (None, "file"):
            raise TierError("expected a regular review file")
    if entry_kind(packet) != "dir":
        raise TierError("run tier set first")
    return packet


def op_mode(args):
    """Choose how an open medium or large packet with seats is run: standalone,
    or coordinated by the conversation that asks. A worker cannot choose, and
    a packet with a running worker is not switched."""
    packet = mode_packet(args.task)
    _, path, state_path = packet_paths(args.task)
    with packet_lock(packet):
        record = load_tier(path, args.task)
        state = read_json(state_path)
        if (not record or record["status"] != "open" or record["declared"] not in ("medium", "large")
                or not isinstance(state, dict) or state.get("status") not in ("open", "awaiting_user")
                or state.get("task_id") != args.task or entry_kind(SEATS_PATH) != "file"):
            raise TierError("modes require an open medium or large packet with seats")
        ensure_idle(read_runs(packet))
        if os.environ.get("CODEX_HARNESS_SESSION") == "1" or os.environ.get("AGENT_ORCH_PARENT"):
            raise TierError("a worker cannot select a mode")
        if args.choice == "orchestrator":
            key = coordinator()
            turn = turn_state(key)
            if turn.get("paused"):
                raise TierError("resolve the context choice first")
            if record.get("coordinator") not in (None, key):
                raise TierError("another conversation coordinates this packet. Switch to standalone before transferring")
            record.update(coordinator=key, scope_id=turn.get("scope", ""))
        else:
            record.pop("coordinator", None)
            record.pop("scope_id", None)
        record["mode"] = args.choice
        record["history"].append(history_entry("mode", record["declared"], args.by, answer=args.choice))
        write_json(path, record)
    print_mode(record)


# The launcher supplies the already resolved model. Check it against the live
# packet under the same lock as tier changes and roster edits. Do not hold
# that lock across Codex or pre-final, which need to read the packet.
PHASES = {"spec": "analysis", "gate": "technical_review", "build": "implementation",
          "verify": "verification", "audit": "cross_review"}


def resources():
    import runpy
    return runpy.run_path(os.path.join(os.path.dirname(__file__), "agent-resources.py"))


@contextlib.contextmanager
def ledger_for(task):
    try:
        with resources()["Ledger"](ROOT, task) as ledger:
            yield ledger
    except (ValueError, KeyError, TypeError, AttributeError) as exc:
        raise TierError(f"resource accounting: {exc}") from exc


def ledger_line(task):
    """The line of the resource ledger in a report. The ledger is read under
    the file lock of its own folder, which is not the packet's lock. On a
    file system that says that it has no file locks there, the line says
    that the figures are not available: no figure is given, least of all a
    zero, and no ledger is made or written. Everything else stays an error:
    a lock request that fails for another reason, a ledger that cannot be
    read and one that is damaged. The commands that write the ledger do not
    come through here and keep needing its lock."""
    try:
        with ledger_for(task) as ledger:
            return ledger.summary()
    except OSError as exc:
        if exc.errno not in NO_FILE_LOCKS:
            raise
        return (f"Budget {task}: not available. The resource ledger is read under the file lock of "
                f"{display(os.path.join(ROOT, '.agents', 'state'))}, and this file system has no file locks there "
                f"({exc.strerror}). Its figures are unknown, not zero; the rest of this report stands. Keep the "
                "project on a disk that has file locks to get them")


def op_resources(args):
    mode_packet(args.task)
    api = resources()
    with ledger_for(args.task) as ledger:
        if args.command == "budget":
            if args.share_with:
                mode_packet(args.share_with)
            limits = {k: getattr(args,k) for k in api["LIMITS"] if getattr(args,k) is not None}
            ledger.configure(args.reason, args.share_with, limits, args.ack_unknown)
        else:
            key = args.host + ":" + hashlib.sha256(args.request.encode()).hexdigest()
            row = api["usage"](args.host, args.input, args.cached, args.created, args.output)
            ledger.record(key, row)
        print(ledger.summary())


def codex_usage(stream):
    """Only completed-turn counters. Cached inputs are included in input_tokens."""
    totals = {}
    for line in stream:
        if b"turn.completed" not in line or len(line) > 65536:
            continue
        try:
            event = json.loads(line)
        except (ValueError, RecursionError):
            continue
        if not isinstance(event, dict) or event.get("type") != "turn.completed":
            continue
        usage = event.get("usage")
        if not isinstance(usage, dict) or any(type(usage.get(k)) is not int or usage[k] < 0
                for k in ("input_tokens", "output_tokens")):
            return {}
        cached = usage.get("cached_input_tokens", 0)
        if type(cached) is not int or not 0 <= cached <= usage["input_tokens"]:
            return {}
        totals["requests"] = totals.get("requests", 0) + 1
        for key in ("input_tokens", "output_tokens", "cached_input_tokens"):
            n = usage.get(key)
            if type(n) is int and n >= 0:
                totals[key] = totals.get(key, 0) + n
    return totals if "input_tokens" in totals and "output_tokens" in totals else {}


COMMAND_COVERAGE = (r"scope=(?:fast|full) passed_now=[0-9]+ reused=[0-9]+ "
                    r"failed=[0-9]+ errors=[0-9]+ skipped=[0-9]+")


def run_line(run):
    usage = run.get("usage")
    coverage = ""
    if run["seat"] == "build":
        recorded = str(run.get("coverage", ""))
        coverage = recorded + " " if re.fullmatch(COMMAND_COVERAGE, recorded) else "coverage=unknown "
    counters = ("usage=unknown" if not usage else
                f"input={usage['input_tokens']} output={usage['output_tokens']} cached={usage.get('cached_input_tokens','?')}")
    return (f"{run['id']} @{run['seat']} {run['status']} model={run['model']} effort={run['effort']} "
            f"exit={run.get('exit', '-')} duration={run.get('seconds', '-')}s "
            f"context={run.get('context', '-')} verification={run.get('verification', 'not_run')} "
            f"{coverage}review={run.get('review', '-')} {counters} "
            f"answer={run.get('answer') or '-'} report={run.get('report') or '-'}")


def op_report(args):
    """Print what is recorded for a coordinated packet: tier, mode, phase, each
    Codex run, the reported tokens, and how each review reads, with the reason
    when one does not count. It grants nothing."""
    packet = mode_packet(args.task)
    record = load_tier(os.path.join(packet, "tier.json"), args.task)
    if not record:
        raise TierError("missing packet tier")
    state_path = os.path.join(packet, "state.json")
    state = read_json(state_path)
    if not isinstance(state, dict):
        raise TierError(f"{display(state_path)} is not a JSON object")
    runs = read_runs(packet)
    print(f"{args.task} tier={record['declared']} mode={record.get('mode', 'standalone')} "
          f"phase={state.get('phase')} status={state.get('status')} Codex calls={len(runs)}")
    for run in runs:
        print(run_line(run))
    usages = [run["usage"] for run in runs if run.get("usage")]
    tokens = sum(u["input_tokens"] + u["output_tokens"] for u in usages)
    print(f"Codex reported_tokens={tokens if usages else 'unknown'} coverage={len(usages)}/{len(runs)}. "
          "Cached tokens are part of input. Coordinator usage is separate.")
    print(ledger_line(args.task))
    trail = state_trail(record, state, state_path)
    reviews = [seat_review(packet, seat, trail) for seat in REVIEWS]
    print("Recorded reviews (may predate a run): " + ", ".join(f"{r.seat} {r.state}" for r in reviews))
    for review in reviews:
        why = review_reason(review, args.task)
        if why:
            print(f"{review.source} ({review.state}): {why}")
    print("Summarize new runs, reused evidence and blockers separately. Exit 0 is not a review verdict.")


def reserve_turn(args, packet, record, state, runs):
    """Reserve one run of a seat for the coordinating conversation and return
    it. Checked first: mode and scope, that seat, host, phase and tier match
    the open packet, the packet's roster, a move that was cut off (finished
    here), the gate review for @build of a large packet, and that the seat
    has not already used its attempt for this revision round."""
    key = coordinator()
    turn = turn_state(key)
    if (record.get("mode") != "orchestrator" or record.get("coordinator") != key
            or turn.get("paused") or record.get("scope_id") != turn.get("scope", "")):
        raise TierError("manual handoff required. Check the coordinating session, scope and mode")
    seat = args.seat
    if not (record["status"] == "open" and record["declared"] in ("medium", "large")
            and (record["declared"] == "large" or seat in ("spec", "build", "verify"))
            and isinstance(state, dict) and state.get("task_id") == args.task
            and state.get("status") == "open" and state.get("owner") == "codex"
            and state.get("phase") == PHASES[seat] and state.get("seat", "@" + seat) == "@" + seat):
        raise TierError("seat, host, phase or tier does not match the open packet")
    roster = read_json(os.path.join(packet, "seats.json"))
    if not isinstance(roster, dict) or roster.get("task") != args.task or not isinstance(roster.get("seats"), dict):
        raise TierError("missing packet roster")
    occ = roster["seats"].get(seat)
    if not isinstance(occ, dict) or (occ.get("host"), occ.get("model"), occ.get("effort")) != (
            "codex", args.model, args.effort):
        raise TierError("the launch does not match the packet's Codex assignment")
    # A move that was cut off is finished before the seat starts, so that
    # the attempt the seat is about to write counts.
    try:
        finished = finish_move(args.task, record, state.get("phase"))
    except FolderReplaced:
        raise
    except TierError as exc:
        raise TierError(f"{exc}; the move into {state.get('phase')} is not finished until it can be read")
    if finished:
        warn(finished)
    if (record["declared"] == "large" and seat == "build"
            and build_gate(packet, state, state_trail(record, state, packet_paths(args.task)[2])) is not None):
        raise TierError("large builds need the latest consistent @gate approval")
    revision = state.get("revision_rounds", 0)
    if type(revision) is not int or revision < 0:
        raise TierError("invalid revision round")
    ensure_idle(runs)
    previous = next((r for r in reversed(runs) if r["seat"] == seat), None)
    if previous and (previous["revision"] >= revision or previous["status"] != "complete"):
        if not previous.get("retry_approved"):
            raise TierError("already attempted. Read tier report. A retry requires a user decision: "
                            f"scripts/agent-guard.sh tier retry --task {args.task} --run {previous['id']} "
                            "--reason TEXT (from the conversation that started that run)")
        previous.pop("retry_approved")
    run = dict(id=secrets.token_hex(12), seat=seat, status="running", pid=args.pid,
               revision=revision, started=now(), start_time=time.time(), model=args.model, effort=args.effort,
               generation=turn.get("generation", ""), coordinator=key)
    if "@" + seat in REVIEWS:
        # How many attempts each of the seat's two files holds now: the end
        # of the turn tells from them whether the turn added one. An older
        # file that cannot be read gets no count, and the end of the turn
        # then looks at the seat's own file only.
        with contextlib.suppress(TierError):
            run["prior_older"] = len(older_attempts(packet, "@" + seat))
        run["prior_attempts"] = len(attempt_sections(os.path.join(packet, REVIEWS["@" + seat][0])) or [])
    with ledger_for(args.task) as ledger:
        ledger.charge("dispatches", retry=bool(previous and (
            previous["revision"] >= revision or previous["status"] != "complete")))
    runs.append(run)
    return run


def op_turn(args):
    """The commands around one coordinated seat run: start it, end it with its
    result and hand-off, mark it interrupted, or record the user's one retry.
    Each runs under the packet's lock."""
    packet = mode_packet(args.task)
    _, path, state_path = packet_paths(args.task)
    with packet_lock(packet):
        record = load_tier(path, args.task)
        runs = read_runs(packet)
        if args.command == "turn-interrupt":
            # A disconnect can arrive before the launcher receives its receipt.
            # Only finalize the active reservation for this host and launcher.
            key = coordinator()
            run = next((r for r in reversed(runs) if r["status"] == "running"
                        and r["coordinator"] == key and r["pid"] == args.pid), None)
            if run is None:
                return
            run.update(status="interrupted", exit=130, finished=now(), verification="not_run",
                       seconds=round(max(0, time.time() - run["start_time"]), 2))
            write_json(os.path.join(packet, "orchestration.json"), runs)
            with ledger_for(args.task) as ledger:
                ledger.add(seconds=run["seconds"], unknown=1)
            return
        if args.command == "turn-start":
            if not record:
                raise TierError("no declared tier")
            run = reserve_turn(args, packet, record, read_json(state_path), runs)
            output = f"{run['id']} {run['coordinator']} {run['generation']}"
        else:
            run = next((r for r in reversed(runs) if r["id"] == args.run), None)
            if not run or not record or run["coordinator"] != coordinator():
                raise TierError("unknown run or mismatched coordinator")
            if args.command == "retry":
                if record["status"] != "open" or record.get("coordinator") != run["coordinator"]:
                    raise TierError("inactive coordinator")
                if (turn_state(run["coordinator"]).get("paused")
                        or next(r for r in reversed(runs) if r["seat"] == run["seat"]) is not run):
                    raise TierError("resolve the context decision and use the latest run of this seat")
                if run["status"] == "running":
                    # Retry only once the launcher has surely ended.
                    if launcher_alive(run) is not False:
                        raise TierError("the launcher is still running")
                    run["status"] = "interrupted"
                ensure_idle(runs)
                run["retry_approved"] = True
                record["history"].append(history_entry("retry", record["declared"], "user",
                                                       answer=run["id"], reason=args.reason))
                write_json(path, record)
                output = "One retry recorded for @" + run["seat"]
            else:
                if run["status"] != "running" or run["pid"] != args.pid:
                    raise TierError("run already ended or launcher changed")
                answer = local_path(".agents", "tasks", args.task, "codex-exec", run["id"] + ".md")
                try:
                    present = entry_kind(answer) == "file" and entry_size(answer) > 0
                except TierError:
                    present = False  # an answer that cannot be looked up is no answer: the run ends blocked
                turn = turn_state(run["coordinator"])
                run["context"] = ("paused" if turn.get("paused") else
                                  "changed" if run["generation"] != turn.get("generation", "") else "unchanged")
                ok = (args.exit == 0 and present and run["context"] == "unchanged"
                      and (run["seat"] != "build" or args.verification == "pass"))
                tag = "@" + run["seat"]
                if tag in REVIEWS:
                    try:
                        # The attempt this turn added must hold the verdict, and must count.
                        run["review"] = turn_review(packet, tag, run, record_trail(record, state_path))
                    except TierError:
                        run["review"] = "unreadable"
                    ok = ok and run["review"] in ("passed", "negative")
                run.update(status="complete" if ok else "blocked", exit=args.exit, finished=now(),
                           usage=codex_usage(sys.stdin.buffer),
                           seconds=round(max(0, time.time() - run["start_time"]), 2),
                           answer=display(answer) if present else None, verification=args.verification,
                           report=display(args.report) if args.report else None)
                # Display only. The validated hook verdict above governs completion.
                if run["seat"] == "build" and args.report:
                    evidence = re.fullmatch(f"status={args.verification} ({COMMAND_COVERAGE})", args.evidence)
                    if evidence:
                        run["coverage"] = evidence[1]
                with ledger_for(args.task) as ledger:
                    ledger.add(seconds=run["seconds"])
                    usage = run["usage"]
                    if usage:
                        row = resources()["usage"]("codex", usage["input_tokens"],
                             usage.get("cached_input_tokens", 0), 0, usage["output_tokens"], usage["requests"])
                        ledger.record("worker:" + run["id"], row)
                    else:
                        ledger.add(unknown=1)
                    output = run_line(run) + "\n" + ledger.summary()
        write_json(os.path.join(packet, "orchestration.json"), runs)
        asked = run.get("handoff") if args.command == "turn-end" else None
        if isinstance(asked, dict):
            # The seat asked for its handoff while it ran. It takes effect
            # here, under the same lock, and only after a complete turn.
            wanted = [asked.get(name) for name in ("to", "reason", "action", "by", "host")]
            if run["status"] != "complete":
                output += (f"\nHandoff not applied: @{run['seat']} asked for {asked.get('from')} -> "
                           f"{asked.get('to')}, and its turn ended {run['status']}.")
            elif not all(item is None or isinstance(item, str) for item in wanted):
                output += "\nHandoff not applied: the request kept with the run is damaged. Run tier advance."
            else:
                try:
                    _, _, _, lines, notes = advance_packet(args.task, *wanted[:4], runs, host=wanted[4],
                                                           own=True)
                    output += "\n" + "\n".join(lines)
                    for note in notes:
                        warn(note)
                except TierError as exc:
                    output += f"\nHandoff not applied: {exc}"
    print(output)
    if args.command == "turn-end" and run["status"] != "complete":
        raise TierError("seat blocked. Inspect its evidence and ask before retrying")


def op_set(args):
    """Declare or change a task's tier. The first set starts the task: it makes
    the tier record and, when the packet has none, its state file."""
    task, tier = args.task, args.tier
    branch, head = repo_state()
    base = check_base(args.base, branch) if args.base is not None else None
    packet, tier_path, state_path = packet_paths(task)
    os.makedirs(packet, exist_ok=True)
    with packet_lock(packet):
        record = load_tier(tier_path, task)
        if record is not None and record["status"] == "closed":
            raise TierError(f"task {task} is closed; use a new task id for new work")
        # Read before anything is written: a state file that is there and
        # cannot be read, or is no JSON object, refuses the set. It is never
        # written anew, and the record is not changed beside it.
        state = read_json(state_path, missing=None)
        if state is not None and not isinstance(state, dict):
            raise TierError(f"{display(state_path)} is not a JSON object; fix it, then set the tier again")
        if record is None:
            record = new_record(task, branch, head)
        first = record["declared"] is None
        if first:
            # The first set starts the task, also when a suggestion made the
            # record: branch, base and start commit are the ones of now.
            record.update(branch=branch, base_ref=base, start_commit=head)
        base_changed, overrode, notes = False, [], []
        if not first and base is not None and base != record["base_ref"]:
            # A branch that does not start from the default branch gets its
            # base later. It changes what is measured, so while a review is
            # negative it warns, like a lowering.
            negative = negative_reviews(packet)
            if negative:
                notes.append(f"changing the --base although the latest {joined_seats(negative)} "
                             f"{'review is' if len(negative) == 1 else 'reviews are'} negative")
            record["base_ref"], base_changed = base, True
        moved = stay_reason = None
        if not first and branch != record.get("branch"):
            default_full, _, default_name = default_branch()
            can_move, stay_reason = follows_branch(record, branch, head, default_full, default_name)
            if can_move:
                moved, record["branch"] = record["branch"], branch
        repair = moved is not None and record["start_commit"] == EMPTY_TREE and record["declared"] == tier
        # Lowering (spec rule 1): below the higher of the declared tier and
        # the current suggestion, also on the first set and as a checkpoint
        # keep (a packet can be reviewed before it, or the scope can grow).
        known = [name for name in (record["declared"], record["suggested"]) if name in TIERS]
        ceiling = max(known, key=TIERS.index) if known else None
        action = None
        if repair:
            if args.reason is not None and ceiling is not None and TIERS.index(tier) < TIERS.index(ceiling):
                action = "updating the reason during a branch repair"
        elif ceiling is not None and TIERS.index(tier) < TIERS.index(ceiling):
            if record["declared"] in TIERS and TIERS.index(tier) < TIERS.index(record["declared"]):
                action = "lowering the tier"
            else:
                action = f"setting the tier below the suggested {ceiling}"
        if action:
            overrode, note = review_override(packet, action, args.reason)
            notes += [note] if note else []
        if not repair and args.reason is None and needs_reason(record, tier):
            raise TierError(f"{tier} is below the suggested {record['suggested']}; this needs --reason TEXT")
        found = None
        # A same-tier repair only moves the task and records the set. Leave
        # coding start to the next measurement and keep the original packet.
        if not repair and stay_reason is None:
            try:
                # Measured as declared: on the first set, from the new base.
                found = collect(dict(record, declared=record["declared"] or tier), branch, head)
            except TierError as exc:
                warn(f"{exc}; the change is not measured")
        if found and found["status"] == "open" and has_code(found) and record["coding_started_tier"] is None:
            record["coding_started_tier"] = record["declared"] or tier
            record["coding_started_at"] = now()
        if args.reason is not None:
            record["reason"] = args.reason
        elif tier != record["declared"]:
            record["reason"] = None
        if record["declared"] != tier:
            if record.get("mode") == "orchestrator":
                ensure_idle(read_runs(mode_packet(task)))
            record.pop("coordinator", None)
            record.pop("scope_id", None)
            record["mode"] = ("pending" if tier != "small"
                              and entry_kind(os.path.join(ROOT, "scripts", "agent-seats.sh")) == "file" else "standalone")
        record["declared"] = tier
        event = "checkpoint" if args.answer is not None else "set"
        entry = history_entry(event, tier, args.by, args.recorded_by, args.answer, args.reason,
                              base if first or base_changed else None, overrode)
        if repair:
            entry["moved_from"] = moved
        record["history"].append(entry)
        # The first state is worked out before anything is written: a roster
        # that cannot be read stops the set here, with no record made.
        fresh = minimal_state(task, tier, record["start_commit"]) if state is None and not repair else None
        if fresh is not None:
            # The new state starts at analysis. A last move that was cut off
            # would then read as one that never took place, and a review it
            # made due would count again. The record keeps that the move may
            # have taken place, as tier advance does before it writes a new
            # state.
            doubted = state_trail(record, None, state_path).doubted
            if doubted is not None and doubted.get("reached") is not True:
                doubted["reached"] = True
                notes.append(f"the move the history recorded at {doubted.get('at')} may have taken place (state.json "
                             "was missing); it is kept as one that did, so the reviews it made due stay due")
        write_json(tier_path, record)
        if not repair:
            state_for_set(state_path, task, tier, record["start_commit"], state, fresh)
        write_text(ACTIVE_PATH, task + "\n")
    for note in notes:  # only once the set is written
        warn(note)
    print(f"Tier set: {tier} (task {task})")
    if base_changed:
        print(f"The base is now {shown(short_ref(base))}.")
    if moved is not None:
        print(f"The task moved to branch {shown(branch)} (it was started on {shown(moved)}).")
    elif stay_reason:
        print(f"Task remains on {branch_name(record.get('branch'))}. {stay_reason}")
        print("The tier remains stale on this branch.")
    count = len(found["files"]) if first and found else 0
    hint = (" If this branch starts from another branch, run tier set again with --base <that branch>."
            if count and needs_base_hint(record, branch) else "")
    if count == 1:
        print("1 file is already changed; it counts toward this task. "
              "Commit or stash it on another branch first if it belongs to other work." + hint)
    elif count:
        print(f"{count} files are already changed; they count toward this task. "
              "Commit or stash them on another branch first if they belong to other work." + hint)
    if not repair:
        line = seats_line("tier-line", "--task", task, "--tier", tier, "--by", args.by)
        if line:
            print(line)
    if tier != "small":
        print_mode(record)


def one_line(text):
    return " ".join(text.split())


def tier_outcome(record, result, needed):
    """(over, missing) for the PR line, as pre-final judges them: the measure
    above the allowed tier (the declared one, or the suggestion a reason
    covers), and the reviews a raise after coding still needs. A stale
    result has neither. needed: the seats whose review the declared tier
    needs and that are not passed, as the command read them once."""
    declared = record["declared"]
    if declared not in TIERS or result["status"] != "open":
        return False, []
    covers = reason_covers(record)
    allowed = covers if covers and record.get("reason") and TIERS.index(declared) < TIERS.index(covers) else declared
    started = record.get("coding_started_tier")
    raised = started in TIERS and TIERS.index(declared) > TIERS.index(started)
    return TIERS.index(result["tier"]) > TIERS.index(allowed), list(needed) if raised else []


def override_note(record, packet):
    """The note for a last set that went past a negative review (spec rule
    1), or None. It names the reviews that are still negative now: once the
    latest attempt of each is no longer negative the note is gone, and the
    history keeps what the set went past. lowered: below the tier declared
    before; kept: the same tier, below the suggestion; set: any other set
    below the suggestion (a first set, a raise that stays below it)."""
    last = last_set_index(record)
    if last < 0:
        return None
    entry, still = record["history"][last], []
    for seat in entry.get("overrode") or []:
        if seat not in REVIEWS:
            continue
        try:
            negative = read_review(packet, seat).state == "negative"
        except TierError:
            negative = True  # a review file that cannot be read does not clear the note
        if negative:
            still.append(seat)
    if not still:
        return None
    tier = entry.get("tier")
    previous = last_set_index(record, before=last)
    before = record["history"][previous].get("tier") if previous >= 0 else None
    if before in TIERS and tier in TIERS and TIERS.index(tier) < TIERS.index(before):
        action = "lowered"
    else:
        action = "kept below the suggestion" if before == tier else "set below the suggestion"
    return f"{action} despite a negative {joined_seats(still)} review"


def op_show(args):
    """Show a task's tier record beside what the working tree measures;
    with --pr-line, as one line for a pull request. The first run after code
    changed notes the coding start in the record, under the packet's lock or
    not at all."""
    task = args.task
    if task is None:
        task = read_active()
        if task is None:
            raise TierError("no active task; use --task <id>")
        if not TASK_ID.fullmatch(task) or task.lower() in RESERVED_IDS:
            raise TierError(f".agents/tasks/ACTIVE does not hold a task id (got: {shown(task)}); use --task <id>")
    _, tier_path, _ = packet_paths(task)
    record = load_tier(tier_path, task)
    if record is None:
        raise TierError(f"task {task} has no tier record; run tier set first")
    found = result = None
    try:
        found = collect(record, *repo_state())
        note_coding_start(record, found, "show")
        result, problem = judge(found, load_rules(args.policy, args.tech_stack)), None
    except TierError as exc:
        problem = str(exc)
    declared, suggested, reason = record["declared"], record["suggested"], record.get("reason")
    note = override_note(record, packet_paths(task)[0])
    if args.pr_line:
        line = f"Tier: {declared or 'not set'}"
        covers = reason_covers(record) if reason else None

        def below(name):
            return name in TIERS and (declared is None or TIERS.index(declared) < TIERS.index(name))

        if below(suggested) or below(covers):
            covered = f"; the reason covers {covers}" if covers and covers != suggested else ""
            line += f" (suggested {suggested}{covered}" + (f": {one_line(reason)}" if reason else "") + ")"
        if result:
            notes = [word for word, on in (("stale", result["status"] == "stale"), ("partial", result["partial"])) if on]
            line += f" · {measured_size(result)}" + (f" ({', '.join(notes)})" if notes else "")
        else:
            line += f" · measured: n/a ({problem})"
        # One read of the reviews the tier needs serves both parts of the line.
        packet, _, state_path = packet_paths(task)
        needed = missing_reviews(packet, declared, record_trail(record, state_path)) if declared in TIERS else []
        if result:
            over, missing = tier_outcome(record, result, needed)
            if over:
                line += f" · measured {result['tier']}, above the tier"
            if missing:
                line += f" · {joined_seats(missing)} review{'s' if len(missing) > 1 else ''} still needed"
        else:
            missing = []
        if record["status"] == "open" and declared in TIERS:
            pending = [name for name in needed if name not in missing]
            if pending:
                line += f" · {joined_seats(pending)} review{'s' if len(pending) > 1 else ''} not passed yet"
        else:
            closing = next((entry for entry in reversed(record["history"]) if entry.get("event") == "close"), {})
            past = [name for name in closing.get("overrode") or [] if name in REVIEWS]
            if past:
                line += f" · closed without {joined_seats(past)} review{'s' if len(past) > 1 else ''}"
        if note:
            line += f" · {note}"
        print(line)
        return
    count = len(record["history"])
    print(f"task: {task}")
    print(f"declared: {declared or 'none'}")
    print_mode(record)
    print(f"suggested: {suggested or 'none'}")
    print(f"reason: {shown(reason) if reason else 'none'}")
    if note:
        print(f"note: {note}")
    stale = found is not None and found["status"] == "stale"
    print(f"status: stale ({found['stale_reason']})" if stale else f"status: {record['status']}")
    print(f"history: {count} {'entry' if count == 1 else 'entries'}")
    if result is None:
        print(f"measured: n/a ({problem})")
        return
    label = f"measured (partial: {result['partial_reason']})" if result["partial"] else "measured"
    print(f"{label}: {result['tier']} ({measured_size(result)})")
    for item in result["reasons"]:
        print(f"- {item}")
    base = result["base"]
    since = plural(base["commits_since"], "commit") + " since"
    if base["sha"] == EMPTY_TREE:
        print(f"base: empty tree ({since})")
    else:
        subject = f' "{shown(base["subject"])}"' if base["subject"] else ""
        print(f"base: {base['sha'][:7]}{subject} ({since})")


def measured_size(result):
    return f"{plural(result['counted_files'], 'file')}, {plural(result['counted_lines'], 'line')}"


DOC_SUFFIXES = (".md", ".mdx")


def has_code(found):
    """True when the change has a file that is not *.md or *.mdx (every path
    of the file counts, a moved one included): a change of docs alone does
    not start coding."""
    return any(not path.lower().endswith(DOC_SUFFIXES) for item in found["files"] for path in item_paths(item))


def note_coding_start(record, found, command):
    """The first time an open task has a change that is not docs only (see
    has_code), records the declared tier as coding_started_tier, with the
    time. Never changed later. A command that owes this note and cannot
    write it says so in the line of not_recorded (command: its name there)
    and goes on with its result: when it does not get the packet's lock,
    and when the packet is read-only. Nothing is said when no note is owed.
    Nothing notes the start later on its own; a later measure or show that
    can write records the tier declared then, with the time of that run.
    Returns the coding_started_tier now on record."""
    if record["coding_started_tier"] is not None or found["status"] != "open" or not has_code(found):
        return record["coding_started_tier"]
    task = record["task_id"]
    packet, tier_path, _ = packet_paths(task)
    try:
        with note_lock(packet) as unheld:
            if unheld:
                not_recorded(command, unheld, f"the coding start of task {task}")
                return None
            record = load_tier(tier_path, task)
            if (record is None or record["status"] != "open" or record["declared"] is None
                    or record["coding_started_tier"] is not None):
                return None if record is None else record["coding_started_tier"]
            record["coding_started_tier"] = record["declared"]
            record["coding_started_at"] = now()
            write_json(tier_path, record)
            return record["coding_started_tier"]
    except FolderReplaced as exc:
        not_recorded(command, exc, f"the coding start of task {task}")
    except OSError as exc:
        if exc.errno not in READ_ONLY:
            raise
        not_recorded(command, "packet is read-only", f"the coding start of task {task}")
    return None


def close_refusal(reviews, tier, task):
    """The refusal of a close before the tier's reviews pass: every seat that
    is not passed, in the order of the path, with its state; why the first
    one is not passed, when its state needs a sentence; and the phase of the
    first one, since a pass that starts there renews the later reviews too."""
    many, first = len(reviews) > 1, reviews[0]
    why = review_reason(first, task)
    return (f"{joined_seats([review.seat for review in reviews])} review{'s have' if many else ' has'} no passing "
            f"latest attempt ({tier} tier): " + ", ".join(f"{review.seat} {review.state}" for review in reviews)
            + (f". {first.source}: {why}" if why else ".")
            + f" Run {'them' if many else 'it'} first, {'starting ' if many else ''}in {REVIEW_PHASE[first.seat]}, "
            "or close anyway with --reason TEXT (the user's words)")


def op_close(args):
    """Close a task. A medium or large packet closes on the reviews its tier
    asks for, or on the user's reason, which the history keeps."""
    task = args.task
    packet, tier_path, state_path = packet_paths(task)
    if entry_kind(packet) != "dir":
        raise TierError(f"task {task} has no tier record; nothing to close")
    with packet_lock(packet):
        record = load_tier(tier_path, task)
        if record and record.get("mode") == "orchestrator":
            ensure_idle(read_runs(mode_packet(task)))
        if record is None:
            # An older packet: a state.json and no tier record. Closing it
            # closes that state; no tier record is made up for it.
            try:
                state = read_json(state_path, missing=None)
            except TierError as exc:
                raise TierError(f"{exc}; fix it, then close again")
            if not isinstance(state, dict) or not isinstance(state.get("status"), str):
                raise TierError(f"task {task} has no tier record; nothing to close")
            if state["status"] == "closed":
                print(f"Packet already closed (task {task})")
                return
            state.update({"phase": "closed", "status": "closed", "closed_by": "user", "updated_at": now()})
            if "seat" in state:
                state["seat"] = "@owner"
            write_json(state_path, state)
            if read_active() == task:
                with contextlib.suppress(FileNotFoundError):
                    os.remove(ACTIVE_PATH)
            print(f"Packet closed: no tier record (task {task})")
            return
        if record["status"] == "closed":
            print(f"Tier already closed (task {task})")
            return
        try:
            state = read_json(state_path, missing=None)
        except TierError as exc:
            raise TierError(f"{exc}; fix it, then close again")
        absent = state is None
        if absent:
            state = minimal_state(task, record["declared"] or "large", record["start_commit"], closing=True)
        if not isinstance(state, dict):
            raise TierError(f"{display(state_path)} is not a JSON object; fix it, then close again")
        # A move that was cut off is finished before the close decides. When
        # a review file cannot be read the move stays unfinished and its
        # review does not count. A state that is missing names no phase.
        phase = None if absent else state.get("phase")
        left = None
        try:
            finished = finish_move(task, record, phase)
            if finished:
                warn(finished)
        except FolderReplaced:
            raise
        except TierError as exc:
            left = Trail(record["history"], phase).unfinished
            warn(f"{exc}; the move into {left.get('to')} is not finished, so its review does not count")
        # A close before the tier's reviews pass is the user's call: it needs
        # their words, and the record keeps the seats it went past.
        trail = state_trail(record, None if absent else state, state_path)
        waiting_for = open_reviews(packet, record["declared"], trail) if record["declared"] in TIERS else []
        pending = [review.seat for review in waiting_for]
        if pending and args.reason is None:
            raise TierError(close_refusal(waiting_for, record["declared"], task))
        if left is None:
            left = trail.doubted  # a move that may have taken place: the state is missing or names no phase
        if left is not None and left.get("reached") is not True:
            # The close takes the packet out of the phase of a move that is
            # still unfinished, or of one that may have taken place, and
            # state.json will no longer show that the packet was there. The
            # record keeps it, and gets it before state.json changes: the
            # move stays one that took place, and its review one that does
            # not count, for a second try of this close and for every report
            # after it.
            left["reached"] = True
            write_json(tier_path, record)
        at = now()
        # The state contract: closed goes with phase closed and closed_by user;
        # a seat tag, when present, follows the phase (closed -> @owner).
        state.update({"phase": "closed", "status": "closed", "closed_by": "user", "updated_at": at})
        if "seat" in state:
            state["seat"] = "@owner"
        record.update({"status": "closed", "closed_at": at, "closed_by": "user"})
        record["history"].append(history_entry("close", record["declared"], "user", reason=args.reason,
                                               overrode=pending))
        # state.json first: if a write fails, the tier stays open and close can run again.
        write_json(state_path, state)
        write_json(tier_path, record)
        if read_active() == task:
            with contextlib.suppress(FileNotFoundError):
                os.remove(ACTIVE_PATH)
    if pending:
        warn(f"closed without a passing {joined_seats(pending)} review (reason: {one_line(args.reason)})")
    print(f"Tier closed: {record['declared'] or 'not set'} (task {task})")
    line = seats_line("close-line", "--task", task)
    if line:
        print(line)


# ---- tier advance: the packet's phase ----
# The path of each tier, and the moves each seat may make (the Exits lists of
# docs/agent-configs/agent-mode-contracts.md). A forward move is the next
# phase of the path; resolution is always the user's.
PATHS = {
    "small": ("analysis", "implementation", "resolution"),
    "medium": ("analysis", "implementation", "verification", "resolution"),
    "large": ("analysis", "technical_review", "implementation", "verification", "cross_review", "resolution"),
}
EXITS = {
    "analysis": ("technical_review", "implementation", "resolution"),
    "technical_review": ("analysis", "implementation", "resolution"),
    "implementation": ("verification", "technical_review", "analysis", "resolution"),
    "verification": ("implementation", "cross_review", "resolution"),
    "cross_review": ("implementation", "resolution"),
}
PHASE_SEAT = {phase: name for name, phase in PHASES.items()}
# The review a forward move leaves behind.
PHASE_REVIEW = {"technical_review": "@gate", "verification": "@verify", "cross_review": "@audit"}
MAX_ROUNDS = 2
PHASE_ACTIONS = {
    "analysis": "@spec: close the spec gap, then tier advance",
    "technical_review": "@gate: check the spec, write the plan and gate-review.md",
    "implementation": "@build: implement, then run pre-final",
    "verification": "@verify: review the diff and the build evidence in verify-review.md",
    "cross_review": "@audit: independent cross-review in audit-review.md",
    "resolution": "the user decides: close, another bounded pass or an earlier phase",
}


def allowed_moves(phase, path):
    """Where a packet may go from phase: back along its seat's Exits, on to
    the next phase of the path, or to resolution."""
    if phase == "resolution":
        return list(path[:-1])
    here = path.index(phase)
    return [target for target in EXITS[phase]
            if target in path and (path.index(target) <= here + 1 or target == "resolution")]


def next_line(task, target, mode):
    """Who has the packet now, and how that seat starts. A packet that still
    waits for its mode says that first: no seat starts before the choice."""
    if target == "resolution":
        return (f"Next: the user decides. Close: scripts/agent-guard.sh tier close --task {task}. "
                f"Another pass or an earlier phase: tier advance --task {task} --to <phase> --reason TEXT")
    name = PHASE_SEAT[target]
    host = seat_host(task, name)
    if host == "codex":
        how = ": " + (codex_dispatch(task, name) if mode == "orchestrator"
                      else f".codex/codex-mode.sh @{name} --task {task}")
    elif host == "claude":
        how = f": /{name} {task}"
    else:
        how = ""
    seat = f"@{name}" + (f" on {host}" if host else "") + how
    if mode == "pending":
        return ("Next: ask the user for standalone or orchestrator and record it: "
                f"scripts/agent-guard.sh tier mode <choice> --task {task}. Then {seat}")
    return "Next: " + seat


def roster_gap(task, seat):
    """The packet roster, when it exists and names no host for the seat."""
    path = os.path.join(TASKS_DIR, task, "seats.json")
    if entry_kind(path, follow=False) is None:
        return None
    try:
        host = read_json(path)["seats"][seat]["host"]
    except (TierError, KeyError, TypeError):
        return path
    return None if isinstance(host, str) and host else path


def recorded_rounds(moves):
    """Returns to implementation among the given moves since the user last
    decided that the packet leaves resolution: a move out of resolution that
    carries their reason. Each such move gives the rounds again once, however
    often the request for it was repeated or finished after it was cut off:
    it is one entry of the history. moves: the moves that took place, as
    every reader of the history sees them (see Trail). A move state.json
    never got is not among them; one that was cut off and is kept as one
    that took place is."""
    count = 0
    for entry in moves:
        reason = entry.get("reason")
        if entry.get("from") == "resolution" and isinstance(reason, str) and reason.strip():
            count = 0
        elif entry.get("to") == "implementation" and entry.get("from") in ("verification", "cross_review"):
            count += 1
    return count


def started_seat():
    """True inside a seat that a coordinator's launcher started."""
    return bool(os.environ.get("AGENT_ORCH_PARENT") or os.environ.get("AGENT_ORCH_RUN"))


def own_turn(run, task):
    """True for the seat the launcher started for this run: it holds the id
    of the run and its task, next to the coordinator's key and the generation
    the run began with. The key and the generation alone are the same for
    every seat one conversation starts, also for a run that has ended."""
    env = os.environ
    return (env.get("AGENT_ORCH_RUN") == run["id"] and env.get("AGENT_ORCH_TASK") == task
            and env.get("AGENT_ORCH_PARENT") == run["coordinator"]
            and env.get("AGENT_ORCH_GENERATION", "") == run["generation"])


def advance_packet(task, to, reason, action, by, runs, *, dry=False, host=None, own=False):
    """Checks one move under the packet lock and, unless dry, writes what
    follows from it: phase, seat, owner, status, revision_rounds,
    requested_action. Returns (the phase state.json held, the target, who
    moved it, the lines to print, the notes to warn about). Unless dry, a
    move that was cut off after state.json got its phase is finished first.
    own: the request comes from inside a seat's own coordinated turn, where
    a reason opens no review toward another seat's phase."""
    packet, tier_path, state_path = packet_paths(task)
    notes, counted = [], False
    record = load_tier(tier_path, task)
    if record is None or record["declared"] not in TIERS:
        raise TierError(f"task {task} has no declared tier; run tier set first")
    if record["status"] == "closed":
        raise TierError(f"task {task} is closed; use a new task id for new work")
    tier = record["declared"]
    # One read says whether a state is there and what it holds. A missing one
    # is remembered as missing: this command writes the first state only
    # while none is there.
    try:
        state = read_json(state_path, missing=None)
    except TierError as exc:
        raise TierError(f"{exc}; fix it, then advance again")
    absent = state is None
    if absent:
        state = minimal_state(task, tier, record["start_commit"])
    elif not isinstance(state, dict):
        raise TierError(f"{display(state_path)} is not a JSON object; restore it, or delete it so that "
                        "the next advance writes a new one at analysis")
    if state.get("task_id") not in (None, task):
        raise TierError(f"{display(state_path)} belongs to task {shown(str(state.get('task_id')))}, "
                        f"not {task}; fix task_id, then advance again")
    found, target, path = state.get("phase"), to, PATHS[tier]
    # A phase that is not a word is off every path: only a repair moves it.
    phase = found if isinstance(found, str) else None
    if phase == "closed" or state.get("status") == "closed":
        raise TierError(f"task {task} is closed in state.json; use a new task id for new work")
    was = phase
    history = record["history"]
    finished = None
    if not dry:
        # Before it decides anything: a move that was cut off after
        # state.json got its phase is finished, and says so at once.
        try:
            finished = finish_move(task, record, None if absent else phase)
        except FolderReplaced:
            raise
        except TierError as exc:
            raise TierError(f"{exc}; the move into {phase} is not finished until it can be read")
        if finished:
            warn(finished)
    # A state that is missing names no phase: the one this command is about
    # to write says nothing about a move that was cut off before.
    trail = state_trail(record, None if absent else state, state_path)
    here = path.index(phase) if phase in path else None
    route = " -> ".join(path)
    if target is None:
        if here is None:
            raise TierError(f"phase {shown(str(found))} is not on the {tier} path ({route}); "
                            "repair it with --to <phase> --reason TEXT")
        if phase == "resolution":
            raise TierError(f"nothing follows resolution: the user decides. Close with tier close --task {task}, "
                            "or go back with --to <phase> --reason TEXT")
        target = path[here + 1]
    if target == phase:
        if finished:
            return found, target, by, [f"Phase: {phase} (task {task}); the move into it is finished"], notes
        raise TierError(f"task {task} is already in {phase}")
    if target not in path:
        raise TierError(f"{target} is not on the {tier} path ({route})")
    if here is None:
        kind = "repair"
    elif phase == "resolution":
        kind = "decision"
    elif target not in allowed_moves(phase, path):
        raise TierError(f"{phase} -> {target} is not a move the seat contracts allow at {tier}; "
                        f"from {phase}: {', '.join(allowed_moves(phase, path))}")
    elif path.index(target) == here + 1:
        kind = "forward"
    else:
        kind = "escalation" if target == "resolution" else "return"
    if reason is None and kind in ("repair", "decision", "escalation"):
        raise TierError({
            "repair": f"phase {shown(str(found))} is not on the {tier} path; a repair needs --reason TEXT",
            "decision": "leaving resolution is the user's decision; give their words with --reason TEXT",
            "escalation": f"{phase} -> resolution leaves the {tier} path early; say why with --reason TEXT",
        }[kind])
    if target != "resolution":
        gap = roster_gap(task, PHASE_SEAT[target])
        if gap:
            raise TierError(f"{display(gap)} names no host for @{PHASE_SEAT[target]}; repair it with "
                            f"scripts/agent-seats.sh use project --task {task} --reason TEXT, then advance again")
    # The history is written before state.json, with "applied": false until
    # the move is complete. The last move that still carries the mark either
    # reached state.json (an unfinished move: finished above, or left to the
    # next command that may write), or is kept as one that took place while
    # the packet is in another phase (never finished, see Trail), or is
    # finished below by the same request, or stays as a move that never took
    # place. Entries without the mark are moves that happened.
    last = next((entry for entry in reversed(history) if entry.get("event") == "advance"), None)
    stalled = None
    if (last is not None and last.get("applied") is False and all(last is not move for move in trail.moves)
            and last.get("from") == was):
        stalled = last
    # A move in doubt is kept below as one that took place, so it counts
    # here already: as a revision round, and for the review it made due.
    made = trail.moves + ([trail.doubted] if trail.doubted is not None else [])
    # The count never falls below what the history shows.
    rounds = state.get("revision_rounds", 0)
    recorded = recorded_rounds(made)
    if type(rounds) is not int or rounds < 0:
        notes.append(f"revision_rounds was not a count; the history shows {recorded}")
        rounds = recorded
    elif rounds < recorded and kind != "decision":
        notes.append(f"revision_rounds was {rounds}; the history shows {recorded}")
        rounds = recorded
    # A seat the coordinator started hands its packet on by ending its turn
    # complete. After a blocked or interrupted run the user decides.
    if record.get("mode") == "orchestrator" and phase in PHASE_SEAT:
        prior = next((run for run in reversed(runs) if run["seat"] == PHASE_SEAT[phase]), None)
        if prior and prior["status"] in ("blocked", "interrupted") and prior["revision"] >= rounds:
            ended = "ended blocked" if prior["status"] == "blocked" else "was interrupted"
            if reason is None:
                raise TierError(f"the last @{prior['seat']} run {ended}, so {phase} -> {target} waits for the user: "
                                f"a retry (scripts/agent-guard.sh tier retry --task {task} --run {prior['id']} "
                                "--reason TEXT), or this move with --reason TEXT")
            notes.append(f"moving on although the last @{prior['seat']} run {ended} (reason: {one_line(reason)})")
    checked = {}

    def read(seat):
        """The seat's review as this command read it. A file that cannot be
        read is a state of its own, with the error in it."""
        if seat not in checked:
            try:
                checked[seat] = seat_review(packet, seat, trail)
            except TierError as exc:
                checked[seat] = Review(seat, f"unreadable: {exc}")
        return checked[seat]

    if tier == "large" and target == "implementation":
        # @build of a large packet starts on a gate review that counts, so a
        # large packet enters implementation only on one, whatever the kind
        # of move, and no reason stands in for it.
        gate = read("@gate")
        if gate.state != "passed":
            if phase == "technical_review":
                way = ("Or go" if review_reason(gate, task) else "Add a new attempt, or go") + " back with --to analysis"
            elif kind in ("decision", "repair"):
                way = f"Go there first: tier advance --task {task} --to technical_review --reason TEXT"
            else:
                way = (f"Go there through the user: tier advance --task {task} --to resolution --reason TEXT, "
                       "then --to technical_review --reason TEXT")
            move = f"{shown(str(found))} -> {target}"
            raise TierError(f"{waiting(gate, task, move)}: @build of a large packet starts on a @gate review that "
                            f"counts, and --reason does not replace it. {way}")
    overrode = []
    if kind == "forward" and phase in PHASE_REVIEW:
        review = read(PHASE_REVIEW[phase])
        if review.state != "passed":
            back = "analysis" if phase == "technical_review" else "implementation"
            waits = waiting(review, task, f"{phase} -> {target}")
            if own and target != "resolution":
                # Inside a seat's own turn no reason opens the way past its
                # review, so the seat is told the two ways that do exist,
                # whether it gave a reason or not.
                lead = ": a reason given inside a seat's own turn does not replace a review." if reason is not None else "."
                raise TierError(f"{waits}{lead} Go back with --to {back}, or hand the decision to the user with "
                                "--to resolution --reason TEXT")
            if reason is None:
                raise TierError(f"{waits}. Go back with --to {back}, or move on without it with --reason TEXT")
            overrode = [review.seat]
            notes.append(f"moving on although the latest {review.seat} review is {review.state} "
                         f"(reason: {one_line(reason)})")
    if kind == "return" and target == "implementation" and phase in ("verification", "cross_review"):
        # The seat contracts: only returns to implementation count, and
        # after the second one the user decides on another pass.
        if rounds >= MAX_ROUNDS:
            raise TierError(f"{MAX_ROUNDS} revision rounds are used, so the user decides on another pass: "
                            f"tier advance --task {task} --to resolution --reason TEXT")
        rounds, counted = rounds + 1, True
    if kind == "decision":
        rounds = 0  # the user allowed another pass
    by = by or ("user" if phase == "resolution" or phase not in PHASE_SEAT else "@" + PHASE_SEAT[phase])
    # The same request as the stalled move finishes it. A request that
    # differs (another target, reason, reviewer or review state, tier or
    # host) is a move of its own: the stalled one keeps its mark and is not
    # counted, and the history names the tier and the host that made the move.
    finishing = bool(stalled and stalled.get("to") == target and stalled.get("reason") == reason
                     and (stalled.get("overrode") or []) == overrode and stalled.get("printed_by") == by
                     and stalled.get("tier") == tier and stalled.get("host") == (host or host_name()))
    if finishing:
        notes.append(f"finishing the move the history recorded at {stalled.get('at')}: state.json did not have it")
    elif stalled:
        notes.append(f"the history holds a move {shown(str(found))} -> {stalled.get('to')} that state.json never got; "
                     "it stays there marked as not applied, and this move is recorded after it")
    if target == "resolution":
        owner, occupant, tag = "user", None, "@owner"
    else:
        owner, occupant = seat_owner(task, PHASE_SEAT[target])
        tag = "@" + PHASE_SEAT[target]
    state.update({
        "phase": target, "seat": tag, "owner": owner,
        "status": "awaiting_user" if target == "resolution" else "open",
        "requested_action": action or PHASE_ACTIONS[target], "revision_rounds": rounds,
        "escalation_reason": reason if target == "resolution" and kind in ("escalation", "repair") else None,
        "updated_at": now(),
    })
    if occupant:
        state["occupant"] = occupant
    else:
        state.pop("occupant", None)
    if target == "implementation" and not state.get("base_commit"):
        state["base_commit"] = record["start_commit"]
    extra = f", revision round {rounds} of {MAX_ROUNDS}" if counted else ""
    lines = [f"Phase: {shown(str(found))} -> {target} (task {task}{extra})",
             next_line(task, target, record.get("mode"))]
    # A move into the phase of a review that is due records what the seat's
    # two files hold: here, before anything is written, and again once
    # state.json has the phase. Afterwards only an attempt that no record
    # holds counts as a new review.
    # A move in doubt counts here already (made, above): the review it made
    # due is recorded by this move, and an attempt written after it is a new
    # review.
    entering, seen = PHASE_REVIEW.get(target), None
    if entering and trail.due_since(entering, made + [{"from": was, "to": target}]) is not None:
        try:
            seen = review_prints(packet, entering)
        except TierError as exc:
            raise TierError(f"{exc}; the move into {target} records that review, so it waits until the file "
                            "can be read")
    if dry:
        return found, target, by, lines, notes
    if trail.doubted is not None and trail.doubted.get("reached") is not True:
        # The state is missing or names no phase, so whether the last recorded move took
        # place cannot be told. This move would settle that as "never": the
        # entry would no longer be the last one. The record keeps the
        # cautious reading instead, and the reviews that move made due stay due.
        trail.doubted["reached"] = True
        notes.append(f"the move the history recorded at {trail.doubted.get('at')} may have taken place (state.json "
                     "was missing or named no phase); it is kept as one that did, so the reviews it made due stay due")
    if finishing:
        entry = stalled
    else:
        entry = history_entry("advance", tier, by, reason=reason, overrode=overrode)
        entry.update({"from": was, "to": target, "applied": False})
        if host:
            entry["host"] = host  # where the seat that asked ran
        history.append(entry)
    if seen is not None:
        add_seen(entry, entering, seen)
    if seen is not None or not finishing:
        # The history first: a failed write here changes nothing, and a
        # failed write of state.json after it is finished by the next call.
        write_json(tier_path, record)
    write_json(state_path, state)
    try:
        if seen is not None:
            add_seen(entry, entering, review_prints(packet, entering, fresh=True))
        del entry["applied"]
        write_json(tier_path, record)
    except (OSError, TierError) as exc:
        # The packet is in the phase and the record is not complete: the
        # move stays unfinished until a command that may write finishes it.
        entry["applied"] = False
        error = (exc.strerror or exc) if isinstance(exc, OSError) else exc
        notes.append(f"the move is done, but its record in {display(tier_path)} is not finished ({error}). "
                     f"Finish it: scripts/agent-guard.sh tier advance --task {task} --to {target}."
                     + (f" Until then a {entering} review does not count." if seen is not None else ""))
    return found, target, by, lines, notes


def op_advance(args):
    """Moves the packet to another phase. Between tier set and tier close
    this is the only writer of phase, seat, owner, status and
    revision_rounds. While a seat the coordinator started is running, only
    that seat may ask, and its move waits for the end of its turn. A started
    seat whose run is not the one running (it has ended, or it belongs to
    another task) moves nothing."""
    task = args.task
    packet = packet_paths(task)[0]
    if entry_kind(packet) != "dir":
        raise TierError(f"task {task} has no tier record; run tier set first")
    with packet_lock(packet):
        runs = read_runs(packet)
        running = next((run for run in runs if run["status"] == "running"), None)
        if running is not None and not own_turn(running, task):
            raise TierError(f"@{running['seat']} is still running for task {task}, so the packet stays where it is: "
                            "its handoff takes effect when that turn ends complete. If its launcher is gone, the "
                            f"user decides: scripts/agent-guard.sh tier retry --task {task} --run {running['id']} "
                            "--reason TEXT")
        if running is None and started_seat():
            raise TierError(f"this seat's turn is not running for task {task} (it has ended, or the seat was "
                            "started for another task), so it moves nothing: the coordinator or the user moves "
                            "the packet")
        found, target, by, lines, notes = advance_packet(task, args.to, args.reason, args.action, args.by, runs,
                                                         dry=running is not None, own=running is not None)
        if running is not None:
            running["handoff"] = {"at": now(), "from": found if isinstance(found, str) else None, "to": target,
                                  "reason": args.reason, "action": args.action, "by": by, "host": host_name()}
            write_json(os.path.join(packet, "orchestration.json"), runs)
            lines = [f"Handoff recorded: {shown(str(found))} -> {target} (task {task}). It takes effect when this "
                     "turn ends complete; end the turn now."]
    for note in notes:
        warn(note)
    for line in lines:
        print(line)


def packet_folder(packet):
    """True when the packet's folder is there, False when nothing is at its
    path. Something else at the path, or where the task folder or the folder
    above it belongs (a file, a link that leads nowhere), is a TierError: it
    says nothing about the packet, and must never read as "there is no
    packet", which is the one answer that asks for no review."""
    for folder in (os.path.dirname(TASKS_DIR), TASKS_DIR, packet):
        kind = entry_kind(folder)
        if kind is None:
            return False
        if kind != "dir":
            raise TierError(f"{display(folder)} is not a folder, so the packet cannot be looked up")
    return True


def op_build_gate(args):
    """Read-only, for the seat script: may @build of this packet start? Prints
    ok, or the one word of build_gate with exit 1. A packet that is not
    declared large and open is not asked. The record, the state and the
    review files are read while this command holds the packet's lock, the one
    every tier command that writes them takes, and through the folder that
    is locked: the answer is the one of a single moment and of a single
    folder, never the history from before a move with the phase and the
    review from after it. It is printed after the lock is left, and only
    when the folder at the packet's path is still the one that was read. A
    record or a state file that cannot be read, a lock that is not obtained
    (the folder cannot be opened, the request fails, the file system has no
    file locks, another tier command keeps it), a folder that was replaced
    meanwhile, or something that is no folder where the packet is looked up,
    ends in an error without a word, which the seat script takes as "could
    not be checked". With --once (the hint at the start of a session) the
    lock is tried once: while another command holds it, the word is busy
    with exit 1, and nothing was read."""
    packet, tier_path, state_path = packet_paths(args.task)
    if not packet_folder(packet):
        print("ok")  # no packet folder: there is no packet to ask about
        return
    word = None
    try:
        with packet_lock(packet, wait=0 if args.once else None):
            record = load_tier(tier_path, args.task)
            if record and record["declared"] == "large" and record["status"] == "open":
                state = read_json(state_path, missing=None)
                word = build_gate(packet, {} if state is None else state, state_trail(record, state, state_path))
    except LockNotHeld as exc:
        if not args.once or exc.kind != "busy":
            raise
        word = "busy"
    print(word or "ok")
    if word:
        sys.exit(1)


def parse_time(text):
    """Packet, history and event times in UTC, on the same clock as --since."""
    if not isinstance(text, str):
        return None
    try:
        stamp = datetime.datetime.fromisoformat(text[:-1] + "+00:00" if text.endswith("Z") else text)
        if stamp.tzinfo is None:
            return None
        return stamp.astimezone(datetime.timezone.utc).replace(tzinfo=None)
    except (ValueError, OverflowError):
        return None


def since_date(value):
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", value):
        raise argparse.ArgumentTypeError("--since must be a date like 2026-10-23")
    try:
        datetime.date.fromisoformat(value)
    except ValueError:
        raise argparse.ArgumentTypeError("--since must be a date like 2026-10-23") from None
    return value


def task_records():
    """Read the two records independently, including packets with legacy
    names: (tier records, states, skipped). skipped counts what the figures
    leave out: a packet that cannot be looked up, a tier record that cannot
    be read, and an older packet whose state, its only document, cannot be
    read."""
    tiers, states, skipped = {}, {}, 0
    tree = os.path.realpath(TASKS_DIR)
    root = os.path.realpath(ROOT)
    if os.path.commonpath([root, tree]) != root:
        return tiers, states, skipped
    try:
        names = sorted(os.listdir(TASKS_DIR))
    except (FileNotFoundError, NotADirectoryError):
        return tiers, states, skipped

    def readable_path(path):
        """True for a regular file that stays inside the task folder once links are resolved."""
        return entry_kind(path) == "file" and os.path.commonpath([tree, os.path.realpath(path)]) == tree

    for name in names:
        packet, tier_path, state_path = packet_paths(name)
        if name.startswith(".") or name.endswith(".tmp") or name.lower() in RESERVED_IDS:
            continue
        try:
            if entry_kind(packet, follow=False) != "dir":
                continue
            has_state, has_record = readable_path(state_path), readable_path(tier_path)
        except TierError:
            skipped += 1  # a packet that cannot be looked up is counted as skipped, not left out silently
            continue
        unread = False
        if has_state:
            try:
                state = read_json(state_path)
            except TierError:
                state, unread = None, True
            if isinstance(state, dict):
                states[name] = state
        if has_record:
            try:
                record = load_tier(tier_path, name)
            except TierError:
                record = None
            if record is None:
                skipped += 1
            else:
                tiers[name] = record
        elif unread:
            skipped += 1  # an older packet: its state is its only document, and it cannot be read
    return tiers, states, skipped


def verification_status(data):
    verification = data.get("verification")
    value = verification.get("status") if isinstance(verification, dict) else None
    if value is None:
        return "not_recorded", None
    if value in ("pass", "passed"):
        return "pass", None
    if value in ("pass_with_conditions", "passed_with_conditions", "pass_with_findings"):
        return "pass_with_conditions", None
    if value in ("fail", "failed"):
        return "fail", None
    if value in ("blocked", "not_run"):
        return value, None
    return "other", value


def check_stats_objects(record, branch, head, default_full, default_name):
    """Check the recorded start, explicit base and selected tree without fetching."""
    start = record["start_commit"]
    if not OBJECT_ID.fullmatch(start):
        raise TierError("invalid start commit")
    if start != EMPTY_TREE:
        git("cat-file", "-e", start + "^{commit}^{tree}")
    base = record.get("base_ref")
    if base is not None:
        if not isinstance(base, str) or not base or base.startswith("-") or "\0" in base:
            raise TierError("invalid base")
        git("cat-file", "-e", base + "^{commit}^{tree}")
    sha, _, _, _ = choose_base(record, branch, head, default_full, default_name)
    if sha not in (EMPTY_TREE, start, base):
        git("cat-file", "-e", sha + "^{tree}")


def stale_on_other_branch(record, branch, head, default_full, default_name):
    old = record.get("branch")
    if branch is None or old is None:
        return False
    if old != default_name:
        return not local_branch_exists(old)
    can_move, _ = follows_branch(record, branch, head, default_full, default_name)
    return can_move


def stale_open(records):
    """The branch and start checks from collect, without measuring files or recording work."""
    token = STATS_GIT.set(True)
    try:
        return local_stale_open(records)
    finally:
        STATS_GIT.reset(token)


def local_stale_open(records):
    stale, elsewhere, unavailable = [], [], []
    result = {"tasks": stale, "elsewhere": elsewhere, "unavailable": unavailable}
    if not records:
        return result
    try:
        branch, head = repo_state()
        default_full, _, default_name = default_branch()
    except TierError:
        unavailable.extend(record["task_id"] for record in records)
        return result
    for record in records:
        task = record["task_id"]
        try:
            other = branch != record.get("branch")
            if other and not stale_on_other_branch(record, branch, head, default_full, default_name):
                elsewhere.append(task)
                continue
            check_stats_objects(record, branch, head, default_full, default_name)
            if other:
                stale.append(task)
        except TierError:
            unavailable.append(task)
    return result


def packet_stats(states, tiers, first, since):
    statuses = dict.fromkeys(("open", "awaiting_user", "parked", "closed", "other"), 0)
    counts = dict.fromkeys(("pass", "pass_with_conditions", "fail", "blocked", "not_run", "not_recorded", "other"), 0)
    waiting, other, undated, candidates = [], [], [], []
    revisions = {"packets": 0, "total": 0}
    today = datetime.datetime.now(datetime.timezone.utc).date()
    for task, state in states.items():
        born = first.get(task) or parse_time(state.get("updated_at"))
        if since and (born is None or born < since):
            continue
        if born is None:
            undated.append(task)
        status = state.get("status")
        statuses[status if isinstance(status, str) and status in statuses else "other"] += 1
        if status == "awaiting_user":
            waiting.append((born or datetime.datetime.max, task, (today - born.date()).days if born else None))
        record = tiers.get(task)
        if status == "open" and record and record["status"] == "open" and record.get("declared"):
            candidates.append(record)
        verdict, raw = verification_status(state)
        counts[verdict] += 1
        if verdict == "other":
            other.append(raw)
        rounds = state.get("revision_rounds")
        if whole_number(rounds) and rounds:
            revisions["packets"] += 1
            revisions["total"] += rounds
    packets = {"total": sum(statuses.values()), "by_status": statuses, "undated": undated,
               "waiting": [{"task": task, "age_days": age} for _, task, age in sorted(waiting)]}
    return {"packets": packets, "verification": {"counts": counts, "other": other},
            "revisions": revisions, "stale_open": stale_open(candidates)}


def stats_events(path):
    """Yield the events of the session event log, one for each well-formed
    line. A log that is missing or cannot be read yields nothing; it is
    measured, never decided on."""
    if not path or loose_kind(path) != "file":
        return
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            for line in handle:
                try:
                    event = json.loads(line)
                except (ValueError, RecursionError):
                    continue
                if isinstance(event, dict) and isinstance(event.get("event"), str):
                    yield event
    except OSError:
        warn(f"tier stats: cannot read {display(path)}")


def event_stats(tasks, since):
    warnings = {"pre_final": {}, "push": {}}
    gates = {"pass": 0, "warn": 0, "fail": 0}
    failed, verification_failed = set(), set()
    missing = undated = 0
    latest = None
    has_events = False
    for event in stats_events(os.environ.get("TIER_EVENTS")):
        at = parse_time(event.get("generated_at"))
        in_range = not since or (at is not None and at >= since)
        has_events = has_events or in_range
        if at and (latest is None or at > latest):
            latest = at
        if event["event"] != "pre_final":
            continue
        block = event.get("tier")
        task = block.get("task") if isinstance(block, dict) else None
        if not isinstance(task, str) or not task.strip():
            task = None
        # Existing warnings follow the task's first tier entry, even for
        # events recorded before generated_at was available.
        if task in tasks and block.get("status") == "exceeded":
            side = warnings["push" if block.get("committed") is True else "pre_final"]
            side[task] = side.get(task, 0) + 1
        if not in_range:
            continue
        undated += at is None
        missing += not isinstance(block, dict)
        gate = event.get("gate_status")
        if gate not in ("pass", "warn", "fail"):
            gate = "other"
        gates[gate] = gates.get(gate, 0) + 1
        if task and gate == "fail":
            failed.add(task)
        if task and verification_status(event)[0] == "fail":
            verification_failed.add(task)
    checks = {"by_gate_status": gates, "no_tier_block": missing, "undated": undated,
              "gate_failures": len(failed), "verification_failures": len(verification_failed)}
    return {k: {"events": sum(v.values()), "tasks": len(v)} for k, v in warnings.items()}, checks, latest, has_events


def last_activity(states, tiers, event_time, since):
    def timestamps():
        yield event_time
        for state in states.values():
            yield parse_time(state.get("updated_at"))
        for record in tiers.values():
            for entry in record["history"]:
                yield parse_time(entry.get("at"))

    latest = max(filter(None, timestamps()), default=None)
    if latest and (not since or latest >= since):
        return latest.isoformat() + "Z"
    return None


def print_usage_stats(report, *, has_events=False):
    packets, checks = report["packets"], report["pre_final"]
    gates = checks["by_gate_status"]
    if packets["total"]:
        status = packets["by_status"]
        print(f"Packets: {packets['total']} ({status['open']} open, {status['awaiting_user']} awaiting user, "
              f"{status['parked']} parked, {status['closed']} closed, {status['other']} other)")
        if packets["waiting"]:
            print("Waiting on the owner (oldest five):")
            for item in packets["waiting"][:5]:
                age = item["age_days"]
                label = plural(age, "day") if age is not None else "age unknown"
                print(f"  {shown(item['task'])} ({label})")
        counts = report["verification"]["counts"]
        print("Verification: " + " · ".join(f"{name.replace('_', ' ')} {n}" for name, n in counts.items()))
        revisions = report["revisions"]
        print(f"Revisions: {plural(revisions['total'], 'round')} on {plural(revisions['packets'], 'packet')}")
        stale = report["stale_open"]
        print("Stale open packets: " + (", ".join(map(shown, stale["tasks"])) or "none"))
        if stale["elsewhere"]:
            print("Open packets elsewhere: " + ", ".join(map(shown, stale["elsewhere"])))
        if stale["unavailable"]:
            print("Stale status unavailable: " + ", ".join(map(shown, stale["unavailable"])))
    if sum(gates.values()):
        print("Pre-final: " + " · ".join(f"{name} {n}" for name, n in gates.items())
              + f" · no tier block {checks['no_tier_block']}")
        print(f"Gate failures: {plural(checks['gate_failures'], 'packet')} · "
              f"verification failures: {plural(checks['verification_failures'], 'packet')}")
    if packets["total"] or sum(gates.values()) or has_events or report["last_activity"]:
        print("Last activity: " + (report["last_activity"] or "unknown"))


def duration(minutes):
    if minutes < 60:
        return f"{round(minutes)} min"
    if minutes < 48 * 60:
        return f"{minutes / 60:.1f} h"
    return f"{minutes / 1440:.1f} d"


def op_stats(args):
    """Read tier, packet and event history, each with its own date rule."""
    records, states, skipped = task_records()
    if skipped:
        warn(f"tier stats: {plural(skipped, 'record')} skipped (not readable)")
    since = datetime.datetime.strptime(args.since, "%Y-%m-%d") if args.since else None
    first = {task: parse_time(record["history"][0].get("at")) if record["history"] else None
             for task, record in records.items()}
    kept = [task for task, at in first.items() if not since or (at and at >= since)]
    tiers = {name: 0 for name in TIERS + ("none",)}
    suggestion = {"kept": 0, "lowered": 0, "raised": 0, "not_compared": 0}
    handoff, after_coding, closed, minutes = 0, 0, 0, {name: [] for name in TIERS}
    for task in kept:
        record = records[task]
        declared, suggested = record.get("declared"), record.get("suggested")
        tiers[declared or "none"] += 1
        inputs = record.get("suggestion_inputs")
        flags = inputs.get("flags") if isinstance(inputs, dict) else None
        handoff += isinstance(flags, list) and "handoff" in flags
        if declared is None or suggested is None:
            suggestion["not_compared"] += 1
        elif declared == suggested:
            suggestion["kept"] += 1
        elif TIERS.index(declared) < TIERS.index(suggested):
            suggestion["lowered"] += 1
        else:
            suggestion["raised"] += 1
        started = record.get("coding_started_tier")
        if declared in TIERS and started in TIERS and TIERS.index(declared) > TIERS.index(started):
            after_coding += 1
        if record.get("status") == "closed":
            closed += 1
            close = next((entry for entry in reversed(record["history"]) if entry.get("event") == "close"), None)
            begin, end = first[task], parse_time((close or {}).get("at"))
            if declared in TIERS and begin and end and end >= begin:
                minutes[declared].append((end - begin).total_seconds() / 60)
    warnings, checks, event_time, has_events = event_stats(set(kept), since)
    report = packet_stats(states, records, first, since)
    report["pre_final"] = checks
    report["last_activity"] = last_activity(states, records, event_time, since)
    report["undated_tiers"] = [task for task in kept if first[task] is None]
    medians = {name: statistics.median(values) for name, values in minutes.items() if values}
    if args.json:
        print(json.dumps({
            "schema": "harness-tier-stats/v1", "since": args.since,
            "tasks": {"total": len(kept), "closed": closed, "open": len(kept) - closed},
            "tiers": tiers, "handoff": handoff, "raised_after_coding": after_coding, "suggestion": suggestion,
            "warnings": warnings,
            "close_minutes_median": {name: round(value, 1) for name, value in medians.items()}, "skipped": skipped,
            **report,
        }, indent=2))
        return
    if not kept:
        print(f"No tier records since {args.since}." if args.since and records else "No tier records yet.")
        print_usage_stats(report, has_events=has_events)
        return
    print(f"Tasks: {len(kept)} ({closed} closed, {len(kept) - closed} open)" + (f" since {args.since}" if args.since else ""))
    line = " · ".join(f"{name} {tiers[name]}" for name in TIERS)
    # Raised after coding compares with the tier coding started at, not
    # with the suggestion, so it is a tier fact.
    print(f"Tier: {line}" + (f" · no tier {tiers['none']}" if tiers["none"] else "")
          + f" · handoff {handoff} · raised after coding {after_coding}")
    print(f"Suggestion: kept {suggestion['kept']} · lowered with a reason {suggestion['lowered']} · "
          f"raised {suggestion['raised']}"
          + (f" · not compared {suggestion['not_compared']}" if suggestion["not_compared"] else ""))
    sides = [f"{label} {warnings[side]['events']} on {plural(warnings[side]['tasks'], 'task')}"
             for side, label in (("pre_final", "pre-final"), ("push", "push")) if warnings[side]["events"]]
    print("Warnings: " + (" · ".join(sides) if sides else "none"))
    if medians:
        print("Time to close (median): " + " · ".join(f"{name} {duration(value)}" for name, value in medians.items()))
    print_usage_stats(report)


def op_classify(args):
    """Hidden, for tests and pre-final: prints the classify result as JSON."""
    try:
        request = json.loads(args.request)
    except ValueError as exc:
        raise TierError(f"tier request is not valid JSON: {exc}")
    if isinstance(request, dict) and args.paths:
        request["files"] = list(request.get("files") or []) + [{"path": path} for path in args.paths]
    print(json.dumps(classify(request, load_rules(args.policy, args.tech_stack)), ensure_ascii=False))


def last_set_index(record, before=None):
    """Find the last tier confirmation. A same-tier branch repair without a
    reason only moves the task; one given --reason confirms the tier."""
    history = record["history"]
    end = len(history) if before is None else before
    for i in range(end - 1, -1, -1):
        entry = history[i]
        if entry.get("event") in ("set", "checkpoint") and (
                "moved_from" not in entry or entry.get("reason") is not None):
            return i
    return -1


def reason_covers(record):
    """Spec rule 1: the suggestion a stored reason was given against, the one
    in force at the tier set that gave it (the last suggest event before
    it); None with no reason or no such suggestion. A later suggestion, lower
    or higher, does not change it."""
    reason, history = record.get("reason"), record["history"]
    given = max((i for i, entry in enumerate(history)
                 if entry.get("event") in ("set", "checkpoint") and entry.get("reason") == reason), default=-1)
    if not reason or given < 0:
        return None
    found = next((entry.get("tier") for entry in reversed(history[:given]) if entry.get("event") == "suggest"), None)
    return found if found in TIERS else None


def suggested_after_set(record):
    """A suggestion came after the last tier confirmation, even if the task moved."""
    last = last_set_index(record)
    return last >= 0 and any(entry.get("event") == "suggest" for entry in record["history"][last + 1:])


def op_measure(args):
    """Hidden, for tests and pre-final: prints the measure result as JSON, with
    the record's declared, suggested, reason and coding_started_tier (all null
    with no record). Without --task it measures the ACTIVE task; --committed
    counts the commits alone (the pre-push hook). A task with no
    tier record is measured with the no-tier rule (status none).
    With --committed the result also has open_related (the packets still open
    on the pushed branches, see pushed_branches) and open_other (how many
    others are not closed), and a push with no declared tier is not measured:
    status none, skipped true.
    raised_after_coding: the declared tier is above coding_started_tier;
    missing_reviews then lists the reviews that tier needs whose latest
    attempt does not pass (empty otherwise)."""
    task = args.task
    if task is None:
        with contextlib.suppress(TierError):
            active = read_active()
            if active and TASK_ID.fullmatch(active) and active.lower() not in RESERVED_IDS:
                task = active
    record = load_tier(packet_paths(task)[1], task) if task else None
    branch, head = repo_state()
    packets = {}
    if args.committed:
        # The push check names the packets still open on the pushed branches
        # and counts the other ones that are not closed.
        here, elsewhere, skipped = open_packets(pushed_branches(branch))
        if skipped:
            warn(f"tier measure: {plural(skipped, 'record')} skipped (not readable) in the list of open packets")
        packets = {"open_related": [{key: item[key] for key in ("task", "tier", "phase", "branch", "last")}
                                    for item in here],
                   "open_other": len(elsewhere)}
        if record is None or record["declared"] is None:
            # A push with no declared tier is not measured. After tier close
            # that is the usual push, and the no-tier base (the default
            # branch) can be far from where the branch started.
            print(json.dumps(dict(packets, status="none", skipped=True, task=record["task_id"] if record else None,
                                  declared=None, suggested=record["suggested"] if record else None, branch=branch),
                             ensure_ascii=False))
            return
    rules = load_rules(args.policy, args.tech_stack)
    found = collect(record, branch, head, committed=args.committed)
    started = note_coding_start(record, found, "measure") if record is not None else None
    result = judge(found, rules)
    record = record or {}
    declared = record.get("declared")
    raised = started in TIERS and declared in TIERS and TIERS.index(declared) > TIERS.index(started)
    # Every review the declared tier needs and that is not passed. It is
    # read once, and both lists are taken from that one answer.
    still_open = task and declared in TIERS and record.get("status") == "open"
    needed = []
    if raised or still_open:
        packet, _, state_path = packet_paths(task)
        needed = missing_reviews(packet, declared, record_trail(record, state_path), args.committed)
    result.update(declared=declared, suggested=record.get("suggested"), reason=record.get("reason"),
                  reason_covers=reason_covers(record) if record else None,
                  suggested_after_set=suggested_after_set(record) if record else False,
                  coding_started_tier=started, raised_after_coding=raised,
                  missing_reviews=needed if raised else [],
                  # Every review the declared tier still needs, raised or not.
                  pending_reviews=needed if still_open else [],
                  base_ref=record.get("base_ref"), branch=branch, base_hint=needs_base_hint(record, branch))
    result.update(packets)
    print(json.dumps(result, ensure_ascii=False))


# ---- open packets: tier list and the push check ----
DAY = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")


def day(value):
    """The date (YYYY-MM-DD) a stored time starts with, or None."""
    text = value[:10] if isinstance(value, str) else ""
    return text if DAY.fullmatch(text) else None


PUSH_REFS_ENV = "AGENT_GUARD_PREPUSH_REFS"
BRANCH_PREFIX = "refs/heads/"
TAG_PREFIX = "refs/tags/"


def pushed_branches(branch):
    """The branches a push names, for the push check. The pre-push hook keeps
    the lines git gives it ("<local ref> <local id> <remote ref> <remote id>")
    in the file AGENT_GUARD_PREPUSH_REFS names. Each line that sends commits
    gives the local branch (HEAD is the checked-out branch) and the remote
    branch. A line that deletes a ref gives none, and neither does one that
    sends a tag, whatever it is made from (HEAD:refs/tags/v1): no branch is
    updated. With no line that sends commits (the check run by hand) the
    answer is the checked-out branch."""
    names, sends = [], False
    lines = []
    path = os.environ.get(PUSH_REFS_ENV)
    if path:
        with contextlib.suppress(OSError):
            with open(path, encoding="utf-8", errors="surrogateescape") as handle:
                lines = handle.read().splitlines()
    for line in lines:
        fields = line.split()
        if len(fields) != 4 or not fields[1].strip("0"):
            continue
        sends = True
        local, remote = fields[0], fields[2]
        if remote.startswith(TAG_PREFIX):
            continue
        if local == "HEAD" and branch is not None:
            names.append(branch)
        names += [ref[len(BRANCH_PREFIX):] for ref in (local, remote) if ref.startswith(BRANCH_PREFIX)]
    if not sends:
        return [branch] if branch is not None else []
    return list(dict.fromkeys(names))


def open_packets(branches):
    """(here, elsewhere, skipped): the packets that are not closed, by task
    id. here: the open tier records whose branch is one of `branches`.
    elsewhere: the other open tier records, and older packets with a
    state.json whose status is not closed and no tier record (their folder
    may have any name). skipped: tier records that cannot be read, and
    older packets whose state cannot be read. A packet whose record reads and
    whose state does not is listed without its phase. It only reads, so it
    also runs where .agents/ is read-only."""
    here, elsewhere, skipped = [], [], 0
    try:
        names = sorted(os.listdir(TASKS_DIR))
    except (FileNotFoundError, NotADirectoryError):
        return here, elsewhere, skipped
    for name in names:
        packet, tier_path, state_path = packet_paths(name)
        if name.startswith(".") or name.lower() in RESERVED_IDS:
            continue
        try:
            if entry_kind(packet) != "dir":
                continue
            has_record = entry_kind(tier_path) == "file"
        except TierError:
            skipped += 1  # a packet that cannot be looked up is counted as skipped, not left out silently
            continue
        unread = False
        try:
            state = read_json(state_path, missing=None)
        except TierError:
            state, unread = None, True
        state = state if isinstance(state, dict) else {}
        phase = state.get("phase") if isinstance(state.get("phase"), str) and state.get("phase") else None
        if TASK_ID.fullmatch(name) and has_record:
            try:
                record = load_tier(tier_path, name)
            except (TierError, OSError, UnicodeDecodeError):
                record = None
            if record is None:
                skipped += 1
            elif record["status"] == "open":
                where = record.get("branch") if isinstance(record.get("branch"), str) else None
                times = [entry.get("at") for entry in record["history"]]
                item = {"task": name, "tier": record["declared"], "record": True, "phase": phase, "branch": where,
                        "last": day(times[-1]) if times else None}
                (here if where is not None and where in branches else elsewhere).append(item)
        elif isinstance(state.get("status"), str) and state["status"] != "closed":
            elsewhere.append({"task": name, "tier": None, "record": False, "phase": phase, "branch": None,
                              "last": day(state.get("updated_at"))})
        elif unread:
            skipped += 1  # the state is this packet's only document here, and it cannot be read
    return here, elsewhere, skipped


def packet_line(item, with_branch):
    facts = [item["tier"] or ("no tier" if item["record"] else "no tier record")]
    if item["phase"]:
        facts.append(f"phase {one_line(shown(item['phase']))}")
    if with_branch and item["branch"]:
        facts.append(f"branch {shown(item['branch'])}")
    if item["last"]:
        facts.append(f"last change {item['last']}")
    return f"- {shown(item['task'])}: {', '.join(facts)}"


def op_list(args):
    branch, _ = repo_state()
    here, elsewhere, skipped = open_packets([branch] if branch is not None else [])
    if skipped:
        warn(f"tier list: {plural(skipped, 'record')} skipped (not readable)")
    if not here and not elsewhere:
        print("No open packets.")
        return
    print(f"Open on this branch ({branch_name(branch)}): {len(here)}")
    for item in here:
        print(packet_line(item, False))
    if elsewhere:
        print(f"Not closed elsewhere: {len(elsewhere)}")
        for item in elsewhere:
            print(packet_line(item, True))
    if any(item["record"] or TASK_ID.fullmatch(item["task"]) for item in here + elsewhere):
        print("Close a packet when the user says its task is done: scripts/agent-guard.sh tier close --task <id>")
    # tier close takes a task id; an older folder may have another kind of name.
    odd = [shown(item["task"]) for item in elsewhere if not item["record"] and not TASK_ID.fullmatch(item["task"])]
    if odd:
        print(f"A packet whose folder name is not a task id ({', '.join(odd)}) is closed in its state.json "
              "(status and phase closed, closed_by user).")
    if here:
        print("Before a push: tell the user which packets on this branch are still open, then push.")


# ---- command line ----
SYNOPSIS = (
    "tier suggest [--task <id>] [--by @seat] [--paths <file>...] [--lines N] [--data] [--access] [--dependency] [--unclear] [--handoff]",
    "tier set <small|medium|large> --task <id> [--reason TEXT] [--base <ref>] [--by @seat] [--recorded-by @seat] [--answer keep|switch|scope]",
    "tier mode <standalone|orchestrator> --task <id> [--by @seat]",
    "tier budget --task <id> --reason TEXT [--ack-unknown] [--share-with ID | --tokens N --requests N --checks N --retries N --dispatches N --seconds N]",
    "tier usage --task <id> --host claude|codex --request ID --input N --output N [--cached N] [--created N]",
    "tier report --task <id>",
    "tier retry --task <id> --run <id> --reason TEXT",
    "tier show [--task <id>] [--pr-line]",
    "tier list",
    "tier advance --task <id> [--to <phase>] [--reason TEXT] [--action TEXT] [--by @seat]",
    "tier close --task <id> [--reason TEXT]",
    "tier stats [--since YYYY-MM-DD] [--json]",
)
USAGE = "".join(("Usage: " if index == 0 else "       ") + "scripts/agent-guard.sh " + line + "\n"
                for index, line in enumerate(SYNOPSIS))
HELP = USAGE + "\n".join((
    "",
    "suggest prints a tier (small, medium or large) and the reasons for it.",
    "  --paths takes every argument up to the next -- option. Leave it out when the files are unknown.",
    "  --lines is your estimate of changed lines, without tests, lock files and generated files.",
    "  --data: changes stored or sent data. --access: changes who may do what.",
    "  --dependency: adds or upgrades a library. --unclear: the request is not clear yet.",
    "  --handoff: two or more agents share the packet (one plans, another codes).",
    "  With --task, it also records the suggestion in .agents/tasks/<id>/tier.json.",
    "set records the tier the user confirmed. Choosing a lower tier than suggested needs --reason.",
    "  A task started before the first commit can move at its declared tier without a new reason.",
    "mode records the user's choice after medium or large. Small and legacy packets are standalone.",
    "report summarizes Codex runs. Only the user can approve a retry. Never retry automatically.",
    "budget sets shared limits by user decision. Link a child task before dispatch. Missing metering requires a decision.",
    "usage records one observed direct request. Claude input excludes cache. Codex input includes cache reads.",
    "  --base names the branch a stacked branch starts from. --answer records a checkpoint answer.",
    "  When every branch starts from one branch that is not the default one, name it once: tier_base in project-tech-stack.json.",
    "show prints the task record and the change since its base; --pr-line prints one line for the PR body.",
    "list prints the packets that are not closed, the ones on the current branch first. Run it before a push.",
    "advance moves the packet to the next phase of its tier and sets the seat and the host that owns it.",
    "  --to goes back to an earlier phase, or to resolution. Passing a review that has not passed, an early",
    "  resolution and leaving resolution need --reason. Do not edit phase, seat, owner or status by hand.",
    "  In a seat the coordinator started, the move is recorded and takes effect when that turn ends complete.",
    "close closes the task. Run it only when the user says the task is done.",
    "  While a review of the tier has not passed, close needs --reason with the user's words.",
    "stats reports tiers, suggestions, warnings, time to close and packet status, including waiting and stale packets.",
    "  It also shows verification results, revisions, pre-final checks and last activity.",
    "  --since includes records from midnight UTC on the given date. Tiers and warnings use the first tier history entry.",
    "  Packets use that time or fall back to updated_at. Pre-final events use generated_at.",
)) + "\n"


class TierParser(argparse.ArgumentParser):
    """Usage errors exit 1 through TierError; help is the tier help text."""

    def format_help(self):
        return HELP

    def format_usage(self):
        return USAGE

    def error(self, message):
        sys.stderr.write(USAGE)
        raise TierError(message)


def utf8_text(value, option):
    try:
        value.encode("utf-8")
    except UnicodeEncodeError:
        raise argparse.ArgumentTypeError(f"{option} is not valid UTF-8 text")
    return value


def task_id(value):
    if value.lower() in RESERVED_IDS:
        raise argparse.ArgumentTypeError(f"task id {shown(value)} is reserved: it clashes with .agents/tasks/ACTIVE")
    if not TASK_ID.fullmatch(value):
        raise argparse.ArgumentTypeError(
            f"task id must be lowercase letters, digits and single dashes, like fix-logout (got: {shown(value)})")
    return value


def seat(value):
    if not SEAT.fullmatch(value):
        raise argparse.ArgumentTypeError(f"must be user or a seat like @build (got: {shown(value)})")
    return value


def reason_text(value):
    if not value.strip():
        raise argparse.ArgumentTypeError("needs some text; it is blank")
    return utf8_text(value, "--reason")


def base_ref(value):
    return utf8_text(value, "--base")


def line_count(value):
    if not re.fullmatch(r"[0-9]+", value):
        raise argparse.ArgumentTypeError(f"must be a whole number, 0 or more (got: {shown(value)})")
    return int(value)


def command_parsers():
    """The argument parser and the function of each tier command, by
    command name."""
    def parser(name):
        return TierParser(prog=f"scripts/agent-guard.sh tier {name}", allow_abbrev=False)

    def paths(command):
        command.add_argument("--paths", nargs="*", action="extend", default=[])

    suggest = parser("suggest")
    suggest.add_argument("--task", type=task_id)
    suggest.add_argument("--by", type=seat, default="user")
    paths(suggest)
    suggest.add_argument("--lines", type=line_count)
    for flag in FLAG_REASONS:
        suggest.add_argument("--" + flag, action="store_true")

    set_ = parser("set")
    set_.add_argument("tier", choices=TIERS)
    set_.add_argument("--task", type=task_id, required=True)
    set_.add_argument("--reason", type=reason_text)
    set_.add_argument("--base", type=base_ref)
    set_.add_argument("--by", type=seat, default="user")
    set_.add_argument("--recorded-by", type=seat)
    set_.add_argument("--answer", choices=ANSWERS)

    mode = parser("mode")
    mode.add_argument("choice", choices=("standalone", "orchestrator"))
    mode.add_argument("--by", type=seat, default="user")
    report = parser("report")
    context = parser("context")
    context.add_argument("host", choices=("claude", "codex"))
    interrupt = parser("turn-interrupt")
    start, end, retry = parser("turn-start"), parser("turn-end"), parser("retry")
    budget, usage = parser("budget"), parser("usage")
    budget.add_argument("--reason", type=reason_text, required=True)
    budget.add_argument("--share-with", type=task_id)
    budget.add_argument("--ack-unknown", action="store_true")
    for metric in ("tokens", "requests", "dispatches", "checks", "retries", "seconds"):
        budget.add_argument("--" + metric, type=line_count)
    usage.add_argument("--host", choices=("codex","claude"), required=True)
    usage.add_argument("--request", type=reason_text, required=True)
    for metric in ("input", "output", "cached", "created"):
        usage.add_argument("--" + metric, type=line_count, default=0, required=metric in ("input", "output"))
    for action in (start, end, interrupt, retry, mode, report, budget, usage):
        action.add_argument("--task", type=task_id, required=True)
    for action in (start, end, interrupt):
        action.add_argument("--pid", type=int, required=True)
    for action in (end, retry):
        action.add_argument("--run", required=True)
    retry.add_argument("--reason", type=reason_text, required=True)
    start.add_argument("--seat", choices=PHASES, required=True)
    start.add_argument("--model", required=True)
    start.add_argument("--effort", required=True)
    end.add_argument("--exit", type=int, required=True)
    end.add_argument("--verification", choices=("not_run", "pass", "fail", "unverified", "error"), required=True)
    end.add_argument("--report")
    end.add_argument("--evidence", default="")

    show = parser("show")
    show.add_argument("--task", type=task_id)
    show.add_argument("--pr-line", action="store_true")

    list_ = parser("list")

    close = parser("close")
    close.add_argument("--task", type=task_id, required=True)
    close.add_argument("--reason", type=reason_text)

    advance = parser("advance")
    advance.add_argument("--task", type=task_id, required=True)
    advance.add_argument("--to", choices=PATHS["large"])
    advance.add_argument("--reason", type=reason_text)
    advance.add_argument("--action", type=reason_text)
    advance.add_argument("--by", type=seat)

    stats_ = parser("stats")
    stats_.add_argument("--since", type=since_date)
    stats_.add_argument("--json", action="store_true")

    classify_ = parser("classify")  # hidden: not in SYNOPSIS or HELP
    classify_.add_argument("--request", required=True)
    paths(classify_)

    measure_ = parser("measure")  # hidden: not in SYNOPSIS or HELP
    measure_.add_argument("--task", type=task_id)
    measure_.add_argument("--committed", action="store_true")

    build_gate_ = parser("build-gate")  # hidden: the seat script asks it before a start of @build
    build_gate_.add_argument("--task", type=task_id, required=True)
    build_gate_.add_argument("--once", action="store_true")

    return {
        "suggest": (suggest, op_suggest), "set": (set_, op_set), "show": (show, op_show), "list": (list_, op_list),
        "close": (close, op_close), "advance": (advance, op_advance),
        "stats": (stats_, op_stats), "classify": (classify_, op_classify),
        "measure": (measure_, op_measure), "build-gate": (build_gate_, op_build_gate),
        "budget": (budget, op_resources), "usage": (usage, op_resources),
        "mode": (mode, op_mode), "report": (report, op_report), "context": (context, op_context),
        "turn-interrupt": (interrupt, op_turn),
        "turn-start": (start, op_turn), "turn-end": (end, op_turn), "retry": (retry, op_turn),
    }


def main(argv):
    """Run one tier command: read the common options, find the command's
    parser and function, and call it. Errors are left to the caller, which
    prints them and sets the exit code."""
    global _review_reads
    _review_reads = {}  # one command: each review file is read once
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="surrogateescape")
    default_root = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
    top = TierParser(prog="scripts/agent-guard.sh tier", allow_abbrev=False)
    top.add_argument("--root", default=default_root)
    top.add_argument("--policy")
    top.add_argument("--tech-stack")
    top.add_argument("command", nargs="?")
    top.add_argument("args", nargs=argparse.REMAINDER)
    options = top.parse_args(argv)
    configure(options.root)
    if options.command == "worker-check":
        return check_parent()
    commands = command_parsers()
    if options.command == "help":
        top.print_help()
        return
    if options.command is None:
        sys.stderr.write(USAGE)
        raise TierError("tier needs a command: suggest, set, show, list, close or stats")
    if options.command not in commands:
        sys.stderr.write(USAGE)
        raise TierError(f"unknown tier command: {shown(options.command)}")
    parser, run = commands[options.command]
    args = parser.parse_args(options.args)
    args.command = options.command
    if options.command == "context":
        return run(args)
    args.policy = options.policy or os.path.join(ROOT, "docs", "agent-configs", "context-policy.json")
    args.tech_stack = options.tech_stack or os.path.join(ROOT, "docs", "superpowers", "specs", "project-tech-stack.json")
    configure_base(args.tech_stack)
    if os.environ.get("HARNESS_KIT_TEST_HOOKS") == "1" and os.environ.get("AGENT_GUARD_TEST_TIER_CRASH") == "1":
        raise RuntimeError("test hook AGENT_GUARD_TEST_TIER_CRASH")
    run(args)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except TierError as exc:
        print(f"agent-guard: ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
    except OSError as exc:
        where = f"{display(exc.filename)}: " if exc.filename else ""
        print(f"agent-guard: ERROR: {where}{exc.strerror or exc}", file=sys.stderr)
        sys.exit(1)
    except Exception as exc:  # noqa: BLE001 - any other failure is a bug here
        print(f"agent-guard: ERROR: tier evaluator failed: {type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(70)
