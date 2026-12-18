#!/bin/bash
# Copies the two hooks to ~/.claude/hooks/. Does not edit settings.json.
set -euo pipefail
cd "$(dirname "$0")"

dir="$HOME/.claude/hooks"
mkdir -p "$dir"

# Keep the first copy of the old hook. A second run must not overwrite it.
if [ -f "$dir/notify-pane.sh" ] && [ ! -e "$dir/notify-pane.sh.bak" ]; then
  cp -p "$dir/notify-pane.sh" "$dir/notify-pane.sh.bak"
  echo "Kept the old hook as $dir/notify-pane.sh.bak"
fi

install -m 755 hooks/notify-pane.sh "$dir/notify-pane.sh"
install -m 755 hooks/clear-pane.sh "$dir/clear-pane.sh"
echo "Installed $dir/notify-pane.sh and $dir/clear-pane.sh"
echo "Now add the UserPromptSubmit entry to ~/.claude/settings.json (see README.md)."
