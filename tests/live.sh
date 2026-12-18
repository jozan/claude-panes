#!/bin/bash
# The fuzz harness against the running app: every parser case over the socket, plus socket
# abuse (R1, R2, R4). Notify cases go to a socket path that does not exist; the harness clears
# them at the end.
source "$(dirname "$0")/lib.sh"
"$HARNESS" live "$SOCK" | tee "$SCRATCH/live.txt" | grep -v '^PASS'
if grep -q '^== all passed' "$SCRATCH/live.txt"; then
  pass "harness live: $(grep -c '^PASS' "$SCRATCH/live.txt") cases"
else
  fail "harness live: $(grep -c '^FAIL' "$SCRATCH/live.txt") failed"
fi
finish
