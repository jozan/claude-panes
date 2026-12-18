#!/bin/bash
# Builds Claude Panes, signs it, and installs it to ~/Applications. Then starts it.
set -euo pipefail
cd "$(dirname "$0")"

identity="Apple Development: johan@latehours.net"
# The full certificate name. After signing, the build checks the app has exactly this signer.
cert_name="$identity (7H9RFA6Y9K)"
team_id=A3V562R336  # the team ID (the certificate's OU), not the ID in its name
app="build/Claude Panes.app"
dest="$HOME/Applications/Claude Panes.app"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# -v lists only valid identities, so a missing or expired one fails here.
if ! security find-identity -v -p codesigning | grep -qF "\"$cert_name\""; then
  echo "build.sh: no valid signing identity \"$identity\"" >&2
  exit 1
fi

rm -rf build
mkdir -p build "$app/Contents/MacOS" "$app/Contents/Resources"

# Top-level code only in main.swift.
swiftc -swift-version 5 -O -target arm64-apple-macos14 -o build/claude-panes Sources/*.swift
cp build/claude-panes "$app/Contents/MacOS/claude-panes"
cp Info.plist "$app/Contents/Info.plist"
cp Resources/menubar-*.svg "$app/Contents/Resources/"

iconset=build/AppIcon.iconset
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" icon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" icon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"

codesign --force -s "$identity" "$app"
# Apple's anchor and the team ID too: a self-signed certificate with the same name must not pass.
codesign --verify --strict -R "=anchor apple generic and certificate leaf[subject.CN] = \"$cert_name\" and certificate leaf[subject.OU] = \"$team_id\"" "$app"

# Quit the running copy (v1 or v2) before replacing it. Send it nothing: SIGTERM only.
# Only the app: no arguments, or flags (--show-history, v1's --notify/--clear). Never a hook
# client (`claude-panes hook ...`), which may be sending a message right now.
binary="$dest/Contents/MacOS/claude-panes"
app_pattern="^$binary( --.*)?\$"
# A copy that does not quit in 3 s gets SIGKILL.
if pkill -TERM -f "$app_pattern" 2>/dev/null; then
  for _ in $(seq 1 30); do
    pgrep -f "$app_pattern" >/dev/null || break
    sleep 0.1
  done
  pkill -KILL -f "$app_pattern" 2>/dev/null || true
fi

mkdir -p "$HOME/Applications"
rm -rf "$dest"
ditto "$app" "$dest"
"$lsregister" -f "$dest"

# Start it in the background. Never with -j: an app started hidden shows no window.
open -g "$dest"

echo "Installed and started $dest"
codesign -dvv "$dest" 2>&1 | grep -E "^(Identifier|Authority)=" | head -2
