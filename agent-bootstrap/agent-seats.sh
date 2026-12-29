#!/usr/bin/env bash
# AGENT_BOOTSTRAP_GENERATED
# Seat configuration for the multi-agent collaboration protocol.
# Seats are the fixed protocol vocabulary (tags); occupants are dynamic data in
# docs/agent-configs/seats.json. Bash only dispatches; one python3 program does
# the JSON work. The program is passed with `python3 -c` so the process keeps
# the caller's stdin (a real terminal stays interactive for `wizard`).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
SEATS_FILE="${AGENT_SEATS_FILE:-$PROJECT_ROOT/docs/agent-configs/seats.json}"
LEGACY_PROFILES="${AGENT_SEATS_LEGACY_PROFILES:-$PROJECT_ROOT/docs/agent-configs/model-profiles.json}"
AGENTS_MD="${AGENT_SEATS_AGENTS_MD:-$PROJECT_ROOT/AGENTS.md}"
SEATS_PROJECT_ROOT="${AGENT_SEATS_PROJECT_ROOT-$PROJECT_ROOT}"

usage() {
  printf '%s\n' \
    "Usage:" \
    "  scripts/agent-seats.sh show                       # roster + warnings (read-only)" \
    "  scripts/agent-seats.sh validate                   # exit 1 on an invalid assignment (read-only)" \
    "  scripts/agent-seats.sh suggest                    # proposed roster (read-only)" \
    "  scripts/agent-seats.sh council [--task <id>] [--wizard | --menu | --json]  # explicit user requests only; see council --help" \
    "  scripts/agent-seats.sh wizard [--yes]             # interactive assignment on a TTY; --yes accepts suggestions" \
    "  scripts/agent-seats.sh set <seat|route> --host <claude|codex|gemini|cursor|windsurf|human> \\" \
    "        [--model <id> --effort <e>] [--fallback-model <id> --fallback-effort <e>] [--no-fallback]" \
    "  scripts/agent-seats.sh init                       # create seats.json once (defaults or legacy migration); never overwrites" \
    "  scripts/agent-seats.sh reset                      # rewrite seats.json from bundle defaults (explicit)" \
    "  scripts/agent-seats.sh render                     # refresh the seat roster block in AGENTS.md" \
    "  scripts/agent-seats.sh roster-block               # print the roster block text (for generators)" \
    "  scripts/agent-seats.sh resolve <seat|route>       # 8 lines for launchers: seat tag phase host model effort fallback_model fallback_effort" \
    "  scripts/agent-seats.sh model-info <model>         # 3 lines: host default_effort efforts(space-separated)" \
    "  scripts/agent-seats.sh model-overlap [--quiet] <seat|route> <model>   # comma-separated other seats (build<->gate, build<->verify, verify<->build) whose codex primary model is <model>; empty when none. A fact for @audit, never an authorization; --quiet drops the stderr note and warnings (the launcher warns itself)" \
    "  scripts/agent-seats.sh roster-check <AGENTS.md>   # exit 1 'roster drift' when the roster block differs from render output" \
    "  scripts/agent-seats.sh conflict <seat|route> <effective-model>   # deprecated: prints 1 when model-overlap for @build is non-empty" \
    "" \
    "A packet keeps its own seats in .agents/tasks/<id>/seats.json, copied from the project roster at its first" \
    "tier set; each change is logged with the user's words. A packet without the file follows the project roster." \
    "  scripts/agent-seats.sh show --task <id>          # seats by host, the tier's seats, facts for @audit" \
    "  scripts/agent-seats.sh use project|claude|codex --task <id> --reason TEXT [--by TAG]" \
    "        # project: copy the roster again; claude: every seat but @owner on Claude; codex: every seat but" \
    "        # @owner on Codex (a seat not yet there takes its project occupant on Codex, else @verify's, else @gate's)" \
    "  scripts/agent-seats.sh set <seat> --host <h> [...] --task <id> --reason TEXT [--by TAG]" \
    "  scripts/agent-seats.sh history --task <id>       # the change log, oldest first" \
    "  scripts/agent-seats.sh handoff <seat> --task <id>  # latest relevant sections, read-only" \
    "  scripts/agent-seats.sh session --host claude|codex # read-only startup hints for direct sessions" \
    "  scripts/agent-seats.sh basis --task <id> --recipe TEXT --environment ID [--against DIGEST] -- FILE..." \
    "        # one check's non-secret inputs (root-relative). A match never establishes a pass." \
    "  scripts/agent-seats.sh check <seat> --host claude|codex [--task <id>]   # ok: (0) or STOP: (1)" \
    "  scripts/agent-seats.sh resolve <seat> --task <id> | open-packet [--seat <seat>] [--locked <id>] | saved-start | tier-line --task <id> --tier <t> | close-line --task <id>" \
    "        # for the launchers and agent-tier.py; without --task, check uses the only open packet" \
    "" \
    "Seats: @spec @gate @build @verify @audit @owner. Route aliases: planning=@spec coding=@build reviewing=@verify." \
    "Exit codes: 0 ok; 1 invalid input, refused (lock busy, end of input, unwritable) or usage — nothing written;" \
    "            2 seats.json written but the roster was not rendered; 3 roster markers unbalanced (nothing written);" \
    "            130 interrupted (if 'seats.json written' was printed, run render)."
}

fail() {
  printf 'agent-seats: ERROR: %s\n' "$*" >&2
  exit 1
}

# Bash 3.2: read -d '' returns non-zero at EOF, hence the || true.
read -r -d '' SEATS_PY <<'PY' || true
import json
import os
import pathlib
import re
import stat
import sys

SEATS_FILE = pathlib.Path(os.environ["SEATS_FILE"])
LEGACY = pathlib.Path(os.environ["LEGACY_PROFILES"])
AGENTS_MD = pathlib.Path(os.environ["AGENTS_MD"])
PROJECT_ROOT_ENV = os.environ.get("AGENT_SEATS_PROJECT_ROOT")
ROSTER_BEGIN = "<!-- BEGIN MANAGED: multi-agent-bootstrap:seat-roster -->"
ROSTER_END = "<!-- END MANAGED: multi-agent-bootstrap:seat-roster -->"
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
args = sys.argv[2:]
# model-overlap --quiet: the caller (the launcher) prints its own warning.
QUIET = cmd == "model-overlap" and "--quiet" in args
if QUIET:
    args = [a for a in args if a != "--quiet"]

SCHEMA = "agent-seats/v1"
HOSTS = ("claude", "codex", "gemini", "cursor", "windsurf", "human")
LAUNCHABLE = ("codex",)
# User-facing route names (resolve, set, model-overlap): planning opens @spec.
ROUTE_ALIASES = {"planning": "spec", "coding": "build", "reviewing": "verify"}
# Legacy model-profiles.json route fields: the old planning_* model was the
# pre-coding reviewer, so migration seeds @gate from it.
LEGACY_ROUTE_SEATS = {"planning": "gate", "coding": "build", "reviewing": "verify"}
SEAT_ORDER = ["spec", "gate", "build", "verify", "audit", "owner"]
SEAT_META = {
    "spec": {"tag": "@spec", "phase": "analysis", "duty": "analysis and specification"},
    "gate": {"tag": "@gate", "phase": "technical_review", "duty": "technical gate and plan"},
    "build": {"tag": "@build", "phase": "implementation", "duty": "build from the plan"},
    "verify": {"tag": "@verify", "phase": "verification", "duty": "verification review"},
    "audit": {"tag": "@audit", "phase": "cross_review", "duty": "independent cross-review"},
    "owner": {"tag": "@owner", "phase": "resolution", "duty": "final decision"},
}
# Duty text that earlier kit releases wrote; a seats.json that still carries it
# shows today's text, while a duty the user wrote stays.
KIT_DUTIES = {
    "gate": ("pre-coding technical review (blocking adequacy verdict)",),
    "build": ("bounded implementation",),
    "verify": ("final technical review",),
}
# Grammar: values that travel through launcher interfaces can never contain
# whitespace or delimiters.
MODEL_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/-]*")
EFFORT_RE = re.compile(r"[a-z][a-z0-9_-]*")
OCCUPANT_KEYS = ("model", "effort", "fallback_model", "fallback_effort")


def duty_of(seat, entry):
    duty = entry.get("duty")
    if not duty or duty in KIT_DUTIES.get(seat, ()):
        return SEAT_META[seat]["duty"]
    return duty


def is_model(v):
    return isinstance(v, str) and MODEL_RE.fullmatch(v) is not None


def is_effort(v):
    return isinstance(v, str) and EFFORT_RE.fullmatch(v) is not None
LEGACY_EFFORTS = ["none", "low", "medium", "high", "xhigh", "max"]
LEGACY_ROUTE_KEYS = ("planning_model", "coding_model", "reviewing_model",
                     "planning_fallback_model", "coding_fallback_model", "reviewing_fallback_model")
# The profile the old generator emitted by default. A legacy file equal to it
# carries no user decision, so seat defaults apply instead of migrating it.
LEGACY_BUNDLE_DEFAULT = {"reasoning_effort": "xhigh", "planning_model": "gpt-5.6-sol", "coding_model": "gpt-5.6-luna",
                         "reviewing_model": "gpt-5.6-sol", "planning_fallback_model": "gpt-5.6-terra",
                         "coding_fallback_model": "gpt-5.6-terra", "reviewing_fallback_model": "gpt-5.6-terra"}
DEFAULT_CATALOG = {
    "gpt-6.3-astra": {"host": "codex", "efforts": ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"], "default_effort": "xhigh"},
    "gpt-6-astra": {"host": "codex", "efforts": ["low", "medium", "high", "xhigh", "max", "ultra"], "default_effort": "ultra"},
    "gpt-5.6-luna": {"host": "codex", "efforts": ["low", "medium", "high", "xhigh", "max"], "default_effort": "xhigh"},
    "gpt-5.6-terra": {"host": "codex", "efforts": ["low", "medium", "high", "xhigh", "max", "ultra"], "default_effort": "xhigh"},
}
DEFAULT_CODEX = {"host": "codex", "model": "gpt-6.3-astra", "effort": "xhigh",
                 "fallback_model": "gpt-5.6-terra", "fallback_effort": "xhigh"}
DEFAULT_SEATS = {
    "spec": {"host": "claude"},
    "gate": DEFAULT_CODEX,
    "build": DEFAULT_CODEX,
    "verify": DEFAULT_CODEX,
    "audit": {"host": "claude"},
    "owner": {"host": "human"},
}


class SeatsError(Exception):
    def __init__(self, message, code=1):
        super().__init__(message)
        self.code = code


class Unread(SeatsError):
    """A record that could not be looked up, listed or read. It says nothing
    about what the record holds, so it is never a reason to write the record
    anew or to go on as if the record were missing."""


class NoAccess(str):
    """The error text of a read that the system refused. The file may be
    sound, unlike one whose content is not valid JSON."""


def out(message=""):
    print(message)


def warn(message):
    print(f"agent-seats: warn: {message}", file=sys.stderr)


def note(message):
    print(f"agent-seats: note: {message}", file=sys.stderr)


def escaped_path(path):
    """Keep refusal diagnostics to one safe, readable physical line."""
    text = str(path)
    result = []
    for char in text:
        code = ord(char)
        if char == "\\":
            result.append("\\\\")
        elif char == "\n":
            result.append("\\n")
        elif char == "\r":
            result.append("\\r")
        elif char == "\t":
            result.append("\\t")
        elif code < 0x20 or 0x7F <= code <= 0x9F:
            result.append(f"\\u{code:04x}")
        else:
            result.append(char)
    return "".join(result)


def lookup(path, follow=True):
    """The system's answer for a path: its stat result, or None when the
    system says that nothing is there (no such file, or a part of the path
    is not a folder). Every other failure is a SeatsError: something that
    cannot be looked up must never read as something that is missing. That
    holds for a link whose target is gone as well: with follow, the system
    reports it like a missing file, but something sits at the path and what
    it stands for cannot be reached. A file in a folder whose lock this
    command holds is looked up below the folder's descriptor (see held_in)."""
    fd, name = held_in(path)
    try:
        if fd is None:
            return os.stat(path) if follow else os.lstat(path)
        return os.stat(name, dir_fd=fd, follow_symlinks=follow)
    except (FileNotFoundError, NotADirectoryError):
        if follow:
            link = lookup(path, follow=False)
            if link is not None and stat.S_ISLNK(link.st_mode):
                raise Unread(f"cannot look up {escaped_path(path)}: it is a link that leads nowhere")
        return None
    except (OSError, ValueError) as exc:
        raise Unread(f"cannot look up {escaped_path(path)}: {getattr(exc, 'strerror', None) or exc}")


def kind_of(path, follow=True):
    """What sits at a path: None when nothing is there, else "dir", "file",
    "link" (only when follow is false) or "other". See lookup()."""
    found = lookup(path, follow)
    if found is None:
        return None
    if stat.S_ISDIR(found.st_mode):
        return "dir"
    if stat.S_ISREG(found.st_mode):
        return "file"
    return "link" if stat.S_ISLNK(found.st_mode) else "other"


def folders_there(*paths):
    """True when every path, given from the outermost one inward, is a
    folder; False at the first one where nothing is. Something else there (a
    file, a link that leads nowhere) is a SeatsError: it says nothing about
    what the folder would hold, and must never read as "no such packet",
    which is the answer that lets a seat start on the project roster."""
    for path in paths:
        kind = kind_of(path)
        if kind is None:
            return False
        if kind != "dir":
            raise SeatsError(f"{escaped_path(path)} is not a folder, so the packets cannot be looked up")
    return True


def packet_there(folder):
    """True when the packet folder is there, False when the task has no
    packet yet. See folders_there() for anything else at its path, at the
    task folder or at the folder above it."""
    return folders_there(folder.parent.parent, folder.parent, folder)


def configured_root():
    """Return the canonical project root selected for this invocation.

    The explicit root is an interface for generated targets and must be an
    absolute existing directory.  The installed script's own project remains
    the default when the variable is absent.
    """
    if PROJECT_ROOT_ENV is not None:
        if not PROJECT_ROOT_ENV or not os.path.isabs(PROJECT_ROOT_ENV):
            raise SeatsError("AGENT_SEATS_PROJECT_ROOT must be a non-empty absolute existing directory")
        root = pathlib.Path(PROJECT_ROOT_ENV)
    else:
        root = pathlib.Path(os.environ["AGENT_SEATS_PROJECT_ROOT"])
    try:
        root = root.resolve(strict=True)
    except (OSError, RuntimeError) as exc:
        raise SeatsError(f"AGENT_SEATS_PROJECT_ROOT is not a usable directory: {escaped_path(exc)}")
    if kind_of(root) != "dir":
        raise SeatsError(f"AGENT_SEATS_PROJECT_ROOT is not a directory: {escaped_path(root)}")
    return root


def canonical_destination(path, root):
    """Resolve an intended destination, including a missing final component."""
    raw = pathlib.Path(path)
    if not raw.is_absolute():
        raw = pathlib.Path.cwd() / raw
    try:
        resolved = raw.resolve(strict=False)
    except (OSError, RuntimeError) as exc:
        raise SeatsError(f"cannot resolve configured destination {escaped_path(raw)}: {escaped_path(exc)}")
    if resolved == root or root not in resolved.parents:
        raise SeatsError(
            f"configured destination outside project root: {escaped_path(raw)} "
            f"(root {escaped_path(root)})"
        )
    return resolved


def check_destinations():
    """Validate both configured write destinations before any project I/O."""
    root = configured_root()
    canonical_destination(SEATS_FILE, root)
    canonical_destination(AGENTS_MD, root)
    return root


def check_destination(path):
    return canonical_destination(path, configured_root())


def clone(value):
    return json.loads(json.dumps(value))


def default_document():
    return {
        "schema": SCHEMA,
        "catalog": {"models": clone(DEFAULT_CATALOG)},
        "seats": {seat: dict(SEAT_META[seat], occupant=clone(DEFAULT_SEATS[seat])) for seat in SEAT_ORDER},
    }


# The folders whose lock this command holds (a packet folder, the folder of
# the council journals), by absolute path, each with the descriptor the lock
# is on. See lock_packet().
HELD = {}
# The descriptors among them through which this command has changed a file.
WROTE = set()


def held_in(path):
    """(descriptor, name) for a file directly in a folder whose lock this
    command holds, else (None, None). The command reaches such a file
    through the descriptor: it is the file of the folder that is locked,
    whatever sits at the folder's path by now."""
    if HELD:
        folder, name = os.path.split(os.path.abspath(str(path)))
        if folder in HELD:
            return HELD[folder], name
    return None, None


def still_there(folder):
    """Stops the command when the folder at the path is no longer the one
    whose lock it holds: a copy took its place, it was moved away, or the
    path cannot be looked up. The lock then guards a folder that no other
    command reaches, so nothing read there decides anything and nothing more
    is written there. No check for a folder that is not held. The error
    says whether the command had changed a file there by then: that change
    is in the folder it locked, and the user looks at the packet before
    running the command again."""
    fd = HELD.get(os.path.abspath(str(folder)))
    if fd is None:
        return
    try:
        same = os.path.samestat(os.fstat(fd), os.stat(str(folder)))
    except OSError:
        same = False
    if not same:
        done = ("what this command wrote went into the folder it locked, and nothing more is written there: look "
                "at the packet before you run the command again" if fd in WROTE
                else "nothing was written there. Run the command again")
        raise SeatsError(f"{folder} is no longer the folder this command locked (it was replaced or cannot be "
                         f"looked up); {done}")


def read_bytes(path):
    """The bytes of a file. One in a folder whose lock this command holds is
    opened below the folder's descriptor (see held_in)."""
    fd, name = held_in(path)
    if fd is None:
        return pathlib.Path(path).read_bytes()
    with open(path, "rb", opener=lambda _path, flags: os.open(name, flags, dir_fd=fd)) as handle:
        return handle.read()


def read_json(path):
    """Return (document, error). error is None when the file parsed, and
    "missing" when nothing sits at the path. A read that the system refused
    gives a NoAccess text, and so does a link whose target is gone: such a
    file is there and cannot be read. Content that is not valid JSON, also
    when it is nested too deep to parse, gives a plain text."""
    try:
        return json.loads(read_bytes(path).decode("utf-8-sig")), None
    except (FileNotFoundError, NotADirectoryError):
        try:
            there = lookup(path, follow=False) is not None
        except SeatsError as exc:
            return None, NoAccess(str(exc))
        return None, NoAccess(f"cannot read {path}: it is a link that leads nowhere") if there else "missing"
    except OSError as exc:
        return None, NoAccess(f"cannot read {path}: {exc}")
    except UnicodeError as exc:
        return None, f"cannot read {path}: {exc}"
    except json.JSONDecodeError as exc:
        return None, f"malformed JSON in {path}: line {exc.lineno} column {exc.colno}"
    except (ValueError, RecursionError) as exc:
        return None, f"malformed JSON in {path}: {'nested too deep' if isinstance(exc, RecursionError) else exc}"


def migrate_legacy(doc):
    """Seed codex seats from a valid legacy model-profiles.json.
    Returns (source, notes): source is "legacy" when seats were seeded, or
    "defaults" when the legacy profile equals the old generator default (no user
    decision). Acceptance mirrors the old launcher: all seven v1 keys present,
    model ids and efforts within the grammar, reasoning_effort in the old set.
    Never produces an invalid document: unknown models and efforts are added
    to the catalog explicitly, with a note."""
    legacy, error = read_json(LEGACY)
    if error == "missing":
        return "defaults", []
    if error:
        raise SeatsError(f"legacy model-profiles.json is not usable: {error}")
    if not isinstance(legacy, dict) or legacy.get("schema") != "agent-model-profiles/v1":
        raise SeatsError("legacy model-profiles.json is not agent-model-profiles/v1")
    default_profile = legacy.get("default_profile")
    if not isinstance(default_profile, str) or not default_profile:
        raise SeatsError("legacy model-profiles.json default_profile must be a non-empty string; fix it, or delete the file and run scripts/agent-seats.sh reset")
    profiles = legacy.get("profiles") or {}
    profile = profiles.get(default_profile) if isinstance(profiles, dict) else None
    if not isinstance(profile, dict):
        raise SeatsError("legacy model-profiles.json has no usable default profile")
    notes = []
    for key in ("reasoning_effort",) + LEGACY_ROUTE_KEYS:
        value = profile.get(key)
        if not isinstance(value, str) or not value:
            raise SeatsError(f"legacy model-profiles.json: profile '{legacy.get('default_profile')}' is missing required field '{key}'; fix it, or delete the file and run scripts/agent-seats.sh reset")
    base_effort = profile["reasoning_effort"]
    seat_defaults = {}

    def allowed_effort(raw, label, seat, fallback=False):
        """Efforts outside the old launcher set are kept in the diagnostic note
        only; the seat default applies instead of failing the migration."""
        if raw in LEGACY_EFFORTS:
            return raw
        default = DEFAULT_SEATS[seat]
        value = default.get("fallback_effort" if fallback else "effort") or default.get("effort")
        notes.append(f"legacy {label} effort {raw!r} is outside {', '.join(LEGACY_EFFORTS)}; the seat default '{value}' applies")
        return value
    for key in LEGACY_ROUTE_KEYS:
        if not is_model(profile[key]):
            raise SeatsError(f"legacy model-profiles.json: invalid model id for '{key}'")
    extra_effort_keys = [k for k in profile if k.endswith("_reasoning_effort") and k != "reasoning_effort"]
    if not extra_effort_keys and all(profile.get(k) == v for k, v in LEGACY_BUNDLE_DEFAULT.items()):
        return "defaults", ["legacy model-profiles.json equals the old generator default (no user customization); seat defaults apply. seats.json is authoritative; the legacy file can be deleted"]
    models = doc["catalog"]["models"]

    def ensure(model, effort):
        if not is_model(model):
            raise SeatsError(f"legacy model id is not usable: {model!r}")
        if not is_effort(effort):
            raise SeatsError(f"legacy effort is not usable for {model}: {effort!r}")
        spec = models.get(model)
        if spec is None:
            spec = {"host": "codex", "efforts": list(LEGACY_EFFORTS), "default_effort": effort}
            models[model] = spec
            notes.append(f"catalog: added {model} from legacy model-profiles.json (efforts {', '.join(LEGACY_EFFORTS)}; default {effort})")
        if effort not in spec["efforts"]:
            spec["efforts"].append(effort)
            notes.append(f"catalog: {model} gains effort '{effort}' declared by the legacy profile")

    for route, seat in LEGACY_ROUTE_SEATS.items():
        model = profile[f"{route}_model"]
        effort = allowed_effort(profile.get(f"{route}_reasoning_effort", base_effort), f"{route} reasoning_effort", seat)
        ensure(model, effort)
        occ = {"host": "codex", "model": model, "effort": effort}
        fallback = profile[f"{route}_fallback_model"]
        fallback_effort = allowed_effort(profile.get(f"{route}_fallback_reasoning_effort", base_effort), f"{route} fallback reasoning_effort", seat, fallback=True)
        ensure(fallback, fallback_effort)
        occ["fallback_model"] = fallback
        occ["fallback_effort"] = fallback_effort
        doc["seats"][seat]["occupant"] = occ
        notes.append(f"{SEAT_META[seat]['tag']}: seeded from legacy route '{route}'")
    return "legacy", notes


def model_spec(models, mid):
    """Catalog entry for mid, or None when absent or not an object. Callers must
    never dereference a raw catalog value: a hand-edited seats.json can hold a
    string, list or boolean there (gate attempt 3, F2)."""
    if not isinstance(models, dict):
        return None
    spec = models.get(mid)
    return spec if isinstance(spec, dict) else None


def catalog_default_effort(models, mid):
    """Return a catalog default only for a typed model identifier.

    Repair mode intentionally starts from structurally sound but semantically
    invalid documents. Do not pass a hand-edited list/dict/bool through dict
    lookup while rebuilding an occupant; validation below will report it and
    keep the original file untouched.
    """
    if not is_model(mid):
        return None
    spec = model_spec(models, mid)
    return spec.get("default_effort") if spec is not None else None


def validate(doc):
    errors, warnings = [], []
    if not isinstance(doc, dict) or doc.get("schema") != SCHEMA:
        return [f"schema must be {SCHEMA}"], warnings
    for key in doc:
        if key not in ("schema", "catalog", "seats"):
            errors.append(f"unknown top-level key {key!r} (allowed: schema, catalog, seats)")
    catalog = doc.get("catalog")
    if isinstance(catalog, dict):
        for key in catalog:
            if key != "models":
                errors.append(f"unknown catalog key {key!r} (allowed: models)")
    models = catalog.get("models") if isinstance(catalog, dict) else None
    if not isinstance(models, dict) or not models:
        errors.append("catalog.models must be a non-empty object")
        models = {}
    for mid, spec in models.items():
        if not is_model(mid):
            errors.append(f"catalog model id {mid!r} violates the model grammar [A-Za-z0-9][A-Za-z0-9._:/-]*")
            continue
        if not isinstance(spec, dict) or spec.get("host") not in HOSTS:
            errors.append(f"catalog model {mid}: host must be one of {', '.join(HOSTS)}")
            continue
        for key in spec:
            if key not in ("host", "efforts", "default_effort"):
                errors.append(f"catalog model {mid}: unknown key {key!r} (allowed: host, efforts, default_effort)")
        efforts = spec.get("efforts")
        if not isinstance(efforts, list) or not efforts or not all(is_effort(e) for e in efforts):
            errors.append(f"catalog model {mid}: efforts must be a non-empty array matching [a-z][a-z0-9_-]*")
        elif spec.get("default_effort") not in efforts:
            errors.append(f"catalog model {mid}: default_effort must be one of its efforts")
        elif len(set(efforts)) != len(efforts):
            warnings.append(f"catalog model {mid}: efforts lists duplicates")
    seats = doc.get("seats")
    if not isinstance(seats, dict):
        return errors + ["seats must be an object"], warnings
    for seat in seats:
        if seat not in SEAT_ORDER:
            errors.append(f"unknown seat {seat!r} (allowed: {', '.join(SEAT_ORDER)})")
    for seat in SEAT_ORDER:
        entry = seats.get(seat)
        if not isinstance(entry, dict):
            errors.append(f"seat {seat}: missing")
            continue
        meta = SEAT_META[seat]
        for key in entry:
            if key not in ("tag", "phase", "duty", "occupant"):
                errors.append(f"seat {seat}: unknown key {key!r} (allowed: tag, phase, duty, occupant)")
        if entry.get("tag") != meta["tag"] or entry.get("phase") != meta["phase"]:
            errors.append(f"seat {seat}: tag/phase are protocol constants ({meta['tag']}, {meta['phase']})")
        occ = entry.get("occupant")
        if not isinstance(occ, dict):
            errors.append(f"seat {seat}: occupant must be an object")
            continue
        for key in occ:
            if key != "host" and key not in OCCUPANT_KEYS:
                errors.append(f"seat {seat}: unknown occupant key {key!r} (allowed: host, {', '.join(OCCUPANT_KEYS)})")
        host = occ.get("host")
        if host not in HOSTS:
            errors.append(f"seat {seat}: occupant.host must be one of {', '.join(HOSTS)}")
            continue
        if seat == "owner" and host != "human":
            errors.append("seat owner: occupant.host must be human")
        # Every serialized field obeys the grammar whatever the host (resolve emits them all).
        for key in OCCUPANT_KEYS:
            if key in occ and occ[key] is not None and not (is_model(occ[key]) if "model" in key else is_effort(occ[key])):
                errors.append(f"seat {seat}: occupant.{key} {occ[key]!r} violates the grammar")
        if occ.get("fallback_effort") is not None and occ.get("fallback_model") is None:
            errors.append(f"seat {seat}: fallback_effort without fallback_model")
        if host in LAUNCHABLE:
            for key, ekey in (("model", "effort"), ("fallback_model", "fallback_effort")):
                mid = occ.get(key)
                if key == "fallback_model" and mid is None:
                    warnings.append(f"seat {seat}: no fallback model; CODEX_USE_FALLBACK launches will be refused")
                    continue
                if not is_model(mid):
                    errors.append(f"seat {seat}: occupant.{key} is required for host {host} and must match the model grammar")
                    continue
                if mid not in models:
                    errors.append(f"seat {seat}: model {mid} is not in catalog.models")
                    continue
                spec = model_spec(models, mid)
                if spec is None:
                    errors.append(f"seat {seat}: catalog entry for {mid} must be an object, not {type(models.get(mid)).__name__}")
                    continue
                if spec.get("host") != host:
                    errors.append(f"seat {seat}: model {mid} belongs to host {spec.get('host')}, not {host}")
                eff = occ.get(ekey)
                supported = [e for e in (spec.get("efforts") or []) if isinstance(e, str)] if isinstance(spec.get("efforts"), list) else []
                if not isinstance(eff, str) or eff not in supported:
                    errors.append(f"seat {seat}: {ekey} '{eff}' is not supported by {mid} (supported: {', '.join(supported)})")
        elif occ.get("model"):
            warnings.append(f"seat {seat}: host {host} is host-controlled; model '{occ.get('model')}' is informational only")
    def occupant_of(seat):
        entry = seats.get(seat)
        occ = entry.get("occupant") if isinstance(entry, dict) else None
        return occ if isinstance(occ, dict) else {}

    for reviewer in ("gate", "verify"):
        oa = occupant_of(reviewer)
        ob = occupant_of("build")
        if oa.get("host") == "codex" and ob.get("host") == "codex":
            # Primary models only: fallbacks are capacity substitutes, not the
            # review authority, so a shared fallback is not a conflict.
            if oa.get("model") and oa.get("model") == ob.get("model"):
                warnings.append(f"{SEAT_META[reviewer]['tag']} and @build share the primary model {oa.get('model')}: review independence is by session only; a fact for @audit, not an authorization")
    return errors, warnings


OVERLAP_PAIRS = {"build": ("gate", "verify"), "verify": ("build",)}


def model_overlap(doc, seat, model):
    """Other seats whose codex occupant uses `model` as primary model (facts for @audit)."""
    found = []
    for other in OVERLAP_PAIRS.get(seat, ()):
        occ = doc["seats"][other]["occupant"]
        if occ.get("host") == "codex" and occ.get("model") == model:
            found.append(other)
    return found


def roster_check(path):
    p = pathlib.Path(path)
    try:
        data = p.read_bytes().replace(b"\r\n", b"\n")
    except OSError as exc:
        raise SeatsError(f"cannot read {path}: {exc}")
    begin, end = ROSTER_BEGIN.encode("utf-8"), ROSTER_END.encode("utf-8")
    nb, ne = data.count(begin), data.count(end)
    if nb != 1 or ne != 1 or data.index(begin) > data.index(end):
        raise SeatsError(f"seat roster block markers in {path} are missing or unbalanced (BEGIN={nb}, END={ne}); run scripts/agent-seats.sh render")
    return data[data.index(begin):data.index(end) + len(end)]


def occupant_text(occ):
    host = occ.get("host", "?")
    if host in LAUNCHABLE:
        text = f"{host} {occ.get('model')} @ {occ.get('effort')}"
        if occ.get("fallback_model"):
            text += f" (fallback {occ.get('fallback_model')} @ {occ.get('fallback_effort')})"
        else:
            text += " (no fallback)"
        return text
    if host == "human":
        return "human (user)"
    return f"{host} (host-controlled model)"


def roster_lines(doc):
    return [f"- `{doc['seats'][s]['tag']}` · {doc['seats'][s]['phase']} · {occupant_text(doc['seats'][s]['occupant'])}" for s in SEAT_ORDER]


def print_roster(doc, title):
    out(title)
    for line in roster_lines(doc):
        out(line)


def report(errors, warnings):
    for w in warnings:
        warn(w)
    for e in errors:
        print(f"agent-seats: ERROR: {e}", file=sys.stderr)


def write_atomic(path, data, new_mode=0o666):
    """Write bytes via a sibling temp file + rename so readers never see a
    truncated file and a failed write leaves the old content intact. A file
    in a folder whose lock this command holds is written through the
    folder's descriptor (see write_held). new_mode: the permission bits of a
    file that was not there, before the umask; only for such a held file."""
    path = pathlib.Path(path)
    check_destination(path)
    fd, name = held_in(path)
    if fd is not None:
        return write_held(fd, name, path, data, new_mode)
    path = pathlib.Path(os.path.realpath(path))  # write through symlinks, never replace the link
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    before = lookup(path)
    if before is not None and not os.access(path, os.W_OK):
        # honour a read-only file instead of renaming over it
        raise PermissionError(f"[Errno 13] Permission denied (read-only): '{path}'")
    try:
        mode = before.st_mode & 0o7777 if before is not None else None
        with open(tmp, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        if mode is not None:
            os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass


def write_held(fd, name, path, data, new_mode):
    """write_atomic for a file directly in a folder whose lock this command
    holds. Every step goes through the folder's descriptor, so the file
    lands in the folder that is locked and nowhere else. Refused once
    another folder sits at the folder's path (the write would go where no
    other command looks), and for a link: such a file is a plain file.
    path: the file's path, for messages."""
    still_there(path.parent)
    before = lookup(path, follow=False)
    if before is not None and stat.S_ISLNK(before.st_mode):
        raise SeatsError(f"{path} is a link; it must be a plain file")
    if before is not None and not os.access(name, os.W_OK, dir_fd=fd):
        # honour a read-only file instead of renaming over it
        raise PermissionError(f"[Errno 13] Permission denied (read-only): '{path}'")
    tmp = f".{name}.{os.getpid()}.tmp"
    try:
        handle = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, new_mode, dir_fd=fd)
        with open(handle, "wb") as fh:
            fh.write(data)
            fh.flush()
            if before is not None:
                os.fchmod(fh.fileno(), before.st_mode & 0o7777)
            os.fsync(fh.fileno())
        os.replace(tmp, name, src_dir_fd=fd, dst_dir_fd=fd)
        WROTE.add(fd)
    finally:
        try:
            os.unlink(tmp, dir_fd=fd)
        except FileNotFoundError:
            pass


SAVED = {"seats": False}


def save(doc):
    check_destination(SEATS_FILE)
    errors, _ = validate(doc)
    if errors:
        report(errors, [])
        raise SeatsError("refusing to write an invalid seats.json")
    try:
        SEATS_FILE.parent.mkdir(parents=True, exist_ok=True)
        write_atomic(SEATS_FILE, (json.dumps(doc, indent=2) + "\n").encode("utf-8"))
    except OSError as exc:
        raise SeatsError(f"cannot write {SEATS_FILE}: {exc}; nothing written")
    SAVED["seats"] = True


def load_current():
    """Current seats.json or a SeatsError with guidance. Legacy is never consulted here."""
    doc, error = read_json(SEATS_FILE)
    if error == "missing":
        raise SeatsError(f"{SEATS_FILE} is missing; run scripts/agent-seats.sh init (or wizard --yes)")
    if error:
        raise SeatsError(f"{error}; fix it by hand or run scripts/agent-seats.sh reset")
    return doc


def structural_errors(doc):
    """Errors that make the document unusable as a starting point for set."""
    if not isinstance(doc, dict) or doc.get("schema") != SCHEMA:
        return [f"schema must be {SCHEMA}"]
    seats = doc.get("seats")
    if not isinstance(seats, dict):
        return ["seats must be an object"]
    errs = []
    for seat in SEAT_ORDER:
        entry = seats.get(seat)
        if not isinstance(entry, dict) or not isinstance(entry.get("occupant"), dict):
            errs.append(f"seat {seat}: missing or occupant is not an object")
    catalog = doc.get("catalog")
    models = catalog.get("models") if isinstance(catalog, dict) else None
    if not isinstance(models, dict):
        errs.append("catalog.models must be an object")
    else:
        for mid, spec in models.items():
            if not isinstance(spec, dict):
                errs.append(f"catalog.models[{mid!r}] must be an object, not {type(spec).__name__}")
    return errs


def proposal(repairing=False):
    """Lifecycle: valid seats.json -> itself; missing -> legacy migration when a
    legacy profile exists, else defaults; malformed seats.json -> error.
    repairing=True (set) accepts a structurally sound but invalid file so the
    result can be validated instead."""
    doc, error = read_json(SEATS_FILE)
    if error is None:
        errors, _ = validate(doc)
        if errors and repairing and not structural_errors(doc):
            for e in errors:
                warn(f"current seats.json: {e}")
            return doc, "current", []
        if errors:
            report(errors, [])
            raise SeatsError("current seats.json is invalid; fix it by hand, repair the offending seat with set, or run reset")
        return doc, "current", []
    if error != "missing":
        raise SeatsError(f"{error}; run scripts/agent-seats.sh reset to start over")
    doc = default_document()
    if kind_of(LEGACY) is not None:
        source, notes = migrate_legacy(doc)
        return doc, source, notes
    return doc, "defaults", []


def render_block_bytes(doc, newline):
    lines = [ROSTER_BEGIN] + roster_lines(doc) + [ROSTER_END]
    return newline.join(lines).encode("utf-8")


def render(doc):
    """Replace exactly one balanced roster block or append one; every byte
    outside the block is preserved. Unbalanced markers -> exit 3, no write."""
    check_destination(AGENTS_MD)
    roster_kind = kind_of(AGENTS_MD)
    if roster_kind is None:
        raise SeatsError(f"{AGENTS_MD} is missing; cannot render the seat roster")
    if roster_kind != "file":
        raise SeatsError(f"{AGENTS_MD} is not a regular file; cannot render the seat roster")
    try:
        data = AGENTS_MD.read_bytes()
    except OSError as exc:
        raise SeatsError(f"cannot read {AGENTS_MD}: {exc}")
    newline = "\r\n" if b"\r\n" in data else "\n"
    begin, end = ROSTER_BEGIN.encode("utf-8"), ROSTER_END.encode("utf-8")
    nb, ne = data.count(begin), data.count(end)
    if nb == 0 and ne == 0:
        section = ("" if data.endswith(newline.encode("utf-8")) or not data else newline) + newline + "## Seat Roster" + newline + newline
        new = data + section.encode("utf-8") + render_block_bytes(doc, newline) + newline.encode("utf-8")
    elif nb == 1 and ne == 1 and data.index(begin) < data.index(end):
        start = data.index(begin)
        stop = data.index(end) + len(end)
        new = data[:start] + render_block_bytes(doc, newline) + data[stop:]
    else:
        raise SeatsError(f"seat roster markers in {AGENTS_MD} are unbalanced (BEGIN={nb}, END={ne}); repair the markers by hand, then rerun render", code=3)
    if new != data:
        try:
            write_atomic(AGENTS_MD, new)
        except OSError as exc:
            raise SeatsError(f"cannot write {AGENTS_MD}: {exc}")
        out("agent-seats: rendered seat roster into AGENTS.md")
    else:
        out("agent-seats: seat roster already current in AGENTS.md")


def write_and_render(doc, title):
    save(doc)
    print_roster(doc, title)
    try:
        render(doc)
    except SeatsError as exc:
        print(f"agent-seats: ERROR: seats.json was written but the roster was NOT rendered: {exc}", file=sys.stderr)
        raise SeatsError(str(exc), code=2)
    except Exception as exc:  # noqa: BLE001 - the configuration is effective; report the stale roster
        print(f"agent-seats: ERROR: seats.json was written but the roster was NOT rendered: {exc}", file=sys.stderr)
        raise SeatsError(str(exc), code=2)


def seat_from_arg(value):
    key = value.lstrip("@")
    key = ROUTE_ALIASES.get(key, key)
    if key not in SEAT_META:
        raise SeatsError(f"unknown seat or route: {value}")
    return key


SET_OPTIONS = ("host", "model", "effort", "fallback_model", "fallback_effort")


def parse_opts(tokens):
    opts = {}
    it = iter(tokens)
    for token in it:
        if token == "--no-fallback":
            opts["no_fallback"] = True
            continue
        if token.startswith("--"):
            key = token[2:].replace("-", "_")
            if key not in SET_OPTIONS:
                raise SeatsError(f"unknown option {token} (see --help)")
            try:
                value = next(it)
            except StopIteration:
                raise SeatsError(f"{token} requires a value")
            if not value or value.startswith("--"):
                raise SeatsError(f"{token} requires a non-empty value")
            opts[key] = value
        else:
            raise SeatsError(f"unexpected argument: {token}")
    if opts.get("no_fallback") and ("fallback_model" in opts or "fallback_effort" in opts):
        raise SeatsError("--no-fallback cannot be combined with --fallback-model/--fallback-effort")
    return opts


NO_ARG_COMMANDS = ("show", "validate", "suggest", "init", "reset", "render", "roster-block")


def validate_command_args():
    """Reject command-specific usage before taking a write lock or reading state."""
    if cmd in NO_ARG_COMMANDS:
        if args:
            raise SeatsError(f"{cmd} takes no arguments (see --help)")
        return
    if cmd == "wizard":
        if args not in ([], ["--yes"]):
            raise SeatsError("wizard accepts only --yes (see --help)")
        return
    if cmd == "set":
        if not args:
            raise SeatsError("set requires a seat")
        seat_from_arg(args[0])
        parse_opts(args[1:])
        return
    if cmd == "resolve":
        if len(args) != 1:
            raise SeatsError("resolve requires exactly one seat or route (see --help)")
        seat_from_arg(args[0])
        return
    if cmd == "model-info":
        if len(args) != 1 or not args[0]:
            raise SeatsError("model-info requires exactly one model id (see --help)")
        return
    if cmd == "roster-check":
        if len(args) != 1 or not args[0]:
            raise SeatsError("roster-check requires exactly one AGENTS.md path (see --help)")
        return
    if cmd in ("conflict", "model-overlap"):
        if len(args) != 2:
            raise SeatsError(f"{cmd} requires exactly a seat and a model (see --help)")
        seat_from_arg(args[0])
        if not is_model(args[1]):
            raise SeatsError(f"{cmd} model must match the model grammar (see --help)")
        return


def ask(prompt, default=""):
    # input(prompt) sends the prompt to stderr on a TTY (CPython stdio readline);
    # write it ourselves so menu and prompt share stdout and `2>/dev/null` cannot hide it.
    sys.stdout.write(prompt)
    sys.stdout.flush()
    try:
        answer = input()
    except EOFError:
        out("")
        raise SeatsError("wizard aborted (end of input); nothing written")
    answer = answer.strip()
    return answer if answer else default


def pick_number(answer, options, what):
    """Enter -> None (keep). A number in range -> index. Anything else -> exit 1."""
    if not answer:
        return None
    if answer.isdigit() and 1 <= int(answer) <= len(options):
        return int(answer) - 1
    raise SeatsError(f"invalid {what} choice {answer!r}: enter a number 1-{len(options)} or press Enter; nothing written")


def interactive_wizard(doc):
    models = doc["catalog"]["models"]
    codex_models = [m for m in models if (model_spec(models, m) or {}).get("host") == "codex"]
    host_map = {"1": "claude", "2": "codex", "3": "gemini", "4": "cursor", "5": "windsurf"}
    for seat in SEAT_ORDER:
        entry = doc["seats"][seat]
        occ = entry["occupant"]
        out("")
        out(f"{entry['tag']} — {duty_of(seat, entry)} (phase {entry['phase']})")
        out(f"  suggestion: {occupant_text(occ)}")
        if seat == "owner":
            out("  @owner is always the human user.")
            continue
        out("  hosts: 1) claude  2) codex  3) gemini  4) cursor  5) windsurf   [Enter = keep suggestion]")
        choice = ask("  host> ")
        if choice and choice not in host_map:
            raise SeatsError(f"invalid host choice {choice!r}: enter a number 1-5 or press Enter; nothing written")
        if choice in host_map and host_map[choice] != occ.get("host"):
            new_host = host_map[choice]
            if new_host == "codex":
                if not codex_models:
                    raise SeatsError("the catalog has no codex model; add one to catalog.models in docs/agent-configs/seats.json (no command edits the catalog). Nothing written")
                default = DEFAULT_SEATS[seat]
                if default.get("host") == "codex" and default["model"] in models and default.get("fallback_model", default["model"]) in models:
                    occ = clone(default)
                else:
                    occ = {"host": "codex", "model": codex_models[0], "effort": (model_spec(models, codex_models[0]) or {}).get("default_effort")}
            else:
                occ = {"host": new_host}
            entry["occupant"] = occ
        if entry["occupant"].get("host") != "codex":
            continue
        occ = entry["occupant"]
        for i, m in enumerate(codex_models, 1):
            spec = model_spec(models, m) or {}
            out(f"    {i}) {m}  efforts: {', '.join(spec['efforts'])}  default: {spec['default_effort']}")
        pick = pick_number(ask(f"  model [{occ.get('model')}]> "), codex_models, "model")
        if pick is not None:
            m = codex_models[pick]
            if m != occ.get("model"):
                occ["model"] = m
                occ["effort"] = (model_spec(models, m) or {}).get("default_effort")
        eff = ask(f"  effort [{occ.get('effort')}]> ")
        if eff:
            occ["effort"] = eff
        fb = ask(f"  fallback model number, or 'none' [{occ.get('fallback_model') or 'none'}]> ")
        if fb == "none":
            occ.pop("fallback_model", None)
            occ.pop("fallback_effort", None)
        elif pick_number(fb, codex_models, "fallback model") is not None:
            m = codex_models[int(fb) - 1]
            if m != occ.get("fallback_model"):
                occ["fallback_model"] = m
                occ["fallback_effort"] = (model_spec(models, m) or {}).get("default_effort")
        if occ.get("fallback_model"):
            fbe = ask(f"  fallback effort [{occ.get('fallback_effort')}]> ")
            if fbe:
                occ["fallback_effort"] = fbe
        errors, warnings = validate(doc)
        seat_errors = [e for e in errors if e.startswith(f"seat {seat}:")]
        if seat_errors:
            report(seat_errors, [])
            raise SeatsError("choice rejected; nothing written. Rerun the wizard")
    return doc


LOCK_FD = None


def no_file_locks(exc):
    """True when the error of a lock request says that the file system has no
    file locks: not supported, or no such call. It only chooses what the
    refusal says (see lock_refusal), the same as in agent-tier.py: no error
    of a lock request lets a command go on without the lock. An error with
    other causes as well (no locks left to give, a kind of object or of
    descriptor the request does not take, an I/O error, a stale handle) is a
    request that failed."""
    import errno
    return exc.errno in tuple(getattr(errno, name) for name in ("ENOTSUP", "EOPNOTSUPP", "ENOSYS")
                              if hasattr(errno, name))


def lock_refusal(folder, exc):
    """The error for a lock request on a folder that failed. A command that
    writes, or that decides on what it reads there, never goes on without
    the lock."""
    if no_file_locks(exc):
        return SeatsError(f"cannot lock {folder}: this file system has no file locks ({exc.strerror}). A command "
                          "that changes seats or a packet needs the lock; commands that only read still work. "
                          "Keep the project on a disk that has file locks")
    return SeatsError(f"cannot lock {folder}: the lock request failed ({exc.strerror or exc})")


def lock_for_write(wait_seconds=10.0):
    """One writer at a time: set/wizard/init/reset/render read-modify-write
    seats.json and AGENTS.md. flock on the config directory itself (no lock
    file, so ownership never matters); bounded wait instead of blocking behind
    an interactive wizard. Without the lock nothing is written, whatever
    kept it away: a folder that cannot be opened, a lock that stays busy, a
    request that fails or a file system without file locks."""
    global LOCK_FD
    import fcntl
    import time
    check_destinations()
    try:
        SEATS_FILE.parent.mkdir(parents=True, exist_ok=True)
        LOCK_FD = os.open(str(SEATS_FILE.parent), os.O_RDONLY)
    except OSError as exc:
        raise SeatsError(f"cannot open {SEATS_FILE.parent} for locking: {exc}")
    deadline = time.monotonic() + wait_seconds
    while True:
        try:
            fcntl.flock(LOCK_FD, fcntl.LOCK_EX | fcntl.LOCK_NB)
            check_destinations()
            return
        except BlockingIOError:
            if time.monotonic() >= deadline:
                raise SeatsError(f"another agent-seats write is in progress on {SEATS_FILE.parent} (waited {wait_seconds:.0f}s); retry")
            time.sleep(0.05)
        except OSError as exc:
            raise lock_refusal(SEATS_FILE.parent, exc)


def occupant_for(doc, seat, opts):
    """The occupant `set` writes for a seat of doc, from its options."""
    prev = doc["seats"][seat]["occupant"]
    host = opts.get("host") or prev.get("host")
    occ = {"host": host}
    if host not in LAUNCHABLE:
        inapplicable = [k for k in ("model", "effort", "fallback_model", "fallback_effort", "no_fallback") if k in opts]
        if inapplicable:
            raise SeatsError(f"host {host} is host-controlled; {', '.join('--' + k.replace('_', '-') for k in inapplicable)} do not apply; nothing written")
    if host in LAUNCHABLE:
        if "fallback_effort" in opts and not (opts.get("fallback_model") or prev.get("fallback_model")):
            raise SeatsError("--fallback-effort requires a fallback model; nothing written")
        models = doc["catalog"]["models"]
        occ["model"] = opts.get("model", prev.get("model"))
        if "effort" in opts:
            occ["effort"] = opts["effort"]
        elif prev.get("model") == occ["model"] and prev.get("effort"):
            occ["effort"] = prev["effort"]
        else:
            occ["effort"] = catalog_default_effort(models, occ["model"])
        if not opts.get("no_fallback"):
            fb = opts.get("fallback_model", prev.get("fallback_model"))
            if fb:
                occ["fallback_model"] = fb
                if "fallback_effort" in opts:
                    occ["fallback_effort"] = opts["fallback_effort"]
                elif prev.get("fallback_model") == fb and prev.get("fallback_effort"):
                    occ["fallback_effort"] = prev["fallback_effort"]
                else:
                    occ["fallback_effort"] = catalog_default_effort(models, fb)
    return occ


PACKET_SCHEMA = "agent-packet-seats/v1"
PACKET_KEYS = ("schema", "task", "seats", "history")
HISTORY_KEYS = ("at", "by", "change", "from", "to", "reason")
TASK_ID = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*")
BY_RE = re.compile(r"user|@[a-z][a-z0-9-]*")
PRESETS = ("project", "claude", "codex")
# The seats a tier's flow uses (the seat contracts' "Flow by tier").
TIER_SEATS = {"small": ("spec", "build"), "medium": ("spec", "build", "verify"),
              "large": ("spec", "gate", "build", "verify", "audit")}
HOST_NAMES = {"claude": "Claude", "codex": "Codex", "human": "You"}
PACKET_COMMANDS = ("use", "history", "check", "handoff", "open-packet", "saved-start", "tier-line", "close-line")


def take_opts(tokens, names):
    """Pull `--name value` pairs for the given names; the other tokens keep their order."""
    opts, rest, it = {}, [], iter(tokens)
    for token in it:
        key = token[2:].replace("-", "_") if token.startswith("--") else None
        if key not in names:
            rest.append(token)
            continue
        try:
            value = next(it)
        except StopIteration:
            raise SeatsError(f"{token} requires a value")
        if key in opts:
            raise SeatsError(f"{token} is given twice")
        opts[key] = value
    return opts, rest


def tasks_dir():
    return configured_root() / ".agents" / "tasks"


def task_folder(task):
    if task == "active" or not TASK_ID.fullmatch(task or ""):
        raise SeatsError(f"task id must be lowercase letters, digits and single dashes, like fix-logout (got: {task!r})")
    return tasks_dir() / task


def utc_now():
    import datetime
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def packet_closed(folder):
    """Whether the packet's tier record or its state says closed. A file of
    the two that exists and cannot be read as a JSON object is a SeatsError:
    it may be the one that says closed."""
    for name in ("tier.json", "state.json"):
        doc, error = read_json(folder / name)
        if error == "missing":
            continue
        if error or not isinstance(doc, dict):
            raise SeatsError(f"cannot tell whether the packet is closed: {error or name + ' is not a JSON object'}")
        if doc.get("status") == "closed":
            return True
    return False


def packet_names(root):
    """The names below the task root that are task ids, sorted; none when
    there is no task root. A root that cannot be looked up or listed is a
    SeatsError, and so is something that is no folder where the root or the
    folder above it belongs."""
    if not folders_there(root.parent, root):
        return []
    try:
        names = os.listdir(root)
    except FileNotFoundError:
        return []  # gone since the lookup: there are no packets
    except OSError as exc:
        raise SeatsError(f"cannot list {escaped_path(root)}: {exc.strerror or exc}")
    return sorted(name for name in names if TASK_ID.fullmatch(name))


def open_states():
    """(task, state) of every open packet, for a session that starts: it
    never guesses. A linked task root, packet or state file, a state that
    is not a small plain file holding a JSON object and a lookup that fails
    are each a SeatsError."""
    root = tasks_dir()
    if any(kind_of(p, follow=False) == "link" for p in (root, root.parent)):
        raise SeatsError("linked task root")
    for name in packet_names(root):
        folder = root / name
        path = folder / "state.json"
        if any(kind_of(p, follow=False) == "link" for p in (folder, path)):
            raise SeatsError("linked packet state")
        found = lookup(path) if kind_of(folder) == "dir" else None
        if found is None:
            continue
        if not stat.S_ISREG(found.st_mode) or found.st_size > 1024 * 1024:
            raise SeatsError("invalid packet state")
        doc, error = read_json(path)
        if error or not isinstance(doc, dict):
            raise SeatsError("invalid packet state")
        if doc.get("status") != "closed":
            yield name, doc


def lost_its_state(folder):
    """True when a packet folder without a state.json may still hold the open
    packet: its tier record is there and does not say what this rule reads
    (it is no JSON object, its status is neither open nor closed, or its
    history is no list of objects), or the record is open and the last move
    it holds is marked as cut off. That move wrote the phase to a state.json
    that is gone since, so the packet was under way. A folder with no tier
    record, with a closed one, or with an open one whose last move is whole
    (or that holds no move) is passed over, as before: it is no started
    packet."""
    record, problem = read_json(folder / "tier.json")
    if problem == "missing":
        return False
    if problem or not isinstance(record, dict):
        return True
    status, history = record.get("status"), record.get("history")
    if status == "closed":
        return False
    if status != "open" or not isinstance(history, list) or not all(isinstance(entry, dict) for entry in history):
        return True
    moves = [entry for entry in history if entry.get("event") == "advance"]
    return bool(moves) and moves[-1].get("applied") is False


def packet_survey():
    """The project's packets as a start without --task sees them: (open,
    unknown). open: the ids whose state.json reads as a JSON object that is
    not closed. unknown: the ids whose folder cannot be looked up, or whose
    state.json exists and cannot be read as a JSON object, unless the tier
    record shows the packet closed; and the ids without a state.json whose
    record shows a packet that was under way (see lost_its_state). Such a
    packet may be the open one, so it is never left out silently. Any other
    packet folder without a state.json is not a started packet."""
    root = tasks_dir()
    found, unknown = [], []
    for name in packet_names(root):
        folder = root / name
        try:
            if kind_of(folder) != "dir":
                continue
        except SeatsError:
            unknown.append(name)
            continue
        doc, error = read_json(folder / "state.json")
        if error == "missing":
            if lost_its_state(folder):
                unknown.append(name)
            continue
        if error or not isinstance(doc, dict):
            record, problem = read_json(folder / "tier.json")
            if problem or not isinstance(record, dict) or record.get("status") != "closed":
                unknown.append(name)
            continue
        if doc.get("status") != "closed":
            found.append(name)
    return found, unknown


def packet_choice(seat):
    """What a start without --task has to choose from: (open, left out).
    left out: the packets of unknown state, named only while they change the
    answer (with two or more readable open packets the project roster is
    followed whatever they are). A start of @build does not go on past
    them: the one it cannot read may be a large packet whose gate review
    does not count."""
    found, unknown = packet_survey()
    left_out = unknown if len(found) <= 1 else []
    if left_out and seat == "build":
        raise SeatsError(f"STOP. Cannot tell which packet @build is for: the state of {', '.join(left_out)} cannot be "
                         "read. Pass --task <id>, or restore the packet's records (where only state.json is missing, "
                         "scripts/agent-guard.sh tier set <tier> --task <id> writes a new one)")
    return found, left_out


def left_out_text(names):
    """The note for a start that goes on without the packets of unknown state."""
    return (f"the state of {', '.join(names)} cannot be read, so {'it is' if len(names) == 1 else 'they are'} "
            "left out; pass --task <id> to follow a packet's seats")


def project_doc():
    doc = load_current()
    errors, _ = validate(doc)
    if errors:
        report(errors, [])
        raise SeatsError("the project seats.json is invalid; run scripts/agent-seats.sh validate")
    return doc


def as_roster(project, occupants):
    """The project document with the packet's occupants, for validate() and the printers."""
    doc = clone(project)
    for seat in SEAT_ORDER:
        doc["seats"][seat]["occupant"] = clone(occupants[seat])
    return doc


def read_packet(task, project):
    """(document or None when the packet has no seats file, path)."""
    path = task_folder(task) / "seats.json"
    if kind_of(path, follow=False) == "link":
        raise SeatsError(f"{path} is a link; a packet's seats file must be a plain file")
    doc, error = read_json(path)
    if error == "missing":
        return None, path
    if isinstance(error, NoAccess):
        raise Unread(error)  # the file may be sound: nothing here says that it needs a repair
    repair = f"; scripts/agent-seats.sh use project --task {task} --reason TEXT rewrites it from the project roster"
    if error:
        raise SeatsError(error + repair)
    if not isinstance(doc, dict) or doc.get("schema") != PACKET_SCHEMA:
        raise SeatsError(f"{path}: schema must be {PACKET_SCHEMA}{repair}")
    problems = []
    if sorted(doc) != sorted(PACKET_KEYS):
        problems.append(f"the keys must be {', '.join(PACKET_KEYS)}")
    if doc.get("task") != task:
        problems.append(f"task must be {task}")
    seats = doc.get("seats")
    # Only the shape is required here: a catalog change must not lock a packet
    # (use project repairs it); occupants are checked on a change and at launch.
    if not isinstance(seats, dict) or sorted(seats) != sorted(SEAT_ORDER) or \
            not all(isinstance(v, dict) for v in seats.values()):
        problems.append(f"seats must hold one occupant for each of {', '.join(SEAT_ORDER)}")
    history = doc.get("history")
    if not isinstance(history, list) or not all(history_entry_ok(e) for e in history):
        problems.append(f"history must be a list of entries with {', '.join(HISTORY_KEYS)}: text in at, by, change "
                        "and reason, seat occupants in to, and null or seat occupants in from")
    if problems:
        raise SeatsError(f"{path} is invalid: " + "; ".join(problems) + repair)
    return doc, path


def history_entry_ok(entry):
    def occupants(value):
        return isinstance(value, dict) and all(isinstance(v, dict) for v in value.values())
    return (isinstance(entry, dict) and sorted(entry) == sorted(HISTORY_KEYS)
            and all(isinstance(entry[k], str) for k in ("at", "by", "change", "reason"))
            and occupants(entry["to"]) and (entry["from"] is None or occupants(entry["from"])))


def effective(task, project):
    """(occupants, packet document or None) for a task, or the project roster.
    A task with no packet folder yet (a new task) follows the project roster;
    something else at the folder's path is an error (see packet_there)."""
    if task and packet_there(task_folder(task)):
        doc, _ = read_packet(task, project)
        if doc is not None:
            return doc["seats"], doc
    return {s: project["seats"][s]["occupant"] for s in SEAT_ORDER}, None


def lock_packet(folder, wait_seconds=10.0):
    """Exclusive flock on the packet folder, the lock agent-tier.py takes.
    Without it the command stops before it reads the packet's records to
    decide or writes them, whatever kept the lock away: a folder that cannot
    be opened, a lock that stays busy, a request that fails or a file system
    without file locks. From here on the command reaches the files of the
    folder through the descriptor the lock is on (see held_in), and it stops
    when another folder sits at the path (see still_there)."""
    import errno
    import fcntl
    import time
    try:
        fd = os.open(str(folder), os.O_RDONLY)
    except OSError as exc:
        raise SeatsError(f"cannot open {folder} for locking: {exc.strerror}")
    deadline = time.monotonic() + wait_seconds
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except OSError as exc:
            if exc.errno not in (errno.EAGAIN, errno.EWOULDBLOCK, errno.EACCES):
                raise lock_refusal(folder, exc)
            if time.monotonic() >= deadline:
                raise SeatsError(f"another command still holds the packet {folder.name}; try again")
            time.sleep(0.05)
    HELD[os.path.abspath(str(folder))] = fd
    still_there(folder)
    return fd


def snapshot(task, project, by, reason):
    occupants = {s: clone(project["seats"][s]["occupant"]) for s in SEAT_ORDER}
    return {"schema": PACKET_SCHEMA, "task": task, "seats": occupants,
            "history": [{"at": utc_now(), "by": by, "change": "snapshot", "from": None,
                         "to": clone(occupants), "reason": reason}]}


def write_packet(path, doc):
    try:
        write_atomic(path, (json.dumps(doc, indent=2) + "\n").encode("utf-8"))
    except OSError as exc:
        raise SeatsError(f"cannot write {path}: {exc}; nothing written")


def occ_short(occ):
    host = occ.get("host", "?")
    return f"{host} ({occ.get('model')})" if host in LAUNCHABLE else host


def grouped(occupants):
    order = ["claude", "codex"] + [h for h in HOSTS if h not in ("claude", "codex", "human")] + ["human"]
    lines = []
    for host in order:
        seats = [s for s in SEAT_ORDER if occupants[s].get("host") == host]
        if seats:
            names = [f"@{s} ({occupants[s].get('model')} {occupants[s].get('effort')})" if host in LAUNCHABLE else f"@{s}"
                     for s in seats]
            lines.append(f"{HOST_NAMES.get(host, host)}: {' '.join(names)}")
    return lines


def tier_line(tier, occupants):
    line = f"Seats for {tier}: " + " → ".join(f"@{s} {occ_short(occupants[s])}" for s in TIER_SEATS[tier])
    return line + (", which plans, builds and verifies" if tier == "small" else "")


def facts(project, occupants):
    """Independence facts for @audit; they never block."""
    build = occupants["build"]
    same = [r for r in ("gate", "verify", "audit") if occupants[r].get("host") == build.get("host")]
    items = []
    if same:
        items.append(f"same_host @build {' '.join('@' + r for r in same)} ({build.get('host')})")
    if build.get("host") == "codex" and build.get("model"):
        overlap = model_overlap(as_roster(project, occupants), "build", build["model"])
        if overlap:
            items.append(f"model_overlap @build {' '.join('@' + o for o in overlap)}")
    return items


def preset_occupants(name, task, current, project):
    if name == "project":
        return {s: clone(project["seats"][s]["occupant"]) for s in SEAT_ORDER}
    result = {s: clone(current[s]) for s in SEAT_ORDER}
    if name == "claude":
        for s in SEAT_ORDER:
            if s != "owner":
                result[s] = {"host": "claude"}
        return result
    donor = next((clone(project["seats"][s]["occupant"]) for s in ("verify", "gate")
                  if project["seats"][s]["occupant"].get("host") == "codex"), None)
    for s in SEAT_ORDER:
        if s == "owner" or result[s].get("host") == "codex":
            continue
        if project["seats"][s]["occupant"].get("host") == "codex":
            result[s] = clone(project["seats"][s]["occupant"])
            continue
        if donor is None:
            raise SeatsError(f"the codex preset needs a Codex model for @{s}, and the project has neither @verify nor "
                             f"@gate on Codex; set it: scripts/agent-seats.sh set {s} --host codex --model <id> "
                             f"--task {task} --reason TEXT")
        result[s] = clone(donor)
    return result


def change_packet(task, by, reason, describe, compute):
    """Load (or snapshot) the packet under its lock, apply compute(current, project),
    append one history entry when anything changed, and write."""
    folder = task_folder(task)
    if kind_of(folder) != "dir":
        raise SeatsError(f"task {task} has no packet ({folder}); start it with scripts/agent-guard.sh tier set")
    if not reason.strip():
        raise SeatsError("--reason needs the user's words")
    if not BY_RE.fullmatch(by):
        raise SeatsError(f"--by must be user or a seat tag like @spec (got: {by!r})")
    lock_packet(folder)
    ensure_no_worker(folder)
    if packet_closed(folder):
        raise SeatsError(f"task {task} is closed; its seats no longer change")
    project = project_doc()
    try:
        doc, path = read_packet(task, project)
    except Unread:
        raise  # not a broken file: one that could not be read is never put aside and written anew
    except SeatsError:
        path = folder / "seats.json"
        if describe != "preset project" or kind_of(path, follow=False) == "link":
            raise
        return repair_packet(task, path, project, by, reason)
    if doc is None:
        doc = snapshot(task, project, by, "first change")
    current = doc["seats"]
    new = compute(current, project)
    errors, warnings = validate(as_roster(project, new))
    report(errors, warnings)
    if errors:
        raise SeatsError("the arrangement is invalid; nothing written")
    moved = [s for s in SEAT_ORDER if not same_seat(current[s], new[s])]
    frm = {s: current[s] for s in moved}
    to = {s: new[s] for s in moved}
    if not to:
        out(f"agent-seats: packet {task} already has that arrangement; nothing written")
        return 0
    doc["seats"] = new
    doc["history"].append({"at": utc_now(), "by": by, "change": describe, "from": clone(frm), "to": clone(to), "reason": reason})
    write_packet(path, doc)
    still_there(folder)
    out(f"Packet {task} seats ({describe}):")
    for line in grouped(new):
        out(f"- {line}")
    note("record the user's decision in the packet's user-decision.md")
    return 0


def repair_packet(task, path, project, by, reason):
    """use project on a broken packet file: keep it aside and start a new trail."""
    kept = path.with_name("seats.json.broken-" + utc_now().replace(":", "").replace("-", ""))
    # The caller holds the packet's lock: the file is put aside in the folder
    # that is locked, and only while that folder is still the one at the path.
    still_there(path.parent)
    fd, name = held_in(path)
    try:
        if fd is None:
            raise SeatsError(f"cannot move {path} aside: the packet's lock is not held; nothing written")
        os.replace(name, kept.name, src_dir_fd=fd, dst_dir_fd=fd)
    except OSError as exc:
        raise SeatsError(f"cannot move {path} aside: {exc}; nothing written")
    WROTE.add(fd)
    doc = snapshot(task, project, by, reason)
    doc["history"][0]["change"] = "repair"
    write_packet(path, doc)
    still_there(path.parent)
    out(f"Packet {task} seats (repaired from the project roster; the broken file is {kept.name}):")
    for line in grouped(doc["seats"]):
        out(f"- {line}")
    note("record the user's decision in the packet's user-decision.md")
    return 0


def same_seat(one, other):
    """Equal as a launcher reads them: a host-controlled seat is its host only."""
    def shape(occ):
        if occ.get("host") not in LAUNCHABLE:
            return {"host": occ.get("host")}
        return {k: v for k, v in occ.items() if v is not None}
    return shape(one) == shape(other)


def history_line(entry):
    details = ", ".join(f"@{s} {occ_short((entry['from'] or {}).get(s, {}))} -> {occ_short(occ)}"
                        for s, occ in entry["to"].items()) if entry["from"] is not None else "from the project roster"
    return f"{entry['at']} {entry['by']} {entry['change']}: {entry['reason']} ({details})"


# Handoffs are read-only navigation. Never interpolate packet prose, paths
# from state or previous verdicts into a command or a model prompt.
HANDOFF = {
    "spec": ("task gate implementation verify audit", "Amend the affected criteria and answer open gaps. Keep settled decisions."),
    "gate": ("task gate implementation", "Check the latest spec delta and open gaps. Update affected plan steps only. One verdict line, the word alone."),
    "build": ("task gate implementation verify audit", "Use the approved plan and target open findings. Own verification once."),
    "verify": ("task gate implementation verify audit", "Review the actual diff against criteria. Inspect the build report before retesting. One verdict line, the word alone."),
    "audit": ("task gate implementation verify audit", "Independently check decisions, coverage, contradictions and residual risk. One verdict line, the word alone."),
    "owner": ("task verify audit", "Resolve open questions and risks."),
}
ARTIFACTS = {
    "task": ("task.md", "## Specification revision", None),
    "gate": ("gate-review.md", "### Attempt", "## Pre-coding technical review"),
    "implementation": ("implementation.md", "## Implementation attempt", None),
    "verify": ("verify-review.md", "### Attempt", "## Final technical review"),
    "audit": ("audit-review.md", "## Cross-review attempt", None),
}


def checked_packet(task):
    """The folder of a task's packet. Refuses when the folder or one of the two
    folders above it is a link."""
    folder = task_folder(task)
    if any(kind_of(p, follow=False) == "link" for p in (folder.parent.parent, folder.parent, folder)):
        raise SeatsError("refusing a linked packet directory")
    return folder


def latest_location(folder, kind):
    """Where the latest entry of one of a packet's documents starts, as text
    for a hand-off line. For the three review kinds it falls back to the
    older shared review file when the seat's own file is absent. None when
    there is no such file; a link is named as unsafe and is not read."""
    name, heading, old_section = ARTIFACTS[kind]
    path = folder / name
    there = kind_of(path, follow=False)
    if there == "link":
        return name + " (unsafe link)"
    legacy = there is None and kind in ("gate", "verify", "audit")
    if legacy:
        path = folder / ("claude-review.md" if kind == "audit" else "codex-review.md")
        there = kind_of(path, follow=False)
    if there != "file":
        return None
    # The old combined Codex review has two independent Attempt sequences.
    active = not legacy or not old_section
    last, fence = None, None
    try:
        with path.open(encoding="utf-8-sig") as stream:
            for number, line in enumerate(stream, 1):
                text = line.strip()
                if fence:
                    if text.startswith(fence) and not text.strip(fence[0]):
                        fence = None
                    continue
                marker = re.match(r"(\x60{3,}|~{3,})", text)
                if marker:
                    fence = marker[1]
                elif legacy and old_section and text.startswith("## "):
                    active = text == old_section
                elif active and re.fullmatch(heading + r" [0-9]+\b.*", text):
                    last = number
    except (OSError, UnicodeError):
        return path.name + " (unreadable)"
    if last:
        return f"{path.name}:{last}"
    return path.name if not legacy or not old_section else None


def handoff_lines(task, seat):
    """The lines that tell a seat what to read first. They are gathered
    before anything is printed, so a lookup that fails stops the command
    before it says that the seat may start."""
    folder = checked_packet(task)
    kinds, action = HANDOFF[seat]
    if kind_of(folder) != "dir":
        return ["No packet yet. Check the request and tier before proceeding."]
    refs = [latest_location(folder, k) for k in kinds.split()]
    lines = ["Check state.json, scope and owner decisions first. Use the latest attempts and open findings."]
    if any(refs):
        lines.append("Latest sections to inspect: " + ", ".join(filter(None, refs)) + ".")
    # Keep the host prompt bounded even when a packet contains years of history.
    state = folder.parent.parent / "state"
    path = state / "evidence" / (task + ".json")
    if not any(kind_of(p, follow=False) == "link" for p in (state, path.parent, path)) and kind_of(path) == "file":
        data, error = read_json(path)
        name = data.get("report") if not error and isinstance(data, dict) else None
        if isinstance(name, str) and re.fullmatch(r"[a-z0-9-]+-(verify|report)\.json", name):
            lines.append(f"Prior evidence: .agents/state/{name}. Check the packet digest and log before reuse.")
    size = 0
    try:
        names = sorted(name for name in os.listdir(folder) if name.endswith(".md"))
    except OSError as exc:
        raise Unread(f"cannot list {escaped_path(folder)}: {exc.strerror or exc}")
    for found in (lookup(folder / name, follow=False) for name in names):
        if found is not None and stat.S_ISREG(found.st_mode):
            size += found.st_size
    if size > 131072:
        lines.append("Long packet. Read only current sections. Offer a fresh session if context is crowded.")
    lines.append(action + " Cite valid evidence by attempt. Recheck changed or uncertain inputs. Never inherit a verdict.")
    return lines


def handoff(task, seat):
    """Print the hand-off lines for a seat of a packet."""
    for line in handoff_lines(task, seat):
        out(line)


def ensure_no_worker(folder):
    """Refuse while the packet's run history shows a running worker, or cannot
    be read. A packet without a run history has none."""
    path = folder / "orchestration.json"
    if kind_of(path, follow=False) == "link":
        raise SeatsError("linked run history")
    runs, error = read_json(path)
    if error == "missing":
        return
    if error:
        kind = Unread if isinstance(error, NoAccess) else SeatsError
        raise kind(f"STOP. The packet's run history cannot be used ({error}). Check tier report before another "
                   "seat or roster change")
    if not isinstance(runs, list) or any(not isinstance(r, dict) or r.get("status") == "running" for r in runs):
        raise SeatsError("STOP. Check tier report before another seat or roster change")


def packet_mode(task):
    """The packet's tier record as the seat checks read it; {} when the
    packet has none. Its tier, status and mode decide whether a start is
    asked about at all, so a record that cannot be read, or whose value for
    one of them is none the tier script writes, is a SeatsError: it is never
    taken for a packet that needs no check."""
    folder = checked_packet(task)
    path = folder / "tier.json"
    if kind_of(path, follow=False) == "link":
        raise SeatsError("linked tier record")
    record, error = read_json(path)
    if error == "missing":
        return {}
    if error:
        raise (Unread if isinstance(error, NoAccess) else SeatsError)(f"invalid tier record: {error}")
    if not isinstance(record, dict):
        raise SeatsError(f"invalid tier record: {escaped_path(path)} is not a JSON object")
    if (record.get("declared") not in (None, "small", "medium", "large")
            or record.get("status") not in ("open", "closed")
            or record.get("mode", "standalone") not in ("standalone", "pending", "orchestrator")):
        raise SeatsError(f"invalid tier record: {escaped_path(path)} holds a tier, a status or a mode that the "
                         "tier script does not write")
    return record


# The states of a gate review that is not passed, as the tier script names them.
GATE_REVIEW_STATES = ("absent", "pending", "negative", "unclear", "outdated")


def build_gate(task, record=None, once=False):
    """Asks the tier script whether @build of this packet may start: None
    when it may, else one fixed word. Only a packet whose record reads as
    declared large and open is asked. The tier script decides, with the one
    reader of review files; no review text is read here. unchecked: the tier
    script could not be asked, and that stops the start as well. once (the
    hint at the start of a session): the packet's lock is tried once, and
    busy says that another command holds it and nothing was read."""
    record = packet_mode(task) if record is None else record
    if record.get("declared") != "large" or record.get("status") != "open":
        return None
    import subprocess
    try:
        done = subprocess.run([sys.executable, "-I", "-S", os.environ.get("SEATS_TIER", ""), "--root",
                               str(configured_root()), "build-gate", "--task", task] + (["--once"] if once else []),
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=30)
    except (OSError, ValueError, subprocess.SubprocessError):
        return "unchecked"
    word = done.stdout.decode("utf-8", "replace").strip()
    if done.returncode == 0 and word == "ok":
        return None
    words = GATE_REVIEW_STATES + ("state", "phase", "unreadable") + (("busy",) if once else ())
    return word if done.returncode == 1 and word in words else "unchecked"


def gate_stop(task, word):
    """The stop for a start of @build of a large packet whose gate review
    does not count. The text is fixed; the word comes from the tier script."""
    why = {"state": "state.json records that the spec is not sufficient",
           "phase": "state.json is missing or names no phase, so whether the packet's last move took place is not known",
           "unreadable": "a gate review file cannot be read",
           "unchecked": "the gate review could not be checked"}.get(word, f"the latest gate review is {word}")
    return (f"STOP. @build of large packet {task} starts on a @gate review that counts, and {why}. "
            f"Read scripts/agent-guard.sh tier report --task {task}")


def coordinating(tier, host):
    import hashlib
    sid = ((os.environ.get("CLAUDE_CODE_SESSION_ID") or os.environ.get("AGENT_HOST_SESSION_ID"))
           if host == "claude" else os.environ.get("CODEX_THREAD_ID"))
    return sid and tier.get("coordinator") == host + "-" + hashlib.sha256(sid.encode()).hexdigest()


def check_mode(task, seat=None, host=None):
    tier = packet_mode(task)
    if tier.get("mode") == "pending":
        raise SeatsError(f"STOP. Ask the user for standalone or orchestrator. Run tier mode <choice> --task {task}")
    if tier.get("mode") == "orchestrator":
        if os.environ.get("AGENT_SEAT_LAUNCH") == "manual":
            raise SeatsError("STOP. Dispatch from the coordinating conversation or explicitly switch to standalone")
        if seat in ("audit", "verify") and coordinating(tier, host):
            raise SeatsError("STOP. The coordinator cannot provide its own independent review")
    if not os.environ.get("CODEX_HARNESS_SESSION"):
        ensure_no_worker(checked_packet(task))


def direct_session(host):
    """Only validated identifiers and fixed messages go into session context."""
    states = open_states()
    first = next(states, None)
    if not first:
        out("No open packet. Confirm a tier before starting substantive work.")
        return
    if next(states, None):
        out("Several open packets. Ask the user to choose before resuming. Never select by recency.")
        return
    task, state = first
    tier = packet_mode(task)
    if tier.get("mode") == "pending":
        out(f"STOP. Ask the user for standalone or orchestrator. Run scripts/agent-guard.sh tier mode <choice> --task {task}.")
        return
    seat = next((key for key, meta in SEAT_META.items() if meta["phase"] == state.get("phase")), None)
    if (not seat or state.get("task_id", task) != task or state.get("status") not in ("open", "awaiting_user")
            or state.get("seat", "@" + seat) != "@" + seat):
        raise SeatsError("inconsistent task or phase")
    if seat == "owner":
        out(f"Packet {task} is in resolution. If awaiting_user, show the pending question first. Wait for the owner.")
        return
    if state["status"] != "open":
        raise SeatsError("invalid waiting state")
    project = project_doc()
    occupants, _ = effective(task, project)
    assigned = occupants[seat].get("host")
    expected = {"human": "user", "claude": "claude", "codex": "codex"}.get(assigned, "agent")
    if assigned not in HOSTS or state.get("owner", expected) != expected:
        raise SeatsError("inconsistent packet owner")
    if tier.get("mode") == "orchestrator":
        if coordinating(tier, host):
            out(f"You coordinate {task} in orchestrator mode. Read scripts/agent-guard.sh tier report --task {task}.")
            ensure_no_worker(checked_packet(task))
            if assigned == "codex":
                how = f".codex/codex-mode.sh @{seat} --task {task} --exec"
                if host == "codex":
                    how = (f"dispatch_seat(task={task}, seat=@{seat}) if available. "
                           f"Otherwise use {how} only outside the macOS sandbox")
                out(f"Only if approved and due, dispatch once. Use {how}. "
                    "Summarize the answer, evidence and unresolved issues. Never retry automatically.")
                return
            if seat in ("verify", "audit"):
                out(f"STOP. Hand @{seat} to an independent session.")
                return
    if assigned != host:
        out(f"If resuming {task}, STOP. @{seat} belongs to {assigned}. Give the user a manual handoff.")
        return
    if seat == "build":
        # A hint, not a start: it does not wait for a packet another command
        # holds. What it could not read is said as that, never as a review
        # that counts; a start of @build asks again and waits.
        stop = build_gate(task, tier, once=True)
        if stop == "busy":
            out(f"The gate review of large packet {task} was not checked: another command holds the packet. That is "
                f"no approval; a start of @build checks it. Read scripts/agent-guard.sh tier report --task {task}.")
        elif stop:
            out(gate_stop(task, stop) + ".")
            return
    lines = handoff_lines(task, seat)
    out(f"If resuming {task}, check @{seat} ({state['phase']}) against the live packet and seat contract.")
    for line in lines:
        out(line)


def evidence_basis(tokens):
    """Compare only declared inputs. Never bless a verdict or execute a recipe."""
    import fnmatch
    import hashlib
    import subprocess

    if "--" not in tokens:
        raise SeatsError("basis requires -- followed by the exact input files")
    i = tokens.index("--")
    opts, extra = take_opts(tokens[:i], ("task", "recipe", "environment", "against"))
    files = sorted(set(tokens[i+1:]))
    if (extra or not files or not opts.get("task")
            or any(opts.get(k, "").strip().lower() in ("", "unknown", "n/a", "none")
                   for k in ("recipe", "environment"))):
        raise SeatsError("basis needs --task, --recipe, --environment and files (see --help)")
    if "against" in opts and not re.fullmatch("[a-f0-9]{64}", opts["against"]):
        raise SeatsError("--against needs the earlier SHA-256 digest")
    task = opts["task"]
    root, folder = configured_root(), checked_packet(task)

    def plain(path):
        """Refuse anything but an existing regular file that is reached without a link."""
        if kind_of(path) != "file" or path.resolve(strict=True) != path:
            raise SeatsError("basis needs existing regular files without links")

    def digest(path):
        plain(path)
        h = hashlib.sha256()
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(131072), b""):
                h.update(chunk)
        return h.hexdigest()

    def capture(*argv):
        return subprocess.run(argv, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              check=True, stdin=subprocess.DEVNULL).stdout

    try:
        plain(folder / "state.json")
        state, error = read_json(folder / "state.json")
        if (error or not isinstance(state, dict) or state.get("task_id") != task
                or not re.fullmatch(r"(?:[a-f0-9]{40}|[a-f0-9]{64})", str(state.get("base_commit", "")))):
            raise SeatsError("cannot establish the packet and its full base_commit")
        # Scope, decisions and base matter even if the working tree did not change.
        decisions = folder / "user-decision.md"
        data = ["basis-v1", task, state["base_commit"], digest(folder / "task.md"),
                digest(decisions) if kind_of(decisions, follow=False) is not None else None, opts["recipe"], opts["environment"]]
        if capture("git", "rev-parse", "--show-prefix").strip():
            raise SeatsError("basis must use the repository root")
        policy = pathlib.Path(os.environ["SEATS_HOOK"])
        patterns = capture(str(policy), "no-scan-paths").decode().splitlines()
        if not patterns:
            raise SeatsError("missing no-scan policy")
        for name in files:
            path = pathlib.Path(name)
            if (path.is_absolute() or not path.parts or path.as_posix() != name or ".." in path.parts
                    or any(p.lower() in (".git", ".agents") for p in path.parts)
                    or any(fnmatch.fnmatchcase(name.lower(), pat.lower() + ("*" if pat.endswith("/") else ""))
                           for pat in patterns)):
                raise SeatsError("basis requires project-relative inputs outside no-scan paths")
            file = root / path
            data.append((name, digest(file), file.stat().st_mode))
        # Literal pathspecs include the staged blob even when unstaged edits
        # hide it. New untracked files already contribute their content above.
        index = capture("git", "--literal-pathspecs", "ls-files", "--stage", "-z", "--", *files)
        if any(not row.partition(b"\t")[0].endswith(b" 0") for row in index.split(b"\0") if row):
            raise SeatsError("unresolved index entries")
        data.append(hashlib.sha256(index).hexdigest())
    except (OSError, UnicodeError, RuntimeError, subprocess.CalledProcessError) as exc:
        raise SeatsError("cannot establish inputs, check packet, files, Git and no-scan policy") from exc
    key = hashlib.sha256(json.dumps(data, separators=(",", ":")).encode()).hexdigest()
    if "against" not in opts:
        out(key)
    elif key != opts["against"]:
        raise SeatsError("inputs changed: recheck the affected evidence")
    else:
        out("Declared inputs match. Check coverage and the original result independently.")
    return 0


SAVED_KEYS = ("mode", "flow", "seat", "task")
SAVED_WORD = re.compile(r"[a-z_]{1,32}")


def saved_start():
    """The Codex launcher's saved start (.codex-mode-lock in the project
    root): {key: value} for mode, flow, seat and task, each with the last
    value the file gives it, or None when no file is there. It is read once,
    so every field is of the same moment. A file that is there and cannot be
    read, is not text, or gives a field a value the launcher never writes is
    a SeatsError: a start that was saved must never read as none."""
    path = configured_root() / ".codex-mode-lock"
    try:
        text = path.read_text(encoding="utf-8")
    except (FileNotFoundError, NotADirectoryError):
        if lookup(path, follow=False) is not None:
            raise SeatsError(f"cannot read {escaped_path(path)}: it is a link that leads nowhere")
        return None
    except (OSError, UnicodeError) as exc:
        raise SeatsError(f"cannot read {escaped_path(path)}: {getattr(exc, 'strerror', None) or exc}")
    fields = {}
    for line in text.splitlines():
        key, equals, value = line.partition("=")
        if equals and key in SAVED_KEYS:
            fields[key] = value
    for key, value in fields.items():
        fine = (TASK_ID.fullmatch(value) and value != "active") if key == "task" else SAVED_WORD.fullmatch(value)
        if not fine:
            raise SeatsError(f"{escaped_path(path)} gives {key} a value the launcher never writes")
    return fields


def packet_main():
    """The commands that work on a packet: hand-off text, the choice of the
    open packet, the seat check before a start, the model-overlap check,
    the launcher's seat lookup, and the changes of a packet's roster."""
    task_opts = {"check": ("task", "reason", "by", "tier", "host"),
                 "open-packet": ("seat", "locked"), "saved-start": ()}.get(cmd, ("task", "reason", "by", "tier"))
    opts, rest = take_opts(args, task_opts)
    task = opts.get("task")
    if cmd == "handoff":
        if not task or len(rest) != 1 or len(opts) != 1:
            raise SeatsError("handoff needs one seat and --task <id>")
        handoff(task, seat_from_arg(rest[0]))
        return 0
    if cmd == "saved-start":
        # For the Codex launcher: its saved start, read once (see saved_start).
        if rest:
            raise SeatsError("saved-start takes no arguments")
        fields = saved_start()
        out("saved=no" if fields is None else "saved=yes")
        for key in SAVED_KEYS:
            if fields and key in fields:
                out(f"{key}={fields[key]}")
        return 0
    if cmd == "open-packet":
        # The packet a launch without --task is for. --locked: the packet the
        # launcher kept from its last start, used while its folder exists. A
        # value that is no task id, or something that is no folder at the
        # packet's path, is an error: it never falls back to another packet.
        if rest:
            raise SeatsError("open-packet takes only --seat <seat> and --locked <task>")
        locked = opts.get("locked")
        if locked is not None and packet_there(task_folder(locked)):
            out(locked)
            return 0
        found, left_out = packet_choice(seat_from_arg(opts["seat"]) if "seat" in opts else None)
        if left_out:
            note(left_out_text(left_out))
        if len(found) == 1:
            out(found[0])
        elif len(found) > 1:
            note(f"several open packets ({', '.join(found)}); pass --task <id> to use a packet's seats")
        return 0
    if cmd == "check":
        if len(rest) != 1 or opts.get("host") not in ("claude", "codex"):
            raise SeatsError("check needs a seat and --host claude|codex (see --help)")
        seat, host = seat_from_arg(rest[0]), opts["host"]
        if not task:
            # The launcher's rule: the only open packet, else the project roster.
            found, left_out = packet_choice(seat)
            task = found[0] if len(found) == 1 else None
            if left_out:
                out("note: " + left_out_text(left_out))
            if len(found) > 1:
                out(f"note: several open packets ({', '.join(found)}); pass --task <id> to follow a packet's seats")
        project = project_doc()
        occupants, doc = effective(task, project)
        has_packet = bool(task) and packet_there(task_folder(task))
        if has_packet:
            check_mode(task, seat, host)
        if task and not has_packet:
            where = f"the project roster (no packet {task} yet)"
        else:
            where = f"packet {task}" if task else "the project roster"
        occ = occupants[seat]
        if occ.get("host") == host:
            if has_packet and seat == "build":
                # Asked only once the seat is known to sit on this host.
                stop = build_gate(task)
                if stop:
                    raise SeatsError(gate_stop(task, stop))
            lines = handoff_lines(task, seat) if has_packet else []
            out(f"ok: @{seat} sits on {host} for {where}")
            for line in lines:
                out(line)
            return 0
        if occ.get("host") == "codex":
            there = f"open it with .codex/codex-mode.sh @{seat}" + (f" --task {task}" if task else "")
        else:
            there = f"open it on {occ.get('host')}"
        # A packet change needs the packet folder; before it exists only the project roster moves.
        move = (f"scripts/agent-seats.sh set {seat} --host {host}" + (" --model <id>" if host in LAUNCHABLE else "")
                + (f' --task {task} --reason "<your words>"' if has_packet else ""))
        out(f"STOP: @{seat} sits on {occ_short(occ)} for {where}, not on {host}; {there}, or move it with {move}")
        return 1
    if not task:
        raise SeatsError(f"{cmd} needs --task <id> (see --help)")
    task_folder(task)
    if cmd == "model-overlap":
        if len(rest) != 2 or not is_model(rest[1]):
            raise SeatsError("model-overlap requires a seat and a model (see --help)")
        project = project_doc()
        occupants, _ = effective(task, project)
        overlap = model_overlap(as_roster(project, occupants), seat_from_arg(rest[0]), rest[1])
        if overlap:
            out(",".join(overlap))
        return 0
    if cmd == "resolve":
        if len(rest) != 1:
            raise SeatsError("resolve requires exactly one seat or route (see --help)")
        if os.environ.get("AGENT_SEAT_LAUNCH") in ("manual", "coordinator"):
            check_mode(task)
        seat = seat_from_arg(rest[0])
        occupants, _ = effective(task, project_doc())
        occ = occupants[seat]
        if seat == "build" and os.environ.get("AGENT_SEAT_LAUNCH") == "manual" and occ.get("host") == "codex":
            # The launcher, started by hand, is about to open the seat.
            stop = build_gate(task)
            if stop:
                raise SeatsError(gate_stop(task, stop))
        for value in (seat, SEAT_META[seat]["tag"], SEAT_META[seat]["phase"], occ.get("host", ""), occ.get("model") or "",
                      occ.get("effort") or "", occ.get("fallback_model") or "", occ.get("fallback_effort") or ""):
            out(value)
        return 0
    if cmd in ("show", "history", "close-line"):
        if rest:
            raise SeatsError(f"{cmd} takes only --task (see --help)")
        project = project_doc()
        occupants, doc = effective(task, project)
        if cmd == "history":
            if doc is None:
                out(f"Packet {task} has no seats file; it follows the project roster.")
            for entry in (doc or {}).get("history", []):
                out(history_line(entry))
            return 0
        changes = len(doc["history"]) - 1 if doc else 0
        if cmd == "close-line":
            source = "" if doc else " (the project roster)"
            out(f"Seats at close{source}: " + " · ".join(grouped(occupants)) + f" ({changes} change{'' if changes == 1 else 's'})")
            return 0
        out(f"Packet {task} seats:" if doc else f"Packet {task} follows the project roster (no seats file yet):")
        for error in validate(as_roster(project, occupants))[0] if doc else []:
            warn(f"packet {task}: {error}; scripts/agent-seats.sh use project --task {task} repairs it")
        for line in grouped(occupants):
            out(f"- {line}")
        tier_doc, error = read_json(task_folder(task) / "tier.json")
        tier = tier_doc.get("declared") if error is None and isinstance(tier_doc, dict) else None
        if tier in TIER_SEATS:
            out(tier_line(tier, occupants))
        found = facts(project, occupants)
        out("Facts for @audit: " + ("; ".join(found) if found else "none"))
        out(f"Changes: {changes} (scripts/agent-seats.sh history --task {task})")
        return 0
    if cmd == "tier-line":
        if rest or opts.get("tier") not in TIER_SEATS:
            raise SeatsError("tier-line needs --task <id> --tier small|medium|large")
        folder = task_folder(task)
        if kind_of(folder) != "dir":
            raise SeatsError(f"task {task} has no packet ({folder})")
        by = opts.get("by", "user")
        lock_packet(folder)
        project = project_doc()
        doc, path = read_packet(task, project)
        if doc is None and not packet_closed(folder):
            doc = snapshot(task, project, by if BY_RE.fullmatch(by) else "user", "first tier set")
            write_packet(path, doc)
        still_there(folder)
        occupants = doc["seats"] if doc else {s: project["seats"][s]["occupant"] for s in SEAT_ORDER}
        out(tier_line(opts["tier"], occupants))
        # Who codes is the user's choice per task: say how to move @build.
        build_host = occupants["build"].get("host")
        other = "claude" if build_host == "codex" else "codex --model <id>"
        out(f"@build codes on {build_host}; the user can move it: scripts/agent-seats.sh set build --host {other} "
            f"--task {task} --reason \"<the user's words>\"")
        return 0
    if cmd == "use":
        if len(rest) != 1 or rest[0] not in PRESETS:
            raise SeatsError(f"use needs one preset: {', '.join(PRESETS)}")
        if "reason" not in opts:
            raise SeatsError("use --task needs --reason with the user's words")
        preset = rest[0]
        return change_packet(task, opts.get("by", "user"), opts["reason"], f"preset {preset}",
                             lambda current, project: preset_occupants(preset, task, current, project))
    if cmd == "set":
        if not rest:
            raise SeatsError("set requires a seat")
        seat = seat_from_arg(rest[0])
        set_opts = parse_opts(rest[1:])
        if "reason" not in opts:
            raise SeatsError("set --task needs --reason with the user's words")

        def compute(current, project):
            new = {s: clone(current[s]) for s in SEAT_ORDER}
            new[seat] = occupant_for(as_roster(project, current), seat, set_opts)
            return new
        return change_packet(task, opts.get("by", "user"), opts["reason"], f"seat {seat}", compute)
    raise SeatsError(f"{cmd} does not take --task")


# User-led review. Default preview is read-only. Journal commands never launch a model.
COUNCIL_LEVELS = ("light", "normal", "heavy")
COUNCIL_MENU = """Council · chọn số hoặc nhập tên
Loại     1 technical (3 senior cùng chuyên môn) · 2 hybrid (4 vai)
Lĩnh vực Nhập chuyên môn hoặc - cho hybrid
Mức      1 light · 2 normal · 3 heavy
Vòng     1–3, tối đa theo mức. Dừng ngay khi đủ bằng chứng.
Phiên    1 shared (chung) · 2 independent (độc lập, cần duyệt riêng)
Ví dụ    1 | Kotlin Coroutines | normal | 2 | 1"""


def council_packet(task):
    """Check the packet a council is asked about and gather what the council
    prompt needs from it. Refuses a state file that is missing, linked, too
    large or not this task's."""
    folder = checked_packet(task)
    path = folder / "state.json"
    found = lookup(path, follow=False)
    if found is None or not stat.S_ISREG(found.st_mode) or found.st_size > 1024 * 1024:
        raise SeatsError("missing or unsafe packet state")
    state, error = read_json(path)
    if (error or not isinstance(state, dict) or state.get("task_id") != task
            or state.get("status") not in ("open","closed","awaiting_user")):
        raise SeatsError("council needs a matching packet")
    seat = next((k for k, v in SEAT_META.items() if v["phase"] == state.get("phase")), None)
    if not seat and state.get("phase") != "closed":
        raise SeatsError("unknown packet phase")
    kinds = list(ARTIFACTS)
    refs = [latest_location(folder, k) for k in kinds]
    decisions = folder / "user-decision.md"
    sources = ["state.json"]
    if kind_of(decisions, follow=False) == "file":
        sources.append(decisions.name)
    return dict(task=task, seat="@" + seat if seat else None, phase=state["phase"],
                read=sources + [r for r in refs if r],
                return_to="independent")


def council_progress(schedule, events):
    # Each event describes an outcome supplied by the caller, never proof of a run.
    status, current, used = "preview", 1, set()
    for value in events:
        action, colon, detail = value.partition(":")
        detail = detail.strip().casefold()
        if status in ("done", "owner", "retired", "reconfirm"):
            raise SeatsError("council has stopped; no automatic retries")
        if action != "next" and colon:
            raise SeatsError("only next accepts a counterexample or evidence ID")
        if status == "paused":
            if action not in ("merge", "replace"):
                raise SeatsError("paused: choose merge or replace")
            status = "reconfirm" if action == "merge" else "retired"
        elif action == "pause":
            status = "paused"
        elif action in ("gap", "critical", "stop"):
            status = "owner"
        elif status in ("need_counterexample", "need_evidence"):
            if action != "next" or not detail or detail in used:
                raise SeatsError("a distinct counterexample or evidence ID is required")
            if status == "need_evidence" and not re.fullmatch(r"[\w./-]+[:#@-][\w./-]+", detail):
                raise SeatsError("name a new evidence reference, e.g. test-44 or Store.swift:18")
            used.add(detail)
            current += 1
            status = "review"
        elif action == "agree":
            status = "done"
        elif action == "conflict":
            status = ("owner" if current == len(schedule) else
                      "need_counterexample" if current == 1 else "need_evidence")
        else:
            raise SeatsError("invalid council event or round transition")
    return status, current


def council_line(value):
    if not value or not value.strip() or not value.isprintable() or len(value) > 2048:
        raise SeatsError("expected a nonempty line of at most 2048 characters")
    return value.strip()


def council_submit(record, opts):
    seat = opts.submit
    if record["status"] != "review" or seat not in record["pending"]:
        raise SeatsError("this contribution is not due")
    reviewer = "shared"
    if record["format"] == "independent":
        reviewer = council_line(opts.reviewer)
        for item in record["findings"]:
            if (seat == item["seat"]) != (reviewer == item["reviewer"]):
                raise SeatsError("independent seats require different, consistent reviewer references")
    elif opts.reviewer:
        raise SeatsError("shared sessions cannot claim an independent reviewer")
    if opts.tokens is not None and opts.tokens < 0:
        raise SeatsError("negative token count")
    record["findings"].append(dict(seat=seat, reviewer=reviewer, round=record["current_round"],
                                   finding=council_line(opts.finding), evidence=council_line(opts.evidence),
                                   tokens=opts.tokens, at=utc_now()))
    record["pending"].remove(seat)
    record["reported_tokens"] += opts.tokens or 0
    record["unmetered"] += int(opts.tokens is None)


def council_advance(record, events):
    if len(events) != 1:
        raise SeatsError("record one transition at a time")
    event = council_line(events[0])
    if event in ("agree", "conflict") and record["pending"]:
        raise SeatsError("collect all scheduled contributions before deciding")
    record["events"].append(event)
    status, current = council_progress(record["schedule"], record["events"])
    if current != record["current_round"]:
        record["pending"] = list(record["schedule"][current-1])
    if status != "review":
        record["pending"] = []
    record.update(status=status, current_round=current)


def council_journal(opts, plan=None):
    """Record user-led review contributions. No launch, seat assignment or
    packet writes. A journal is written only while this command holds the
    lock of the journals' folder, so that two writers never lose an entry;
    without the lock the write is refused. Showing a journal takes no lock."""
    import secrets
    folder = configured_root()
    for component in (".agents", "state", "councils"):
        folder = folder / component
        if kind_of(folder, follow=False) == "link":
            raise SeatsError("refusing a linked council directory")
    cid = secrets.token_hex(12) if plan else opts.id
    if not re.fullmatch("[a-f0-9]{24}", cid):
        raise SeatsError("invalid council id")
    if plan:
        folder.mkdir(parents=True, exist_ok=True)
    path = folder / (cid + ".json")
    writes = bool(plan or opts.submit or opts.event or opts.conclude)
    if writes:
        lock_packet(folder)
    record_kind = kind_of(path, follow=False)
    if record_kind == "link" or (plan and record_kind is not None):
        raise SeatsError("unsafe council record")
    if plan:
        record = dict(plan, schema="council/v1", id=cid, status="review", created=utc_now(),
                      pending=list(plan["schedule"][0]), events=[], findings=[],
                      report=None, reported_tokens=0, unmetered=0)
    else:
        record, error = read_json(path)
        if (error or not isinstance(record, dict) or record.get("schema") != "council/v1"
                or record.get("id") != cid):
            raise SeatsError("invalid or missing council")
        if opts.submit:
            council_submit(record, opts)
        elif opts.event:
            council_advance(record, opts.event)
        elif opts.conclude:
            if record["report"] or record["status"] not in ("done", "owner"):
                raise SeatsError("conclude once after agreement or escalation")
            record["report"] = dict(recommendation=council_line(opts.conclude),
                                    confidence=council_line(opts.confidence),
                                    dissent=council_line(opts.dissent),
                                    rejected=council_line(opts.rejected), at=utc_now())
    if writes:
        try:
            write_atomic(path, json.dumps(record, ensure_ascii=False, indent=2).encode("utf-8"), new_mode=0o600)
        except OSError as exc:
            raise SeatsError(f"cannot write the council journal: {exc.strerror or exc}; nothing written")
        still_there(folder)
    if opts.json:
        out(json.dumps(record, ensure_ascii=False))
    else:
        out(f"{cid} · {record['status']} · V{record['current_round']} · pending "
            f"{','.join(record['pending']) or '-'} · reported tokens {record['reported_tokens']} "
            f"· unknown {record['unmetered']}")
        out(f".agents/state/councils/{cid}.json")
        if record["report"]:
            for field, value in record["report"].items():
                out(f"{field} · {value}")
    return 0


def council(tokens):
    import argparse

    class Parser(argparse.ArgumentParser):
        def error(self, message):
            raise SeatsError(message)

    parser = Parser(prog="agent-seats.sh council", allow_abbrev=False,
                    description="Preview or record a separate user-led review. No model calls or delegation.",
                    epilog=COUNCIL_MENU, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    for name in ("wizard", "menu", "json"):
        mode.add_argument("--" + name, action="store_true")
    for name in ("task", "question", "answer", "profile", "domain", "level", "rounds", "format", "reason"):
        parser.add_argument("--" + name)
    parser.add_argument("--start", action="store_true", help="open a separate local journal")
    parser.add_argument("--id", help="read or update one existing review")
    parser.add_argument("--submit", choices=tuple("ABCD"))
    parser.add_argument("--tokens", type=int)
    for name in ("finding", "evidence", "reviewer", "conclude", "dissent", "rejected"):
        parser.add_argument("--" + name)
    parser.add_argument("--confidence", choices=("low", "medium", "high"))
    parser.add_argument("--user-requested", action="store_true",
                        help="declare the user's explicit Council request for this question only")
    parser.add_argument("--risk", choices=("local", "cross", "irreversible"))
    parser.add_argument("--disputed", action="store_true")
    parser.add_argument("--event", action="append", default=[],
                        help="simulate agree, conflict, next:REF, gap, critical, stop, pause, merge or replace")
    opts = parser.parse_args(tokens)
    # A person can open a blank wizard directly. Agents and pipelines must
    # declare the request on each invocation, before reading packet context.
    # This declaration is not proof of identity or authorization to delegate.
    direct = sys.stdin.isatty() and (not tokens or tokens == ["--wizard"])
    if not opts.user_requested and not direct:
        if opts.json:
            out(json.dumps({"status": "user_request_required"}))
            return 1
        raise SeatsError("Council requires an explicit user request for this question. Continue the current seat.")
    if opts.id is not None:
        if any(getattr(opts, name) is not None for name in (
                "task", "question", "answer", "profile", "domain", "level", "rounds", "format", "reason", "risk"
        )) or opts.start or opts.menu or opts.wizard or opts.disputed:
            raise SeatsError("the recorded scope and configuration cannot change")
        if sum(bool(x) for x in (opts.submit, opts.conclude, opts.event)) > 1:
            raise SeatsError("choose one journal action")
    elif opts.submit or opts.conclude is not None or (opts.start and (opts.event or opts.menu)):
        raise SeatsError("use --id for journal updates")
    if not opts.submit and any(x is not None for x in (opts.finding, opts.evidence, opts.reviewer, opts.tokens)):
        raise SeatsError("use --submit for contributions")
    if not opts.conclude and any(x is not None for x in (opts.confidence, opts.dissent, opts.rejected)):
        raise SeatsError("use --conclude for the final recommendation")
    if opts.id is not None:
        return council_journal(opts)
    wizard = opts.wizard or direct
    if opts.menu or tokens == ["--user-requested"]:
        out(COUNCIL_MENU)
        return 0
    packet = council_packet(opts.task) if opts.task is not None else None
    if opts.answer is not None:
        fields = [s.strip() for s in opts.answer.split("|")]
        if len(fields) != 5 or any(v is not None for v in (opts.profile, opts.domain, opts.level, opts.rounds, opts.format)):
            raise SeatsError("use --answer 'profile | domain | level | rounds | format' or individual options")
        opts.profile, opts.domain, opts.level, opts.rounds, opts.format = fields
    if wizard:
        out(COUNCIL_MENU)

    def field(value, prompt, choices=(), default=""):
        if value is None and wizard:
            value = ask(prompt + (f" [{default}]" if default else "") + "> ", default)
        value = (value or default).strip()
        if not value.isprintable() and value:
            raise SeatsError("use a single line of printable text")
        if not choices or not value:
            return value
        for n, option in enumerate(choices, 1):
            if value.casefold() in (str(n), option):
                return option
        raise SeatsError(f"{prompt}: choose " + ", ".join(choices))

    suggested = ("heavy" if opts.risk == "irreversible" else
                 "normal" if opts.disputed or opts.risk == "cross" else
                 "light" if opts.risk == "local" else None)
    question = field(opts.question, "Câu hỏi")
    profile = field(opts.profile, "Loại 1/2", ("technical", "hybrid"))
    domain = field(opts.domain, "Chuyên môn") if profile == "technical" else ""
    if profile == "hybrid" and opts.domain not in ("", "-", None):
        raise SeatsError("use technical for a shared specialty, or - for hybrid")
    hint = f" (gợi ý {suggested})" if suggested else ""
    level = field(opts.level, "Mức 1/2/3" + hint, COUNCIL_LEVELS)
    maximum = COUNCIL_LEVELS.index(level) + 1 if level else 3
    rounds = int(field(opts.rounds, "Số vòng tối đa", tuple(str(n) for n in range(1, maximum + 1)), str(maximum)))
    form = field(opts.format, "Phiên 1/2", ("shared", "independent"), "shared")
    missing = [k for k, v in (("question", question), ("profile", profile), ("level", level)) if not v]
    if profile == "technical" and domain in ("", "-"):
        missing.append("domain")
    reason = opts.reason
    if level and suggested and maximum < COUNCIL_LEVELS.index(suggested) + 1:
        reason = field(reason, "Lý do giảm mức")
        if not reason:
            missing.append("reason")
    if missing:
        if opts.event:
            raise SeatsError("complete the council configuration first")
        if opts.json:
            out(json.dumps(dict(status="needs_input", missing=missing, suggested=suggested, packet=packet)))
        else:
            out("Cần nhập: " + ", ".join(missing) + hint + ". Xem council --user-requested --menu.")
        return 0

    if profile == "technical":
        roles = [("Senior · " + domain, focus) for focus in ("thiết kế", "phản ví dụ", "bằng chứng")]
    else:
        roles = [("Planner/BA", "phạm vi"), ("Dev Lead", "kiến trúc"), ("QC", "hồi quy"), ("Tester", "bằng chứng")]
    seats = [dict(id=k, role=r, focus=f) for k, (r, f) in zip("ABCD", roles)]
    ids = [s["id"] for s in seats]
    schedule = [ids, ids[:2], ids[-1:]][:rounds]
    status, current = council_progress(schedule, opts.event)
    result = dict(schema="council-preview/v0", status=status, question=question, packet=packet,
                  suggested=suggested, level=level, reason=reason, profile=profile, format=form,
                  approval_required=form == "independent", seats=seats, rounds=rounds, schedule=schedule,
                  max_contributions=sum(map(len, schedule)), current_round=current, model_calls=0)
    if opts.start:
        return council_journal(opts, result)
    if opts.json:
        out(json.dumps(result, ensure_ascii=False))
        return 0
    out(f"{question}  [{level} · {form} · tối đa {rounds} vòng]")
    if packet:
        out(f"{packet['task']} · {packet['seat']} → {packet['return_to']} | " + ", ".join(packet["read"]))
    for seat in seats:
        out(f"{seat['id']}  {seat['role']} — {seat['focus']}")
    out("Dự kiến: " + " → ".join(f"V{n}: {'+'.join(group)}" for n, group in enumerate(schedule, 1)))
    if form == "independent":
        out("Phiên độc lập cần người dùng duyệt riêng. Không tự tạo agent.")
    guidance = {
        "preview": "Chỉ mở vòng tiếp theo khi cần.",
        "review": "Chỉ xét điểm còn tranh luận.",
        "need_counterexample": "Cần phản ví dụ mới để mở vòng 2.",
        "need_evidence": "Cần mã bằng chứng mới để mở vòng 3.",
        "owner": "Dừng và chuyển chủ packet.",
        "paused": "Chờ người dùng chọn Gộp hoặc Nạp chồng.",
        "reconfirm": "Xác nhận lại phạm vi sau khi gộp.",
        "retired": "Dừng phạm vi cũ tại điểm an toàn và giữ bằng chứng.",
        "done": "Ghi kết luận vào báo cáo Council độc lập.",
    }
    out(f"Mô phỏng · {status} · V{current} · 0 lần gọi model. {guidance[status]}")
    return 0


def main():
    """Run the command given on the command line."""
    if cmd == "council":
        return council(args)
    if cmd == "session":
        if len(args) != 2 or args[0] != "--host" or args[1] not in ("codex", "claude"):
            raise SeatsError("session requires --host claude|codex")
        try:
            direct_session(args[1])
        except (SeatsError, OSError, ValueError, TypeError, RuntimeError):
            out("STOP before packet work. Resolve unreadable or inconsistent state, phase or roster with the user.")
        return 0
    if cmd == "basis":
        return evidence_basis(args)
    if cmd in PACKET_COMMANDS or (cmd in ("show", "set", "resolve", "model-overlap") and "--task" in args):
        return packet_main()
    if cmd == "set" and any(a in ("--reason", "--by") for a in args):
        raise SeatsError("--reason and --by go with --task <id>")
    validate_command_args()
    if cmd in ("render", "set", "wizard", "reset", "init"):
        check_destinations()
    if cmd in ("set", "wizard", "reset", "render"):
        lock_for_write()
    if cmd == "suggest":
        doc, source, notes = proposal()
        print_roster(doc, {"current": "Current seats (seats.json):", "legacy": "Suggested seats (migrated from model-profiles.json):", "defaults": "Suggested seats (bundle defaults):"}[source])
        for n in notes:
            note(n)
        return 0
    if cmd == "reset":
        doc = default_document()
        write_and_render(doc, "seats.json reset to bundle defaults:")
        return 0
    if cmd == "init":
        def init_precheck(appeared):
            """True when a file is already there and valid. Raises on anything
            present but unusable. Only a 'missing' result may create the file,
            and the fast path and the post-lock recheck apply the same rules
            (gate attempt 3, F1: a file that appeared during the wait was
            overwritten with defaults and init still reported success)."""
            doc, error = read_json(SEATS_FILE)
            where = " (it appeared while waiting for the lock)" if appeared else ""
            if error is None:
                errors, _ = validate(doc)
                if errors:
                    report(errors, [])
                    raise SeatsError(f"existing seats.json is invalid{where}; init does not overwrite. Fix it by hand, repair the seat with set, or run reset")
                return True
            if error != "missing":
                raise SeatsError(f"{error}{where}; init does not overwrite. Run reset")
            return False

        # Read-only fast path: a present file never takes the lock and never
        # prompts, so generators and launchers can call init unconditionally.
        if init_precheck(False):
            out("agent-seats: seats.json present and valid; nothing written")
            return 0
        lock_for_write()
        if init_precheck(True):  # same rules under the lock
            out("agent-seats: seats.json appeared while waiting for the lock; nothing written")
            return 0
        doc = default_document()
        source, notes = "defaults", []
        if kind_of(LEGACY) is not None:
            source, notes = migrate_legacy(doc)
        save(doc)
        for n in notes:
            note(n)
        print_roster(doc, f"seats.json created from {source}:")
        return 0
    if cmd == "wizard":
        accept_all = "--yes" in args
        doc, source, notes = proposal()
        for n in notes:
            note(n)
        if source == "current":
            note("starting from the current seats.json")
        interactive = sys.stdin.isatty() and not accept_all
        if interactive:
            doc = interactive_wizard(doc)
        write_and_render(doc, "seats.json written:")
        return 0
    if cmd == "show":
        doc = load_current()
        errors, warnings = validate(doc)
        if not errors:
            print_roster(doc, "Seats:")
        report(errors, warnings)
        return 1 if errors else 0
    if cmd == "validate":
        doc = load_current()
        errors, warnings = validate(doc)
        report(errors, warnings)
        if errors:
            return 1
        out("agent-seats: seats.json valid")
        return 0
    if cmd == "render":
        doc = load_current()
        errors, _ = validate(doc)
        if errors:
            report(errors, [])
            raise SeatsError("refusing to render an invalid assignment")
        render(doc)
        return 0
    if cmd == "roster-block":
        doc = load_current()
        errors, _ = validate(doc)
        if errors:
            report(errors, [])
            raise SeatsError("invalid assignment")
        sys.stdout.write(render_block_bytes(doc, "\n").decode("utf-8") + "\n")
        return 0
    if cmd == "resolve":
        if not args:
            raise SeatsError("resolve requires a seat or route")
        seat = seat_from_arg(args[0])
        doc = load_current()
        errors, _ = validate(doc)
        if errors:
            report(errors, [])
            return 1
        entry = doc["seats"][seat]
        occ = entry["occupant"]
        for value in (seat, entry["tag"], entry["phase"], occ.get("host", ""), occ.get("model") or "", occ.get("effort") or "", occ.get("fallback_model") or "", occ.get("fallback_effort") or ""):
            out(value)
        return 0
    if cmd == "model-info":
        if not args:
            raise SeatsError("model-info requires a model id")
        doc = load_current()
        if structural_errors(doc):
            report(structural_errors(doc), [])
            raise SeatsError("seats.json is structurally invalid; run validate")
        spec = model_spec(doc.get("catalog", {}).get("models"), args[0])
        if spec is None:
            raise SeatsError(f"model {args[0]} is not in catalog.models; add it to catalog.models in docs/agent-configs/seats.json (no command edits the catalog)")
        errors, _ = validate(doc)
        if errors:
            report(errors, [])
            raise SeatsError("seats.json is invalid; run validate")
        out(spec.get("host", ""))
        out(spec.get("default_effort", ""))
        out(" ".join(spec.get("efforts") or []))
        return 0
    if cmd == "roster-check":
        doc = load_current()
        errors, _ = validate(doc)
        if errors:
            report(errors, [])
            raise SeatsError("invalid assignment")
        found = roster_check(args[0])
        if found != render_block_bytes(doc, "\n"):
            raise SeatsError("roster drift: run scripts/agent-seats.sh render")
        out("agent-seats: seat roster current")
        return 0
    if cmd in ("conflict", "model-overlap"):
        seat = seat_from_arg(args[0])
        model = args[1]
        doc = load_current()
        errors, warnings = validate(doc)
        report(errors, [] if QUIET else warnings)
        if errors:
            raise SeatsError("seats.json is invalid; run validate")
        overlap = model_overlap(doc, seat, model)
        if overlap and not QUIET:
            note(f"@{seat} effective model {model} is also the primary model of {', '.join('@' + o for o in overlap)}: a fact for @audit, not an authorization")
        if cmd == "model-overlap":
            if overlap:
                out(",".join(overlap))
            return 0
        out("1" if seat == "build" and overlap else "0")
        return 0
    if cmd == "set":
        if not args:
            raise SeatsError("set requires a seat")
        seat = seat_from_arg(args[0])
        opts = parse_opts(args[1:])
        if read_json(SEATS_FILE)[1] == "missing":
            raise SeatsError(f"{SEATS_FILE} is missing; run scripts/agent-seats.sh init first (set never creates the file)")
        doc, source, notes = proposal(repairing=True)
        for n in notes:
            note(n)
        occ = occupant_for(doc, seat, opts)
        doc["seats"][seat]["occupant"] = occ
        errors, warnings = validate(doc)
        report(errors, warnings)
        if errors:
            raise SeatsError("assignment is invalid; nothing written")
        write_and_render(doc, f"agent-seats: {SEAT_META[seat]['tag']} -> {occupant_text(occ)}")
        return 0
    raise SeatsError(f"unknown command: {cmd}")


try:
    sys.exit(main())
except SeatsError as exc:
    print(f"agent-seats: ERROR: {exc}", file=sys.stderr)
    sys.exit(exc.code)
except OSError as exc:
    print(f"agent-seats: ERROR: {exc}", file=sys.stderr)
    sys.exit(1)
except KeyboardInterrupt:
    if SAVED["seats"]:
        print("\nagent-seats: ERROR: interrupted after seats.json was written; the roster may be stale: run scripts/agent-seats.sh render", file=sys.stderr)
    else:
        print("\nagent-seats: ERROR: interrupted; nothing written", file=sys.stderr)
    sys.exit(130)
PY

cmd="${1:-}"
case "$cmd" in
  session|council)
    # Startup reads only the installed project. Ignore inherited seat overrides
    # and exclude project modules from the Python import path.
    shift
    SEATS_FILE="$PROJECT_ROOT/docs/agent-configs/seats.json" LEGACY_PROFILES="$LEGACY_PROFILES" \
      AGENTS_MD="$PROJECT_ROOT/AGENTS.md" AGENT_SEATS_PROJECT_ROOT="$PROJECT_ROOT" \
      SEATS_TIER="$SCRIPT_DIR/agent-tier.py" \
      python3 -I -S -c "$SEATS_PY" "$cmd" "$@"
    ;;
  show|validate|suggest|wizard|set|init|reset|render|roster-block|resolve|model-info|conflict|model-overlap|roster-check|use|history|check|handoff|basis|open-packet|saved-start|tier-line|close-line)
    python3 -I -S -c 'import sys' >/dev/null 2>&1 || fail "python3 is required (a working interpreter, not the macOS command-line-tools stub)"
    shift
    # Whether a seat may start is decided on the packets of the project this
    # script is installed in. A project root inherited from the environment
    # (another tool's setting) names another project's packets, so the
    # commands that decide a start do not follow it.
    case "$cmd" in
      check|resolve|open-packet|saved-start) SEATS_PROJECT_ROOT="$PROJECT_ROOT" ;;
    esac
    SEATS_FILE="$SEATS_FILE" LEGACY_PROFILES="$LEGACY_PROFILES" AGENTS_MD="$AGENTS_MD" \
      AGENT_SEATS_PROJECT_ROOT="$SEATS_PROJECT_ROOT" SEATS_HOOK="$SCRIPT_DIR/agent-hook.sh" \
      SEATS_TIER="$SCRIPT_DIR/agent-tier.py" \
      python3 -I -S -c "$SEATS_PY" "$cmd" "$@"
    ;;
  -h|--help|help|"")
    usage
    ;;
  *)
    fail "unknown command: $cmd"
    ;;
esac
