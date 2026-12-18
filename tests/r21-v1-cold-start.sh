#!/bin/bash
# R21 (review finding 7): with v1 hooks and the app not running, `open -n ... --notify` starts
# it, and the `--clear` for the same pane comes from a second copy while the first still loads
# its state. The notify came first, so it must run first: else the clear finds nothing and the
# alert stays although Johan typed. Another process holds the store at the start
# (lock_store), so the clear surely comes before the load ends.
source "$(dirname "$0")/lib.sh"
T=cpt-r21
tmux_kill $T
tmux_start $T
S=$(tmux_socket $T)
P=$(tmux_pane $T alpha:0.0)
LOCKER=""
cleanup() {
  [ -n "$LOCKER" ] && kill "$LOCKER" 2>/dev/null
  app_answers || start_app
  clear_key "$S" "$P"
  tmux_kill $T
}
trap cleanup EXIT
# The log lines since $before.
since() { tail -n +"$((before + 1))" "$LOG"; }
# The notify ran: shown, or dropped as cleared before it was shown.
notify_ran() { since | grep -E '"ev":"alert\.(new|cleared-before-shown)"' | grep -qF "\"key\":\"$S|$P\""; }

quit_app
lock_store 4 || fail "could not hold the store"
before=$(log_lines)
open -g -n "$APP" --args --notify --socket "$S" --pane "$P" --message "MSGMARK v1 cold"
sleep 0.1
open -g -n "$APP" --args --clear --socket "$S" --pane "$P"
wait_for 10 app_answers || fail "the app did not start"
wait_for 6 notify_ran || fail "the v1 notify never ran"
sleep 0.5
# The --clear must have waited for the load, or this test shows nothing.
first_prompt=$(since | grep -n '"ev":"conn"' | grep '"op":"prompt"' | head -1 | cut -d: -f1)
load_slow=$(since | grep -n '"ev":"store.load-slow"' | head -1 | cut -d: -f1)
[ -n "$first_prompt" ] && [ -n "$load_slow" ] && [ "$first_prompt" -lt "$load_slow" ] \
  && pass "the --clear came while the app was loading" || fail "the --clear did not come while loading ($first_prompt, $load_slow)"
check "the pane has no open alert" none "$(alert_field "$S|$P" kind)"
if since | grep -F '"ev":"alert.cleared-before-shown"' | grep -qF "\"key\":\"$S|$P\"" \
  || [ "$(ended_reason "$S|$P")" == "cleared: you typed a prompt" ]; then
  pass "the --clear ended it"
else
  fail "the --clear did not end it ($(ended_reason "$S|$P"))"
fi
wait "$LOCKER"
LOCKER=""
finish
