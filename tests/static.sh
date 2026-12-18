#!/bin/bash
# Checks on the code and the installed app that need no running test (audit findings 5, 7, 8
# and the store-error suspicion), so a later edit can't quietly undo them.
source "$(dirname "$0")/lib.sh"
cd "$ROOT"
grep -q 'anchor apple generic and certificate leaf\[subject.CN\]' build.sh && grep -q 'certificate leaf\[subject.OU\]' build.sh \
  && pass "build.sh checks Apple's anchor and the team ID" || fail "build.sh checks only the certificate name"
grep -q 'anchor apple generic' Sources/Common.swift && grep -q 'subject.OU' Sources/Common.swift \
  && pass "the self-check uses the full signing requirement" || fail "the self-check checks only the name"
req=$(sed -n 's/^  "\(anchor apple generic.*\)"$/\1/p' Sources/Common.swift | sed 's/\\(signerName)/Apple Development: johan@latehours.net (7H9RFA6Y9K)/; s/\\(signerTeam)/A3V562R336/; s/\\"/"/g')
codesign --verify --strict -R "=$req" "$APP" 2>/dev/null && pass "the installed app meets it" || fail "the installed app does not meet: $req"
check "Signature check green in the app" false "$(dq '.checks[] | select(.name == "Signature") | .red')"
check "no raw error text logged by the store" 0 "$(grep -c 'String(describing: error)' Sources/AppStore.swift)"
check "hook commands in the README silence stdout too" 0 "$(grep -c ' 2>/dev/null || true' README.md)"
check "session names capped at 64 characters" 1 "$(grep -c '#{=64:session_name}' Sources/AppTmux.swift)"
# build.sh stops the app, never a hook client that may be sending (closing item 7).
binary="$BIN"
eval "$(grep '^app_pattern=' build.sh)"
for cmd in "$BIN" "$BIN --show-history" "$BIN --notify --socket /s --pane %1 --message m"; do
  echo "$cmd" | grep -qE "$app_pattern" && pass "build.sh stops: ${cmd#"$BIN"}" || fail "build.sh misses the app: ${cmd#"$BIN"}"
done
for cmd in "$BIN hook notify" "$BIN hook tool-done"; do
  echo "$cmd" | grep -qE "$app_pattern" && fail "build.sh would stop a hook client: ${cmd#"$BIN"}" || pass "build.sh leaves alone: ${cmd#"$BIN"}"
done
finish
