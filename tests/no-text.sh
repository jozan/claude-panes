#!/bin/bash
# No message text and no titles in the log or the diagnostics. The other tests put MSGMARK in
# every message and TITLEMARK in pane titles; run this one last.
source "$(dirname "$0")/lib.sh"
for f in "$LOG" "$LOG.1"; do
  [ -f "$f" ] || continue
  check "no message text in $(basename "$f")" 0 "$(grep -c MSGMARK "$f")"
  check "no titles in $(basename "$f")" 0 "$(grep -c TITLEMARK "$f")"
done
d=$(diag)
check "no message text in the diagnostics" 0 "$(echo "$d" | grep -c MSGMARK)"
check "no titles in the diagnostics" 0 "$(echo "$d" | grep -c TITLEMARK)"
check "log mode 600" 600 "$(stat -f %Lp "$LOG")"
finish
