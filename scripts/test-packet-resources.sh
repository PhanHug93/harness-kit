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
import fcntl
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
# Folder names, "./" and an empty "**/" match like .gitignore; a miss is reported.
configure(check("base"),check("deep","targeted",paths=["src/**/a"]),check("dir","targeted",paths=["src/"]),
          check("bare","targeted",paths=["./src"]),check("miss","targeted",paths=["other/"]),
          check("all","targeted",paths=["./"]),check("long","targeted",paths=["a/**/b/**/c/**/d/**/e/**/*.x"]))
assert [x["status"] for x in verify()["results"]] == ["pass","pass","pass","pass","skipped","pass","pass"]
assert "no changed file matches its paths: sh check.sh miss" in run(guard,"pre-final","--task","demo","--run-verify")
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
# A damaged packet elsewhere does not turn every close-out into an error.
broken = Path(".agents/tasks/broken")
broken.mkdir()
for damage in ("{", "[" * 10000):
    (broken / "state.json").write_text(damage)
    out = run(guard, "pre-final", "--run-verify", "--advisory", AGENT_GUARD_VERIFY_REPORT_NAME="broken-report.json")
    assert json.loads((state / "broken-report.json").read_text())["status"] == "pass", out
(broken / "state.json").unlink()
broken.rmdir()
# Another seat holds the checkout: unverified (Stop warns), and strict runs still fail.
busy = dict(HARNESS_KIT_TEST_HOOKS="1", AGENT_GUARD_TEST_VERIFY_LOCK_SECONDS="0.5")
held = os.open(".", os.O_RDONLY)
fcntl.flock(held, fcntl.LOCK_EX)
out = run(guard, "pre-final", "--task", "demo", "--run-verify", "--advisory",
          AGENT_GUARD_VERIFY_REPORT_NAME="busy-report.json", **busy)
assert json.loads((state / "busy-report.json").read_text())["status"] == "unverified" and "busy" in out, out
strict = subprocess.run([guard, "pre-final", "--task", "demo", "--run-verify"], env=dict(env, **busy),
                        capture_output=True, text=True, timeout=50)
assert strict.returncode == 4, (strict.returncode, strict.stderr[-400:])
# A Stop that finds the only open packet busy keeps the change: the next Stop
# verifies it (here the check fails, so that Stop blocks).
def claude_hook(event, data, ok=True, **settings):
    cmd = json.loads(Path(".claude/settings.json").read_text())["hooks"][event][0]["hooks"][0]["command"]
    r = subprocess.run(["sh", "-c", cmd], input=json.dumps(dict(data, hook_event_name=event)), capture_output=True,
                       text=True, timeout=120, env=dict(env, CLAUDE_PROJECT_DIR=os.getcwd(), **settings))
    assert (r.returncode == 0) == ok, (event, r.returncode, r.stdout[-300:], r.stderr[-600:])
    return r.stdout + r.stderr
others = {p: p.read_text() for p in Path(".agents/tasks").glob("*/state.json") if p.parent.name != "demo"}
for path, text in others.items():
    path.write_text(json.dumps(dict(json.loads(text), status="closed")))
claude_hook("SessionStart", {"session_id": "busy-stop", "source": "startup"})
Path("src/a").write_text("edit while another seat verifies")
out = claude_hook("Stop", {"session_id": "busy-stop"}, **busy)
assert "verification is busy" in out and "fill verification" not in out, out
os.close(held)
Path("../fail").touch()
claude_hook("Stop", {"session_id": "busy-stop"}, ok=False)
Path("../fail").unlink()
for path, text in others.items():
    path.write_text(text)
# A project below the Git root: git diff names files from the Git root, check
# paths are project-relative.
resources = __import__("runpy").run_path("scripts/agent-resources.py")
# A check path counts as written and without its outer spaces.
matches = resources["path_matches"]
assert matches(" src/a", " src/a") and matches(" src/a", " src/**") and matches("src/a", " src/a ")
assert not matches("src/b", " src/a")
mono = (Path.cwd().parent / "mono").resolve()
(mono / "app/lib").mkdir(parents=True)
(mono / "app/lib/x").write_text("1")
(mono / "app/app/lib").mkdir(parents=True)
(mono / "app/app/lib/z").write_text("1")
(mono / "app/app/lib/s").write_text("1")
(mono / " sp/lib").mkdir(parents=True)
(mono / " sp/lib/q").write_text("1")
git = lambda *a: subprocess.run(["git", "-C", str(mono), "-c", "user.name=T", "-c", "user.email=t@example.invalid", *a],
                                check=True, capture_output=True, text=True).stdout.strip()
git("init", "-q")
git("add", "-A")
git("commit", "-qm", "base")
(mono / "app/.agents/tasks/t").mkdir(parents=True)
(mono / "app/.agents/tasks/t/state.json").write_text(json.dumps({"task_id": "t", "status": "open", "base_commit": git("rev-parse", "HEAD")}))
(mono / "app/lib/x").write_text("2")
(mono / "app/new.txt").write_text("n")
(mono / "app/app/lib/z").write_text("2")
# A change only in the index: staged, then the file put back.
(mono / "app/app/lib/s").write_text("2")
git("add", "app/app/lib/s")
(mono / "app/app/lib/s").write_text("1")
# A project folder whose name starts with a space.
(mono / " sp/.agents/tasks/t").mkdir(parents=True)
(mono / " sp/.agents/tasks/t/state.json").write_text(json.dumps({"task_id": "t", "status": "open", "base_commit": git("rev-parse", "HEAD")}))
(mono / " sp/lib/q").write_text("2")
for relative in ("false", "true"):
    # diff.relative=true must not strip the project prefix twice.
    git("config", "diff.relative", relative)
    probe = resources["Verification"](mono / "app", "t", mono / "app/r.json", "fast", False)
    probe.snapshot()
    assert {"lib/x", "new.txt", "app/lib/z", "app/lib/s"} <= probe.changed, (relative, probe.changed)
    assert "lib/z" not in probe.changed and "lib/s" not in probe.changed, (relative, probe.changed)
    assert probe.affected(["lib/"]) and probe.affected(["app/lib/"]) and not probe.affected(["other/"])
    os.close(probe.lock)
    spaced = resources["Verification"](mono / " sp", "t", mono / " sp/r.json", "fast", False)
    spaced.snapshot()
    assert "lib/q" in spaced.changed, (relative, spaced.changed)
    os.close(spaced.lock)
print("packet resources: ok")
PY
