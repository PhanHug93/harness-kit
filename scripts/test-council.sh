#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
python3 -I -S - "${1:-$root/agent-bootstrap/agent-seats.sh}" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

def run(*args, stdin="", ok=True, requested=True):
    if requested:
        args = ("--user-requested", *args)
    p = subprocess.run([str(program), "council", *args], input=stdin, text=True, capture_output=True,
                       timeout=5, cwd=tmp, env=dict(os.environ, AGENT_SEATS_PROJECT_ROOT=tmp))
    assert p.returncode == (0 if ok else 1), (p.args, p.stdout, p.stderr)
    return p.stdout if ok else p.stderr

def preview(*args):
    return json.loads(run("--json", "--question", "Dừng hai lần?", *args))

with tempfile.TemporaryDirectory() as tmp:
    program = Path(tmp)/"scripts/agent-seats.sh"
    program.parent.mkdir()
    shutil.copy2(sys.argv[1], program)
    # Risk, a fully specified plan, an old decision or a pipe cannot authorize a council.
    for args in [(), ("--menu",), ("--wizard",), ("--risk","irreversible","--disputed"),
                 ("--question","Q","--answer","1|Kotlin|3|3|1","--event","agree")]:
        refusal = run(*args,stdin="Q\n1\nJava\n3\n3\n1\n",requested=False,ok=False)
        assert "user request" in refusal and "technical" not in refusal
    blocked = subprocess.run([str(program),"council","--json","--task","missing","--risk","irreversible"],
                             capture_output=True,text=True,input="",timeout=5)
    assert blocked.returncode == 1 and json.loads(blocked.stdout) == {"status":"user_request_required"}
    assert "Kotlin" in run() and "heavy" in run("--menu")
    assert "normal" in run("--wizard",stdin="Ghi trùng?\n1\nKotlin\n2\n2\n1\n")
    assert "độc lập" in run("--wizard",stdin="Ghi trùng?\nhybrid\nheavy\n2\nindependent\n")
    run("--wizard",stdin="Ghi trùng?\n",ok=False)
    assert preview()["status"] == "needs_input"
    tech = ["--profile","technical","--domain","Kotlin Coroutines"]
    for risk,level,cap,limit in (("local","light",1,3),("cross","normal",2,5),("irreversible","heavy",3,6)):
        p = preview(*tech,"--risk",risk)
        assert p["suggested"] == level and p["status"] == "needs_input"
        data = preview(*tech,"--level",level,"--risk",risk)
        assert data["status"] == "preview" and data["rounds"] == cap
        assert data["max_contributions"] == limit and data["model_calls"] == 0
        assert len(data["seats"]) == 3 and all("Senior" in s["role"] and "Kotlin Coroutines" in s["role"] for s in data["seats"])
        assert len(set(s["focus"] for s in data["seats"])) == 3
    assert preview(*tech,"--disputed","--risk","local")["suggested"] == "normal"
    assert preview("--profile","1","--level","2")["status"] == "needs_input"
    assert preview(*tech,"--level","light","--risk","irreversible")["status"] == "needs_input"
    assert preview(*tech,"--level","light","--risk","irreversible","--reason","Giới hạn 1 góc")["rounds"] == 1
    choice = ["--answer","1 | Kotlin | 3 | 3 | 1"]
    assert preview(*choice)["format"] == "shared"
    hybrid = preview("--answer","hybrid | - | normal | 2 | independent")
    assert len(hybrid["seats"]) == 4 and hybrid["approval_required"]
    assert preview(*choice,"--event","agree")["status"] == "done"
    for event in ("critical","gap"):
        assert preview(*choice,"--event",event)["status"] == "owner"
    assert preview(*choice,"--event","pause")["status"] == "paused"
    for decision in ("merge","replace"):
        assert preview(*choice,"--event","pause","--event",decision)["status"] == ("reconfirm" if decision=="merge" else "retired")
    again = ["--event","conflict","--event","next:offline","--event","conflict"]
    assert preview(*choice,*again)["status"] == "need_evidence"
    assert preview(*choice,*again,"--event","next:test-44","--event","conflict")["status"] == "owner"
    assert preview(*tech,"--level","normal",*again)["status"] == "owner"
    for args in [("--level","x"),("--level","light","--rounds","2"),("--rounds","0"),
                 ("--answer","1|Kotlin|3|2"),("--answer","1|Kotlin|3|1|1","--domain","Swift"),
                 (*choice,"--event","pause","--event","agree"),(*choice,"--event","agree","--event","conflict"),
                 (*choice,*again,"--event","next:offline"),(*choice,*again,"--event","next:"),
                 (*choice,"--event","next:skip"),(*choice,"--event","conflict","--event","next:"),
                 ("--task","../../outside"),("--execute",)]:
        run("--question","Q",*args,ok=False)
    assert list(Path(tmp).iterdir()) == [program.parent]
    folder = Path(tmp)/".agents/tasks/demo"
    folder.mkdir(parents=True)
    context = dict(task_id="demo",phase="verification",status="open",seat="@verify",owner="codex")
    (folder/"state.json").write_text(json.dumps(context))
    (folder/"implementation.md").write_text("private text\n## Implementation attempt 1\n")
    (folder/"task.md").write_text("## Specification revision 1\nprivate text\n")
    def snapshot():
        return {p.name:p.read_bytes() for p in folder.iterdir()}
    before = snapshot()
    p = preview(*choice,"--task","demo")
    assert "user request" in run(*choice,"--task","demo","--question","Q",requested=False,ok=False)
    assert p["packet"]["seat"]=="@verify" and p["packet"]["return_to"]=="independent"
    assert "implementation.md:2" in p["packet"]["read"] and "private text" not in str(p)
    assert "user-decision.md" not in p["packet"]["read"]
    assert snapshot()==before
    (folder/"tier.json").write_text('{"status":"closed"}')
    assert preview(*choice,"--task","demo")["packet"]["read"]
    (folder/"state.json").write_text(json.dumps(dict(context, status="closed",phase="closed",closed_by="user")))
    before = snapshot()
    opened = preview(*choice,"--task","demo","--start")
    assert opened["status"]=="review" and opened["pending"]==["A","B","C"]
    cid = opened["id"]
    def update(*args, ok=True):
        result=run("--json","--id",cid,*args,ok=ok)
        if ok:
            return json.loads(result)
    run("--id",cid,requested=False,ok=False)
    run("--id","../unsafe",ok=False)
    update("--question","new",ok=False)
    update("--event","agree",ok=False)
    update("--submit","D","--finding","risk","--evidence","a:2",ok=False)
    for seat in "ABC":
        update("--submit",seat,"--finding","risk "+seat,"--evidence","a:2","--tokens","12")
    update("--submit","A","--finding","duplicate","--evidence","a:2",ok=False)
    assert update("--event","conflict")["status"]=="need_counterexample"
    assert update("--event","next:offline")["pending"]==["A","B"]
    for seat in "AB":
        update("--submit",seat,"--finding","bounded","--evidence","test-42")
    assert update("--event","agree")["status"]=="done"
    update("--event","conflict",ok=False)
    result=update("--conclude","retain","--confidence","medium","--dissent","B objects","--rejected","delete")
    assert result["report"]["dissent"]=="B objects" and result["reported_tokens"]==36
    assert result["unmetered"]==2 and len(result["findings"])==5 and snapshot()==before
    assert "B objects" in run("--id",cid)
    update("--conclude","overwrite","--confidence","high","--dissent","none","--rejected","none",ok=False)
    cid=preview("--answer","hybrid | - | light | 1 | independent","--start")["id"]
    submit=["--submit","A","--finding","missing","--evidence","test-12"]
    update(*submit,ok=False)
    update(*submit,"--reviewer","approved-session-1")
    update("--submit","B","--finding","second","--evidence","b:3","--reviewer","approved-session-1",ok=False)
    assert update("--event","critical")["status"]=="owner"
    assert snapshot()==before
print("council: ok")
PY
