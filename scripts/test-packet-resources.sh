#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd -P)"
work="$(mktemp -d "${TMPDIR:-/tmp}/kit-resources.XXXXXX")"
trap 'rm -rf "$work"' EXIT
git init -q "$work/demo"
bash "$root/agent-bootstrap/bootstrap-multi-agent-project.sh" --workflow full --target "$work/demo" >"$work/setup.log" 2>&1 ||
  { tail -20 "$work/setup.log"; exit 1; }
cd "$work/demo"
python3 -I -S - <<'PY'
import concurrent.futures
import json
import os
from pathlib import Path
import subprocess

env = {k:v for k,v in os.environ.items() if not k.startswith(("AGENT_", "CODEX_", "CLAUDE"))}
env.update(AGENT_VERIFY_ENVIRONMENT="toolchain-v1", HOME=str(Path.cwd().parent))
guard = "scripts/agent-guard.sh"
contract = Path("docs/superpowers/specs/project-tech-stack.json")
state = Path(".agents/state")
packet = Path(".agents/tasks/demo")
counter = Path("../runs")

def run(*args, ok=True, **settings):
    r = subprocess.run(args, env=dict(env, **settings), capture_output=True, text=True, timeout=50)
    assert (r.returncode == 0) == ok, (args,r.returncode,r.stdout[-300:],r.stderr[-600:])
    return r.stdout + r.stderr

def tier(*args, task="demo", **kw):
    return run(guard,"tier",*args,"--task",task,**kw)

def verify(*args, name="checks-report.json", **kw):
    run(guard,"preflight")
    output = run(guard,"pre-final","--task","demo","--run-verify",*args,AGENT_GUARD_VERIFY_REPORT_NAME=name,**kw)
    report = json.loads((state/name).read_text())
    results = report["results"]
    now = sum(r["status"] == "pass" and not r.get("reused") for r in results)
    prior = sum(bool(r.get("reused")) for r in results)
    summary = report["summary"]
    line = (f"agent-guard: evidence status={report['status']} scope={report['scope']} "
            f"passed_now={now} reused={prior} failed={summary['fail']} "
            f"errors={summary['error']} skipped={summary['skipped']}")
    assert output.splitlines().count(line) == 1, (line, output[-600:])
    if report["status"] != "pass":
        assert "pre-final ok" not in output, output
    return report

def check(label, scope="fast", **attrs):
    return dict(command="sh check.sh "+label, scope=scope, purpose="verification", source="local", **attrs)

def configure(*checks):
    spec = json.loads(contract.read_text())
    spec["verification"] = list(checks)
    contract.write_text(json.dumps(spec))

Path("check.sh").write_text('echo "$1" >>../runs\nif test -e ../fail; then exit 1; fi\nif test -e ../edit; then echo edit >>src/a; fi\n')
Path("src").mkdir()
Path("src/a").write_text("A")
configure(check("base"))
run("git","add","-A")
run("git","-c","user.name=Test","-c","user.email=test@example.invalid","commit","-qm","base")
tier("set","medium")
tier("mode","standalone")
(packet/"task.md").write_text("Scope")
Path("src/a").write_text("B")
assert verify()["status"]=="pass"
assert verify()["results"][0].get("reused"), "unchanged seat verification must reuse the prior pass"
assert counter.read_text().splitlines()==["base"]
for path in ["src/a","src/new","src/fixture","user-decision.md","task.md"]:
    target = (packet/path) if path.endswith(".md") else Path(path)
    with target.open("a") as f:
        f.write("new")
    assert not verify()["results"][0].get("reused"), path
assert not verify(AGENT_VERIFY_ENVIRONMENT="toolchain-v2")["results"][0].get("reused")
assert not verify("--verify-scope","full")["results"][0].get("reused")
Path("../fail").touch()
assert verify("--refresh",ok=False)["status"]=="fail"
assert verify(ok=False)["status"]=="fail"
assert verify("--advisory")["status"]=="fail"
Path("../fail").unlink()
Path("../edit").touch()
verify()
Path("../edit").unlink()
assert not verify()["results"][0].get("reused")
assert verify()["results"][0].get("reused")
log = Path(verify()["results"][0]["log_path"])
log.write_text("corrupt")
assert not verify()["results"][0].get("reused")
Path("src/a").write_text("C")
before = len(counter.read_text().splitlines())
with concurrent.futures.ThreadPoolExecutor(2) as pool:
    rows = list(pool.map(lambda n: verify(name=n), ["first-report.json","second-report.json"]))
assert len(counter.read_text().splitlines()) == before+1
assert sum(bool(r["results"][0].get("reused")) for r in rows)==1
configure(check("base"),check("src","targeted",paths=["src/**"]),check("other","targeted",paths=["other/**"]),check("full","full"))
assert [x["status"] for x in verify()["results"]] == ["pass","pass","skipped","skipped"]
assert [x["status"] for x in verify("--verify-scope","full")["results"]] == ["pass"]*4
assert not verify(AGENT_VERIFY_ENVIRONMENT="")["results"][0].get("reused")
assert not verify(AGENT_VERIFY_ENVIRONMENT="")["results"][0].get("reused")
configure(check("base"))
verify()
handoff = run("scripts/agent-seats.sh","handoff","audit","--task","demo")
assert "evidence" in handoff and "checks-report.json" in handoff
(packet/"implementation.md").write_text("private context "*10000 + "\n## Implementation attempt 1\n")
handoff = run("scripts/agent-seats.sh","handoff","verify","--task","demo")
assert "private context" not in handoff and "fresh session" in handoff and len(handoff)<1200
tier("budget","--tokens","24","--requests","2","--reason","owner cap")
usage = ("usage","--host","claude","--request","req1","--input","2","--cached","10","--created","4","--output","3")
tier(*usage)
tier(*usage)
tier(*usage,"--output","4",ok=False)
tier("set","small",task="linked")
tier("budget","--share-with","demo","--reason","same job",task="linked")
tier("usage","--host","codex","--request","req2","--input","4","--cached","2","--output","1",task="linked")
summary = tier("report")
assert "tokens=24" in summary and "requests=2" in summary and "cached=12" in summary and "created=4" in summary, summary
assert "budget" in verify("--refresh",ok=False)["error"]
assert "paused" in tier("report",task="linked")
tier("budget","--tokens","100","--requests","10","--reason","extend")
assert verify("--refresh")["status"] == "pass"
assert "tokens=24" in tier("report",task="linked")
tier("budget","--tokens","-1","--reason","invalid",ok=False)
tier("budget","--share-with","linked","--reason","cycle",ok=False)
tier("usage","--host","codex","--request","req3","--input","1","--cached","2","--output","0",ok=False)
print("packet resources: ok")
PY
