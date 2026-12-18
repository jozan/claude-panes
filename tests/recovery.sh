#!/bin/bash
# Recovery: kill -9 and a stale socket, a second copy, a corrupt store, a hung tmux server.
source "$(dirname "$0")/lib.sh"
T=cpt-rec
tmux_kill $T
tmux_start $T
S=$(tmux_socket $T)
P=$(tmux_pane $T alpha:0.0)
Q=$(tmux_pane $T beta:0.0)
HUNG_DIR=$(mktemp -d "$SCRATCH/hung.XXXXXX")
BACKUP=$(mktemp -d "$SCRATCH/store-backup.XXXXXX")
restore_store() {
  if ls "$BACKUP"/history.store* >/dev/null 2>&1; then
    quit_app
    rm -f "$SUPPORT"/history.store "$SUPPORT"/history.store-wal "$SUPPORT"/history.store-shm
    rm -f "$SUPPORT"/history-broken-*.store*
    mv "$BACKUP"/history.store* "$SUPPORT"/
    start_app
  fi
}
trap 'restore_store; tmux_kill $T; rm -rf "$HUNG_DIR" "$BACKUP"' EXIT

# --- kill -9 mid-run, stale socket, state back ---------------------------------------------
hook notify "$S" "$P" '{"message":"MSGMARK before the crash","notification_type":"idle_prompt"}'
wait_for 5 is_open "$S|$P"
sleep 1  # the store write is off the main thread
pid=$(app_pid)
kill -9 "$pid"
wait_for 5 bash -c "! kill -0 $pid 2>/dev/null"
[ -S "$SOCK" ] && pass "kill -9 left a stale socket file" || note "no socket file left"
before=$(log_lines)
hook notify "$S" "$Q" '{"message":"MSGMARK after the crash","notification_type":"permission_prompt"}'
line=$(hook_line "$before" notify "$Q")
ms=$(echo "$line" | jq -r .ms)
echo "$line" | grep -q '"launched":true' && pass "the next hook started the app" || fail "not started ($line)"
[ "${ms:-9999}" -le 1000 ] && pass "back and answered in $ms ms (under 1 s)" || fail "took $ms ms"
check "the alert from before the crash is back" idle_prompt "$(alert_field "$S|$P" kind)"
check "the new alert is there" permission_prompt "$(alert_field "$S|$Q" kind)"
check "socket mode 600" 600 "$(stat -f %Lp "$SOCK")"
check "folder mode 700" 700 "$(stat -f %Lp "$SUPPORT")"
check "store mode 600" 600 "$(stat -f %Lp "$SUPPORT/history.store")"
check "log mode 600" 600 "$(stat -f %Lp "$LOG")"

# --- a second copy quits --------------------------------------------------------------------
pid=$(app_pid)
"$BIN" &
second=$!
wait_for 3 bash -c "! kill -0 $second 2>/dev/null" && pass "a second copy quits at once" || fail "second copy still runs"
check "the first copy keeps running" "$pid" "$(app_pid)"

# --- hung tmux server: killed after 3 s, the app answers meanwhile ---------------------------
H="$HUNG_DIR/hung"
python3 -I "$ROOT/tests/fake-tmux.py" "$H" 20 &
faker=$!
sleep 0.5
before=$(log_lines)
hook notify "$H" "%1" '{"message":"MSGMARK hung tmux","notification_type":"idle_prompt"}'
"$HARNESS" pingloop "$SOCK" 4 >"$SCRATCH/hung-ping.txt"
read -r _ n _ failed _ worst <"$SCRATCH/hung-ping.txt"
check "no ping failed while tmux hung" 0 "$failed"
python3 -I -c "import sys; sys.exit(0 if float('$worst') < 100 else 1)" && pass "slowest ping $worst ms" || fail "slowest ping $worst ms"
tail -n +"$((before + 1))" "$LOG" | grep -q '"ev":"run.killed"' && pass "the hung tmux call was killed after 3 s" || fail "no kill logged"
wait_for 3 is_open "$H|%1"
check "the alert still came (no names: Claude)" idle_prompt "$(alert_field "$H|%1" kind)"
# Closing item 4: while the alert waits and in view is armed, the hung server rests after one
# timed-out poll, instead of holding the tmux queue every second.
sleep 9
since_hung=$(tail -n +"$((before + 1))" "$LOG")
kills=$(echo "$since_hung" | grep -c '"ev":"run.killed"')
if echo "$since_hung" | grep -q '"ev":"inview.rest"'; then
  [ "$kills" -le 2 ] && pass "in view rests the hung server ($kills timeouts in 13 s)" || fail "in view kept asking the hung server ($kills timeouts)"
else
  note "in view was not armed (no input in Ghostty), so the rest was not needed ($kills timeouts)"
fi
# While the alert waits, in view may poll the hung server (each call killed at 3 s). Clear it
# first; then no tmux call on that socket may be left.
clear_key "$H" "%1"
no_tmux_left() { [ "$(pgrep -f "tmux -S $H" | wc -l | tr -d ' ')" -eq 0 ]; }
wait_for 5 no_tmux_left && pass "no tmux process left on the hung socket" || fail "a tmux process is left on the hung socket"
kill $faker 2>/dev/null
wait $faker 2>/dev/null

# --- corrupt store: moved aside, fresh one, red check -----------------------------------------
quit_app
mv "$SUPPORT"/history.store* "$BACKUP"/
head -c 4096 /dev/urandom >"$SUPPORT/history.store"
start_app
wait_for 10 test "$(dq '.store_note')" != opening
note "store: $(dq '.store_note')"
dq '.store_note' | grep -q 'moved a broken store aside' && pass "corrupt store moved aside" || fail "store note: $(dq '.store_note')"
ls "$SUPPORT"/history-broken-*.store >/dev/null 2>&1 && pass "the broken file is kept" || fail "no broken file"
diag | jq -e '.checks[] | select(.name == "History store") | .red' >/dev/null && pass "self-check red for the store" || fail "self-check not red"
check "icon shows the problem" problem "$(dq '.ui.icon')"
hook notify "$S" "$P" '{"message":"MSGMARK fresh store","notification_type":"idle_prompt"}'
wait_for 5 is_open "$S|$P" && pass "alerts work on the fresh store" || fail "no alert on the fresh store"
restore_store
check "real store back (note ok)" ok "$(dq '.store_note')"
check "the alert from before is back with it" idle_prompt "$(alert_field "$S|$P" kind)"
clear_key "$S" "$P"
clear_key "$S" "$Q"
finish
