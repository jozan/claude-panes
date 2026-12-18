#!/bin/bash
# R20 (review finding 2): the store loads late (after 2 s the app goes on without it). When it
# comes, an alert whose pane was cleared meanwhile must not come back as open; a held alert
# (a pause that ended while the app was not running) must show; an alert a newer one replaced
# meanwhile goes into Recent. Another process holds the store at the start (lock_store).
source "$(dirname "$0")/lib.sh"
T=cpt-r20
tmux_kill $T
tmux_start $T
S=$(tmux_socket $T)
P=$(tmux_pane $T alpha:0.0) # cleared while the store is slow
Q=$(tmux_pane $T beta:0.0)  # held in a pause
"$TMUX_BIN" -L $T new-window -d -t alpha:1
R=$(tmux_pane $T alpha:1.0) # replaced while the store is slow
DOMAIN=net.latehours.claude-panes
old_pause=$(defaults read $DOMAIN pauseUntil 2>/dev/null || echo 0)
LOCKER=""
restore() {
  [ -n "$LOCKER" ] && kill "$LOCKER" 2>/dev/null
  quit_app
  defaults write $DOMAIN pauseUntil -float "$old_pause"
  start_app
  clear_key "$S" "$P"
  clear_key "$S" "$Q"
  clear_key "$S" "$R"
  tmux_kill $T
}
trap restore EXIT
in_nc() { dq '.notification_center[]' | grep -qxF "$1"; }
# logged <event> <text>: a log line of that event, with that text, since $before.
logged() { tail -n +"$((before + 1))" "$LOG" | grep -F "\"ev\":\"$1\"" | grep -qF "$2"; }

# Before the quit: P and R shown, Q held in a pause.
quit_app
defaults write $DOMAIN pauseUntil -float 0
start_app
hook notify "$S" "$P" '{"message":"MSGMARK r20 cleared","notification_type":"idle_prompt"}'
hook notify "$S" "$R" '{"message":"MSGMARK r20 replaced","notification_type":"idle_prompt"}'
wait_for 5 is_open "$S|$P"
wait_for 5 is_open "$S|$R"
check "P is shown" true "$(alert_field "$S|$P" delivered)"
quit_app
defaults write $DOMAIN pauseUntil -float "$(($(date +%s) + 300))"
start_app
hook notify "$S" "$Q" '{"message":"MSGMARK r20 held","notification_type":"idle_prompt"}'
wait_for 5 is_open "$S|$Q"
check "Q is held in the pause" false "$(alert_field "$S|$Q" delivered)"
quit_app
# The pause ends while the app is not running.
defaults write $DOMAIN pauseUntil -float 0

# Start with the store held for 6 s.
lock_store 6 || fail "could not hold the store"
before=$(log_lines)
start_app
wait_for 4 logged store.load-slow '"lvl":"warn"' && pass "the app went on without the store" || fail "the store was not slow"
check "P is not known yet" none "$(alert_field "$S|$P" kind)"
clear_key "$S" "$P"
hook notify "$S" "$R" '{"message":"MSGMARK r20 newer","notification_type":"permission_prompt"}'
wait_for 5 is_open "$S|$R"
wait "$LOCKER"
LOCKER=""
wait_for 5 logged store.loaded '"late":true' && pass "the store came late" || fail "no late load"
check "P, cleared meanwhile, does not come back" none "$(alert_field "$S|$P" kind)"
check "P ended as cleared" "cleared: you typed a prompt" "$(ended_reason "$S|$P")"
check "Q, held, is shown now" true "$(alert_field "$S|$Q" delivered)"
wait_for 3 in_nc "$S|$Q" && pass "Q is in Notification Center" || fail "Q is not in Notification Center"
check "R is the newer alert" permission_prompt "$(alert_field "$S|$R" kind)"
check "the old R is in Recent as replaced" "replaced by a newer alert" "$(ended_reason "$S|$R")"
check "the store opened fine" ok "$(dq .store_note)"
finish
