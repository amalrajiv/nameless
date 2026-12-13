#!/bin/zsh
# ISO-02 disk-trace audit, the part outside Nameless's sandbox container (docs/experiments/ISO-02.md).
# The container itself is protected by macOS; Nameless scans it with Settings → Disk-trace audit.
#
#   scripts/disk-trace-audit.sh start <stampfile>          record the start of the session
#   scripts/disk-trace-audit.sh scan  <stampfile> <marker> [host ...]
#
# scan reports, for everything this user can read:
#   1. Nameless and WebKit folders under the per-user cache and temp directories: every file, and
#      any that contains the marker or a host;
#   2. files anywhere under ~/Library changed since the stamp (except the protected containers and
#      this assistant's own app data, which records the commands it runs): count, and any that
#      contain the marker or a host;
#   3. the unified log since the stamp: lines containing the marker or a host.
# It reads only. Hosts are matched as plain text, so common names can also match unrelated data.
set -uo pipefail
cmd=${1:-}; stamp=${2:-}
[[ -n "$cmd" && -n "$stamp" ]] || { sed -n 2,15p "$0"; exit 2; }
if [[ "$cmd" == start ]]; then
  date -u +"%Y-%m-%d %H:%M:%S" > "$stamp"; touch "$stamp"; echo "stamp: $(cat "$stamp") UTC"; exit 0
fi
marker=${3:?marker}; shift 3; hosts=("$@")
patterns=("$marker" "${hosts[@]}")
since=$(cat "$stamp")
cache=$(getconf DARWIN_USER_CACHE_DIR); temp=$(getconf DARWIN_USER_TEMP_DIR)
matchfiles() { # NUL-separated paths on stdin → each pattern found in each file, as UTF-8 or UTF-16LE
  python3 -I -c '
import sys
patterns = sys.argv[1:]
needles = [(p, [p.encode(), p.encode("utf-16-le")]) for p in patterns]
for path in sys.stdin.buffer.read().split(b"\0"):
    if not path: continue
    try:
        data = open(path, "rb").read()
    except OSError:
        continue
    for p, forms in needles:
        if any(f in data for f in forms):
            print("  MATCH [%s] %s" % (p, path.decode(errors="replace")))
' "${patterns[@]}"
}

echo "== 1. Per-user cache/temp folders for Nameless and its WebKit processes"
dirs=( ${cache}*NamelessBrowser*(N/) ${temp}*NamelessBrowser*(N/) )
for d in $dirs; do echo "  $(find "$d" -type f | wc -l | tr -d ' ') files  $(du -sh "$d" | cut -f1)  $d"; done
find $dirs -type f -print0 2>/dev/null | matchfiles

echo "== 2. Files under ~/Library changed since $since UTC"
changed=$(mktemp)
find ~/Library \( -path ~/Library/Containers -o -path ~/Library/Group\ Containers -o -path "$HOME/Library/Application Support/Claude" \
  -o -path "$HOME/Library/Caches/com.anthropic.claudefordesktop" -o -path "$HOME/Library/Logs/Claude" \) -prune \
  -o -type f -newer "$stamp" -size -50M -print0 2>/dev/null > "$changed"
echo "  $(tr -cd '\0' < "$changed" | wc -c | tr -d ' ') files changed"
tr '\0' '\n' < "$changed" | sed -E "s#^$HOME/Library/##" | cut -d/ -f1-3 | sort | uniq -c | sort -rn | head -25 | sed 's/^/   /'
matchfiles < "$changed"
rm -f "$changed"

echo "== 3. Unified log since $since UTC"
for p in "${patterns[@]}"; do
  n=$(/usr/bin/log show --start "$(date -j -u -f '%Y-%m-%d %H:%M:%S' "$since" +'%Y-%m-%d %H:%M:%S%z' 2>/dev/null || echo "$since")" --style compact 2>/dev/null | LC_ALL=C grep -cF -- "$p")
  echo "  [$p] $n lines"
done
