---
name: keepass
description: Find entries in Jona's KeePassXC database and use their passwords in commands without ever seeing them. Use when a task needs a credential (API token, login, SSH/DB password, …) that lives in KeePass. Never ask Jona to paste a secret into the chat; use `agent-kp` instead.
---

# KeePass passwords via `agent-kp`

`agent-kp` talks to the running KeePassXC over the Secret Service D-Bus API.
**You never see a password, and you must keep it that way.**

- `run` and `forget` go through the `agent-kp` user service (socket-activated
  on `$XDG_RUNTIME_DIR/agent-kp.sock`), which keeps one connection to
  KeePassXC for the whole login. `search`, `ls` and `info` talk to KeePassXC
  directly.
- If the database is locked, KeePassXC asks Jona to unlock it (face auth or
  password, its own prompt).
- Each `run` shows Jona a dialog with the entry, the command, the program
  file it resolves to, your session, the cwd and your reason. The service
  reads your session and cwd from `/proc` of the `agent-kp` process.
  KeePassXC may confirm the access in its own prompt as well, but its
  "Remember" now holds until the service stops.
- If he picks **Allow `<program>` for this session** (with URLs in the
  command: **Allow curl to api.example.com …**), later `run`s on that entry
  **from your session** (`CLAUDE_CODE_SESSION_ID` in Claude Code,
  `OPENCODE_SESSION_ID` in OpenCode) skip the dialog when they
  run the same program file, with the password passed the same way (option
  and `--format`) and any arguments whose `scheme://` URLs name exactly the
  same `scheme://host:port`s, for 6 hours or until the service stops.
  Anything else asks again. `agent-kp` then prints `<program> allowed for this
  session until HH:MM, no dialog` to stderr. Always write URLs with their
  scheme: a host without one isn't seen, so the dialog can't name it.
- **Some runs only get "Allow once"**, because the command could be anything:
  - shells, interpreters and command runners: `sh`, `bash`, `python*`,
    `perl`, `node`, `jq`, `sed`, `env`, `xargs`, `timeout`, `nix`, `uv`,
    `make`, `find`, `pytest`, `npm`, `git` (hooks), `docker`, … (anything
    that runs what its arguments or the project say). That includes
    coreutils: `cat`, `base64`, … are one multi-call binary with `env`.
  - programs outside the Nix store (a script you wrote, `.venv/bin/…`,
    `node_modules/.bin/…`): their code can change between runs.
  - runs without a session ID.

  So call the Nix-installed CLI directly, with `{file}` and `--format` below
  instead of a `sh -c` wrapper, and repeated runs need one approval.
- Every `run` and `forget` lands in the journal with your session (title and
  ID), the command, the cwd and your reason: `journalctl --user -t agent-kp`
  (`-o verbose` for all `KP_*` fields). Service errors:
  `journalctl --user -u agent-kp`.
- The password reaches the command via an env var, stdin or a 0600 tmpfs file,
  never argv. Anything the command prints has it replaced by `********`.

## Finding the entry

Searching and listing only read paths, usernames and URLs, never passwords, and
don't ask Jona anything (unless the DB is locked).

```bash
agent-kp search github          # path<TAB>username<TAB>URL of matching entries
agent-kp ls                     # all entry paths
agent-kp ls Work                # entries under /Work
agent-kp info "/Work/GitHub"    # Path, UserName, URL
```

`--entry` takes a full path (from `search`/`ls`), a title or a UUID. An
ambiguous title fails and lists the candidates.

## Using a password

```bash
# as an env var (default name: $SECRET)
agent-kp run --entry "/Work/GitHub" --env GH_TOKEN \
  --reason "List the open PRs on zeratax/dotfiles" -- gh pr list -R zeratax/dotfiles

# on stdin (password + newline)
agent-kp run --entry "/Servers/registry" --stdin \
  --reason "Log in to the registry to push the archive-browser image" -- \
  docker login -u jona --password-stdin registry.example

# as a file; $NAME holds the path, deleted afterwards
agent-kp run --entry "/Servers/db" --file PGPASSFILE --reason "…" -- psql -h db …

# the file's path as an argument: every {file} after the program is replaced
# by it; --format wraps the password first (every {} becomes the password)
agent-kp run --entry "/Work/GitHub" --format 'Authorization: Bearer {}' \
  --reason "Read my GitHub profile via the API" -- \
  curl -fsS -H @{file} https://api.github.com/user
```

`--format` works with `--env`, `--stdin` and files alike, e.g.
`--stdin --format 'jona:{}'` for a tool that wants `user:password` on stdin.
It does no quoting or escaping, so use it for a header line or a plain value,
not for JSON, netrc or config files, which break on `"`, `\` or spaces in the
password. `curl -H @{file}` needs the full header line, so always pair it
with `--format 'Header-Name: …{}'`; a bare password there is silently dropped.
`{file}` alone implies a file (combine it with `--file NAME` if the tool also
wants the path in a variable); it can't be mixed with `--env` or `--stdin`.
The file has no trailing newline; `--stdin` adds one.

The variable only exists inside the command. **Don't expand it into an
argument with `sh -c '… $SECRET …'`**: that puts the password into the
child's argv, which is world-readable in `/proc`, and a shell only gets "Allow
once" anyway. Look for the tool's file, stdin or env option: a file path
argument (`curl -H @file`, `--password-file`) takes `{file}`, a `*_FILE`
variable takes `--file NAME`, `--password-stdin` takes `--stdin`. If the tool
only takes the password as an argument, ask Jona.

Only the entry's **Password** field is available. Protected custom attributes
are not exposed over Secret Service. Ask Jona if you need one.

## Rules

- **Run every `run` call in the background** (Claude Code:
  `run_in_background: true`, OpenCode: `background: true`) because it waits
  for Jona's approval, and `search`/`ls`/`info` too if the DB may be locked.
  Tell him a dialog may be waiting. Don't poll; you'll be notified.
- **A program allowed for the session is still Jona's call per use.** Give
  the same honest reason and take the same care: the allowance covers any
  arguments, so don't use a program's escape hatches to run other commands
  (`ssh -o ProxyCommand=…`, `psql -c '\! …'`, `gh` aliases and extensions,
  `curl -K`), don't send the password to hosts the dialog didn't name, and
  don't route runs through a wrapper script, symlink, `LD_PRELOAD` or similar
  environment to get around "Allow once". Never talk to `agent-kp.sock`
  yourself, and don't stop, restart or reconfigure the `agent-kp` service or
  socket. `agent-kp forget` drops every allowed program; run it when Jona
  asks.
- Don't unset or change the `CLAUDE_CODE_*` / `OPENCODE_*` / `AI_AGENT`
  variables for `agent-kp`: they're how the log and the dialog name your
  session.
- **Never make the password visible**: no `echo $SECRET`, `env`, `printenv`,
  `set -x`, `cat $FILE`, verbose/debug flags that dump headers, and no writing
  it into files that outlive the command. Masking is a safety net, not
  permission. It misses encoded forms (base64, URL-encoded, hashed) and short
  passwords.
- **Never put the password into argv**, neither expanded by your own shell
  (`--password=$SECRET`) nor by a `sh -c '…'` inside the command: argv is
  world-readable in `/proc`.
- Don't use `secret-tool`, `keepassxc-cli` or raw D-Bus calls to read
  passwords. They would print them into your context.
- **The reason is for Jona**: what the command does with the password. Exit
  126 = denied, dismissed or no answer within 15 min. Don't retry; ask.
- Exit 2 is an error, **not a deny**: e.g. `dialog failed: …` (the dialog
  couldn't show or crashed) or `agent-kp service not reachable`. Tell Jona
  the message; don't treat it as his answer.
- `agent-kp` only reads. To add or change entries, ask Jona.
- Needs KeePassXC running with Secret Service enabled. If it says "no Secret
  Service" or "no collections", tell Jona.
