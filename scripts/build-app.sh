#!/bin/zsh
# Generates the Xcode project from App/project.yml and builds the app (ad-hoc signed).
set -euo pipefail
cd "$(dirname "$0")/.."
xcodegen generate --spec App/project.yml --quiet
xcodebuild -project App/Nameless.xcodeproj -scheme Nameless -configuration "${CONFIGURATION:-Debug}" \
  -derivedDataPath build -destination 'platform=macOS,arch=arm64' build "$@"
