#!/bin/bash
# R8: a prompt clears only when Johan typed it. The transcript line says how the prompt came
# (promptSource). System turns (task notification, peer message, heartbeat, idle notice) must
# not clear. The line is written after the hook starts, as in Claude Code.
source "$(dirname "$0")/lib.sh"
T=cpt-r8
tmux_kill $T
tmux_start $T
S=$(tmux_socket $T)
P=$(tmux_pane $T alpha:0.0)
PROJ="$HOME/.claude/projects/-claude-panes-test-$$"
mkdir -p "$PROJ"
TR="$PROJ/session.jsonl"
trap 'rm -rf "$PROJ"; tmux_kill $T' EXIT

# Some lines before, so the tail read has to find the right one.
for i in $(seq 1 50); do
  echo "{\"type\":\"assistant\",\"promptId\":\"00000000-0000-0000-0000-$(printf %012d "$i")\",\"message\":\"MSGMARK filler $i\"}" >>"$TR"
done

# run_case <name> <promptSource or none> <origin json or ""> <expect: clears|stays> [prompt path]
run_case() {
  local name=$1 source=$2 origin=$3 expect=$4 path=${5:-$TR}
  local id
  id=$(uuidgen | tr 'A-Z' 'a-z')
  hook notify "$S" "$P" '{"message":"MSGMARK idle","notification_type":"idle_prompt"}'
  wait_for 5 is_open "$S|$P" || fail "$name: no alert to start with"
  local before
  before=$(log_lines)
  local input="{\"session_id\":\"x\",\"transcript_path\":\"$path\",\"prompt_id\":\"$id\",\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"MSGMARK prompt text\"}"
  local t0=$(python3 -I -c 'import time; print(time.time())')
  hook prompt "$S" "$P" "$input" &
  local hp=$!
  sleep 0.3
  if [ "$source" != none ]; then
    echo "{\"parentUuid\":null,\"promptId\":\"$id\",\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"MSGMARK prompt text\"},\"promptSource\":\"$source\"$origin}" >>"$TR"
  fi
  wait $hp
  local secs=$(python3 -I -c "import time; print(round(time.time() - $t0, 1))")
  local line
  line=$(hook_line "$before" prompt "$P")
  if [ "$expect" == clears ]; then
    wait_for 3 is_closed "$S|$P"
    check "$name: clears" "cleared: you typed a prompt" "$(ended_reason "$S|$P")"
  else
    sleep 0.3
    check "$name: alert stays" idle_prompt "$(alert_field "$S|$P" kind)"
    echo "$line" | grep -q '"sent":false' && pass "$name: nothing sent" || fail "$name: something was sent ($line)"
  fi
  note "$name: hook took $secs s; $(echo "$line" | jq -c '{note, sent, ok, lvl}' 2>/dev/null)"
}

run_case "typed" typed ',"origin":{"kind":"human"}' clears
run_case "suggestion accepted" suggestion_accepted ',"origin":{"kind":"human"}' clears
run_case "queued" queued '' clears
run_case "task notification" system ',"origin":{"kind":"task-notification"}' stays
run_case "peer message" system ',"origin":{"kind":"peer"}' stays
run_case "heartbeat (no origin)" system '' stays
run_case "idle notice (no origin)" system '' stays

# No line in 3 s: nothing sent, a warning in the log.
before=$(log_lines)
run_case "line missing" none '' stays
line=$(hook_line "$before" prompt "$P")
echo "$line" | grep -q '"note":"prompt source unknown"' && pass "line missing: warning logged" || fail "line missing: no warning ($line)"
echo "$line" | grep -q '"lvl":"warn"' && pass "line missing: level warn" || fail "line missing: not warn"

# A transcript path outside ~/.claude/projects: refused, nothing sent.
before=$(log_lines)
run_case "transcript outside projects" typed '' stays "$SCRATCH/../../etc/x.jsonl"
line=$(hook_line "$before" prompt "$P")
echo "$line" | grep -q '"note":"bad transcript path"' && pass "outside path: refused" || fail "outside path ($line)"

# A FIFO named *.jsonl under projects: the hook must not wait on it forever (audit suspicion).
mkfifo "$PROJ/fifo.jsonl"
before=$(log_lines)
printf '{"transcript_path":"%s","prompt_id":"0000-f1f0"}' "$PROJ/fifo.jsonl" | TMUX="$S,1,0" TMUX_PANE="$P" "$BIN" hook prompt &
hp=$!
if wait_for 6 bash -c "! kill -0 $hp 2>/dev/null"; then
  pass "a FIFO transcript: the hook ends"
else
  fail "a FIFO transcript: the hook still waits after 6 s"
  kill -9 $hp
fi
line=$(hook_line "$before" prompt "$P")
echo "$line" | grep -q '"sent":false' && pass "a FIFO transcript: nothing sent" || fail "a FIFO transcript ($line)"

# The self-check counts every prompt with an unknown source, a bad prompt id too, not only a
# missing line (review finding 3: a renamed prompt_id would stop all clears and still say "ok").
# The checks run at start, so restart the app before and after.
unknown_count() {
  local n
  n=$(dq '.checks[] | select(.name == "Prompt source") | .note' | sed -n 's/^\([0-9][0-9]*\) prompts.*/\1/p')
  echo "${n:-0}"
}
has_checks() { [ -n "$(dq '.checks[] | select(.name == "Prompt source") | .note')" ]; }
quit_app
start_app
wait_for 5 has_checks || fail "no self-check after the start"
n0=$(unknown_count)
before=$(log_lines)
hook prompt "$S" "$P" "{\"transcript_path\":\"$TR\",\"prompt_id\":\"not a prompt id\"}"
line=$(hook_line "$before" prompt "$P")
echo "$line" | grep -q '"note":"bad prompt id"' && pass "a bad prompt id: refused" || fail "a bad prompt id ($line)"
quit_app
start_app
wait_for 5 has_checks || fail "no self-check after the restart"
n1=$(unknown_count)
[ "$n1" -gt "$n0" ] && pass "the self-check counts it ($n0 before, $n1 after)" || fail "the self-check did not count it ($n0 before, $n1 after)"

clear_key "$S" "$P"
finish
