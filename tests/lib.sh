#!/bin/bash
# Helpers for the automated tests. Source it; do not run it.
# Every test talks to the installed app. Test alerts use throwaway tmux servers
# (tmux -L cpt-*, never Johan's config) or socket paths that do not exist, and are cleared
# at the end. Messages hold MSGMARK and pane titles TITLEMARK, so no-text.sh can look
# for them.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$HOME/Applications/Claude Panes.app"
BIN="$APP/Contents/MacOS/claude-panes"
SUPPORT="$HOME/Library/Application Support/Claude Panes"
SOCK="$SUPPORT/panes.sock"
LOG="$HOME/Library/Logs/claude-panes.jsonl"
HARNESS="$ROOT/build/harness"
TMUX_BIN=/opt/homebrew/bin/tmux
SCRATCH="${CP_TEST_SCRATCH:-${TMPDIR:-/private/tmp}/claude-panes-tests}"
mkdir -p "$SCRATCH"
chmod 700 "$SCRATCH"
# The app refuses a tmux socket path with a link in it, and /var is a link to /private/var.
SCRATCH=$(realpath "$SCRATCH")

FAILS=0
TEST_NAME="${TEST_NAME:-$(basename "$0" .sh)}"

pass() { echo "PASS  $TEST_NAME: $*"; }
fail() {
  echo "FAIL  $TEST_NAME: $*"
  FAILS=$((FAILS + 1))
}
note() { echo "      $*"; }
finish() {
  [ "$FAILS" -eq 0 ] && exit 0 || exit 1
}

# check <name> <expected> <actual>
check() {
  if [ "$2" == "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}

diag() { "$BIN" --diagnostics 2>/dev/null; }

# jq over the diagnostics. Prints "" if the app does not answer.
dq() { diag | jq -r "$1" 2>/dev/null; }

send() {
  # build.sh removes build/, so make the harness again when it is missing.
  [ -x "$HARNESS" ] || "$ROOT/tests/build-harness.sh" >/dev/null 2>&1
  "$HARNESS" send "$SOCK" "$1"
}

# wait_for <seconds> <command...>: runs the command every 0.2 s until it succeeds.
wait_for() {
  local tries=$(($1 * 5))
  shift
  while [ "$tries" -gt 0 ]; do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 0.2
    tries=$((tries - 1))
  done
  return 1
}

# The app's pid: from its own answer, or else the process that holds the lock file open.
app_pid() {
  local p
  p=$(dq .pid)
  if [ -z "$p" ] || [ "$p" == null ]; then
    p=$(lsof -t "$SUPPORT/app.lock" 2>/dev/null | head -1)
  fi
  echo "$p"
}

app_answers() { [ "$(send '{"v":1,"op":"ping"}')" == '{"ok":true}' ]; }

# Quits the app with SIGTERM and waits until it is gone.
quit_app() {
  local pid
  pid=$(app_pid)
  [ -z "$pid" ] && return 0
  kill -TERM "$pid"
  wait_for 5 bash -c "! kill -0 $pid 2>/dev/null"
}

start_app() {
  open -g "$APP" --args "$@"
  wait_for 10 app_answers
}

# alert_field <key> <jq field>: a field of the open alert for the key, or "none".
alert_field() {
  local v
  v=$(diag | jq -r --arg k "$1" "[.alerts[] | select(.key == \$k)][0] | if . == null then \"none\" else (.$2 | tostring) end")
  echo "${v:-none}"
}

is_open() { [ "$(alert_field "$1" kind)" != "none" ]; }
is_closed() { [ "$(alert_field "$1" kind)" == "none" ]; }

# The reason the newest ended alert for the key went.
ended_reason() {
  diag | jq -r --arg k "$1" '[.recent_ended[] | select(.key == $k)][0].reason // "none"'
}

# --- Throwaway tmux servers ---------------------------------------------------------------

# tmux_start <name>: a server with sessions alpha and beta. Prints nothing.
tmux_start() {
  local name=$1
  env -u TMUX -u TMUX_PANE "$TMUX_BIN" -L "$name" -f /dev/null new-session -d -s alpha -x 120 -y 30
  env -u TMUX -u TMUX_PANE "$TMUX_BIN" -L "$name" -f /dev/null new-session -d -s beta -x 120 -y 30
}

tmux_socket() { echo "/private/tmp/tmux-$(id -u)/$1"; }

tmux_pane() { "$TMUX_BIN" -L "$1" display-message -p -t "$2" '#{pane_id}'; }

tmux_kill() {
  "$TMUX_BIN" -L "$1" kill-server 2>/dev/null
  rm -f "$(tmux_socket "$1")"
}

# hook <event> <socket> <pane> <json>: runs the installed hook client as Claude Code would.
hook() {
  local event=$1 socket=$2 pane=$3 input=$4
  if [ -n "$socket" ]; then
    printf '%s' "$input" | TMUX="$socket,1,0" TMUX_PANE="$pane" "$BIN" hook "$event"
  else
    printf '%s' "$input" | env -u TMUX -u TMUX_PANE "$BIN" hook "$event"
  fi
}

# The newest hook log line for an event and pane, written after the given line count.
hook_line() {
  local since=$1 event=$2 pane=$3
  tail -n +"$((since + 1))" "$LOG" | grep '"ev":"hook"' | grep "\"event\":\"$event\"" | grep "\"pane\":\"$pane\"" | tail -1
}

log_lines() { wc -l <"$LOG" | tr -d ' '; }

# clear_key <socket> <pane>: ends a test alert with a prompt request.
clear_key() { send "{\"v\":1,\"op\":\"prompt\",\"socket\":\"$1\",\"pane\":\"$2\"}" >/dev/null; }

# lock_store <seconds>: another process holds the store, so even a read waits (a slow load at
# start). Quit the app first. BEGIN EXCLUSIVE alone stops only writers (the store is in WAL
# mode); with the exclusive locking mode it stops readers too. Nothing is written. Returns
# once the lock is held; LOCKER is the pid of the holder.
lock_store() {
  local flag="$SCRATCH/$TEST_NAME-locked"
  rm -f "$flag"
  python3 -I - "$SUPPORT/history.store" "$1" "$flag" <<'PY' &
import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1], timeout=5, isolation_level=None)
c.execute("PRAGMA locking_mode=EXCLUSIVE")
c.execute("BEGIN EXCLUSIVE")
open(sys.argv[3], "w").write("locked")
time.sleep(float(sys.argv[2]))
c.execute("ROLLBACK")
c.close()
PY
  LOCKER=$!
  wait_for 5 test -s "$flag"
}
