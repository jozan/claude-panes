#!/bin/bash
# Alerts from the hook client: names from tmux, replace, typed prompt clears, v1 calls.
source "$(dirname "$0")/lib.sh"
T=cpt-rules
tmux_kill $T
tmux_start $T
S=$(tmux_socket $T)
P=$(tmux_pane $T alpha:0.0)
Q=$(tmux_pane $T beta:0.0)
"$TMUX_BIN" -L $T select-pane -t "$P" -T "✳ TITLEMARK rules-claude"

hook notify "$S" "$P" '{"message":"MSGMARK first","notification_type":"idle_prompt"}'
wait_for 5 is_open "$S|$P" && pass "notify makes an alert" || fail "notify makes an alert"
check "kind from notification_type" idle_prompt "$(alert_field "$S|$P" kind)"
check "alert is shown (delivered)" true "$(alert_field "$S|$P" delivered)"

hook notify "$S" "$P" '{"message":"MSGMARK second","notification_type":"permission_prompt"}'
wait_for 5 test "$(alert_field "$S|$P" kind)" == permission_prompt
check "a newer alert replaces the old one" permission_prompt "$(alert_field "$S|$P" kind)"
check "the old one ended as replaced" "replaced by a newer alert" "$(ended_reason "$S|$P")"
check "still one alert for the pane" 1 "$(dq "[.alerts[] | select(.key == \"$S|$P\")] | length")"

hook notify "$S" "$Q" '{"message":"MSGMARK other session\u001b[31m with ESC","notification_type":"Strange-Type"}'
wait_for 5 is_open "$S|$Q"
check "odd notification_type becomes other" other "$(alert_field "$S|$Q" kind)"

long=$(python3 -I -c 'print("MSGMARK " + "x" * 6000)')
hook notify "$S" "$Q" "{\"message\":\"$long\",\"notification_type\":\"idle_prompt\"}"
wait_for 5 test "$(alert_field "$S|$Q" kind)" == idle_prompt
check "a 6000 byte message is cut and accepted" idle_prompt "$(alert_field "$S|$Q" kind)"

# Real alerts from Johan's sessions may be open too, so compare with the open list.
want=$(dq '[.alerts[] | select(.snoozed_until == null)] | length')
check "count next to the icon" " $want" "$(dq '.ui.count_title')"

# v1 calls, through a second copy of the binary: forwarded, then it quits.
pid=$(app_pid)
"$BIN" --clear --socket "$S" --pane "$P"
check "v1 --clear clears" "cleared: you typed a prompt" "$(ended_reason "$S|$P")"
"$BIN" --notify --socket "$S" --pane "$P" --message "MSGMARK v1 call"
wait_for 5 is_open "$S|$P"
check "v1 --notify makes an alert (kind other)" other "$(alert_field "$S|$P" kind)"
check "the second copy quit; the app kept running" "$pid" "$(app_pid)"

clear_key "$S" "$P"
clear_key "$S" "$Q"
wait_for 5 is_closed "$S|$Q"
check "prompt request clears" "cleared: you typed a prompt" "$(ended_reason "$S|$Q")"
tmux_kill $T
finish
