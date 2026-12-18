#!/bin/bash
# R12 (found in B15): during a pause, a newer alert for a pane is held, so it does not replace
# the old one on screen. The old one must leave the screen at once. The app starts paused
# here (pauseUntil in its defaults); the old value comes back at the end.
source "$(dirname "$0")/lib.sh"
T=cpt-r12
tmux_kill $T
tmux_start $T
S=$(tmux_socket $T)
P=$(tmux_pane $T alpha:0.0)
DOMAIN=net.latehours.claude-panes
old_pause=$(defaults read $DOMAIN pauseUntil 2>/dev/null || echo 0)
restore() {
  quit_app
  defaults write $DOMAIN pauseUntil -float "$old_pause"
  start_app
  clear_key "$S" "$P"
  tmux_kill $T
}
trap restore EXIT
in_nc() { dq '.notification_center[]' | grep -qxF "$1"; }
not_in_nc() { ! in_nc "$1"; }

hook notify "$S" "$P" '{"message":"MSGMARK before the pause","notification_type":"idle_prompt"}'
wait_for 5 in_nc "$S|$P" && pass "the first alert is on screen" || fail "first alert not on screen"
quit_app
defaults write $DOMAIN pauseUntil -float "$(($(date +%s) + 300))"
start_app
[ "$(dq .paused_until)" != "" ] && pass "the app started paused" || fail "not paused"
hook notify "$S" "$P" '{"message":"MSGMARK during the pause","notification_type":"permission_prompt"}'
wait_for 5 test "$(alert_field "$S|$P" kind)" == permission_prompt
check "the newer alert is held" false "$(alert_field "$S|$P" delivered)"
wait_for 3 not_in_nc "$S|$P" && pass "the old alert left the screen" || fail "the old alert is still on screen"
finish
