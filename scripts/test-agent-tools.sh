#!/usr/bin/env bash
set -euo pipefail

# agent-tools.sh against stub npm, agentmemory, codegraph, claude and codex in
# a fake HOME: check, offer, upgrade and install of both tools, the order of
# their steps, consent rules, secret redaction, process matching, the
# `harness-kit-run.sh --tool` dispatch and the installer's shell block.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOOLS="$ROOT_DIR/agent-bootstrap/agent-tools.sh"
VERIFY="$ROOT_DIR/agent-bootstrap/verify-ai-deps.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/agent-tools-test.XXXXXX")"
TMP="$(cd "$TMP" && pwd -P)"
PIDS=()
cleanup() {
  local pid
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill "$pid" 2>/dev/null || true; done
  [[ -n "${AGENT_TOOLS_TEST_KEEP:-}" ]] || rm -rf "$TMP"
}
trap cleanup EXIT
# The caller's settings must not reach a real data dir or start command.
unset AGENTMEMORY_DATA_DIR AGENTMEMORY_START_CMD AGENT_TOOLS_ASSUME_TTY AGENT_TOOLS_STOP_WAIT
fail() {
  printf 'agent-tools-test: FAIL: %s\n' "$*" >&2
  exit 1
}

AM_PIN="$(sed -n 's/^AGENTMEMORY_TESTED="\(.*\)"$/\1/p' "$VERIFY")"
CG_PIN="$(sed -n 's/^CODEGRAPH_TESTED="\(.*\)"$/\1/p' "$VERIFY")"
[[ -n "$AM_PIN" && -n "$CG_PIN" ]] || fail "pins missing in the verifier"
SECRET="s3cr3t-SENTINEL-$$"
export CALLS="$TMP/calls.log" STATE="$TMP/state"
mkdir -p "$TMP/py" "$TMP/stub" "$STATE" "$TMP/kithome"
ln -s "$(command -v python3)" "$TMP/py/python3"
ln -s "$(command -v git)" "$TMP/py/git"

# mkpkg PREFIX PACKAGE VERSION: an npm global layout whose command is a stub.
cat >"$TMP/mkpkg.sh" <<'SH'
#!/bin/sh
prefix="$1" pkg="$2" ver="$3"
dir="$prefix/lib/node_modules/$pkg"
mkdir -p "$dir/dist/bin" "$prefix/bin"
printf '{"name": "%s", "version": "%s"}\n' "$pkg" "$ver" >"$dir/package.json"
case "$pkg" in
  @agentmemory/agentmemory) cmd=agentmemory script="$dir/dist/cli.mjs" ;;
  *) cmd=codegraph script="$dir/dist/bin/codegraph.js" ;;
esac
cat >"$script" <<'STUB'
#!/bin/sh
name="$(basename "$0")"
echo "$name $*" >>"$CALLS"
case "$name:$1" in
  agentmemory:stop)
    rm -f "$STATE/am-up"
    if [ -f "$STATE/engine.pid" ]; then kill "$(cat "$STATE/engine.pid")" 2>/dev/null; rm -f "$STATE/engine.pid"; fi
    ;;
  agentmemory: | agentmemory:--port) touch "$STATE/am-up" ;;
  codegraph:index)
    if [ -n "${CG_INDEX_DROP:-}" ]; then
      python3 -c 'import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); c.execute("delete from files where path = ?", (sys.argv[2],)); c.commit()' \
        "$2/.codegraph/codegraph.db" "$CG_INDEX_DROP"
    fi
    ;;
esac
exit 0
STUB
chmod +x "$script"
ln -sf "$script" "$prefix/bin/$cmd"
SH
chmod +x "$TMP/mkpkg.sh"

# npm: logs, then installs the stub package into --prefix or the global prefix.
cat >"$TMP/stub/npm" <<SH
#!/bin/sh
echo "npm \$*" >>"\$CALLS"
echo "npm notice AGENTMEMORY_SECRET=$SECRET Authorization: Bearer $SECRET"
if [ "\$1" = prefix ]; then echo "\$NPM_GLOBAL_PREFIX"; exit 0; fi
[ -z "\${NPM_FAIL:-}" ] || exit 1
[ -z "\${NPM_NOOP:-}" ] || exit 0
prefix="\$NPM_GLOBAL_PREFIX" spec=""
while [ \$# -gt 0 ]; do
  case "\$1" in --prefix) prefix="\$2"; shift 2 ;; install | -g) shift ;; *) spec="\$1"; shift ;; esac
done
"$TMP/mkpkg.sh" "\$prefix" "\${spec%@*}" "\${spec##*@}"
SH
for host in claude codex; do
  # shellcheck disable=SC2016 # the stub expands $* and $CALLS itself
  printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n' "$host" >"$TMP/stub/$host"
done
printf '#!/bin/sh\necho v24.16.0\n' >"$TMP/stub/node"
chmod +x "$TMP/stub/"*

# A fake agentmemory server: answers only while $STATE/am-up exists, checks
# the bearer, and serves record counts from $STATE/counts.json.
PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
cat >"$TMP/server.py" <<'PY'
import http.server, json, os, sys
state, secret = sys.argv[2], sys.argv[3]


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if not os.path.exists(os.path.join(state, "am-up")):
            self.close_connection = True
            return
        if "/lessons" in self.path and os.path.exists(os.path.join(state, "lessons-fail")):
            self.send_response(500)
            self.end_headers()
            return
        if self.headers.get("Authorization") != "Bearer " + secret:
            self.send_response(401)
            self.end_headers()
            return
        with open(os.path.join(state, "counts.json")) as handle:
            counts = json.load(handle)
        name, _, query = self.path.split("/agentmemory/", 1)[-1].partition("?")
        items = [{}] * counts.get(name, 0)
        if name == "lessons":
            # Like agentmemory: one slice of at most `limit`, no paging data.
            limit = int(dict(kv.split("=", 1) for kv in query.split("&") if "=" in kv).get("limit", "100"))
            body = {name: items[:limit]}
        else:
            # Pages of three records: the client must follow nextCursor.
            start = 3 if "cursor=p2" in query else 0
            body = {"status": "ok"} if name == "health" else {name: items[start:start + 3]}
            if name != "health" and start == 0 and len(items) > 3:
                body["nextCursor"] = "p2"
            if name != "health" and start == 3:
                body[name] = items[3:]
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PY
(python3 "$TMP/server.py" "$PORT" "$STATE" "$SECRET" & echo "$!" >"$TMP/server.pid")
PIDS+=("$(cat "$TMP/server.pid")")

# new_home: a fresh fake HOME with the secret and an agentmemory data dir.
new_home() {
  rm -rf "${TMP:?}/home" "${STATE:?}"/* "$CALLS"
  mkdir -p "$TMP/home/.agentmemory" "$TMP/home/data" "$TMP/home/.claude" "$TMP/home/.codex"
  printf '%s\n' "$SECRET" >"$TMP/home/.agentmemory/secret"
  printf 'store' >"$TMP/home/data/state_store.db"
  printf '{"hooks": {"Stop": [{"hooks": [{"command": "agentmemory hook stop"}]}]}}\n' >"$TMP/home/.claude/settings.json"
  printf '[mcp_servers.codegraph]\ncommand = "codegraph"\n' >"$TMP/home/.codex/config.toml"
  printf '{"memories": 5, "lessons": 2, "actions": 3}\n' >"$STATE/counts.json"
  : >"$CALLS"
}

# tools PREFIX-BIN... -- ARGS: run agent-tools.sh in the fake environment.
run_tools() {
  local path="$TMP/stub:$TMP/py:/usr/bin:/bin" rc=0
  while [[ "$1" != -- ]]; do path="$1:$path"; shift; done
  shift
  HOME="$TMP/home" PATH="$path" AGENT_BOOTSTRAP_HOME="$TMP/kithome" AGENTMEMORY_URL="http://127.0.0.1:$PORT" \
    NPM_GLOBAL_PREFIX="$TMP/global" AGENT_TOOLS_START_WAIT=10 XDG_STATE_HOME="$TMP/xdg" \
    bash "$TOOLS" "$@" >"$TMP/out" 2>"$TMP/err" || rc=$?
  printf '%s' "$rc"
}
json_field() { python3 -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))[sys.argv[2]]))' "$TMP/out" "$1"; }
called() { grep -Fxq -- "$1" "$CALLS" || fail "expected call '$1'; calls: $(tr '\n' '|' <"$CALLS")"; }
not_called() { ! grep -Fq -- "$1" "$CALLS" || fail "unexpected call '$1'"; }
order() { # CALL... in this order
  python3 - "$CALLS" "$@" <<'PY' || fail "calls out of order: $*"
import sys
lines = open(sys.argv[1]).read().splitlines()
at = [next(i for i, line in enumerate(lines) if line == want) for want in sys.argv[2:]]
sys.exit(0 if at == sorted(at) else 1)
PY
}
# shellcheck disable=SC2012 # log names have no odd characters
last_log() { ls -t "$TMP/kithome/logs/"agent-tools-*[0-9].log | head -n 1; }

# --- check ------------------------------------------------------------------
new_home
[[ "$(run_tools -- agentmemory --check --json)" == 3 ]] || fail "check with nothing installed did not exit 3"
[[ "$(json_field action)" == '"install"' && "$(json_field installed)" == null ]] || fail "missing tool: $(cat "$TMP/out")"

"$TMP/mkpkg.sh" "$TMP/am-pin" @agentmemory/agentmemory "$AM_PIN"
[[ "$(run_tools "$TMP/am-pin/bin" -- agentmemory --check --json)" == 0 ]] || fail "check at the pin did not exit 0"
[[ "$(json_field action)" == '"none"' ]] || fail "at the pin: $(cat "$TMP/out")"

"$TMP/mkpkg.sh" "$TMP/cg-new" @colbymchenry/codegraph 99.0.0
[[ "$(run_tools "$TMP/cg-new/bin" -- codegraph --check --json)" == 0 ]] || fail "check above the pin did not exit 0"
[[ "$(json_field action)" == '"newer-than-pin"' ]] || fail "above the pin: $(cat "$TMP/out")"
[[ "$(run_tools "$TMP/cg-new/bin" -- codegraph --yes)" == 0 ]] || fail "--yes above the pin did not exit 0"
not_called "npm install"

"$TMP/mkpkg.sh" "$TMP/am-old" @agentmemory/agentmemory 0.9.1
touch "$STATE/am-up"
[[ "$(run_tools "$TMP/am-old/bin" -- agentmemory --check --json)" == 3 ]] || fail "check of an old copy did not exit 3"
[[ "$(json_field action)" == '"upgrade"' ]] || fail "old copy: $(cat "$TMP/out")"
[[ "$(json_field needs_consent)" == '["stop-server"]' ]] || fail "old copy consent: $(cat "$TMP/out")"
[[ "$(json_field optional_steps)" == '["migrate-graph"]' ]] || fail "old copy optional steps: $(cat "$TMP/out")"
[[ ! -s "$CALLS" ]] || fail "--check ran something: $(cat "$CALLS")"
# Lessons come back unpaged: all 6,001 are counted, not one page of them.
printf '{"memories": 5, "lessons": 6001, "actions": 3}\n' >"$STATE/counts.json"
[[ "$(run_tools "$TMP/am-old/bin" -- agentmemory --check)" == 3 ]] || fail "check with many lessons did not exit 3"
grep -Fq "lessons: 6001" "$TMP/out" || fail "lessons were not all counted: $(grep records "$TMP/out")"
printf '{"memories": 5, "lessons": 2, "actions": 3}\n' >"$STATE/counts.json"

# Two installs refuse and name --prefix.
"$TMP/mkpkg.sh" "$TMP/am-two" @agentmemory/agentmemory 0.9.2
[[ "$(run_tools "$TMP/am-old/bin" "$TMP/am-two/bin" -- agentmemory --check)" == 1 ]] || fail "two installs did not refuse"
grep -Fq -- "--prefix" "$TMP/out" || fail "two installs did not name --prefix"
[[ "$(run_tools "$TMP/am-old/bin" "$TMP/am-two/bin" -- agentmemory --check --prefix "$TMP/am-two")" == 3 ]] ||
  fail "--prefix did not pick one install"

# A wrapper script that names the prefix's bin directory is the same install.
mkdir -p "$TMP/wrap"
# shellcheck disable=SC2016 # the wrapper expands its own variables
printf '#!/usr/bin/env bash\nNODE_BIN="%s/bin"\nexec "${NODE_BIN}/agentmemory" "$@"\n' "$TMP/am-old" >"$TMP/wrap/agentmemory"
chmod +x "$TMP/wrap/agentmemory"
[[ "$(run_tools "$TMP/wrap" -- agentmemory --check --json)" == 3 ]] || fail "wrapper: $(cat "$TMP/out")"
[[ "$(json_field installed)" == '"0.9.1"' ]] || fail "wrapper did not lead to the install: $(cat "$TMP/out")"

# --- offer and usage --------------------------------------------------------
[[ "$(run_tools "$TMP/am-pin/bin" -- agentmemory --offer)" == 0 && ! -s "$TMP/out" ]] || fail "offer at the pin was not quiet"
[[ "$(run_tools "$TMP/am-old/bin" -- agentmemory --offer)" == 0 ]] || fail "offer did not exit 0"
[[ "$(wc -l <"$TMP/out" | tr -d ' ')" == 1 ]] || fail "offer without a terminal printed more than one line"
grep -Fq "scripts/harness-kit.sh --tool agentmemory" "$TMP/out" || fail "offer line: $(cat "$TMP/out")"
[[ "$(run_tools -- nothing)" == 2 ]] || fail "unknown tool did not exit 2"
[[ "$(run_tools -- codegraph --bogus)" == 2 ]] || fail "unknown option did not exit 2"
[[ "$(run_tools -- codegraph --offer --json)" == 2 ]] || fail "--offer --json did not exit 2"

# Default mode with a terminal and the answer no changes nothing.
: >"$CALLS"
rc=0
printf 'n\n' | HOME="$TMP/home" PATH="$TMP/am-old/bin:$TMP/stub:$TMP/py:/usr/bin:/bin" AGENT_BOOTSTRAP_HOME="$TMP/kithome" \
  AGENTMEMORY_URL="http://127.0.0.1:$PORT" AGENT_TOOLS_ASSUME_TTY=1 bash "$TOOLS" agentmemory >"$TMP/out" 2>&1 || rc=$?
[[ "$rc" == 3 ]] || fail "declined default run exited $rc"
[[ ! -s "$CALLS" ]] || fail "declined default run changed something: $(cat "$CALLS")"

# --- agentmemory upgrade ----------------------------------------------------
new_home
"$TMP/mkpkg.sh" "$TMP/am-up" @agentmemory/agentmemory 0.9.1
touch "$STATE/am-up"
rc="$(AGENTMEMORY_DATA_DIR="$TMP/home/data" run_tools "$TMP/am-up/bin" -- agentmemory --yes --json)"
[[ "$rc" == 0 ]] || fail "agentmemory --yes exited $rc: $(cat "$TMP/out" "$TMP/err")"
[[ "$(json_field result)" == '"done"' ]] || fail "agentmemory result: $(cat "$TMP/out")"
order "agentmemory stop --port $PORT" "npm install -g --prefix $TMP/am-up @agentmemory/agentmemory@$AM_PIN" \
  "agentmemory connect claude-code --with-hooks" "agentmemory --port $PORT"
not_called "agentmemory connect codex"
not_called "graph-index"
backup="$(find "$TMP/home/.agentmemory/backups" -mindepth 1 -maxdepth 1 -type d)"
[[ -f "$backup/state_store.db" && "$backup" == *"-0.9.1" ]] || fail "no backup of the store: $backup"
mode="$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$backup")"
[[ "$mode" == 700 ]] || fail "backup is mode $mode, not 700"
[[ "$(sed -n 's/.*"version": "\(.*\)".*/\1/p' "$TMP/am-up/lib/node_modules/@agentmemory/agentmemory/package.json")" == "$AM_PIN" ]] ||
  fail "the pin was not installed"
for file in "$TMP/out" "$TMP/err" "$(last_log)"; do
  ! grep -Fq "$SECRET" "$file" || fail "the secret is in $file"
done
grep -Fq "AGENTMEMORY_SECRET=***" "$(last_log)" || fail "the log was not redacted where the secret was"

# A store that is a directory of per-key files (agentmemory 0.9.33 has one):
# found without AGENTMEMORY_DATA_DIR and backed up whole.
new_home
rm -f "$TMP/home/data/state_store.db"
mkdir -p "$TMP/home/data/state_store.db"
printf 'a' >"$TMP/home/data/state_store.db/mem%3Aactions.bin"
printf 'b' >"$TMP/home/data/state_store.db/mem%3Alessons.bin"
"$TMP/mkpkg.sh" "$TMP/am-dir" @agentmemory/agentmemory 0.9.1
touch "$STATE/am-up"
rc="$(run_tools "$TMP/am-dir/bin" -- agentmemory --yes --json)"
[[ "$rc" == 0 ]] || fail "agentmemory --yes with a store directory exited $rc: $(cat "$TMP/out" "$TMP/err")"
backup="$(find "$TMP/home/.agentmemory/backups" -mindepth 1 -maxdepth 1 -type d)"
diff -rq "$TMP/home/data/state_store.db" "$backup/state_store.db" >/dev/null ||
  fail "the store directory was not backed up whole: $backup"

# A copy of a store directory that differs refuses before npm runs and starts
# the old server again.
new_home
rm -f "$TMP/home/data/state_store.db"
mkdir -p "$TMP/home/data/state_store.db" "$TMP/cp-damage"
printf 'a' >"$TMP/home/data/state_store.db/mem%3Aactions.bin"
cat >"$TMP/cp-damage/cp" <<'SH'
#!/usr/bin/env bash
# cp, then damage the store's copy when the target holds one.
/bin/cp "$@" || exit
for last; do :; done
shard="${last%/}/state_store.db/mem%3Aactions.bin"
[[ ! -f "$shard" ]] || printf 'Z' >>"$shard"
SH
chmod +x "$TMP/cp-damage/cp"
"$TMP/mkpkg.sh" "$TMP/am-dmg" @agentmemory/agentmemory 0.9.1
touch "$STATE/am-up"
rc="$(run_tools "$TMP/cp-damage" "$TMP/am-dmg/bin" -- agentmemory --yes)"
[[ "$rc" == 1 ]] || fail "a backup that differs from the store exited $rc"
not_called "npm install"
grep -Fq "backup check failed" "$(last_log)" || fail "no backup check failure in the log"
[[ -f "$STATE/am-up" ]] || fail "the server was not started again after a failed backup"

# --migrate-graph runs the one-way migration after the start; fewer records warn.
new_home
"$TMP/mkpkg.sh" "$TMP/am-mg" @agentmemory/agentmemory 0.9.1
touch "$STATE/am-up"
cat >"$TMP/stub/npm-drop" <<SH
#!/bin/sh
printf '{"memories": 4, "lessons": 2, "actions": 3}\n' >"$STATE/counts.json"
exec "$TMP/stub/npm" "\$@"
SH
chmod +x "$TMP/stub/npm-drop"
mkdir -p "$TMP/stub-drop"
ln -sf "$TMP/stub/npm-drop" "$TMP/stub-drop/npm"
rc="$(AGENTMEMORY_DATA_DIR="$TMP/home/data" run_tools "$TMP/stub-drop" "$TMP/am-mg/bin" -- agentmemory --yes --migrate-graph)"
[[ "$rc" == 3 ]] || fail "fewer records did not exit 3: $(cat "$TMP/out")"
grep -Fq "fewer records after the upgrade: memories: 5 before, 4 after" "$TMP/out" || fail "no record warning: $(cat "$TMP/out")"
order "agentmemory --port $PORT" "agentmemory graph-index migrate --allow-legacy-scan"

# A count that fails after the upgrade is unknown, not zero: no warning.
new_home
"$TMP/mkpkg.sh" "$TMP/am-lf" @agentmemory/agentmemory 0.9.1
touch "$STATE/am-up"
cat >"$TMP/stub/npm-lf" <<SH
#!/bin/sh
touch "$STATE/lessons-fail"
exec "$TMP/stub/npm" "\$@"
SH
chmod +x "$TMP/stub/npm-lf"
mkdir -p "$TMP/stub-lf"
ln -sf "$TMP/stub/npm-lf" "$TMP/stub-lf/npm"
rc="$(AGENTMEMORY_DATA_DIR="$TMP/home/data" run_tools "$TMP/stub-lf" "$TMP/am-lf/bin" -- agentmemory --yes)"
[[ "$rc" == 0 ]] || fail "a failed lesson count warned: $(cat "$TMP/out")"
! grep -Fq "fewer records" "$TMP/out" || fail "a failed count was read as zero"

# No data dir and no terminal: refuse before stopping anything.
new_home
rm -rf "$TMP/home/data"
touch "$STATE/am-up"
"$TMP/mkpkg.sh" "$TMP/am-nd" @agentmemory/agentmemory 0.9.1
[[ "$(run_tools "$TMP/am-nd/bin" -- agentmemory --yes)" == 1 ]] || fail "unknown data dir did not refuse"
not_called "agentmemory stop"

# A failed npm install starts the old server again and fails.
new_home
"$TMP/mkpkg.sh" "$TMP/am-nf" @agentmemory/agentmemory 0.9.1
touch "$STATE/am-up"
rc="$(NPM_FAIL=1 AGENTMEMORY_DATA_DIR="$TMP/home/data" run_tools "$TMP/am-nf/bin" -- agentmemory --yes)"
[[ "$rc" == 1 ]] || fail "failed npm install exited $rc"
order "agentmemory stop --port $PORT" "agentmemory --port $PORT"
[[ -f "$STATE/am-up" ]] || fail "the server was not started again after a failed install"
grep -Fq "to go back:" "$TMP/out" || fail "no rollback line after a failed install"

# npm succeeds but nothing readable is installed: the old server starts again.
new_home
"$TMP/mkpkg.sh" "$TMP/am-noop" @agentmemory/agentmemory 0.9.1
touch "$STATE/am-up"
rc="$(NPM_NOOP=1 AGENTMEMORY_DATA_DIR="$TMP/home/data" run_tools "$TMP/am-noop/bin" -- agentmemory --yes)"
[[ "$rc" == 1 ]] || fail "an unreadable install exited $rc"
[[ -f "$STATE/am-up" ]] || fail "the server was not started again after an unreadable install"
grep -Fq "to go back:" "$TMP/out" || fail "no rollback line after an unreadable install"

# The server does not answer but its engine still holds the store: stop it
# before the backup; an engine that survives the stop refuses the upgrade.
start_engine() {
  ( (exec -a iii perl -e 'sleep 300' -- --file "$TMP/home/data/compose/worker-compose.yaml") >/dev/null 2>&1 &
    echo "$!" >"$STATE/engine.pid")
  PIDS+=("$(cat "$STATE/engine.pid")")
}
new_home
"$TMP/mkpkg.sh" "$TMP/am-hung" @agentmemory/agentmemory 0.9.1
start_engine
rc="$(AGENT_TOOLS_STOP_WAIT=3 AGENTMEMORY_DATA_DIR="$TMP/home/data" run_tools "$TMP/am-hung/bin" -- agentmemory --yes)"
[[ "$rc" == 0 ]] || fail "a hung server was not handled: $(cat "$TMP/out")"
order "agentmemory stop --port $PORT" "npm install -g --prefix $TMP/am-hung @agentmemory/agentmemory@$AM_PIN"
new_home
"$TMP/mkpkg.sh" "$TMP/am-stuck" @agentmemory/agentmemory 0.9.1
start_engine
cp "$STATE/engine.pid" "$TMP/stuck.pid"
rm -f "$STATE/engine.pid"
rc="$(AGENT_TOOLS_STOP_WAIT=2 AGENTMEMORY_DATA_DIR="$TMP/home/data" run_tools "$TMP/am-stuck/bin" -- agentmemory --yes)"
[[ "$rc" == 1 ]] || fail "an engine that survived the stop did not refuse: $rc"
not_called "npm install"
[[ ! -d "$TMP/home/.agentmemory/backups" ]] || fail "a backup was taken while the engine still ran"
kill "$(cat "$TMP/stuck.pid")" 2>/dev/null || true

# --- agentmemory install ----------------------------------------------------
new_home
rm -rf "$TMP/global"
[[ "$(run_tools "$TMP/global/bin" -- agentmemory --yes)" == 0 ]] || fail "install: $(cat "$TMP/out" "$TMP/err")"
order "npm install -g @agentmemory/agentmemory@$AM_PIN" "agentmemory init" "agentmemory --port $PORT" \
  "agentmemory connect claude-code --with-hooks" "agentmemory connect codex --with-hooks"

# --- CodeGraph upgrade ------------------------------------------------------
new_home
"$TMP/mkpkg.sh" "$TMP/cg-old" @colbymchenry/codegraph 0.9.7
project="$TMP/project"
rm -rf "$project"
mkdir -p "$project/.codegraph" "$project/src"
git -C "$project" init -q
printf 'fun a() {}\n' >"$project/src/A.kt"
printf 'fun b() {}\n' >"$project/src/B.kt"
printf '<x/>\n' >"$project/src/a.xml"
printf '.agents/\n.codegraph/\n' >"$project/.gitignore"
python3 - "$project/.codegraph/codegraph.db" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("create table files (path text, language text)")
c.executemany("insert into files values (?, ?)", [("src/A.kt", "kotlin"), ("src/B.kt", "kotlin"),
                                                   ("src/a.xml", "xml"), (".agents/copy/A.kt", "kotlin")])
c.commit()
PY
# Detached from job control: one process of the install (argv0 under its
# bin), one unrelated process that only names a file of the package.
( (exec -a "$TMP/cg-old/bin/codegraph" sleep 300) >/dev/null 2>&1 & echo "$!" >"$TMP/own.pid")
( (exec -a vim perl -e 'sleep 301' "$TMP/cg-old/lib/node_modules/@colbymchenry/codegraph/README.md") >/dev/null 2>&1 &
  echo "$!" >"$TMP/other.pid")
( (exec -a "$TMP/cg-old/bin/codegraph-worker" sleep 302) >/dev/null 2>&1 & echo "$!" >"$TMP/worker.pid")
own="$(cat "$TMP/own.pid")"
other="$(cat "$TMP/other.pid")"
worker="$(cat "$TMP/worker.pid")"
PIDS+=("$own" "$other" "$worker")
printf '{"projects": {"/elsewhere": {"mcpServers": {"codegraph": {}}}}}\n' >"$TMP/home/.claude.json"
sleep 0.5
rc="$(run_tools "$TMP/cg-old/bin" -- codegraph --check --json --project "$project")"
[[ "$rc" == 3 && "$(json_field needs_consent)" == '["stop-processes"]' ]] || fail "codegraph check: $(cat "$TMP/out")"
rc="$(run_tools "$TMP/cg-old/bin" -- codegraph --yes --project "$project")"
[[ "$rc" == 0 ]] || fail "codegraph --yes exited $rc: $(cat "$TMP/out" "$TMP/err")"
! kill -0 "$own" 2>/dev/null || fail "the install's process is still running"
kill -0 "$other" 2>/dev/null || fail "an unrelated process was stopped"
kill -0 "$worker" 2>/dev/null || fail "bin/codegraph-worker was taken for bin/codegraph"
order "npm install -g --prefix $TMP/cg-old @colbymchenry/codegraph@$CG_PIN" "codegraph telemetry off" \
  "claude mcp add --scope user codegraph -e DO_NOT_TRACK=1 -e CODEGRAPH_MCP_TOOLS=explore,search,node,callers,callees,impact,status,files -e CODEGRAPH_EXPLORE_MAX_CHARS=8000 -e PATH=$TMP/stub:/usr/bin:/bin:/usr/sbin:/sbin -- $TMP/cg-old/bin/codegraph serve --mcp" \
  "codegraph index $project"
not_called "codex mcp add"
grep -Fq "Codex: kept your codegraph MCP entry" "$TMP/out" || fail "kept Codex entry not reported"
grep -Fq "same file counts per language" "$TMP/out" || fail "no count comparison: $(cat "$TMP/out")"
not_called "codegraph upgrade"
not_called "codegraph install"

# --prefix B while another install leads PATH: the hosts get B's executable.
new_home
"$TMP/mkpkg.sh" "$TMP/cg-a" @colbymchenry/codegraph 0.9.7
"$TMP/mkpkg.sh" "$TMP/cg-b" @colbymchenry/codegraph 0.9.7
cp "$TMP/stub/node" "$TMP/cg-b/bin/node"
rc="$(run_tools "$TMP/cg-a/bin" "$TMP/cg-b/bin" -- codegraph --yes --prefix "$TMP/cg-b")"
[[ "$rc" == 0 ]] || fail "--prefix upgrade exited $rc: $(cat "$TMP/out")"
grep -Fq -- "-- $TMP/cg-b/bin/codegraph serve --mcp" "$CALLS" || fail "the MCP entry does not name the chosen install"
# The entry must also start from an app that has only the system PATH.
grep -Fq -- "-e PATH=$TMP/cg-b/bin:/usr/bin:/bin:/usr/sbin:/sbin -- " "$CALLS" || fail "the MCP entry does not name the install's own node"
not_called "--prefix $TMP/cg-a"

# A rebuilt index that lost a tracked Kotlin file warns; a lost XML file does not.
new_home
"$TMP/mkpkg.sh" "$TMP/cg-x" @colbymchenry/codegraph 0.9.7
rc="$(CG_INDEX_DROP=src/a.xml run_tools "$TMP/cg-x/bin" -- codegraph --yes --project "$project")"
[[ "$rc" == 0 ]] || fail "an XML drop warned: $(cat "$TMP/out")"
"$TMP/mkpkg.sh" "$TMP/cg-k" @colbymchenry/codegraph 0.9.7
rc="$(CG_INDEX_DROP=src/B.kt run_tools "$TMP/cg-k/bin" -- codegraph --yes --project "$project")"
[[ "$rc" == 3 ]] || fail "a Kotlin drop did not exit 3: $(cat "$TMP/out")"
grep -Fq "kotlin: 2 before, 1 after" "$TMP/out" || fail "Kotlin drop not named (ignored copies must not count): $(cat "$TMP/out")"

# --- harness-kit-run.sh --tool ------------------------------------------------
new_home
repo="$TMP/repo"
mkdir -p "$repo"
git -C "$repo" init -q
rc=0
HOME="$TMP/home" PATH="$TMP/cg-old/bin:$TMP/stub:$TMP/py:/usr/bin:/bin" AGENT_BOOTSTRAP_HOME="$TMP/kithome" \
  bash "$ROOT_DIR/agent-bootstrap/harness-kit-run.sh" --target "$repo" --tool codegraph --check --json >"$TMP/out" 2>"$TMP/err" || rc=$?
[[ "$rc" == 0 ]] || fail "--tool dispatch exited $rc: $(cat "$TMP/out" "$TMP/err")"
[[ "$(json_field tool)" == '"codegraph"' ]] || fail "--tool did not print the tool report"
[[ -z "$(git -C "$repo" status --porcelain --ignored)" ]] || fail "--tool --check wrote into the project"
rc=0
HOME="$TMP/home" PATH="$TMP/stub:$TMP/py:/usr/bin:/bin" \
  bash "$ROOT_DIR/agent-bootstrap/harness-kit-run.sh" --target "$repo" --tool codegraph >"$TMP/out" 2>"$TMP/err" || rc=$?
[[ "$rc" == 3 ]] || fail "bare --tool exited $rc: $(cat "$TMP/err")"

# --- installer shell block ----------------------------------------------------
kh="$TMP/kh"
rc_file="$TMP/zshrc"
HOME="$TMP/home" PATH="$TMP/stub:$TMP/py:/usr/bin:/bin" bash "$ROOT_DIR/agent-bootstrap/install-agent-bootstrap-home.sh" \
  --home "$kh" --zshrc "$rc_file" --write-zshrc --no-git >"$TMP/out" 2>&1 || fail "installer failed: $(tail -5 "$TMP/out")"
if ! grep -Fq 'agent-memory-update()' "$rc_file" || ! grep -Fq 'agent-codegraph-update()' "$rc_file" ||
  ! grep -Fq 'agent-mcp-check()' "$rc_file"; then
  fail "the shell block lacks the tool functions"
fi
HOME="$TMP/home" python3 -I -S -B "$kh/agent-mcp-check.py" --help >/dev/null || fail "the exported agent-mcp-check.py does not run"
[[ -x "$kh/agent-tools.sh" ]] || fail "the installer did not export agent-tools.sh"
grep -Fq "agentmemory is not installed" "$TMP/out" || fail "the installer did not offer agentmemory"
printf 'keep me\n# >>> agent-bootstrap >>>\nexport AGENT_BOOTSTRAP_HOME=/elsewhere\n# <<< agent-bootstrap <<<\n' >"$TMP/zshrc-other"
cp "$TMP/zshrc-other" "$TMP/zshrc-other.orig"
HOME="$TMP/home" PATH="$TMP/stub:$TMP/py:/usr/bin:/bin" bash "$ROOT_DIR/agent-bootstrap/install-agent-bootstrap-home.sh" \
  --home "$kh" --zshrc "$TMP/zshrc-other" --refresh-zshrc --no-git >"$TMP/out" 2>&1 || fail "refresh run failed"
cmp -s "$TMP/zshrc-other" "$TMP/zshrc-other.orig" || fail "--refresh-zshrc rewrote another home's block"
grep -Fq 'Add this managed block manually' "$TMP/out" || fail "no block hint when nothing was refreshed"
printf 'keep me\n# >>> agent-bootstrap >>>\nexport AGENT_BOOTSTRAP_HOME=%s\nagent-update() { :; }\n# <<< agent-bootstrap <<<\n' "$kh" >"$TMP/zshrc-own"
HOME="$TMP/home" PATH="$TMP/stub:$TMP/py:/usr/bin:/bin" bash "$ROOT_DIR/agent-bootstrap/install-agent-bootstrap-home.sh" \
  --home "$kh" --zshrc "$TMP/zshrc-own" --refresh-zshrc --no-git >"$TMP/out" 2>&1 || fail "own refresh run failed"
if ! grep -Fq 'agent-codegraph-update()' "$TMP/zshrc-own" || ! grep -Fxq 'keep me' "$TMP/zshrc-own"; then
  fail "--refresh-zshrc did not refresh this home's block"
fi

printf 'agent-tools-test: ok\n'
