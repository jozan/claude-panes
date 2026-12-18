#!/bin/bash
# Claude Code Notification hook: hands the message to Claude Panes.
input=$(cat)
msg=$(printf '%s' "$input" | jq -r '.message // "Claude needs your attention"')
exec open -g -n "$HOME/Applications/Claude Panes.app" --args \
  --notify --socket "${TMUX%%,*}" --pane "$TMUX_PANE" --message "$msg"
