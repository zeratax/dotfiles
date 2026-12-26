"""roam-session: read a Pi Roam session from its link, read-only.

Roam (the self-hosted Pi agent behind roam.abdinghoff.org) runs natively on
the NAS. Its server keeps session metadata in store.sqlite and the text of
every message (user turns and agent replies, no tool calls) in the search
index search.sqlite. This tool runs one small script on the NAS over ssh,
opens both databases with sqlite3 -readonly and prints the conversation.

    roam-session https://roam.abdinghoff.org/w/<root>/<session>?app=...
    roam-session <session-uuid> --all
    roam-session --list
"""

import argparse
import json
import os
import re
import subprocess
import sys
from datetime import datetime

HOST = os.environ.get("ROAM_HOST", "root@192.168.178.161")
SSH = ["ssh", "-F", "/dev/null", "-i", os.path.expanduser("~/.ssh/id_ed25519"),
       "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]
BASE = "https://roam.abdinghoff.org/w/"
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")

# Runs on the NAS as `bash -s -- MODE ARG...`. Every id it puts into SQL is
# checked against the UUID pattern first (here and again on the client).
REMOTE = r"""
set -euo pipefail
d=/var/lib/pi-roam/.local/share/pi/pis/default/server
bin=$(nix-store -qR /run/current-system | grep -m1 -E -- '-sqlite-[0-9.]+-bin$')
[ -n "$bin" ] || { echo "no sqlite3 in the NAS's system closure" >&2; exit 3; }
sq() { "$bin/bin/sqlite3" -readonly -json "$@"; }
W='"pi.things.store:pi.things.workspaces"'
P='"pi.things.store:pi.things.persons"'
uuid='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
mode=$1; shift
info() {  # $1: one session id
  sq "$d/store.sqlite" "select w.workspace as id, w.name, w.pathText as path,
      w.madeAt as made_at, w.archived, p.name as folder, p.kind as folder_kind,
      coalesce(per.name, json_extract(w.madeBy, '\$.kind')) as author,
      w.touchedAt as last_at
    from $W w left join $W p on p.workspace = w.parent
    left join $P per on per.person = json_extract(w.madeBy, '\$.person')
    where w.workspace = '$1' and w.kind = 'pi.sessions.session'"
}
case $mode in
  show)
    sid=
    for ((i = $#; i >= 1; i--)); do  # the last id in the link that is a session
      id=${!i}; [[ $id =~ $uuid ]] || continue
      k=$("$bin/bin/sqlite3" -readonly "$d/store.sqlite" "select kind from $W where workspace = '$id'")
      if [ "$k" = pi.sessions.session ]; then sid=$id; break; fi
    done
    [ -n "$sid" ] || { echo "none of those ids is a Roam session" >&2; exit 4; }
    echo '@@info'; info "$sid"
    echo '@@messages'
    sq "$d/search.sqlite" "select role, messageAt as at, text from messages
      where session = '$sid' order by messageAt, rowid"
    ;;
  list)
    n=$1; [[ $n =~ ^[0-9]+$ ]] || exit 2
    echo '@@list'
    sq "$d/store.sqlite" "select w.workspace as id, w.name, w.pathText as path, w.archived,
        p.name as folder, coalesce(per.name, json_extract(w.madeBy, '\$.kind')) as author,
        w.touchedAt as last_at
      from $W w left join $W p on p.workspace = w.parent
      left join $P per on per.person = json_extract(w.madeBy, '\$.person')
      where w.kind = 'pi.sessions.session'
      order by coalesce(last_at, w.madeAt) desc limit $n"
    ;;
  *) exit 2 ;;
esac
"""


def remote(*args):
    p = subprocess.run(SSH + [HOST, "bash", "-s", "--", *args], input=REMOTE,
                       capture_output=True, text=True, timeout=120)
    if p.returncode != 0:
        sys.exit(f"roam-session: {p.stderr.strip() or f'ssh exited {p.returncode}'}")
    out, key = {}, None
    for line in p.stdout.splitlines(keepends=True):
        if line.startswith("@@"):
            key = line[2:].strip()
            out[key] = ""
        elif key:
            out[key] += line
    # sqlite3 -json prints nothing (not []) for no rows
    return {k: json.loads(v) if v.strip() else [] for k, v in out.items()}


def ts(ms, fmt="%Y-%m-%d %H:%M"):
    return datetime.fromtimestamp(ms / 1000).strftime(fmt) if ms else "?"


def link(path):
    return BASE + path.strip("/") + "?app=pi.coding.app"


def where(row):
    folder = row.get("folder") or "?"
    return "no folder" if folder == "Root" else f"folder {folder}"


def show(args):
    ids = UUID.findall(args.session.lower().split("?")[0])
    if not ids:
        sys.exit("roam-session: no session id in that link")
    r = remote("show", *ids)
    if not r.get("info"):
        sys.exit("roam-session: session not found")
    s, msgs = r["info"][0], r["messages"]
    if args.json:
        json.dump({"session": s, "messages": msgs}, sys.stdout, ensure_ascii=False, indent=1)
        print()
        return
    if args.grep:
        msgs = [m for m in msgs if args.grep.lower() in (m["text"] or "").lower()]
    total = len(msgs)
    if not args.all and not args.grep:
        msgs = msgs[-args.tail:]
    print(f"Session: {s['name']}")
    print(f"In {where(s)}, by {s['author'] or '?'}{', archived' if s.get('archived') else ''}")
    first = ts(r["messages"][0]["at"]) if r["messages"] else ts(s["made_at"])
    line = f"Started {first}, last activity {ts(s['last_at'])}, {len(r['messages'])} messages"
    if args.grep:
        line += f" ({total} match)"
    if len(msgs) < total:
        line += f", showing the last {len(msgs)} (--all for every one)"
    print(line)
    print(f"Link: {link(s['path'])}")
    day = None
    for m in msgs:
        when = datetime.fromtimestamp(m["at"] / 1000)
        stamp = when.strftime("%H:%M:%S" if when.date() == day else "%Y-%m-%d %H:%M:%S")
        day = when.date()
        text = (m["text"] or "").strip()
        if args.short:
            text = " ".join(text.split())
            text = text if len(text) <= 300 else text[:300] + " …"
            print(f"{stamp} {m['role']}: {text}")
        else:
            print(f"\n── {stamp} {m['role']}\n{text}")


def list_sessions(args):
    rows = remote("list", str(args.list))["list"]
    if args.json:
        json.dump(rows, sys.stdout, ensure_ascii=False, indent=1)
        print()
        return
    for s in rows:
        name = " ".join((s["name"] or "").split())[:90]
        extra = ", archived" if s.get("archived") else ""
        print(f"{ts(s['last_at'])}  {name}\n    {where(s)}, by {s['author'] or '?'}{extra}  {link(s['path'])}")


def main():
    ap = argparse.ArgumentParser(description="Read a Pi Roam session (read-only, over ssh to the NAS).")
    ap.add_argument("session", nargs="?", help="a roam.abdinghoff.org/w/... link or a session id")
    ap.add_argument("--all", action="store_true", help="every message, not just the last ones")
    ap.add_argument("--tail", type=int, default=40, metavar="N", help="show the last N messages (default 40)")
    ap.add_argument("--short", action="store_true", help="one line per message, cut at 300 characters")
    ap.add_argument("--grep", metavar="TEXT", help="only messages containing TEXT (any case)")
    ap.add_argument("--list", nargs="?", type=int, const=20, metavar="N",
                    help="list the N most recently active sessions (default 20)")
    ap.add_argument("--json", action="store_true", help="raw JSON")
    args = ap.parse_args()
    if args.list is not None:
        list_sessions(args)
    elif args.session:
        show(args)
    else:
        ap.error("give a session link or id, or --list")


if __name__ == "__main__":
    main()
