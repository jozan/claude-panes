#!/bin/bash
# R7: tmux marks a client focused after attach and switch-client, even after a real focus-out.
# A fake client shows the alert's pane, while Ghostty's focused terminal is elsewhere: the
# alert must not clear in view. (The in-view check is armed only while Ghostty is in front
# and there was input in the last 30 s; the test says whether it was.)
source "$(dirname "$0")/lib.sh"
T=cpt-r7
tmux_kill $T
tmux_start $T
S=$(tmux_socket $T)
P=$(tmux_pane $T alpha:0.0)
trap 'tmux_kill $T' EXIT
hook notify "$S" "$P" '{"message":"MSGMARK r7","notification_type":"idle_prompt"}'
wait_for 5 is_open "$S|$P"
before=$(log_lines)
python3 -I "$(dirname "$0")/fake-client.py" $T beta "$P" "${R7_SECONDS:-14}" | sed 's/^/      /'
flags=$("$TMUX_BIN" -L $T list-clients -F '#{client_flags}' 2>/dev/null)
check "alert still open after ${R7_SECONDS:-14} s with a stale focused client" idle_prompt "$(alert_field "$S|$P" kind)"
# The state is logged only when it changes: take the one in effect at the start, plus changes.
states=$( (head -n "$before" "$LOG" | grep '"ev":"inview.state"' | tail -1; tail -n +"$((before + 1))" "$LOG" | grep '"ev":"inview') | jq -r '.ev + " " + (.s // .why // "")' | sort | uniq -c)
note "in-view log while it ran:"
echo "$states" | sed 's/^/        /'
if echo "$states" | grep -q 'focused tty'; then
  pass "in-view check was armed (Ghostty in front, input) and still did not clear"
else
  note "in-view check was not armed (no input in Ghostty during the test); the alert stayed anyway"
fi
clear_key "$S" "$P"
finish
