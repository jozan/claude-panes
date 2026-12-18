#!/bin/bash
# R9: a permission or question alert clears when that exact tool call finishes
# (PostToolUse with the same tool and every input key of the request). A deny fires no hook,
# so its alert stays until another rule clears it.
source "$(dirname "$0")/lib.sh"
T=cpt-r9
tmux_kill $T
tmux_start $T
S=$(tmux_socket $T)
P=$(tmux_pane $T alpha:0.0)
trap 'tmux_kill $T' EXIT

BASH_IN='{"command":"touch approve.txt","description":"MSGMARK Create empty file"}'
BASH_IN2='{"description":"MSGMARK Create empty file","command":"touch approve.txt"}'
BASH_OTHER='{"command":"touch other.txt","description":"MSGMARK Create empty file"}'
ASK_IN='{"questions":[{"question":"MSGMARK Red or blue?","header":"Color","options":[{"label":"Red","description":"r"},{"label":"Blue","description":"b"}],"multiSelect":false}]}'
ASK_DONE='{"questions":[{"question":"MSGMARK Red or blue?","header":"Color","options":[{"label":"Red","description":"r"},{"label":"Blue","description":"b"}],"multiSelect":false}],"answers":{"MSGMARK Red or blue?":"Blue"},"annotations":{}}'

ask() {  # ask <tool> <input>: PermissionRequest, then the permission_prompt notification
  hook permission "$S" "$P" "{\"hook_event_name\":\"PermissionRequest\",\"tool_name\":\"$1\",\"tool_input\":$2}"
  hook notify "$S" "$P" '{"message":"Claude needs your permission","notification_type":"permission_prompt"}'
  wait_for 5 is_open "$S|$P"
}
done_() {  # done_ <tool> <input>: PostToolUse
  hook tool-done "$S" "$P" "{\"hook_event_name\":\"PostToolUse\",\"tool_name\":\"$1\",\"tool_input\":$2,\"tool_response\":{\"stdout\":\"MSGMARK out\"}}"
}

ask Bash "$BASH_IN"
check "permission alert has the tool" Bash "$(alert_field "$S|$P" tool)"
done_ Bash "$BASH_IN2"
wait_for 3 is_closed "$S|$P"
check "equal Bash input (keys in another order) clears" "cleared: you answered (tool done)" "$(ended_reason "$S|$P")"

ask AskUserQuestion "$ASK_IN"
check "question alert has the tool" AskUserQuestion "$(alert_field "$S|$P" tool)"
done_ AskUserQuestion "$ASK_DONE"
wait_for 3 is_closed "$S|$P"
check "AskUserQuestion with answers and annotations clears" "cleared: you answered (tool done)" "$(ended_reason "$S|$P")"

ask Bash "$BASH_IN"
done_ Bash "$BASH_OTHER"
sleep 0.5
check "a different command does not clear" permission_prompt "$(alert_field "$S|$P" kind)"
done_ Read "$BASH_IN"
sleep 0.5
check "a different tool does not clear" permission_prompt "$(alert_field "$S|$P" kind)"
# Deny: no hook at all. The alert stays; a typed prompt clears it (sent here directly).
sleep 0.5
check "deny (no hook): alert stays" permission_prompt "$(alert_field "$S|$P" kind)"
clear_key "$S" "$P"
check "then a prompt clears it" "cleared: you typed a prompt" "$(ended_reason "$S|$P")"
check "the prompt dropped the pending permission" 0 "$(dq "[.pending_permissions[] | select(.key == \"$S|$P\")] | length")"
done_ Bash "$BASH_IN"
check "a late matching tool-done finds nothing to clear" none "$(alert_field "$S|$P" kind)"

# A newer alert of another kind drops the pending permission.
ask Bash "$BASH_IN"
hook notify "$S" "$P" '{"message":"MSGMARK idle","notification_type":"idle_prompt"}'
wait_for 5 test "$(alert_field "$S|$P" kind)" == idle_prompt
done_ Bash "$BASH_IN"
sleep 0.5
check "pending dropped by a newer idle alert: no clear" idle_prompt "$(alert_field "$S|$P" kind)"

# Approved before the notification came (within 6 s): the pending one goes, nothing shows.
clear_key "$S" "$P"
hook permission "$S" "$P" "{\"tool_name\":\"Bash\",\"tool_input\":$BASH_IN}"
done_ Bash "$BASH_IN"
check "approved before the alert: no pending left" 0 "$(dq "[.pending_permissions[] | select(.key == \"$S|$P\")] | length")"

# An idle alert open while a system turn asks for permission: the permission alert replaces it
# and keeps the tool.
hook notify "$S" "$P" '{"message":"MSGMARK idle","notification_type":"idle_prompt"}'
wait_for 5 is_open "$S|$P"
ask Bash "$BASH_IN"
wait_for 5 test "$(alert_field "$S|$P" kind)" == permission_prompt
check "permission replaces idle and keeps the tool" Bash "$(alert_field "$S|$P" tool)"
done_ Bash "$BASH_IN"
wait_for 3 is_closed "$S|$P"
check "and the approval clears it" "cleared: you answered (tool done)" "$(ended_reason "$S|$P")"
# The same, but a typed prompt ends the idle alert before the permission alert comes (it comes
# about 6 s after the request). The pending permission must stay for that alert (review
# finding 1: the prompt dropped it, and the approval no longer cleared the alert).
hook notify "$S" "$P" '{"message":"MSGMARK idle","notification_type":"idle_prompt"}'
wait_for 5 is_open "$S|$P"
hook permission "$S" "$P" "{\"tool_name\":\"Bash\",\"tool_input\":$BASH_IN}"
clear_key "$S" "$P"
wait_for 3 is_closed "$S|$P"
check "a prompt ends the idle alert" "cleared: you typed a prompt" "$(ended_reason "$S|$P")"
check "the pending permission stays" 1 "$(dq "[.pending_permissions[] | select(.key == \"$S|$P\")] | length")"
hook notify "$S" "$P" '{"message":"Claude needs your permission","notification_type":"permission_prompt"}'
wait_for 5 is_open "$S|$P"
check "the permission alert after the prompt has the tool" Bash "$(alert_field "$S|$P" tool)"
done_ Bash "$BASH_IN"
wait_for 3 is_closed "$S|$P"
check "and its approval clears it" "cleared: you answered (tool done)" "$(ended_reason "$S|$P")"
# A big tool input (a 2 MB Write) and a big tool output (3 MB): over the old 1 MB limit the hook
# dropped them and the alert stayed (audit finding 7).
clear_key "$S" "$P"
python3 -I - "$SCRATCH" <<'PY'
import json, sys
inp = {"file_path": "/tmp/x", "content": "MSGMARK " + "y" * 2_000_000}
open(sys.argv[1] + "/r9-perm.json", "w").write(json.dumps({"tool_name": "Write", "tool_input": inp}))
done = {"tool_name": "Write", "tool_input": inp, "tool_response": {"stdout": "MSGMARK " + "z" * 3_000_000}}
open(sys.argv[1] + "/r9-done.json", "w").write(json.dumps(done))
PY
TMUX="$S,1,0" TMUX_PANE="$P" "$BIN" hook permission <"$SCRATCH/r9-perm.json"
hook notify "$S" "$P" '{"message":"Claude needs your permission","notification_type":"permission_prompt"}'
wait_for 5 test "$(alert_field "$S|$P" tool)" == Write
check "a 2 MB permission request is read" Write "$(alert_field "$S|$P" tool)"
TMUX="$S,1,0" TMUX_PANE="$P" "$BIN" hook tool-done <"$SCRATCH/r9-done.json"
wait_for 3 is_closed "$S|$P"
check "a 3 MB tool-done clears it" none "$(alert_field "$S|$P" kind)"
rm -f "$SCRATCH/r9-perm.json" "$SCRATCH/r9-done.json"
finish
