#!/bin/bash
# Claude Code PermissionRequest hook: hands the input to Claude Panes. Never blocks Claude.
exec "$HOME/Applications/Claude Panes.app/Contents/MacOS/claude-panes" hook permission
