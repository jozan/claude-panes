#!/bin/bash
# Copies the four hooks to ~/.claude/hooks/. Does not edit settings.json.
set -euo pipefail
cd "$(dirname "$0")"

dir="$HOME/.claude/hooks"
mkdir -p "$dir"
for h in notify-pane clear-pane permission-pane tool-done-pane; do
  install -m 755 "hooks/$h.sh" "$dir/$h.sh"
  echo "Installed $dir/$h.sh"
done
echo "Now check the hook entries in ~/.claude/settings.json (see README.md)."
