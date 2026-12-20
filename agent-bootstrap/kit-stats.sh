#!/usr/bin/env bash
set -euo pipefail

# Use the home evaluator even when a project has an older copy.
exec python3 -I -S -B - "${BASH_SOURCE[0]}" "$@" <<'PY'
import argparse
import json
import os
from pathlib import Path
import stat
import subprocess
import sys

home = Path(sys.argv[1]).resolve().parent
parser = argparse.ArgumentParser(prog="kit-stats.sh", allow_abbrev=False)
parser.add_argument("--json", action="store_true", help="print a JSON array")
parser.add_argument("projects", metavar="PROJECT", nargs="+")
args = parser.parse_args(sys.argv[2:])


def version_of(project):
    path = project / "docs/agent-configs/agent-bootstrap.lock.json"
    try:
        if not stat.S_ISREG(os.stat(path).st_mode):
            return None
        lock = json.loads(path.read_text(encoding="utf-8"))
    except (FileNotFoundError, ValueError, RecursionError):
        return None
    version = lock.get("version") if isinstance(lock, dict) else None
    return version if isinstance(version, str) and version else None


def summary(name):
    project = Path(name).resolve(strict=True)
    if not name or not project.is_dir() or not os.access(project, os.R_OK | os.X_OK):
        raise ValueError("expected a readable project directory")
    version = version_of(project)
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1")
    env.pop("AGENT_STATE_DIR", None)
    env["TIER_EVENTS"] = str(project / ".agents/state/session-events.jsonl")
    output = subprocess.check_output(
        [sys.executable, "-I", "-S", "-B", home / "agent-tier.py", "--root", project, "stats", "--json"],
        cwd=project, env=env)
    stats = json.loads(output)
    packets = stats["packets"]
    counts = packets["by_status"]
    checks = stats["pre_final"]
    row = {"project": str(project), "version": version, "last_activity": stats["last_activity"]}
    has_data = (version or row["last_activity"] or packets["total"] or stats["tasks"]["total"]
                or sum(checks["by_gate_status"].values()))
    return dict(row, status="ok" if has_data else "no kit data",
                closed=counts["closed"], waiting=counts["awaiting_user"], open=counts["open"],
                verification_failures=checks["verification_failures"], gate_failures=checks["gate_failures"],
                lowered=stats["suggestion"]["lowered"], raised=stats["suggestion"]["raised"])


def line(row):
    project = row["project"]
    if row["status"] != "ok":
        return f"{project}: {row.get('error', row['status'])}"
    return (f"{project}: kit {row['version'] or 'unknown'} · last activity {row['last_activity'] or 'unknown'}"
            f" · closed {row['closed']} · waiting {row['waiting']} · open {row['open']}"
            f" · verification failures {row['verification_failures']} · gate failures {row['gate_failures']}"
            f" · lowered {row['lowered']} · raised {row['raised']}")


rows = []
for name in args.projects:
    try:
        rows.append(summary(name))
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as exc:
        rows.append({"project": name, "status": "error", "error": str(exc)})
print(json.dumps(rows, indent=2) if args.json else "\n".join(map(line, rows)))
sys.exit(1 if any(row["status"] == "error" for row in rows) else 0)
PY
