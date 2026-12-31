#!/bin/bash
# Builds Satchel.app and puts it in your Applications folder.
set -euo pipefail
cd "$(dirname "$0")"

if [[ "$(uname)" != Darwin ]]; then echo "Run this on your Mac."; exit 1; fi
if ! xcode-select -p >/dev/null 2>&1; then
  echo "Apple's free Command Line Tools are needed. Run:  xcode-select --install"
  echo "When that finishes, run this script again."
  exit 1
fi

echo "Building (the first time takes a minute or two)…"
LOG="$(mktemp)"
if ! swift build -c release --product Satchel >"$LOG" 2>&1; then
  echo "The build failed. These are the errors:"
  grep -E '^[^ ].*error:' "$LOG" | cut -c1-300 | sort -u || true
  echo "Full log: $LOG"
  exit 1
fi
rm -f "$LOG"
BIN="$(swift build -c release --show-bin-path)/Satchel"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Satchel.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Satchel"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/Satchel.icns Resources/7zz-License.txt "$APP/Contents/Resources/"

if [[ "$(uname -m)" == arm64 ]]; then
  cp Resources/7zz "$APP/Contents/Resources/7zz"
  chmod 755 "$APP/Contents/Resources/7zz"
elif [[ ! -x /usr/local/bin/7zz ]]; then
  echo "The included 7-Zip engine is for Apple silicon. On this Intel Mac, also run:  brew install sevenzip"
fi

# The parts came from a download; clear that mark on the app you just built, then sign it for this Mac.
xattr -cr "$APP"
if [[ -f "$APP/Contents/Resources/7zz" ]]; then codesign --force --sign - "$APP/Contents/Resources/7zz"; fi
codesign --force --sign - "$APP"

DEST=/Applications
[[ -w "$DEST" ]] || { DEST="$HOME/Applications"; mkdir -p "$DEST"; }
if pgrep -xq Satchel; then echo "Quit Satchel first, then run this again."; exit 1; fi
rm -rf "$DEST/Satchel.app"
ditto "$APP" "$DEST/Satchel.app"
/System/Library/CoreServices/pbs -update 2>/dev/null || true
echo "Installed: $DEST/Satchel.app"
open "$DEST/Satchel.app"
