# MCP check: say why CodeGraph or agentmemory tools are missing

Date: 2026-12-22. Branch: `feature/upgrade-safety-usage-report` (owner: same
branch, after its first part was merged as PR #31). Owner decisions: a
read-only tool that prints the change; the two small kit fixes below in the
same change.

## The case

After a reboot Codex Desktop started with the login session, gave up reading
the login shell after 5 s and kept `/usr/bin:/bin:/usr/sbin:/sbin`. The MCP
entries named `codegraph` and `npx` without a folder, so both servers failed
with "No such file or directory". The settings, the approvals and the
instructions were all in place, and `--tool codegraph --check` still reported
"has a codegraph entry". New sessions failed too. The agents told the user
that access had been taken away.

## The tool

`agent-bootstrap/agent-mcp-check.py`, home and release copies only, run by
`scripts/harness-kit.sh --tool mcp` and `agent-mcp-check`.

- Reads the user settings of Codex, and the user and local scope of Claude
  Code. It leaves out a repository's `.mcp.json`: its commands need the user's
  trust first.
- Starts each entry in an empty temporary folder, with the PATH of this shell
  and with the short PATH, and lists its tools over MCP. Codex passes a fixed
  set of variables to a server; the check passes the same set.
- When a start fails, it tries the full path of the command, then the full
  path plus a `PATH` with its Node.js, and prints only a change that worked.
- agentmemory without `memory_lesson_save` runs without its server; the check
  then connects to the server's port to tell "down" from "refused".
- Compares the commands of a new terminal with those of this shell, because a
  changed entry does not repair the shell: that needs the app reopened.

Must stay true:

- It writes no host setting and nothing in the project, prints no setting's
  value except PATH, and leaves no process behind, also after Ctrl-C.
- It runs on Python 3.9 without a TOML module. A layout it cannot read is
  `unreadable`, never "no entry".
- In a sandbox a failed start is `not testable here`, not a verdict; a missing
  command still counts.

## Not done

- No automatic change. `codex mcp add` over an entry drops its tool
  approvals, and writing two settings formats is a risk the printed change
  avoids.
- Not part of the install or update offers and not a hook: it starts servers
  and takes a few seconds.
- No check of the app logs: their place and format belong to the host.

## Kit fixes in the same change

- The CodeGraph entry the kit adds gets a `PATH` with the Node.js of its
  install.
- The `agentmemory-mcp` skill points to the check instead of naming one cause.
