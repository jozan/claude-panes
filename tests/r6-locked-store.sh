#!/bin/bash
# R6: another process holds the store with BEGIN EXCLUSIVE for 10 s. SwiftData then waits with
# no error. Pings (answered on the main thread) stay under 100 ms, and alerts still reach the
# menu (memory), because the store is written off the main thread.
source "$(dirname "$0")/lib.sh"
T=cpt-r6
tmux_kill $T
tmux_start $T
S=$(tmux_socket $T)
P=$(tmux_pane $T alpha:0.0)
trap 'tmux_kill $T' EXIT
STORE="$SUPPORT/history.store"

python3 -I - "$STORE" <<'PY' &
import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1], timeout=5, isolation_level=None)
c.execute("BEGIN EXCLUSIVE")
print("locked", flush=True)
time.sleep(10)
c.execute("ROLLBACK")
PY
locker=$!
sleep 1
"$HARNESS" pingloop "$SOCK" 8 >"$SCRATCH/r6-ping.txt" &
pinger=$!
sleep 1
t0=$(python3 -I -c 'import time; print(time.time())')
hook notify "$S" "$P" '{"message":"MSGMARK r6","notification_type":"idle_prompt"}'
ms=$(python3 -I -c "import time; print(int((time.time() - $t0) * 1000))")
[ "$ms" -lt 1000 ] && pass "notify while locked answered in $ms ms" || fail "notify while locked took $ms ms"
check "the alert is in memory while the store is locked" idle_prompt "$(alert_field "$S|$P" kind)"
want=$(dq '[.alerts[] | select(.snoozed_until == null)] | length')
check "the icon count follows while locked" " $want" "$(dq '.ui.count_title')"
wait $pinger
read -r _ n _ failed _ worst <"$SCRATCH/r6-ping.txt"
note "pings $n, failed $failed, slowest $worst ms"
check "no ping failed while locked" 0 "$failed"
python3 -I -c "import sys; sys.exit(0 if float('$worst') < 100 else 1)" && pass "slowest ping under 100 ms" || fail "slowest ping $worst ms"
wait $locker
clear_key "$S" "$P"
sleep 2
check "the app still answers after the lock" true "$(app_answers && echo true || echo false)"
check "the store thread is not the main thread" 0 "$(grep -c '"ev":"store.thread","lvl":"error"' "$LOG")"
finish
