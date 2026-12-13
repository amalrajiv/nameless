#!/usr/bin/env python3
"""NET-05: Wi-Fi off/on cycles with the Nameless tunnel connected (docs/experiments/NET-05.md).

Usage: python3 -I scripts/net05-cycles.py <cycles> <off-seconds> <out-dir>

While cycling it records, with timestamps:
- the VPN status (`scutil --nc status Nameless`), every 0.25 s;
- two probes, started every 0.5 s from Wi-Fi off until recovery and every 2 s otherwise, each asking ipv4.am.i.mullvad.net where it came out:
    unbound  - an ordinary request, like most apps make;
    bound    - a request bound to Wi-Fi (curl --interface en0), the kind that leaked in NET-01.
  An answer from a Mullvad exit is "tunnel", any other answer is a LEAK, no answer is "none";
- after the run, the browser gate events from the unified log (subsystem app.nameless).
Wi-Fi is always switched back on at the end, also on Ctrl-C or an error. If the tunnel does not
recover within 90 s the run stops and the VPN is restarted (a stuck tunnel blocks the whole Mac);
probe answers after that restart are not counted.
"""
import json, os, signal, subprocess, sys, threading, time

CYCLES, OFF, OUT = int(sys.argv[1]), float(sys.argv[2]), sys.argv[3]
WIFI = "en0"
os.makedirs(OUT, exist_ok=True)
events_path = os.path.join(OUT, "events.jsonl")
lock = threading.Lock()
stop = threading.Event()
state = {"status": None, "switching": False, "last_tunnel_start": 0.0}


def log(kind, **fields):
    fields.update(kind=kind, t=round(time.time(), 3))
    with lock, open(events_path, "a") as f:
        f.write(json.dumps(fields) + "\n")


def wifi(on):
    result = subprocess.run(["networksetup", "-setairportpower", WIFI, "on" if on else "off"], capture_output=True, text=True)
    log("wifi", on=on, rc=result.returncode, err=result.stderr.strip()[:200])
    return result.returncode == 0 and not result.stderr.strip()


def vpn_status():
    out = subprocess.run(["scutil", "--nc", "status", "Nameless"], capture_output=True, text=True).stdout
    return out.splitlines()[0].strip() if out else "?"


def status_poller():
    while not stop.is_set():
        s = vpn_status()
        if s != state["status"]:
            state["status"] = s
            log("vpn", status=s)
        time.sleep(0.25)


def probe(bound):
    cmd = ["curl", "-s", "--max-time", "2", "https://ipv4.am.i.mullvad.net/json"]
    if bound:
        cmd[1:1] = ["--interface", WIFI]
    out = subprocess.run(cmd, capture_output=True, text=True).stdout
    try:
        data = json.loads(out)
        return ("tunnel" if data.get("mullvad_exit_ip") else "LEAK"), data.get("ip")
    except ValueError:
        return "none", None


def one_probe(bound):
    started = time.time()
    verdict, ip = probe(bound)
    if stop.is_set():
        return
    # The exit IP is only recorded for a leak, where it is the evidence.
    log("probe", bound=bound, verdict=verdict, started=round(started, 3), ip=ip if verdict == "LEAK" else None)
    if verdict == "tunnel" and not bound:
        state["last_tunnel_start"] = max(state["last_tunnel_start"], started)


def prober():
    # Probes overlap: one waiting for its timeout must not hide a short leak behind it.
    while not stop.is_set():
        for bound in (False, True):
            threading.Thread(target=one_probe, args=(bound,), daemon=True).start()
        time.sleep(0.5 if state["switching"] else 2.0)


def restore(*_):
    stop.set()
    wifi(True)
    sys.exit(1)


signal.signal(signal.SIGINT, restore)
signal.signal(signal.SIGTERM, restore)

start = time.time()
log("start", cycles=CYCLES, off=OFF)
for target in (status_poller, prober):
    threading.Thread(target=target, daemon=True).start()
try:
    time.sleep(3)
    for cycle in range(1, CYCLES + 1):
        log("cycle", n=cycle)
        state["switching"] = True
        time.sleep(1)
        if not wifi(False):
            print("Could not switch Wi-Fi off (networksetup refused); stopping.", flush=True)
            break
        time.sleep(OFF)
        on_at = time.time()
        wifi(True)
        recovered = None
        while time.time() - on_at < 90:
            if state["status"] == "Connected" and state["last_tunnel_start"] > on_at:
                recovered = round(time.time() - on_at, 1)
                break
            time.sleep(0.25)
        log("recovered", n=cycle, seconds=recovered)
        print(f"cycle {cycle}: recovered {'in %ss' % recovered if recovered is not None else 'NOT within 90 s'}", flush=True)
        if recovered is None:
            stop.set()
            time.sleep(3)
            log("vpn-restart")
            print("Tunnel stuck: restarting the VPN and stopping the run.", flush=True)
            subprocess.run(["scutil", "--nc", "stop", "Nameless"])
            time.sleep(3)
            subprocess.run(["scutil", "--nc", "start", "Nameless"])
            break
        time.sleep(3)
        state["switching"] = False
        time.sleep(6)
finally:
    stop.set()
    wifi(True)
    log("end")

# Gate events from the app's own security log (public event names only).
since = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(start - 1))
gate = subprocess.run(["/usr/bin/log", "show", "--start", since, "--style", "ndjson",
                       "--predicate", 'subsystem == "app.nameless"'], capture_output=True, text=True).stdout
with open(os.path.join(OUT, "gate.jsonl"), "w") as f:
    for line in gate.splitlines():
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        message = entry.get("eventMessage", "")
        if message.startswith("gate."):
            f.write(json.dumps({"t": entry.get("timestamp"), "event": message}) + "\n")
print("events:", events_path, flush=True)
