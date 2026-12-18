#!/bin/bash
# Builds the fuzz harness into build/harness. Signed with the app's certificate and identifier,
# so the app's peer check lets it in (the same rule as the app's own hook client).
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swiftc -swift-version 5 -O -target arm64-apple-macos14 -o build/harness \
  Sources/Protocol.swift Sources/Server.swift Sources/Log.swift Sources/Common.swift Sources/Hook.swift Sources/AppText.swift \
  tests/harness/main.swift 2>&1 | grep -E "error" || true
test -x build/harness
codesign --force -s "Apple Development: johan@latehours.net" -i net.latehours.claude-panes build/harness
