#!/bin/zsh
# Spec §17.2 rule 3: no fake "protected" state in production. Fails if the Nameless app target
# depends on GuardianTestSupport, or if any app source outside App/Harness imports it.
set -uo pipefail
cd "$(dirname "$0")/.."
rc=0
deps=$(awk '/^  Nameless:/{f=1;next} /^  [A-Za-z]+:/{f=0} f' App/project.yml | grep -n "GuardianTestSupport" || true)
if [[ -n "$deps" ]]; then echo "FAIL: Nameless target links GuardianTestSupport"; rc=1; fi
imports=$(grep -rln "import GuardianTestSupport" App Sources --include='*.swift' | grep -v '^App/Harness/' || true)
if [[ -n "$imports" ]]; then echo "FAIL: test doubles imported outside the harness:"; echo "$imports"; rc=1; fi
APP=build/Build/Products/Debug/Nameless.app/Contents/MacOS/Nameless
if [[ -f "$APP" ]] && nm "$APP" 2>/dev/null | grep -q "GuardianTestSupport"; then echo "FAIL: built Nameless binary contains GuardianTestSupport symbols"; rc=1; fi
(( rc == 0 )) && echo "OK: Nameless does not link the fake tunnel"
exit $rc
