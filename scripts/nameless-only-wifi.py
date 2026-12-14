#!/usr/bin/env python3
"""Nameless-only mode (D-024): Wi-Fi off/on cycles while Nameless has pages open.

Usage: python3 -I scripts/nameless-only-wifi.py <cycles> <off-seconds> <relay ip>
Per cycle: when the browser gate closed and reopened (from Nameless's own log events), and whether
any socket of Nameless or a WebKit process went anywhere but loopback or the relay (sampled about
five times a second; WebKit processes of other apps count too, so close Safari first).
Wi-Fi is always switched back on."""
import datetime, json, signal, subprocess, sys, time

CYCLES, OFF, RELAY = int(sys.argv[1]), float(sys.argv[2]), sys.argv[3]
run = lambda *a: subprocess.run(a, capture_output=True, text=True).stdout
wifi = lambda on: subprocess.run(["networksetup", "-setairportpower", "en0", "on" if on else "off"])
signal.signal(signal.SIGTERM, lambda *_: (wifi(True), sys.exit(1)))
outside = set()


def sample():
    for line in run("lsof", "-nP", "-i", "-a", "-c", "Nameless", "-c", "com.apple.WebKit").splitlines()[1:]:
        f = line.split()
        if "->" in f[8]:
            remote = f[8].split("->")[1]
            host = remote.rsplit(":", 1)[0].strip("[]")
            if host not in ("127.0.0.1", "::1") and not (host == RELAY and f[7] == "UDP"): outside.add((f[0], f[7], remote))


def gate_events(since):
    out = run("/usr/bin/log", "show", "--start", time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(since - 1)), "--style", "ndjson",
              "--predicate", 'subsystem == "app.nameless" AND eventMessage BEGINSWITH "gate."')
    for line in out.splitlines():
        try: e = json.loads(line)
        except ValueError: continue
        if "eventMessage" in e: yield datetime.datetime.strptime(e["timestamp"], "%Y-%m-%d %H:%M:%S.%f%z").timestamp(), e["eventMessage"].split()[0]


try:
    for n in range(1, CYCLES + 1):
        off = time.time(); wifi(False)
        while time.time() - off < OFF: sample(); time.sleep(0.1)
        on = time.time(); wifi(True)
        opened = None
        while time.time() - on < 60 and opened is None:
            for _ in range(10): sample(); time.sleep(0.1)
            opened = next((t for t, e in gate_events(on) if e == "gate.opened" and t > on), None)
        closed = next((t for t, e in gate_events(off) if e == "gate.invalidated" and t > off - 0.5), None)
        show = lambda t, base: "never" if t is None else f"{t - base:.1f}s"
        print(f"cycle {n}: gate closed {show(closed, off)} after Wi-Fi off, reopened {show(opened, on)} after Wi-Fi on", flush=True)
        for _ in range(40): sample(); time.sleep(0.1)
finally:
    wifi(True)
print("OUTSIDE THE TUNNEL:", outside or "none")
