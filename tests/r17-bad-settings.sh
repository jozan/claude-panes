#!/bin/bash
# R17 (audit finding 4): settings the app can't use don't crash it. An infinite test time
# scale in its defaults crashed it at start and on every diag; a pause end from the command
# line (`open --args -pauseUntil 1e300`) paused it for good and crashed the menu.
source "$(dirname "$0")/lib.sh"
DOMAIN=net.latehours.claude-panes
old_scale=$(defaults read $DOMAIN debugTimeScale 2>/dev/null || echo "")
restore() {
  quit_app
  if [ -n "$old_scale" ]; then defaults write $DOMAIN debugTimeScale -float "$old_scale"; else defaults delete $DOMAIN debugTimeScale 2>/dev/null; fi
  start_app
}
trap restore EXIT

quit_app
defaults write $DOMAIN debugTimeScale -float 1e309
start_app && pass "starts with an infinite time scale" || fail "did not start with an infinite time scale"
check "time scale falls back to 1" 1 "$(dq .settings.time_scale)"
defaults delete $DOMAIN debugTimeScale

quit_app
open -g "$APP" --args -pauseUntil 1e300 -debugTimeScale 1e309
wait_for 10 app_answers && pass "starts with -pauseUntil 1e300 on the command line" || fail "did not start"
check "a pause from the command line is ignored" "" "$(dq .paused_until)"
check "a time scale from the command line is ignored" 1 "$(dq .settings.time_scale)"
finish
