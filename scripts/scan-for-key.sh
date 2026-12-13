#!/bin/zsh
# NET-07 verification: searches readable locations for a WireGuard private key in plain text.
# Usage: scripts/scan-for-key.sh path/to/config.conf
# Prints only match counts and paths, never the key. The .conf itself is excluded.
set -uo pipefail
CONF="${1:?usage: scan-for-key.sh path/to/config.conf}"
KEY=$(awk -F'=' '/^[[:space:]]*PrivateKey[[:space:]]*=/{sub(/^[[:space:]]+/, "", $2); print $2"="; exit}' "$CONF" | tr -d '[:space:]')
[[ ${#KEY} -eq 44 ]] || { echo "Could not read a 44-character key from the file"; exit 2; }
CONF_REAL=$(cd "$(dirname "$CONF")" && pwd)/$(basename "$CONF")
hits=0
for dir in ~/Library /Library/Preferences /Library/Application\ Support /Applications/Nameless.app ~/nameless; do
  [[ -d "$dir" ]] || continue
  while IFS= read -r f; do
    [[ "$f" == "$CONF_REAL" ]] && continue
    echo "FOUND in: ${f/#$HOME/~}"; hits=$((hits+1))
  done < <(grep -rlF --exclude-dir=.build --exclude-dir=build --exclude-dir=target "$KEY" "$dir" 2>/dev/null)
done
echo "plain-text copies of the private key outside the .conf: $hits"
unset KEY
