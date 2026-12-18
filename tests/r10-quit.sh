#!/bin/bash
# R10 (found by r5-visible): SIGTERM must quit the app. It hung for good: the quit waited for
# main-queue blocks while it ran inside one. Also with a locked store, the quit waits at most
# 1.5 s for the store writes.
source "$(dirname "$0")/lib.sh"
start_app
pid=$(app_pid)
t0=$(python3 -I -c 'import time; print(time.time())')
kill -TERM "$pid"
if wait_for 3 bash -c "! kill -0 $pid 2>/dev/null"; then
  pass "SIGTERM quits in $(python3 -I -c "import time; print(round(time.time() - $t0, 2))") s"
else
  fail "SIGTERM did not quit in 3 s"
  kill -9 "$pid"
fi
start_app

python3 -I - "$SUPPORT/history.store" <<'PY' &
import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1], timeout=5, isolation_level=None)
c.execute("BEGIN EXCLUSIVE")
time.sleep(6)
c.execute("ROLLBACK")
PY
locker=$!
sleep 0.5
T=cpt-r10
tmux_kill $T
tmux_start $T
S=$(tmux_socket $T)
P=$(tmux_pane $T alpha:0.0)
hook notify "$S" "$P" '{"message":"MSGMARK r10","notification_type":"idle_prompt"}'
pid=$(app_pid)
t0=$(python3 -I -c 'import time; print(time.time())')
kill -TERM "$pid"
if wait_for 4 bash -c "! kill -0 $pid 2>/dev/null"; then
  pass "SIGTERM with a locked store quits in $(python3 -I -c "import time; print(round(time.time() - $t0, 2))") s"
else
  fail "SIGTERM with a locked store did not quit in 4 s"
  kill -9 "$pid"
fi
wait $locker
start_app
# The store write of that alert was lost in the quit, but the alert is still on screen.
# A clear for the pane must take it off anyway (found by Johan in B4: a leftover r10 alert).
in_nc() { dq '.notification_center[]' | grep -qxF "$1"; }
wait_for 3 in_nc "$S|$P" && note "the alert is still in Notification Center after the restart" || note "the alert is not in Notification Center (the store write made it)"
clear_key "$S" "$P"
not_in_nc() { ! in_nc "$1"; }
wait_for 3 not_in_nc "$S|$P" && pass "a clear takes it off the screen" || fail "it stays on screen after a clear"
tmux_kill $T
finish
