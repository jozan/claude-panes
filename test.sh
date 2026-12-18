#!/bin/bash
# Runs every automated test. Exit 1 if any fails.
# The harness cases (parser, client, and server: a server inside the harness) need nothing.
# The rest talk to the installed app (~/Applications/Claude Panes.app, built by ./build.sh):
# they post a few short-lived test alerts, restart the app, and open the history window once
# (R5).
set -uo pipefail
cd "$(dirname "$0")"
failed=()
# The harness is signed like the app and passes its peer check: don't leave it on disk.
trap 'rm -f build/harness' EXIT

./tests/build-harness.sh || exit 1
for mode in parser client server; do
  ./build/harness "$mode" >"build/harness-$mode.txt" || failed+=("harness $mode")
  grep -v '^PASS' "build/harness-$mode.txt"
done

if [ "${1:-}" == "--offline" ]; then
  echo "Offline: skipped the tests against the installed app."
else
  if ! "$HOME/Applications/Claude Panes.app/Contents/MacOS/claude-panes" --diagnostics >/dev/null; then
    open -g "$HOME/Applications/Claude Panes.app"
    sleep 2
  fi
  for t in live clear-rules r5-visible r6-locked-store r7-stale-focus r8-system-turns r9-tool-done r10-quit r12-pause-replace r14-peer-handover r17-bad-settings r19-socket-link r20-late-load r21-v1-cold-start recovery static no-text; do
    echo "== $t"
    TEST_NAME=$t ./tests/$t.sh || failed+=("$t")
  done
fi

echo
if [ ${#failed[@]} -eq 0 ]; then
  echo "== all tests passed"
  exit 0
fi
echo "== failed: ${failed[*]}"
exit 1
