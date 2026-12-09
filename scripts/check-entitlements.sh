#!/bin/zsh
# APP-01: fails if the app holds an entitlement outside config/entitlements-allowlist.txt,
# any com.apple.security.cs.* hardened-runtime exception, or get-task-allow in a Release build.
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${1:?usage: check-entitlements.sh path/to/Nameless.app [--release]}"
RELEASE="${2:-}"
allow=(${(f)"$(grep -v '^#' config/entitlements-allowlist.txt | grep -v '^$')"})
held=(${(f)"$(codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -convert json -o - - | /usr/bin/python3 -c 'import json,sys; [print(k) for k in json.load(sys.stdin)]')"})
rc=0
for key in $held; do
  if [[ "$key" == com.apple.security.cs.* ]]; then echo "FAIL: hardened-runtime exception $key"; rc=1; continue; fi
  if [[ "$key" == com.apple.security.get-task-allow ]]; then
    if [[ "$RELEASE" == "--release" ]]; then echo "FAIL: get-task-allow in release build"; rc=1; fi
    continue
  fi
  if (( ! ${allow[(Ie)$key]} )); then echo "FAIL: entitlement not allow-listed: $key"; rc=1; fi
done
flags=$(codesign -d --verbose=2 "$APP" 2>&1 | grep -o 'flags=0x[0-9a-f]*([^)]*)' || true)
if [[ "$flags" != *runtime* ]]; then echo "FAIL: hardened runtime not enabled ($flags)"; rc=1; fi
(( rc == 0 )) && echo "OK: ${#held} entitlements, all allow-listed; hardened runtime on"
exit $rc
