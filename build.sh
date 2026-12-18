#!/bin/bash
# Builds Claude Panes, signs it, and installs it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

identity="Apple Development: johan@latehours.net"
# The full certificate name. After signing, the build checks the app has exactly this signer.
cert_name="$identity (7H9RFA6Y9K)"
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

swiftc -swift-version 5 -O -target arm64-apple-macos14 -o build/claude-panes Sources/main.swift
cp build/claude-panes "$app/Contents/MacOS/claude-panes"
cp Info.plist "$app/Contents/Info.plist"

iconset=build/AppIcon.iconset
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" icon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" icon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"

codesign --force -s "$identity" "$app"
codesign --verify --strict -R "=certificate leaf[subject.CN] = \"$cert_name\"" "$app"

mkdir -p "$HOME/Applications"
rm -rf "$dest"
ditto "$app" "$dest"
"$lsregister" -f "$dest"

echo "Installed $dest"
codesign -dvv "$dest" 2>&1 | grep -E "^(Identifier|Authority)=" | head -2
