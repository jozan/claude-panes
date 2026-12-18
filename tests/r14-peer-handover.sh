#!/bin/bash
# R14 (audit finding 1): a socket handed to a signed child for the peer check, then written by
# an unsigned process, is refused (peer-signer). The short refusal may go to the child, which
# also reads the socket, so the app's log says what happened.
source "$(dirname "$0")/lib.sh"
[ -x "$HARNESS" ] || "$ROOT/tests/build-harness.sh" >/dev/null 2>&1
before=$(log_lines)
got=$(python3 -I "$ROOT/tests/r14-peer-handover.py" "$SOCK" "$BIN" "$HARNESS")
note "the unsigned writer got: $got"
[ "$got" != answered ] && pass "the app did not act on it" || fail "the app answered the handed-over socket"
refused=$(tail -n +"$((before + 1))" "$LOG" | grep '"ev":"conn"' | grep -c '"outcome":"peer-signer"')
[ "$refused" -ge 1 ] && pass "the app refused it (peer-signer)" || fail "no peer-signer refusal logged"
check "the app still answers" true "$(app_answers && echo true || echo false)"
finish
