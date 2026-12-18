#!/bin/bash
# R19 (audit finding 6): a tmux socket reached through a linked folder is not used: the app
# checks the folder it names, so the path must have no link in it. Control: the same socket by
# its real path is used.
source "$(dirname "$0")/lib.sh"
D=$(mktemp -d "$SCRATCH/sockdir.XXXXXX")
L="$SCRATCH/socklink.$$"
ln -s "$D" "$L"
env -u TMUX -u TMUX_PANE "$TMUX_BIN" -S "$D/s" -f /dev/null new-session -d -s linked -x 80 -y 20
P=$("$TMUX_BIN" -S "$D/s" display-message -p -t linked:0.0 '#{pane_id}')
trap '"$TMUX_BIN" -S "$D/s" kill-server 2>/dev/null; rm -rf "$D" "$L"' EXIT

named_for() {  # named_for <socket path>: the "named" field of the newest alert.new for it
  tail -n 300 "$LOG" | grep '"ev":"alert.new"' | grep -F "\"key\":\"$1|$P\"" | tail -1 | jq -r .named
}
hook notify "$D/s" "$P" '{"message":"MSGMARK real path","notification_type":"idle_prompt"}'
wait_for 5 is_open "$D/s|$P"
check "by its real path: tmux names the pane" true "$(named_for "$D/s")"
hook notify "$L/s" "$P" '{"message":"MSGMARK through a link","notification_type":"idle_prompt"}'
wait_for 5 is_open "$L/s|$P"
check "through a linked folder: tmux is not asked" false "$(named_for "$L/s")"
clear_key "$D/s" "$P"
clear_key "$L/s" "$P"
finish
