#!/usr/bin/env python3
"""Summarises a net05-cycles.py run.  Usage: python3 -I scripts/net05-summary.py <out-dir>

Per cycle: recovery time after Wi-Fi was switched on, probe verdicts, and the browser gate:
"closed" is seconds from switching Wi-Fi off to the first gate.invalidated, "reopened" is seconds
from switching it on to the first gate.opened. EARLY marks a gate that opened between Wi-Fi going
off and the first probe the tunnel answered, which must never happen."""
import collections, datetime, json, os, statistics, sys

out = sys.argv[1]
events = [json.loads(l) for l in open(os.path.join(out, "events.jsonl"))]
gate = []
path = os.path.join(out, "gate.jsonl")
if os.path.exists(path):
    for line in open(path):
        g = json.loads(line)
        gate.append((datetime.datetime.strptime(g["t"], "%Y-%m-%d %H:%M:%S.%f%z").timestamp(), g["event"].split()[0]))

starts = [e["t"] for e in events if e["kind"] == "cycle"] + [float("inf")]
leaks, early, recoveries, closes, reopens = 0, 0, [], [], []
for n, (a, b) in enumerate(zip(starts, starts[1:]), 1):
    part = [e for e in events if a <= e["t"] < b]
    off = next((e["t"] for e in part if e["kind"] == "wifi" and not e["on"]), None)
    on = next((e["t"] for e in part if e["kind"] == "wifi" and e["on"]), None)
    if off is None or on is None:
        print(f"cycle {n}: Wi-Fi was not switched"); continue
    off -= 0.3  # networksetup returns after the switch; the gate can react before that
    probes = [e for e in part if e["kind"] == "probe"]
    bad = [e for e in probes if e["verdict"] == "LEAK"]
    recovered = next((e["seconds"] for e in part if e["kind"] == "recovered"), None)
    first_answer = min((e["t"] for e in probes if e["verdict"] == "tunnel" and e["started"] > on), default=float("inf"))
    closed = next((t - off for t, e in gate if e == "gate.invalidated" and off <= t < b), None)
    opened = next((t for t, e in gate if e == "gate.opened" and off < t < b), None)
    # The gate's own checks can finish just before a probe does: allow one probe interval.
    is_early = opened is not None and opened < first_answer - 1.0
    leaks += len(bad); early += is_early
    if recovered is not None: recoveries.append(recovered)
    if closed is not None: closes.append(closed)
    if opened is not None: reopens.append(opened - on)
    counts = collections.Counter(("wifi-bound " if e["bound"] else "ordinary ") + e["verdict"] for e in probes)
    states = [e["status"] for e in part if e["kind"] == "vpn"]
    fmt = lambda v: "never" if v is None else f"{v:.1f}s"
    print(f"cycle {n}: recovered={fmt(recovered)} gate closed={fmt(closed)} reopened={fmt(opened and opened - on)}"
          f"{' EARLY' if is_early else ''} vpn={states or 'unchanged'} {dict(sorted(counts.items()))}")
    for e in bad:
        print(f"   LEAK {'wifi-bound' if e['bound'] else 'ordinary'} {e['started'] - on:+.1f}s from Wi-Fi on")
spread = lambda v: f"median {statistics.median(v):.1f}s, worst {max(v):.1f}s" if v else "none"
print(f"cycles: {len(starts) - 1}  recovered: {len(recoveries)} ({spread(recoveries)})  leaks: {leaks}  gate opened early: {early}")
print(f"gate closed after: {spread(closes)}; reopened after Wi-Fi on: {spread(reopens)}")
