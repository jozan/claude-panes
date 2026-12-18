#!/bin/bash
# R5: the app started by the hook client is not hidden, and the history window becomes
# visible. (An app started with open -j is hidden and shows no window at all.)
# Note: the window part brings the history window to the front for a moment.
source "$(dirname "$0")/lib.sh"
T=cpt-r5
tmux_kill $T
tmux_start $T
S=$(tmux_socket $T)
P=$(tmux_pane $T alpha:0.0)
trap 'tmux_kill $T' EXIT

quit_app && pass "app quit" || fail "app did not quit"
before=$(log_lines)
hook notify "$S" "$P" '{"message":"MSGMARK r5","notification_type":"idle_prompt"}'
line=$(hook_line "$before" notify "$P")
echo "$line" | grep -q '"launched":true' && pass "hook client started the app" || fail "client did not start the app ($line)"
echo "$line" | grep -q '"ok":true' && pass "the started app answered" || fail "no answer ($line)"
note "client: $(echo "$line" | jq -c '{ms}')"
check "started by the client: not hidden" false "$(dq '.ui.hidden')"
check "the alert from that call is there" idle_prompt "$(alert_field "$S|$P" kind)"

quit_app
open -g "$APP" --args --show-history
wait_for 10 app_answers
wait_for 5 test "$(dq '.ui.history_window_visible')" == true
check "history window visible" true "$(dq '.ui.history_window_visible')"
check "not hidden" false "$(dq '.ui.hidden')"
check "Dock icon while open (regular)" regular "$(dq '.ui.activation_policy')"
check "the alert survived the restart" idle_prompt "$(alert_field "$S|$P" kind)"

quit_app
start_app
check "back to no Dock icon (accessory)" accessory "$(dq '.ui.activation_policy')"
clear_key "$S" "$P"
finish
