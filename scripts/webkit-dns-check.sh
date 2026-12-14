#!/bin/zsh
# Does WebKit ask this Mac's own resolver for names although it has a proxy (D-024, S1's open gap)?
# Loads a page full of DNS hints twice, without the proxy (control: must show lookups) and with it
# (must show none), and reads mDNSResponder's log for lookups by the test's WebKit networking
# process. Names are masked in that log; only which process asked is used.
set -uo pipefail
cd "$(dirname "$0")/.."
swift build --build-tests 2>&1 | grep -E "error:" && exit 1
for mode in direct proxy; do
  before=$(pgrep -f "com.apple.WebKit.Networking" | sort)
  since=$(date "+%Y-%m-%d %H:%M:%S"); sleep 1
  NAMELESS_DNS_CHECK=$mode swift test --skip-build --filter pageWithNameHints > /tmp/nameless-dns-check.$$ 2>&1 &
  test_pid=$!
  pids=""
  while kill -0 $test_pid 2>/dev/null; do
    for p in $(pgrep -f "com.apple.WebKit.Networking"); do
      grep -qx "$p" <<< "$before" || [[ " $pids " == *" $p "* ]] || pids+=" $p"
    done
    sleep 0.3
  done
  inside=$(grep -o "inside the tunnel:.*" /tmp/nameless-dns-check.$$); rm -f /tmp/nameless-dns-check.$$
  sleep 2
  count=0
  for p in ${=pids}; do
    n=$(/usr/bin/log show --start "$since" --style compact --predicate "process == \"mDNSResponder\" AND eventMessage CONTAINS \"PID[$p]\"" 2>/dev/null | grep -cE "START|start")
    m=$(/usr/bin/log show --start "$since" --style compact --predicate "process == \"mDNSResponder\" AND eventMessage CONTAINS \"pid: $p\"" 2>/dev/null | grep -cE "START|start")
    count=$((count + n + m))
  done
  echo "$mode: WebKit networking processes:${pids:- none}; lookups at this Mac's resolver: $count; $inside"
done
