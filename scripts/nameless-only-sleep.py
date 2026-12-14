#!/usr/bin/env python3
"""NET-05 in Nameless-only mode: what happens around sleep and wake (docs/experiments/NET-05.md).

Usage: python3 -I scripts/nameless-only-sleep.py <full wakes to wait for> <relay ip> <out-dir>
Only watches: it changes nothing in Nameless. Start it, then close and open the lid.

About five times a second it lists the sockets of Nameless and of the WebKit networking processes
that use Nameless's private proxy, and notes any that goes anywhere but loopback or the relay. A
sleep shows as wall-clock time that the monotonic clock did not count. It stops 45 s after the last
wake, or after 30 minutes. Then it lines up macOS's sleep log, the browser gate's events and the
sockets. Sampling can miss a connection that lives for less than the sampling interval."""
import datetime, json, os, re, subprocess, sys, time

WAKES, RELAY, OUT = int(sys.argv[1]), sys.argv[2], sys.argv[3]
os.makedirs(OUT, exist_ok=True)
run = lambda *a: subprocess.run(a, capture_output=True, text=True).stdout
start = time.time()
stamp = lambda t: time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(t))


def sockets():
    """(pid, name, protocol, remote) of every connected socket of Nameless and all WebKit processes."""
    rows, port = [], None
    for line in run("lsof", "-nP", "-i", "-a", "-c", "Nameless", "-c", "com.apple.WebKit").splitlines()[1:]:
        f = line.split()
        if f[0] == "Nameless" and "(LISTEN)" in line and f[8].startswith("127.0.0.1:"): port = f[8].rsplit(":", 1)[1]
        if "->" in f[8]: rows.append((f[1], f[0], f[7], f[8].split("->")[1]))
    return rows, port


def full_wakes():
    """Wakes with the screen on since the start (maintenance wakes are logged as DarkWake)."""
    out = []
    for line in run("pmset", "-g", "log").splitlines():
        m = re.match(r"(\S+ \S+ [+-]\d{4}) (Sleep|Wake|DarkWake)\s+(Entering .*|Wake from .*|DarkWake from .*)", line)
        if m:
            t = datetime.datetime.strptime(m[1], "%Y-%m-%d %H:%M:%S %z").timestamp()
            if t >= start - 1: out.append((t, m[2], m[3][:60]))
    return out


ours, outside, samples, relay_seen, gaps = set(), [], 0, [], []
wall, mono = time.time(), time.monotonic()
done_at = None
print("watching", flush=True)
while time.time() - start < 1800 and (done_at is None or time.time() < done_at):
    rows, port = sockets()
    now = time.time()
    samples += 1
    for pid, name, proto, remote in rows:
        host = remote.rsplit(":", 1)[0].strip("[]")
        if name == "Nameless" or (port and remote == f"127.0.0.1:{port}"): ours.add(pid)
        if host in ("127.0.0.1", "::1"): continue
        if host == RELAY and proto == "UDP": relay_seen.append(now); continue
        outside.append((now, pid, name, proto, remote))
    w, m = time.time(), time.monotonic()
    if (w - wall) - (m - mono) > 3:
        gaps.append((w, (w - wall) - (m - mono)))
        done_at = None
    wall, mono = w, m
    if gaps and done_at is None and w - gaps[-1][0] > 5:
        if sum(kind == "Wake" for _, kind, _ in full_wakes()) >= WAKES: done_at = time.time() + 45
    time.sleep(0.15)

power = full_wakes()
gate = []
for line in run("/usr/bin/log", "show", "--start", stamp(start - 1), "--style", "ndjson", "--predicate",
                'subsystem == "app.nameless" AND eventMessage BEGINSWITH "gate."').splitlines():
    try: e = json.loads(line)
    except ValueError: continue
    if "eventMessage" in e:
        gate.append((datetime.datetime.strptime(e["timestamp"], "%Y-%m-%d %H:%M:%S.%f%z").timestamp(), e["eventMessage"]))
mine = [o for o in outside if o[1] in ours]
json.dump({"power": power, "gate": gate, "gaps": gaps, "outside": mine, "samples": samples, "start": start}, open(os.path.join(OUT, "run.json"), "w"))

clock = lambda t: time.strftime("%H:%M:%S", time.localtime(t))
print(f"{samples} samples from {clock(start)} to {clock(time.time())}; asleep {len(gaps)} times, {sum(g for _, g in gaps):.0f} s in total")
wakes = [t for t, kind, _ in power if kind == "Wake"]
for n, t in enumerate(wakes, 1):
    previous = wakes[n - 2] if n > 1 else start
    first_sleep = min((p for p, kind, _ in power if kind == "Sleep" and previous < p < t), default=None)
    closed = [g for g, e in gate if previous < g < t + 2 and "gate.invalidated code=1" in e]
    end = wakes[n] if n < len(wakes) else time.time()
    opened = next((g for g, e in gate if e.startswith("gate.opened") and t - 1 < g < end), None)
    early = [g for g, e in gate if e.startswith("gate.opened") and first_sleep and first_sleep < g < t - 1]
    print(f"wake {n} at {clock(t)}: slept {t - first_sleep:.0f} s; " if first_sleep else f"wake {n} at {clock(t)}: ",
          f"gate closed for sleep: {'yes, ' + clock(closed[0]) if closed else 'NO'}; ",
          f"reopened {opened - t:.1f} s after waking" if opened else "did NOT reopen",
          f"; opened {len(early)} times during dark wakes" if early else "", sep="")
print("maintenance (dark) wakes:", sum(kind == "DarkWake" for _, kind, _ in power))
print("OUTSIDE THE TUNNEL:", sorted({(n, p, r) for _, _, n, p, r in mine}) or "none")
