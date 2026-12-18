# Claude Panes

A macOS menu bar app that shows Claude Code alerts for tmux panes. A click jumps to the pane:
tmux switches to it, and its Ghostty window comes to the front.

- Title: the Claude name (the pane title without its leading glyph). The tmux session name if
  there is none.
- Subtitle: the pane, as `session:window.pane`. Body: Claude's message.
- One alert per pane: a new one replaces the old one. One stack per tmux session. No sound.
- The menu bar icon shows the count of waiting alerts. The menu lists them by tmux session,
  with Snoozed, Recent (4 h), the full history, Troubleshoot and Quit.

The app is `~/Applications/Claude Panes.app`, bundle id `net.latehours.claude-panes`.
It must live in `~/Applications`: macOS refuses notifications from an app in `/private/tmp`.

## When an alert goes away

| What you do | History says |
|---|---|
| Type a prompt in that pane | cleared: you typed a prompt |
| Approve or answer the prompt (the tool call finishes) | cleared: you answered (tool done) |
| Look at the pane for 10 s (Ghostty in front, that pane in the focused terminal, screen unlocked, input in the last 30 s) | cleared: in view 10 s |
| Click the alert | clicked the alert |
| Click its row in the menu | clicked in the menu |
| Close the alert | dismissed the alert |
| Dismiss in the menu | dismissed in the menu |

Never: a turn Claude starts itself (a background task ends, a message from another session, a
heartbeat, an idle notice), or a deny (no hook fires; the alert stays until you type or look).

- **Snooze** (alert button: 15 min; menu: 15 min or 1 h): the alert leaves the screen and comes
  back as a new alert later, unless it was cleared meanwhile.
- **Pause** (menu, 45 min): no alerts pop up; the menu still fills. At the end, the waiting
  alerts pop up. The end time survives a restart.

## How it works

One binary, several modes:

| Mode | Run by | What it does |
|---|---|---|
| `claude-panes hook <event>` | the hooks | reads the hook input, sends one message to the app over a Unix socket, starts the app first if needed |
| `claude-panes --diagnostics` | you | prints the running app's report (JSON) |
| `claude-panes --notify ...` / `--clear ...` | v1 hooks | v1 calls; still accepted |
| no arguments | login, the hook client, macOS for a click | the menu bar app (one copy only) |

The socket is `~/Library/Application Support/Claude Panes/panes.sock` (mode 0600). The app
answers only a peer that runs as you and is signed like the app itself, checked when it
connects and again when its message is in. This is defence in depth, not a wall: any program
running as you can run the app's own signed binary (`claude-panes hook ...`) and so send any
message. The worst it can do is post or clear alerts and read the diagnostics. Protocol v1 is
described at the top of `Sources/Protocol.swift`.

For `UserPromptSubmit`, the hook client waits for the prompt's line in the transcript and
reads its `promptSource`: `system` sends nothing; `typed`, `suggestion_accepted`, `queued`
clear. If it finds no line in 3 s it sends nothing and logs a warning ("prompt source
unknown"); the Troubleshoot menu counts these. `promptId` and `promptSource` are Claude Code
internals: if an update changes them, prompts stop clearing (they never clear wrongly).

Files:

- History: `~/Library/Application Support/Claude Panes/history.store` (SwiftData, mode 0600,
  14 days). A broken store is moved aside as `history-broken-<time>.store`.
- Log: `~/Library/Logs/claude-panes.jsonl` (JSON lines, mode 0600, moves to `.1` past 1 MB).
  It holds ids, events and times, never message text or titles. v1's `claude-panes.log` is old.

## Needs

- macOS 14 or later, Apple silicon. tmux at `/opt/homebrew/bin/tmux`. Ghostty 1.4 or later.
- The signing identity `Apple Development: johan@latehours.net` in the keychain.

## Install

1. `./build.sh` builds, signs, installs and starts the app. It quits a running copy first.
   The first start adds a login item (macOS says "Login Item Added" once). Turn it off in
   System Settings > General > Login Items if you want; the app does not turn it on again.
   The hook client starts the app anyway when it is not running.
2. First install only: allow notifications, set the style to **Persistent** (System Settings >
   Notifications > Claude Panes), and click **OK** when it asks to control Ghostty.
3. `./install-hooks.sh` copies the four hooks to `~/.claude/hooks/`.
4. The hook entries in `~/.claude/settings.json` (`install-hooks.sh` does not edit it):

   ```json
   "Notification": [
     { "matcher": "", "hooks": [ { "type": "command",
       "command": "/Users/johan.ruokangas/.claude/hooks/notify-pane.sh >/dev/null 2>&1 || true",
       "async": true } ] }
   ],
   "UserPromptSubmit": [
     { "hooks": [ { "type": "command",
       "command": "/Users/johan.ruokangas/.claude/hooks/clear-pane.sh >/dev/null 2>&1 || true",
       "async": true } ] }
   ],
   "PermissionRequest": [
     { "matcher": "", "hooks": [ { "type": "command",
       "command": "/Users/johan.ruokangas/.claude/hooks/permission-pane.sh >/dev/null 2>&1 || true",
       "async": true } ] }
   ],
   "PostToolUse": [
     { "matcher": "", "hooks": [ { "type": "command",
       "command": "/Users/johan.ruokangas/.claude/hooks/tool-done-pane.sh >/dev/null 2>&1 || true",
       "async": true } ] }
   ],
   "PostToolUseFailure": [
     { "matcher": "", "hooks": [ { "type": "command",
       "command": "/Users/johan.ruokangas/.claude/hooks/tool-done-pane.sh >/dev/null 2>&1 || true",
       "async": true } ] }
   ]
   ```

   `PostToolUseFailure` runs the same hook as `PostToolUse`: a tool call that fails after you
   approved it is finished too, and fires only `PostToolUseFailure`.

   A `PermissionRequest` hook that prints nothing and exits 0 makes no decision, so the prompt
   shows as usual. `>/dev/null` makes sure of that: nothing a hook prints can be read as a
   decision. Other entries for the same events (such as `longrun`) stay as they are.

## Rebuild, and keeping it working

Run `./build.sh` again. Permissions stay: notifications are kept per bundle id, and "control
Ghostty" survives a rebuild with the same certificate.

The certificate ends 2027-07-21. Renew it in Xcode (personal account), delete the old one in
Keychain Access, update `cert_name` in `build.sh` if the ID changed, and run `./build.sh`. The
app's peer check reads the app's own signing rule at run time, so it needs no change.

After a macOS, Ghostty, tmux or AeroSpace update: `./test.sh`, then B13, B14 and B16.

## Tests

`./test.sh` runs everything automated and exits 1 on a fail. It deletes `build/harness` at the
end: the harness is signed like the app, so it passes the app's peer check. `./test.sh --offline` runs only
the harness cases (parser, client, and server: a server inside the harness). The rest talk to
the installed app: they post a few short-lived test alerts (throwaway tmux servers `cpt-*`),
restart the app, and open the history window once.

| Test | What |
|---|---|
| `tests/harness` parser, client, server | protocol v1 cases (R3 bad UTF-8, NUL, lone surrogate), cleaning, key hashes (R9), v1 calls, menu columns (R11), hook messages answered while the main thread is blocked (R13), no CPU spin and a 5 s answer limit (R15), invisible characters and huge names (R18), numbers JSON can't hold (R17), a `--diagnostics` answer JSON can't write, a response to an older alert of a pane |
| `tests/live.sh` | every parser case over the socket, socket abuse (R1 SIGPIPE, R2 bursts, R4 diag), a foreign peer refused, a slow reader can't stall others (R16) |
| `tests/clear-rules.sh` | names, replace, prompt clears, v1 calls through a second copy |
| `tests/r5-visible.sh` | the app started by the client is not hidden; the history window shows |
| `tests/r6-locked-store.sh` | a locked store does not slow the main thread |
| `tests/r7-stale-focus.sh` | tmux's stale `focused` flag does not clear an alert |
| `tests/r8-system-turns.sh` | system turns never clear; typed prompts do; the self-check counts every unknown prompt source |
| `tests/r9-tool-done.sh` | the exact tool call clears; others and denies do not; a prompt that ends another alert keeps the pending permission |
| `tests/r10-quit.sh` | SIGTERM quits at once, also with a locked store; a clear takes an unknown alert off the screen |
| `tests/r12-pause-replace.sh` | during a pause, a newer alert takes the old one off the screen |
| `tests/r14-peer-handover.sh` | a socket handed to a signed child for the peer check is refused |
| `tests/r17-bad-settings.sh` | an infinite time scale or a pause from the command line can't crash or stall the app |
| `tests/r19-socket-link.sh` | a tmux socket reached through a linked folder is not used |
| `tests/r20-late-load.sh` | a store that loads late: a pane cleared meanwhile stays cleared, a held alert shows, a replaced one goes to Recent |
| `tests/r21-v1-cold-start.sh` | v1 hooks start the app with `--notify`; a `--clear` from a second copy during the load still clears it |
| `tests/recovery.sh` | kill -9 and a stale socket, second copy, hung tmux (in view rests it), corrupt store |
| `tests/static.sh` | the signing requirement (Apple anchor, team ID), hook commands, name caps, no raw store errors in the log, build.sh stops only the app |
| `tests/no-text.sh` | no message text or titles in the log or diagnostics |

Rule: every bug a test finds gets a test here that stays.

Manual tests, on a throwaway tmux server in its own Ghostty window (B1, B3, B4, B6, B7,
B10-B17) and with real hooks (B-real1 to B-real6): see the v2 plan, section 5.4.

Test-only setting: `defaults write net.latehours.claude-panes debugTimeScale -float 60` makes
minutes pass 60 times faster (snooze, pause), after a restart of the app.
`defaults delete net.latehours.claude-panes debugTimeScale` turns it off.

## Rollback to v1

Quit Claude Panes (menu > Quit), then `git checkout v1.0`, `./build.sh`, `./install-hooks.sh`, remove the `PermissionRequest`,
`PostToolUse` and `PostToolUseFailure` entries for Claude Panes from `settings.json` (and `async` on Notification if
you want), and turn off the login item. The v2 store and log stay unused.
