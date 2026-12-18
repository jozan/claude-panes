#!/bin/bash
# Claude Code UserPromptSubmit hook: clears this pane's Claude Panes alert.
if [ -z "$TMUX_PANE" ]; then
  exit 0
fi
exec open -g -n "$HOME/Applications/Claude Panes.app" --args \
  --clear --socket "${TMUX%%,*}" --pane "$TMUX_PANE"
