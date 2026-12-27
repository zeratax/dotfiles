"""roam-handoff: pack a coding session's handoff for Pi Roam as one zip.

The zip holds HANDOFF.md (written by the agent for whoever continues),
manifest.json (where the work came from and what the zip holds), files/
(copies the next agent needs) and, for work in a jj or git repository,
repo.bundle (the commits its remote doesn't have yet) with REPO.md (how to
restore them). It is dropped on Roam's start screen in the project and
folder where the work belongs, so it lands on that project's machine; the
manifest never names a destination.

    roam-handoff pack <staging-dir> --title "..." [--repo DIR] [--copy] [--reveal]
    roam-handoff inspect <zip>
"""

import argparse
import fnmatch
import hashlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import zipfile
from datetime import datetime
from pathlib import Path

FORMAT = "roam-handoff/1"
# Roam's composer leaves out files over 25 MB; stay under it either way.
MAX_BYTES = 25 * 1000 * 1000
# Basenames that hold credentials far more often than not.
SECRET_NAMES = [
    ".env", ".env.*", "*.pem", "*.key", "*.p12", "*.pfx", "*.keytab", "*.kdbx",
    "id_rsa*", "id_ecdsa*", "id_ed25519*", "id_dsa*", ".netrc", ".pgpass",
    ".git-credentials", "credentials", "credentials.*", "*.secret", "*.secrets",
]
HARMLESS_SUFFIXES = (".example", ".sample", ".template", ".pub")


def tool(path, name):
    """A store path filled in by Nix, else the tool on PATH (for testing)."""
    if not path.startswith("@"):
        return path
    found = shutil.which(name)
    if not found:
        sys.exit(f"roam-handoff: {name} not found")
    return found


GIT = tool("@git@", "git")
GITLEAKS = tool("@gitleaks@", "gitleaks")


def run(cmd, cwd=None, check=True):
    return subprocess.run(cmd, cwd=cwd, check=check, text=True, capture_output=True)


def out(cmd, cwd=None):
    return run(cmd, cwd=cwd).stdout.strip()


def slugify(text):
    slug = re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")
    return slug[:50].rstrip("-") or "handoff"


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def allowed(rel, patterns):
    return any(fnmatch.fnmatch(rel, p) for p in patterns)


def looks_secret(name):
    low = name.lower()
    if low.endswith(HARMLESS_SUFFIXES):
        return False
    return any(fnmatch.fnmatch(low, p) for p in SECRET_NAMES)


def collect(staging, allow):
    """HANDOFF.md and files/**, refusing anything else, links and key files."""
    handoff = staging / "HANDOFF.md"
    if not handoff.is_file() or not handoff.read_text(errors="replace").strip():
        sys.exit(f"roam-handoff: {handoff} is missing or empty")
    extra = sorted(p.name for p in staging.iterdir() if p.name not in ("HANDOFF.md", "files"))
    if extra:
        sys.exit("roam-handoff: the staging folder may only hold HANDOFF.md and files/, found: " + ", ".join(extra))
    entries = [("HANDOFF.md", handoff)]
    problems = []
    files = staging / "files"
    if files.exists():
        for root, dirs, names in os.walk(files):
            for d in list(dirs):
                if (Path(root) / d).is_symlink():
                    problems.append(f"{Path(root, d).relative_to(staging)}: a link (copy the real folder)")
                    dirs.remove(d)
            for n in sorted(names):
                p = Path(root) / n
                rel = p.relative_to(staging).as_posix()
                if p.is_symlink():
                    problems.append(f"{rel}: a link (copy the real file)")
                elif looks_secret(n) and not allowed(rel, allow):
                    problems.append(f"{rel}: looks like a key or credentials file")
                else:
                    entries.append((rel, p))
    if problems:
        sys.exit("roam-handoff: refusing to pack:\n  " + "\n  ".join(problems))
    return entries


def clean_url(url):
    """A remote's address without a user or token in it, GitHub's as https
    (Roam's GitHub App clones over https; it has no ssh key)."""
    if not url:
        return None
    m = re.match(r"^(?:ssh://)?git@github\.com[:/](.+)$", url)
    if m:
        return f"https://github.com/{m.group(1)}"
    return re.sub(r"(://)[^/@]+@", r"\1", url)


def repo_info(repo, slug, tmp):
    """Bundle the commits of the repository at `repo` that its remote lacks."""
    repo = Path(repo).resolve()
    jj = shutil.which("jj")
    if jj and run([jj, "root"], cwd=repo, check=False).returncode == 0:
        vcs = "jj"
        root = out([jj, "root"], cwd=repo)
        gitdir = out([jj, "git", "root"], cwd=repo)
        # This also snapshots the working copy, so @ holds the latest edits.
        tpl = 'commit_id ++ "\\t" ++ change_id ++ "\\t" ++ if(empty, "1", "0") ++ "\\t" ++ description.first_line() ++ "\\n"'
        rows = run([jj, "log", "--no-graph", "-r", "@ | @-", "-T", tpl], cwd=repo).stdout.splitlines()
        head, change, empty, desc = rows[0].split("\t", 3)
        if empty == "1" and not desc and len(rows) > 1:
            head, change, _, desc = rows[1].split("\t", 3)  # an empty, undescribed @ adds nothing
        remotes = out([jj, "git", "remote", "list"], cwd=repo).splitlines()
        pairs = [r.split(None, 1) for r in remotes if r.strip()]
    else:
        vcs = "git"
        root = out([GIT, "-C", str(repo), "rev-parse", "--show-toplevel"])
        gitdir = out([GIT, "-C", str(repo), "rev-parse", "--absolute-git-dir"])
        head = out([GIT, "-C", root, "rev-parse", "HEAD"])
        change = None
        desc = out([GIT, "-C", root, "log", "-1", "--format=%s", head])
        if out([GIT, "-C", root, "status", "--porcelain"]):
            print("roam-handoff: warning: the git working tree has changes that are not in HEAD; they are not in the bundle", file=sys.stderr)
        pairs = [(n, out([GIT, "-C", root, "remote", "get-url", n])) for n in out([GIT, "-C", root, "remote"]).split()]
    remote = dict(pairs).get("origin") or (pairs[0][1] if pairs else None)
    git = [GIT, "--git-dir", gitdir]
    has_remotes = bool(out(git + ["for-each-ref", "--count=1", "refs/remotes"]))
    excl = ["--not", "--remotes"] if has_remotes else []
    count = int(out(git + ["rev-list", "--count", head] + excl))
    ref = f"refs/roam-handoff/{slug}"
    bundle = None
    if count:
        # A ref outside refs/heads and refs/tags, which jj never imports,
        # made only for the bundle and removed straight after.
        run(git + ["update-ref", ref, head])
        try:
            run(git + ["bundle", "create", str(tmp / "repo.bundle"), ref] + excl)
        finally:
            run(git + ["update-ref", "-d", ref])
        bundle = "repo.bundle"
    return {
        "vcs": vcs,
        "root": root,
        "remote": clean_url(remote),
        "head": head,
        "change_id": change,
        "description": desc,
        "bundle": bundle,
        "bundle_ref": ref if bundle else None,
        "commits_in_bundle": count,
        "bundle_needs_remote": bool(bundle and excl),
        "_scan_range": f"{head} --not --remotes" if excl else head,
        "_gitdir": gitdir,
    }


def repo_md(info, slug):
    """Exact restore commands, so nobody has to work them out."""
    ref, head, remote = info["bundle_ref"], info["head"], info["remote"]
    lines = [
        "# Repository",
        "",
        f"- Remote: {remote or 'none'}",
        f"- Head: `{head}`" + (f" (jj change `{info['change_id']}`)" if info["change_id"] else "") + f": {info['description'] or '(no description)'}",
    ]
    if info["bundle"]:
        lines.append(f"- `repo.bundle` holds {info['commits_in_bundle']} commit(s)" + (" the remote doesn't have; restore needs the remote too." if info["bundle_needs_remote"] else ", the whole history."))
    else:
        lines.append("- Everything is on the remote already; there is no bundle.")
    lines += ["", f"Restore into a new folder `repo` next to this file (`H` = the folder this file is in), as branch `handoff/{slug}`:", "", "```bash"]
    lines.append('H="$PWD"')
    if remote:
        lines.append(f"jj git clone --colocate {remote} repo && cd repo")
    else:
        lines.append("mkdir repo && cd repo && git init -q")
    if info["bundle"]:
        lines.append(f"git fetch \"$H/repo.bundle\" '{ref}:refs/heads/handoff/{slug}'")
        if not remote:
            lines.append("jj git init --colocate")
        lines.append(f"jj new handoff/{slug}")
    else:
        lines.append(f"jj new {head}")
    lines += ["```", "", "If the folder already holds a clone of the same repository, fetch the bundle into it the same way instead of cloning."]
    return "\n".join(lines) + "\n"


def scan(entries, info, allow, tmp):
    """gitleaks over the files and the bundled commits; findings stop the pack."""
    findings = []
    scandir = tmp / "scan"
    for rel, src in entries:
        dst = scandir / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
    flags = ["--no-banner", "--redact", "--log-level", "error", "--report-format", "json", "--exit-code", "0"]
    report = tmp / "files.json"
    run([GITLEAKS, "dir", str(scandir)] + flags + ["--report-path", str(report)], cwd=tmp)
    for f in json.loads(report.read_text() or "[]"):
        rel = Path(f["File"]).resolve().relative_to(scandir.resolve()).as_posix()
        if not allowed(rel, allow):
            findings.append(f"{rel}:{f.get('StartLine')}: {f.get('RuleID')} ({f.get('Description')})")
    if info and info["bundle"]:
        report = tmp / "repo.json"
        run([GITLEAKS, "git", info["_gitdir"], "--log-opts", info["_scan_range"]] + flags + ["--report-path", str(report)], cwd=tmp)
        for f in json.loads(report.read_text() or "[]"):
            findings.append(f"commit {f.get('Commit', '')[:12]} {f.get('File')}:{f.get('StartLine')}: {f.get('RuleID')} ({f.get('Description')})")
    if findings:
        sys.exit("roam-handoff: gitleaks found what looks like secrets; nothing was packed:\n  " + "\n  ".join(findings))


def first_message(slug):
    return (f"Unpack the attached handoff into handoff/{slug}/ in this session's folder (overwrite nothing), "
            "read its HANDOFF.md and continue from there. Check what it says against the live state before acting on it.")


def pack(a):
    staging = Path(a.staging).resolve()
    slug = slugify(a.slug or a.title)
    entries = collect(staging, a.allow)
    outdir = Path(a.out).expanduser()
    outdir.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().astimezone()
    with tempfile.TemporaryDirectory(prefix="roam-handoff-") as t:
        tmp = Path(t)
        info = repo_info(a.repo, slug, tmp) if a.repo else None
        scan(entries, info, a.allow, tmp)
        generated = []
        if info:
            (tmp / "REPO.md").write_text(repo_md(info, slug))
            generated.append(("REPO.md", tmp / "REPO.md"))
            if info["bundle"]:
                generated.append(("repo.bundle", tmp / "repo.bundle"))
        session = a.session or os.environ.get("CLAUDE_CODE_SESSION_ID")
        session = session or os.environ.get("OPENCODE_SESSION_ID")
        manifest = {
            "format": FORMAT,
            "title": a.title,
            "slug": slug,
            "created": stamp.isoformat(timespec="seconds"),
            "first_message": first_message(slug),
            "source": {
                "harness": a.harness,
                "host": socket.gethostname(),
                "session": session,
                "cwd": os.getcwd(),
            },
            "files": [
                {"path": rel, "bytes": src.stat().st_size, "sha256": sha256(src)}
                for rel, src in entries + generated
            ],
            "repo": {k: v for k, v in info.items() if not k.startswith("_")} if info else None,
        }
        name = f"{stamp:%Y-%m-%d}-{slug}.handoff.zip"
        target = outdir / name
        n = 2
        while target.exists():
            target = outdir / f"{stamp:%Y-%m-%d}-{slug}-{n}.handoff.zip"
            n += 1
        with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as z:
            z.writestr(zinfo("manifest.json", stamp), json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
            for rel, src in entries + generated:
                z.writestr(zinfo(rel, stamp), src.read_bytes())
    size = target.stat().st_size
    if size > MAX_BYTES:
        biggest = sorted(manifest["files"], key=lambda f: -f["bytes"])[:5]
        target.unlink()
        listing = "\n  ".join(f"{f['path']} {f['bytes'] / 1e6:.1f} MB" for f in biggest)
        sys.exit(f"roam-handoff: the zip would be {size / 1e6:.1f} MB, over Roam's 25 MB upload limit; largest:\n  {listing}")
    print(f"{target}  ({size / 1e3:.0f} kB, {len(manifest['files'])} files)")
    if info:
        what = f"{info['commits_in_bundle']} commit(s) bundled" if info["bundle"] else "nothing to bundle, head is on the remote"
        print(f"repo: {info['remote'] or 'no remote'}, head {info['head'][:12]}, {what}")
    print("\nFirst message for Roam:\n" + manifest["first_message"])
    if a.copy:
        if subprocess.run([tool("@wlcopy@", "wl-copy")], input=manifest["first_message"], text=True).returncode == 0:
            print("(copied to the clipboard)")
    if a.reveal:
        uri = target.resolve().as_uri()
        subprocess.run([tool("@gdbus@", "gdbus"), "call", "--session", "--dest", "org.freedesktop.FileManager1",
                        "--object-path", "/org/freedesktop/FileManager1",
                        "--method", "org.freedesktop.FileManager1.ShowItems", f"['{uri}']", ""],
                       capture_output=True)


def zinfo(name, stamp):
    i = zipfile.ZipInfo(name, date_time=stamp.timetuple()[:6])
    i.compress_type = zipfile.ZIP_DEFLATED
    i.external_attr = 0o644 << 16
    return i


def inspect(a):
    with zipfile.ZipFile(a.zip) as z:
        m = json.loads(z.read("manifest.json"))
        print(f"{m['title']}  [{m['format']}, {m['created']}]")
        s = m["source"]
        print(f"from {s['harness']} on {s['host']}, session {s.get('session')}, in {s['cwd']}")
        for f in m["files"]:
            print(f"  {f['bytes']:>10}  {f['path']}")
        if m.get("repo"):
            r = m["repo"]
            print(f"repo: {r['remote'] or 'no remote'}, head {r['head'][:12]}, {r['commits_in_bundle']} commit(s) in bundle: {r['bundle'] or 'none'}")
        print("\n" + z.read("HANDOFF.md").decode())


def main():
    p = argparse.ArgumentParser(prog="roam-handoff", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    pk = sub.add_parser("pack", help="zip a staging folder (HANDOFF.md + files/) into a handoff")
    pk.add_argument("staging")
    pk.add_argument("--title", required=True)
    pk.add_argument("--slug", help="short name for files and the branch (default: from the title)")
    pk.add_argument("--repo", help="a jj or git repository whose unpushed commits go along as repo.bundle")
    pk.add_argument("--out", default="~/Downloads")
    pk.add_argument("--allow", action="append", default=[], metavar="GLOB",
                    help="a files/ path the secret checks may let through (only once Jona confirmed it holds no secret)")
    pk.add_argument("--session", help="the source session's id (default: $CLAUDE_CODE_SESSION_ID or $OPENCODE_SESSION_ID)")
    pk.add_argument("--harness",
                    default="opencode" if os.environ.get("OPENCODE_SESSION_ID") else "claude-code")
    pk.add_argument("--copy", action="store_true", help="copy the first message for Roam to the clipboard")
    pk.add_argument("--reveal", action="store_true", help="show the zip in the file manager, ready to drag")
    pk.set_defaults(func=pack)
    ins = sub.add_parser("inspect", help="show a handoff zip's manifest, files and HANDOFF.md")
    ins.add_argument("zip")
    ins.set_defaults(func=inspect)
    a = p.parse_args()
    try:
        a.func(a)
    except subprocess.CalledProcessError as e:
        sys.exit(f"roam-handoff: {' '.join(map(str, e.cmd))} failed:\n{e.stderr or e.stdout}")


if __name__ == "__main__":
    main()
