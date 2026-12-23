#!/bin/bash
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd -P)"
APP="$SRC/dist/CodexQuota.app"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "CodexQuota must be built on macOS 13 or newer." >&2
  exit 1
fi
command -v swiftc >/dev/null || { echo "Install Xcode Command Line Tools." >&2; exit 1; }

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -target "$(uname -m)-apple-macosx13.0" \
  "$SRC/src/main.swift" \
  "$SRC/src/CodexQuotaCore.swift" \
  "$SRC/src/Graphics.swift" \
  "$SRC/src/OpenAIUsage.swift" \
  "$SRC/src/SettingsWindow.swift" \
  -o "$APP/Contents/MacOS/CodexQuota"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
cp "$SRC/assets/AppIcon.icns" "$SRC/assets/quota.svg" "$APP/Contents/Resources/"
# Ad-hoc signing is sufficient for building locally. Set a trusted identity if desired.
codesign --force --deep --sign "${CODESIGN_IDENTITY:--}" "$APP"
"$APP/Contents/MacOS/CodexQuota" --openai-self-test
echo "Built: $APP"
echo "Open the app yourself after verifying the source; no existing installation is replaced."
