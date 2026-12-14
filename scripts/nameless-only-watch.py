#!/usr/bin/env python3
"""Nameless-only mode (D-024): watch for anything that leaves outside the in-app tunnel.

Usage: python3 -I scripts/nameless-only-watch.py <seconds> <relay ip> [url ...]
Relaunches Nameless with the given pages (DEBUG builds), then for <seconds>:
- lists every socket of Nameless and of the WebKit processes that appear with it, about five times
  a second, and reports any that is not loopback or the relay;
- afterwards counts lookups those processes made at this Mac's own resolver (mDNSResponder's log),
  and the connections macOS's certificate service (trustd) made, which the tunnel does not cover.
Sampling can miss a connection that lives for less than the sampling interval."""
import collections, re, subprocess, sys, time

SECONDS, RELAY, URLS = float(sys.argv[1]), sys.argv[2], sys.argv[3:]
run = lambda *a: subprocess.run(a, capture_output=True, text=True).stdout
pids = lambda pattern: set(run("pgrep", "-f", pattern).split())

run("osascript", "-e", 'quit app "Nameless"')
for _ in range(40):
    if not run("pgrep", "-x", "Nameless"): break
    time.sleep(0.5)
time.sleep(1)
others = pids("com.apple.WebKit")
since = time.strftime("%Y-%m-%d %H:%M:%S")
command = ["open", "-a", "/Applications/Nameless.app"]
if URLS: command += ["--env", "NAMELESS_DEBUG_OPEN=" + " ".join(URLS)]
subprocess.run(command)

ours, seen, outside, samples = set(), collections.Counter(), collections.Counter(), 0
end = time.time() + SECONDS
while time.time() < end:
    ours |= pids("com.apple.WebKit") - others
    ours |= set(run("pgrep", "-x", "Nameless").split())
    if ours:
        samples += 1
        for line in run("lsof", "-nP", "-i", "-a", "-p", ",".join(ours)).splitlines()[1:]:
            f = line.split()
            remote = f[8].split("->")[1] if "->" in f[8] else None
            if remote is None: continue
            host = remote.rsplit(":", 1)[0].strip("[]")
            kind = "loopback" if host in ("127.0.0.1", "::1") else "relay" if host == RELAY and f[7] == "UDP" else "OUTSIDE"
            seen[f[0], kind] += 1
            if kind == "OUTSIDE": outside[f[0], f[7], remote] += 1
    time.sleep(0.15)

print(f"samples: {samples}; processes watched: {len(ours)}")
for (name, kind), n in sorted(seen.items()): print(f"  {name:12} {kind}: {n} sightings")
print("OUTSIDE THE TUNNEL:", dict(outside) if outside else "none")
log = lambda p: run("/usr/bin/log", "show", "--start", since, "--style", "compact", "--predicate", p)
dns = log('process == "mDNSResponder"')
mine = [l for l in dns.splitlines() if re.search(r"(PID\[|pid: ?)(" + "|".join(ours) + r")\b", l) and re.search(r"start", l, re.I)]
print(f"lookups by Nameless or its WebKit at this Mac's resolver: {len(mine)} (resolver log lines in total: {len(dns.splitlines())})")
for l in mine[:5]: print("   ", re.sub(r"\s+", " ", l)[:200])
trust = log('process == "trustd" AND (eventMessage CONTAINS[c] "ocsp" OR eventMessage CONTAINS[c] "http")')
print(f"trustd log lines about OCSP or HTTP: {sum('ocsp' in l.lower() or 'http' in l.lower() for l in trust.splitlines()[1:])}")
for l in trust.splitlines()[1:6]: print("   ", re.sub(r"\s+", " ", l)[:200])
