#!/usr/bin/env python3
"""agent-mcp-check.py against fake MCP servers in a fake HOME.

Every case runs the shipped file in its own process. Where the real system
folders would decide the result (a machine with /usr/bin/node), a small driver
imports the file and replaces its SHORT_PATH; the shipped file has no switch
for tests.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parent.parent
CHECK = ROOT / "agent-bootstrap/agent-mcp-check.py"
SECRET = "s3cr3t-SENTINEL-value"

DRIVER = """
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("check", sys.argv[1])
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)
for name, value in json.loads(sys.argv[2]).items():
    setattr(check, name, value)
sys.argv = ["agent-mcp-check.py"] + sys.argv[3:]
sys.exit(check.main())
"""

# A stdio MCP server. Its first argument picks the behaviour.
SERVER = r'''
import json, os, subprocess, sys, time
mode = sys.argv[1] if len(sys.argv) > 1 else "ok"
with open(os.environ["HOME"] + "/starts.log", "a") as log:
    log.write("%d %s\n" % (os.getpid(), mode))
if mode == "crash":
    sys.stderr.write("loading\ncannot start with %s\n" % os.environ.get("SOME_VALUE", ""))
    sys.exit(4)
if mode == "no-program":  # what `env` of Ubuntu 26.04 prints
    sys.stderr.write("env: 'node': No such file or directory\nenv: use -[v]S to pass options in shebang lines\n")
    sys.exit(127)
if mode == "hang":
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
    with open(os.environ["HOME"] + "/starts.log", "a") as log:
        log.write("%d child\n" % child.pid)
    time.sleep(60)
names = {"local": ["memory_save"], "full": ["memory_save", "memory_lesson_save"]}.get(mode, ["a", "b", "c"])
print("a line that is not JSON", flush=True)
for line in sys.stdin:
    message = json.loads(line)
    if message["method"] == "initialize":
        result = {"serverInfo": {"name": "stub", "version": "9.9"}, "capabilities": {}}
    elif message["method"] == "tools/list":
        if mode == "pages" and not message["params"].get("cursor"):
            result = {"tools": [{"name": "first"}], "nextCursor": "2"}
        else:
            result = {"tools": [{"name": n} for n in names]}
    else:
        continue
    print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}), flush=True)
'''


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(state) and not state.startswith("Z")


def program(path, text):
    path.write_text(text, encoding="utf-8")
    path.chmod(0o755)


class McpCheck(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Shared by all cases: macOS scans every new program on its first start.
        cls.tools = Path(tempfile.mkdtemp(prefix="mcp-check-tools.")).resolve()
        cls.addClassCleanup(shutil.rmtree, cls.tools, True)
        cls.bin, cls.system = cls.tools / "node/bin", cls.tools / "system"
        cls.bin.mkdir(parents=True)
        cls.system.mkdir()
        program(cls.bin / "node", '#!/bin/sh\nexec "%s" -B "$@"\n' % sys.executable)
        for name in ("codegraph", "npx"):
            program(cls.bin / name, "#!/usr/bin/env node\n" + SERVER)
        program(cls.bin / "adb", "#!/bin/sh\n")
        # The login shell: each case says in its HOME what a terminal finds.
        program(cls.tools / "shell", '#!/bin/sh\n. "$HOME/profile"\neval "$2"\n')

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="mcp-check-test.")).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home, self.project, self.temp = self.tmp / "home", self.tmp / "project", self.tmp / "temp"
        for folder in (self.home / ".codex", self.home / ".claude", self.project, self.temp):
            folder.mkdir(parents=True)
        self.shell("%s:%s" % (self.bin, self.system))
        self.node_path = "%s:%s" % (self.bin, self.system)

    def shell(self, path, first=""):
        (self.home / "profile").write_text('%s\nPATH="%s"\n' % (first, path))

    def codex(self, text):
        (self.home / ".codex/config.toml").write_text(text, encoding="utf-8")

    def claude(self, data):
        (self.home / ".claude.json").write_text(json.dumps(data), encoding="utf-8")

    def environment(self, path=None, **extra):
        env = {"HOME": str(self.home), "PATH": path or str(self.system), "SHELL": str(self.tools / "shell"),
               "TMPDIR": str(self.temp), "LANG": "C"}
        env.update(extra)
        return env

    def run_check(self, *args, path=None, change=None, env=None):
        values = dict({"SHORT_PATH": str(self.system)}, **(change or {}))
        return subprocess.run([sys.executable, "-I", "-B", "-c", DRIVER, str(CHECK), json.dumps(values),
                               "--project", str(self.project)] + list(args),
                              env=self.environment(path, **(env or {})), stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=60)

    def report(self, *args, code, **options):
        ran = self.run_check("--json", *args, **options)
        self.assertEqual(ran.returncode, code, ran.stdout + ran.stderr)
        data = json.loads(ran.stdout)
        self.printed = ran.stdout
        data["by"] = {(row["host"], row["server"]): row for row in data["entries"]}
        return data

    def starts(self):
        try:
            lines = (self.home / "starts.log").read_text().splitlines()
        except FileNotFoundError:
            return []
        return [(int(line.split()[0]), line.split()[1]) for line in lines]

    # --- what it finds ------------------------------------------------------

    def test_working_entries(self):
        entry = {"command": str(self.bin / "codegraph"), "args": ["pages"], "env": {"PATH": self.node_path}}
        self.codex('[mcp_servers.codegraph]\ncommand = "%s"\nargs = ["ok"]\nenv = { PATH = "%s" }\n'
                   '[mcp_servers.agentmemory]\ncommand = "%s"\nargs = ["full"]\n[mcp_servers.agentmemory.env]\nPATH = "%s"\n'
                   % (self.bin / "codegraph", self.node_path, self.bin / "npx", self.node_path))
        self.claude({"mcpServers": {"codegraph": entry}})
        data = self.report(code=0)
        self.assertEqual(data["result"], "ok")
        self.assertEqual([data["by"]["codex", s]["status"] for s in ("codegraph", "agentmemory")], ["ok", "ok"])
        self.assertEqual(data["by"]["codex", "codegraph"]["tools"], 3)
        self.assertEqual(data["by"]["codex", "codegraph"]["version"], "9.9")
        self.assertEqual(data["by"]["claude", "codegraph"]["tools"], 4, "the second page of tools was not read")
        self.assertEqual(data["by"]["claude", "agentmemory"]["status"], "no-entry")
        text = self.run_check()
        self.assertIn("ok: 3 tools (9.9)", text.stdout)
        self.assertIn("result: ok", text.stdout)

    def test_the_reported_failure(self):
        # Codex Desktop after a reboot: bare commands, only the system PATH.
        self.codex('[mcp_servers.codegraph]\ncommand = "codegraph"\nargs = ["ok"]\n'
                   '[mcp_servers.agentmemory]\ncommand = "npx"\nargs = ["full"]\n')
        data = self.report(code=3)
        row = data["by"]["codex", "codegraph"]
        self.assertEqual((row["status"], row["reason"]), ("broken", "codegraph: command not found"))
        self.assertEqual(row["change"], {"command": str(self.bin / "codegraph"), "path": self.node_path})
        self.assertEqual(data["result"], "action-needed")
        self.assertIn("adb", data["shell"]["missing"])
        self.assertTrue(any("quit and reopen the app" in step for step in data["next"]))
        # The printed change works.
        self.codex("".join('[mcp_servers.%s]\ncommand = "%s"\nargs = ["%s"]\nenv = { PATH = "%s" }\n'
                           % (name, data["by"]["codex", name]["change"]["command"], mode,
                              data["by"]["codex", name]["change"]["path"])
                           for name, mode in (("codegraph", "ok"), ("agentmemory", "full"))))
        self.report(code=0)

    def test_works_here_but_not_with_the_short_path(self):
        self.claude({"mcpServers": {"codegraph": {"command": str(self.bin / "codegraph"), "args": ["ok"]}}})
        data = self.report(code=3, path=self.node_path)
        row = data["by"]["claude", "codegraph"]
        self.assertEqual(row["status"], "short-path")
        self.assertIn("node", row["reason"])
        self.assertEqual(row["change"], {"command": None, "path": self.node_path})
        self.assertEqual(data["shell"]["missing"], [])
        self.assertIn("FAILS when the app starts with a short PATH", self.run_check(path=self.node_path).stdout)

    def test_a_wrapper_needs_only_its_path(self):
        wrapper = self.tmp / "local/codegraph"
        wrapper.parent.mkdir()
        program(wrapper, '#!/bin/sh\nPATH="%s:$PATH" exec "%s" "$@"\n' % (self.bin, self.bin / "codegraph"))
        self.shell("%s:%s" % (wrapper.parent, self.node_path))
        self.codex('[mcp_servers.codegraph]\ncommand = "codegraph"\nargs = ["ok"]\n')
        row = self.report(code=3)["by"]["codex", "codegraph"]
        self.assertEqual(row["change"], {"command": str(wrapper), "path": None})

    def test_not_installed_and_crashing(self):
        self.codex('[mcp_servers.codegraph]\ncommand = "codegraph-gone"\n'
                   '[mcp_servers.agentmemory]\ncommand = "%s"\nargs = ["crash"]\n'
                   'env = { PATH = "%s", SOME_VALUE = "%s" }\n' % (self.bin / "npx", self.node_path, SECRET))
        data = self.report(code=3)
        gone, crash = data["by"]["codex", "codegraph"], data["by"]["codex", "agentmemory"]
        self.assertEqual((gone["status"], gone["change"]), ("broken", None))
        self.assertEqual((crash["status"], crash["change"]), ("broken", None))
        self.assertEqual(crash["reason"], "cannot start with ***")
        self.assertNotIn(SECRET, self.printed + self.run_check().stdout)

    def test_the_reason_names_the_missing_program(self):
        self.codex('[mcp_servers.codegraph]\ncommand = "%s"\nargs = ["no-program"]\nenv = { PATH = "%s" }\n'
                   % (self.bin / "codegraph", self.node_path))
        row = self.report(code=3)["by"]["codex", "codegraph"]
        self.assertEqual((row["status"], row["reason"]), ("broken", "env: 'node': No such file or directory"))

    def test_agentmemory_without_its_server(self):
        with socket.socket() as server:
            server.bind(("127.0.0.1", 0))
            port = server.getsockname()[1]
            self.codex('[mcp_servers.agentmemory]\ncommand = "%s"\nargs = ["local"]\n[mcp_servers.agentmemory.env]\n'
                       'PATH = "%s"\nAGENTMEMORY_URL = "http://user:%s@127.0.0.1:%d"\n'
                       % (self.bin / "npx", self.node_path, SECRET, port))
            down = self.report(code=3)["by"]["codex", "agentmemory"]
            self.assertEqual(down["status"], "no-server")
            self.assertIn("no agentmemory server answers at 127.0.0.1:%d" % port, down["reason"])
            self.assertNotIn(SECRET, down["reason"])
            server.listen(5)
            refused = self.report(code=3)["by"]["codex", "agentmemory"]
            self.assertIn("refused it", refused["reason"])

    def test_an_entry_that_hangs_waits_once(self):
        self.codex('[mcp_servers.codegraph]\ncommand = "%s"\nargs = ["hang"]\nenv = { PATH = "%s" }\n'
                   % (self.bin / "codegraph", self.node_path))
        row = self.report("--timeout", "2", code=3)["by"]["codex", "codegraph"]
        self.assertEqual((row["status"], row["reason"]), ("broken", "no answer in 2 s"))
        self.assertEqual([mode for _, mode in self.starts()], ["hang", "child"])
        for pid, _ in self.starts():
            self.assertFalse(alive(pid), "a started process was left behind")

    def test_a_sandbox_is_not_a_verdict(self):
        self.codex('[mcp_servers.codegraph]\ncommand = "%s"\nargs = ["crash"]\nenv = { PATH = "%s" }\n'
                   % (self.bin / "codegraph", self.node_path))
        data = self.report(code=3, env={"CODEX_SANDBOX": "seatbelt"})
        self.assertEqual((data["result"], data["by"]["codex", "codegraph"]["status"]), ("not-tested", "untested"))
        self.assertIsNone(data["shell"]["seconds"])
        self.codex('[mcp_servers.codegraph]\ncommand = "codegraph"\n')
        data = self.report(code=3, env={"CODEX_SANDBOX": "seatbelt"})
        self.assertEqual(data["by"]["codex", "codegraph"]["status"], "broken", "a missing command needs no sandbox")

    def test_no_temporary_folder(self):
        self.codex('[mcp_servers.codegraph]\ncommand = "%s"\n' % (self.bin / "codegraph"))
        ran = subprocess.run(
            [sys.executable, "-I", "-B", "-c",
             "import tempfile\ndef refuse(**_): raise OSError(1, 'no')\ntempfile.mkdtemp = refuse\n" + DRIVER,
             str(CHECK), "{}", "--json", "--project", str(self.project)],
            env=self.environment(), capture_output=True, text=True, timeout=60)
        self.assertEqual((ran.returncode, json.loads(ran.stdout)["result"]), (3, "not-tested"), ran.stderr)

    # --- what it reads ------------------------------------------------------

    def test_claude_scopes(self):
        good = {"command": str(self.bin / "codegraph"), "args": ["ok"], "env": {"PATH": self.node_path}}
        bad = {"command": "nowhere"}
        (self.project / ".mcp.json").write_text(json.dumps({"mcpServers": {"agentmemory": dict(good, args=["full"])}}))
        self.claude({"mcpServers": {"codegraph": bad},
                     "projects": {str(self.project): {"mcpServers": {"codegraph": good}}, "/other": {"mcpServers": {"agentmemory": bad}}}})
        data = self.report(code=0)
        self.assertEqual(data["by"]["claude", "codegraph"]["status"], "ok", "the project's own entry must win")
        self.assertEqual(data["by"]["claude", "agentmemory"]["status"], "no-entry")
        self.assertEqual({mode for _, mode in self.starts()}, {"ok"}, "a repository's .mcp.json was started")
        self.claude({"mcpServers": {"codegraph": bad}, "projects": {str(self.project): {"disabledMcpServers": ["codegraph"]}}})
        self.assertEqual(self.report(code=0)["by"]["claude", "codegraph"]["status"], "disabled")

    def test_hosts_that_are_not_there(self):
        data = self.report(code=0)
        self.assertEqual({row["status"] for row in data["entries"]}, {"no-host"})
        self.codex("[mcp_servers.codegraph\n")
        (self.home / ".claude.json").write_text("{")
        self.codex('[mcp_servers]\ncodegraph = { command = """x""" }\n')
        data = self.report(code=3, change={"tomllib": None})
        self.assertEqual({row["status"] for row in data["entries"]}, {"unreadable"})

    def test_toml_without_tomllib(self):
        spec = importlib.util.spec_from_file_location("check", CHECK)
        check = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(check)
        text = '''model = "x" # [mcp_servers.codegraph]
[projects."/a.b/c"]
trust_level = "trusted"
[mcp_servers.other]
command = "no"
[mcp_servers."codegraph"] # ours
command = "/a b/code\\"graph" # why
args = [
  "serve", # one
  '--mcp',
]
enabled = true
startup_timeout_sec = 20
env = { CODEGRAPH_MCP_TOOLS = "explore,search", 'PATH' = "/x:/y", }
tools.codegraph_explore.approval_mode = "approve"

[mcp_servers.codegraph.tools.codegraph_node]
approval_mode = "approve"

[mcp_servers.agentmemory]
command = 'npx'
args = ["-y", "@agentmemory/mcp"]
env.AGENTMEMORY_URL = "http://localhost:3111"
env_vars = ["A"]
[[hooks]]
command = "not an entry"
[features]
memories = true
'''
        got = check.toml_servers(text)
        self.assertEqual(got["codegraph"], {
            "command": '/a b/code"graph', "args": ["serve", "--mcp"], "enabled": True, "startup_timeout_sec": "20",
            "env": {"CODEGRAPH_MCP_TOOLS": "explore,search", "PATH": "/x:/y"}})
        self.assertEqual(got["agentmemory"], {
            "command": "npx", "args": ["-y", "@agentmemory/mcp"], "env_vars": ["A"],
            "env": {"AGENTMEMORY_URL": "http://localhost:3111"}})
        if check.tomllib:
            real = check.tomllib.loads(text.replace('"/x:/y", }', '"/x:/y" }'))["mcp_servers"]
            for name in got:
                for key in ("command", "args", "env"):
                    self.assertEqual(got[name][key], real[name][key])
        for odd in ('mcp_servers.codegraph.command = "x"\n', '[mcp_servers]\ncodegraph = { command = "x" }\n',
                    '[mcp_servers.codegraph]\ncommand = "x\n', '[mcp_servers.codegraph]\nargs = ["x"\n'):
            with self.assertRaises(check.Unreadable, msg=odd):
                check.toml_servers(odd)
        self.assertEqual(check.toml_servers("[mcp_servers.other]\ncommand = 1\n"), {})

    def test_guidance_and_a_slow_shell(self):
        self.codex('[mcp_servers.codegraph]\ncommand = "%s"\nenv = { PATH = "%s" }\n' % (self.bin / "codegraph", self.node_path))
        self.assertIn("note: no instruction file names codegraph for Codex", self.run_check().stdout)
        (self.home / ".codex/AGENTS.md").write_text("## CodeGraph\n")
        self.assertEqual(self.report(code=0)["by"]["codex", "codegraph"]["guidance"], "~/.codex/AGENTS.md")
        self.shell(self.node_path, "/bin/sleep 30")
        ran = self.run_check(change={"SHELL_WAIT": 1})
        self.assertIn("did not print its PATH in 1 s", ran.stdout)
        self.assertEqual(ran.returncode, 0, ran.stdout)

    # --- what it leaves alone -----------------------------------------------

    def snapshot(self):
        return {str(p): hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else "folder"
                for p in self.tmp.rglob("*") if p.name != "starts.log"}

    def test_it_changes_nothing(self):
        self.codex('[mcp_servers.codegraph]\ncommand = "codegraph"\nargs = ["ok"]\n')
        self.claude({"mcpServers": {"agentmemory": {"command": "npx", "args": ["crash"]}}})
        before = self.snapshot()
        self.report(code=3)
        self.assertEqual(self.snapshot(), before)

    def test_ctrl_c_stops_what_it_started(self):
        self.codex('[mcp_servers.codegraph]\ncommand = "%s"\nargs = ["hang"]\nenv = { PATH = "%s" }\n'
                   % (self.bin / "codegraph", self.node_path))
        running = subprocess.Popen([sys.executable, "-I", "-S", "-B", str(CHECK), "--project", str(self.project)],
                                   env=self.environment(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        end = time.monotonic() + 20
        while len(self.starts()) < 2 and time.monotonic() < end:
            time.sleep(0.05)
        running.send_signal(signal.SIGINT)
        self.assertEqual(running.wait(10), 130)
        self.assertEqual(len(self.starts()), 2)
        end = time.monotonic() + 5
        while any(alive(pid) for pid, _ in self.starts()) and time.monotonic() < end:
            time.sleep(0.05)
        self.assertFalse(any(alive(pid) for pid, _ in self.starts()), "Ctrl-C left a started process behind")

    # --- the ways in --------------------------------------------------------

    def test_usage(self):
        for args in (["--yes"], ["--timeout", "0"], ["--project", str(self.tmp / "none")], ["codegraph"]):
            ran = subprocess.run([sys.executable, "-I", "-S", "-B", str(CHECK)] + args, env=self.environment(),
                                 capture_output=True, text=True, timeout=30)
            self.assertEqual(ran.returncode, 2, args)
        self.assertEqual(self.report("--check", code=0)["schema"], "agent-mcp-check-v1")

    def test_harness_kit_tool_mcp(self):
        subprocess.run(["git", "init", "-q", str(self.project)], check=True)
        env = dict(self.environment(), PATH=os.environ["PATH"])
        ran = subprocess.run(["bash", str(ROOT / "agent-bootstrap/harness-kit-run.sh"), "--target", str(self.project),
                              "--tool", "mcp", "--check", "--json"], env=env, stdin=subprocess.DEVNULL,
                             capture_output=True, text=True, timeout=60)
        self.assertEqual((ran.returncode, json.loads(ran.stdout)["schema"]), (0, "agent-mcp-check-v1"), ran.stderr)
        status = subprocess.run(["git", "-C", str(self.project), "status", "--porcelain", "--ignored"],
                                capture_output=True, text=True, check=True).stdout
        self.assertEqual(status, "")


if __name__ == "__main__":
    unittest.main()
