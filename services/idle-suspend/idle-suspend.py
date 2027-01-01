"""Suspend this machine when nobody is using it.

Run every few minutes by idle-suspend.timer. Each run collects the reasons to
stay awake; a run that finds none counts as one idle check, and after
IDLE_CHECKS idle checks in a row it suspends. Any reason resets the count.

  idle-suspend          one check (what the timer runs)
  idle-suspend status   show what a check would see, without counting or suspending

Settings come from the environment (the unit sets them): see the names below.
"""

import json
import os
import pathlib
import subprocess
import sys
import time

RUNTIME = pathlib.Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")) / "idle-suspend"
# swayidle (idle-suspend-watch.service) creates this after IDLE_MINUTES without input
# and removes it on the next input.
DESKTOP_IDLE = RUNTIME / "desktop-idle"
STATE = RUNTIME / "state.json"
DISABLE = pathlib.Path(os.environ.get("DISABLE_FILE", pathlib.Path.home() / ".config/idle-suspend/disable"))

IDLE_CHECKS = int(os.environ.get("IDLE_CHECKS", "3"))
IDLE_MINUTES = os.environ.get("IDLE_MINUTES", "30")
CPU_PERCENT = float(os.environ.get("CPU_PERCENT", "5"))
GPU_PERCENT = float(os.environ.get("GPU_PERCENT", "40"))
# systemd units whose CPU use means someone is working: other users' slices, nix builds.
CPU_UNITS = os.environ.get("CPU_UNITS", "nix-daemon.service").split()
# uids whose GPU processes count as busy (rootless podman maps into a subuid range).
GPU_UIDS = [tuple(map(int, r.split("-"))) if "-" in r else (int(r), int(r))
            for r in os.environ.get("GPU_UIDS", "").split()]
# KDE inhibitions to ignore, by app name (Steam's web helper holds a stuck
# "Video Wake Lock" for hours).
IGNORE_APPS = set(os.environ.get("IGNORE_APPS", "steamwebhelper").split())
WATCHER = "idle-suspend-watch.service"


def run(*cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=30, check=True).stdout
    except (OSError, subprocess.SubprocessError):
        return None


def busctl_json(*args):
    out = run("/usr/bin/busctl", "--json=short", *args)
    return json.loads(out)["data"] if out else None


def desktop():
    """A reason if someone is at the desktop, else None."""
    sessions = json.loads(run("/usr/bin/loginctl", "list-sessions", "--json=short") or "[]")
    if not any(s.get("uid") == os.getuid() and s.get("seat") for s in sessions):
        return None  # nobody logged in at the seat
    if run("/usr/bin/systemctl", "--user", "is-active", "--quiet", WATCHER) is None:
        return f"{WATCHER} isn't running, so desktop idle is unknown"
    if not DESKTOP_IDLE.exists():
        return f"desktop input in the last {IDLE_MINUTES} min"
    return None


def inhibitors():
    reasons = []
    kde = busctl_json("--user", "call", "org.kde.Solid.PowerManagement",
                      "/org/kde/Solid/PowerManagement/PolicyAgent",
                      "org.kde.Solid.PowerManagement.PolicyAgent", "ListInhibitions")
    for app, why in (kde[0] if kde else []):
        if os.path.basename(app) not in IGNORE_APPS:
            reasons.append(f"KDE inhibition: {app} ({why})")
    logind = busctl_json("call", "org.freedesktop.login1", "/org/freedesktop/login1",
                         "org.freedesktop.login1.Manager", "ListInhibitors")
    for what, who, why, mode, uid, pid in (logind[0] if logind else []):
        if mode == "block" and {"sleep", "idle"} & set(what.split(":")):
            reasons.append(f"inhibitor: {who} ({why}), uid {uid}")
    return reasons


def uid_of(pid):
    try:
        for line in pathlib.Path(f"/proc/{pid}/status").read_text().splitlines():
            if line.startswith("Uid:"):
                return int(line.split()[1])
    except OSError:
        pass
    return None


def gpu():
    reasons = []
    samples = []
    for i in range(3):
        out = run("/usr/bin/nvidia-smi", "--query-gpu=utilization.gpu", "--format=csv,noheader,nounits")
        if out:
            samples.append(float(out.split()[0]))
        if i < 2:
            time.sleep(1)
    if samples and sum(samples) / len(samples) > GPU_PERCENT:
        reasons.append(f"GPU at {sum(samples) / len(samples):.0f}%")
    out = run("/usr/bin/nvidia-smi", "--query-compute-apps=pid,process_name", "--format=csv,noheader")
    for line in (out or "").splitlines():
        pid, _, name = line.partition(", ")
        uid = uid_of(pid.strip())
        if uid is not None and any(lo <= uid <= hi for lo, hi in GPU_UIDS):
            reasons.append(f"GPU process of uid {uid}: {name}")
    return reasons


def cpu(state):
    """Reasons from CPU use since the last run. Monotonic time excludes suspend."""
    reasons = []
    now = time.monotonic()
    prev = state.get("cpu", {})
    current = {}
    for unit in CPU_UNITS:
        out = run("/usr/bin/systemctl", "show", unit, "-p", "CPUUsageNSec", "--value")
        try:
            current[unit] = int(out)
        except (TypeError, ValueError):
            continue  # unit not loaded, or no accounting: no CPU use to count
        before = prev.get(unit)
        if before is None or "at" not in prev:
            reasons.append(f"{unit}: no CPU baseline yet")
            continue
        percent = (current[unit] - before) / ((now - prev["at"]) * 1e9) * 100
        if percent > CPU_PERCENT:
            reasons.append(f"{unit} used {percent:.0f}% of a core")
    current["at"] = now
    return reasons, current


def main():
    status = sys.argv[1:] == ["status"]
    RUNTIME.mkdir(parents=True, exist_ok=True)
    try:
        state = json.loads(STATE.read_text())
    except (OSError, ValueError):
        state = {}

    if DISABLE.exists():
        reasons = [f"disabled ({DISABLE} exists)"]
        cpu_reasons, state["cpu"] = cpu(state)
    else:
        cpu_reasons, new_cpu = cpu(state)
        reasons = [r for r in [desktop()] if r] + inhibitors() + gpu() + cpu_reasons
        state["cpu"] = new_cpu

    count = 0 if reasons else state.get("idle_checks", 0) + 1
    if status:
        print("\n".join(reasons) if reasons else
              f"idle: this would be check {count}/{IDLE_CHECKS}")
        return
    state["idle_checks"] = count
    if reasons:
        print("busy: " + "; ".join(reasons))
    elif count < IDLE_CHECKS:
        print(f"idle check {count}/{IDLE_CHECKS}")
    else:
        state["idle_checks"] = 0
        print(f"idle for {IDLE_CHECKS} checks: suspending")
    STATE.write_text(json.dumps(state))
    if not reasons and count >= IDLE_CHECKS:
        # Refused (non-zero) if a blocking inhibitor appeared meanwhile.
        sys.exit(subprocess.run(["/usr/bin/systemctl", "suspend"]).returncode)


if __name__ == "__main__":
    main()
