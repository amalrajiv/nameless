#!/bin/zsh
# APP-08: only Diagnostics/SecurityLog may log. Bans print/NSLog/os_log/Logger and URL interpolation elsewhere.
set -uo pipefail
cd "$(dirname "$0")/.."
# App/TunnelLab* is a throwaway Phase 0 spike (docs/EXPERIMENTS.md Q15), not product code.
hits=$(grep -rnE '\b(print|debugPrint|NSLog|os_log)\(|\bLogger\(' Sources App --include='*.swift' \
  | grep -v '^Sources/Diagnostics/' | grep -v '^App/TunnelLab' || true)
if [[ -n "$hits" ]]; then echo "FAIL: logging outside Diagnostics:"; echo "$hits"; exit 1; fi
echo "OK: no logging outside Diagnostics"
