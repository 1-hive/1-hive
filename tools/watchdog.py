#!/usr/bin/env python3
"""Tell the operator on Telegram when 1-hive is down, and again when it is back.

    watchdog.py [--dry-run]

Run every two minutes by the `1-hive-watchdog` timer (deploy/up.sh). Checks the record's
databases (Postgres containers), the gateway's health, and that every 1-hive service is active
and no 1-hive timer job failed. Since 2026-12-09 also: the Telegram bridge's and the Floor's heartbeat
files (hive-bridge v0.5.61+: a loop that stopped, a step failing again and again, an overdue digest),
the newest backup's age, and that the proto-hive's own watchdog on vm2 (proto-hive deploy/watchdog.py)
has run lately: nothing else would notice vm2, or its watchdog, going silent. A problem must show on two checks in a row before it is
reported, so a restart in progress isn't an alert. Only changes are sent: what broke, and
"all clear" once nothing is wrong. It messages Telegram's API directly (hive-bridge's telegram-say.py),
so it works while the Telegram bridge is down. Touches nothing on the record.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

# The message goes out through hive-bridge's telegram-say.py, as installed by deploy/up.sh.
SAY = Path.home() / ".local" / "share" / "1-hive" / "hive-bridge" / "telegram-say.py"
STATE = Path.home() / ".local" / "share" / "1-hive" / "watchdog.json"
CONTAINERS = ["1hive-pg"]
SERVICES = [
    "1-hive-gateway", "1-hive-supervisor", "1-hive-dispatcher", "1-hive-cos", "1-hive-telegram",
    "1-hive-floor", "1-hive-agent-ports",
]
JOBS = ["1-hive-backup", "1-hive-sweeper", "1-hive-offsite"]  # oneshots: only "failed" is a problem
BRIDGE_DIR = Path.home() / ".local" / "share" / "1-hive" / "hive-bridge"
HEARTBEATS = {   # name -> file (hive-bridge README, "Liveness"); a file that doesn't exist yet is skipped
    "the Telegram bridge": Path(os.environ.get("WATCH_BRIDGE_HEARTBEAT", "~/work/1hive/.telegram/heartbeat.json")).expanduser(),
    "the Floor": Path(os.environ.get("WATCH_FLOOR_HEARTBEAT", "~/work/1hive/.floor/heartbeat.json")).expanduser(),
}
HEARTBEAT_STALE_MIN, STEP_FAILS, DIGEST_LATE_HOURS = 10, 10, 3
BACKUPS = Path.home() / ".local" / "share" / "1-hive" / "backups"
BACKUP_MAX_HOURS = 30
# vm2's watchdog writes its last run here; reading it over SSH is the cross-host check
VM2 = os.environ.get("PROTO_HIVE_SSH", "root@202.181.159.71")
VM2_KEY = Path(os.environ.get("PROTO_HIVE_SSH_KEY", Path.home() / ".ssh" / "proto-hive-review"))
VM2_STATE = "/var/lib/hive/watchdog/state.json"
VM2_STALE_MIN = 15


def ts(v) -> float | None:
    if isinstance(v, (int, float)):
        return float(v)
    try:
        return datetime.fromisoformat(str(v).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def ago(seconds: float) -> str:
    m = int(seconds // 60)
    return f"{m} min" if m < 120 else f"{m // 60} h" if m < 2880 else f"{m // 1440} days"


def heartbeats(now: float) -> list[str]:
    found = []
    for name, f in HEARTBEATS.items():
        if not f.is_file():
            continue
        try:
            hb = json.loads(f.read_text())
        except (OSError, ValueError):
            found.append(f"{name}'s heartbeat file can't be read ({f})")
            continue
        at = ts(hb.get("at")) or f.stat().st_mtime
        if now - at > HEARTBEAT_STALE_MIN * 60:
            found.append(f"{name} has not completed a loop for {ago(now - at)}")
            continue
        for step, s in sorted((hb.get("steps") or {}).items()):
            n = (s or {}).get("consecutive_failures") or 0
            if n >= STEP_FAILS:
                found.append(f"{name}: step {step} failed {n} times in a row ({str((s or {}).get('last_error') or '')[:160]})")
        due = ts((hb.get("digest") or {}).get("next_due_at"))
        if due and now - due > DIGEST_LATE_HOURS * 3600:
            found.append(f"{name}: the daily digest is {ago(now - due)} overdue")
    return found


def backups(now: float) -> list[str]:
    done = sorted(BACKUPS.glob("1-hive-*Z"))
    if done and now - done[-1].stat().st_mtime > BACKUP_MAX_HOURS * 3600:
        return [f"the newest 1-hive backup is {ago(now - done[-1].stat().st_mtime)} old"]
    return []


def vm2(now: float) -> list[str]:
    if not VM2_KEY.exists():
        return []
    r = None
    for _ in range(3):   # vm2's sshd drops some new connections under load
        try:
            r = subprocess.run(["ssh", "-i", str(VM2_KEY), "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", VM2,
                                f"cat {VM2_STATE}"], capture_output=True, text=True, timeout=45)
        except subprocess.TimeoutExpired:
            r = None
            continue
        if r.returncode != 255:
            break
    if r is None or r.returncode == 255:
        return ["vm2 (proto-hive) can't be reached over SSH"]
    try:
        at = ts(json.loads(r.stdout).get("at"))
    except ValueError:
        at = None
    if r.returncode != 0 or at is None:
        return []   # its watchdog hasn't been installed yet (proto-hive deploy/up.sh)
    if now - at > VM2_STALE_MIN * 60:
        return [f"the proto-hive's watchdog on vm2 hasn't run for {ago(now - at)} (hive-watchdog.timer)"]
    return []


def run(*cmd: str) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, timeout=60)


def problems() -> list[str]:
    found = []
    for c in CONTAINERS:
        r = run("podman", "inspect", "--format", "{{.State.Running}}", c)
        if r.stdout.strip() != "true":
            found.append(f"database container {c} is not running")
    for s in SERVICES:
        state = run("systemctl", "--user", "is-active", s).stdout.strip()
        if state != "active":
            found.append(f"{s} is {state or 'unknown'}")
    for j in JOBS:
        if run("systemctl", "--user", "is-failed", j).stdout.strip() == "failed":
            found.append(f"{j} failed its last run")
    if "1-hive-gateway is" not in " ".join(found):
        r = run(str(Path.home() / ".local" / "bin" / "hive"), "health")
        try:
            ok = r.returncode == 0 and json.loads(r.stdout).get("status") == "ok"
        except ValueError:
            ok = False
        if not ok:
            found.append("the record gateway is running but its health check fails")
    now = time.time()
    for check in (heartbeats, backups, vm2):
        try:
            found += check(now)
        except Exception as e:  # one broken check must not hide the others
            found.append(f"watchdog check {check.__name__} raised {e!r}"[:200])
    return found


def main() -> None:
    dry = "--dry-run" in sys.argv
    now = problems()
    if dry:
        print("\n".join(now) or "all clear")
        return
    try:
        prev = json.loads(STATE.read_text())
    except (OSError, ValueError):
        prev = {"seen": [], "reported": []}
    # report a problem once it shows twice in a row; drop it once it's gone
    confirmed = sorted(p for p in now if p in prev["seen"])
    reported = prev["reported"]
    message = None
    if confirmed and confirmed != reported:
        message = "1-hive watchdog: something is down.\n- " + "\n- ".join(confirmed)
        message += "\n(Reply here goes to the chief of staff; the operator's host session can fix this.)"
        reported = confirmed
    elif reported and not now:
        message = "1-hive watchdog: all clear, everything is running again."
        reported = []
    if message:
        r = subprocess.run([sys.executable, str(SAY), message],
                           capture_output=True, text=True, timeout=60)
        if r.returncode != 0:  # retry on the next run
            reported = prev["reported"]
            print("could not send:", r.stderr.strip(), file=sys.stderr)
    STATE.parent.mkdir(parents=True, exist_ok=True)
    STATE.write_text(json.dumps({"seen": sorted(now), "reported": reported}))
    print("\n".join(now) or "all clear")


if __name__ == "__main__":
    main()
