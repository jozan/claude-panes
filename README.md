# Claude Panes

A small macOS app that shows Claude Code notifications for tmux panes.
A click jumps to the pane: tmux switches to it, and its Ghostty window comes to the front.

- Title: the Claude name (the pane title without its leading glyph). The tmux session name if
  there is none.
- Subtitle: the pane, as `session:window.pane`.
- Body: Claude's message.
- One alert per pane: a new one replaces the old one. One stack per tmux session.
- No sound.
- The next prompt in that pane clears the alert.

The app is `~/Applications/Claude Panes.app`, bundle id `net.latehours.claude-panes`.
It must live in `~/Applications`: macOS refuses notifications from an app in `/private/tmp`.

## How it works

The app has three modes:

| Mode | Started by | What it does |
|---|---|---|
| `--notify --socket <S> --pane <P> --message <M>` | the `Notification` hook | asks tmux for the names, posts the alert, quits |
| `--clear --socket <S> --pane <P>` | the `UserPromptSubmit` hook | removes the pane's alert, quits |
| no arguments | macOS, for a click | moves the tmux client to the pane, focuses Ghostty, quits |

On a click it picks the tmux client used most recently, runs `switch-client` to the pane (or
to the session if the pane is gone), and asks Ghostty (AppleScript) to focus the terminal
with that client's tty. If that fails, it brings Ghostty to the front.

The log is `~/Library/Logs/claude-panes.log`. It holds ids, names and exit codes, never the
message text. Past 1 MB it moves to `claude-panes.log.1` and starts again.

## Needs

- macOS 14 or later, Apple silicon.
- tmux at `/opt/homebrew/bin/tmux`.
- Ghostty 1.4 or later (its AppleScript has the terminal `tty`).
- `jq` (used by the Notification hook).
- The signing identity `Apple Development: johan@latehours.net` in the keychain.

## Install

1. Build, sign and install the app:

   ```sh
   ./build.sh
   ```

   The icon must be in the very first build. Notification Center keeps the icon it saw
   first.

2. Send one test notification. Run this in a tmux pane, in the repo folder:

   ```sh
   echo '{"message":"Test from Claude Panes"}' | ./hooks/notify-pane.sh
   ```

   macOS asks whether Claude Panes may send notifications. Click **Allow**.

3. System Settings > Notifications > Claude Panes: set the style to **Persistent**.
   Wait a few seconds before the next test; the change takes a moment.

4. Send the test again from another pane (also in the repo folder), go back to this pane,
   and click the alert.
   macOS asks whether Claude Panes may control Ghostty. Click **OK**.

5. Install the hooks:

   ```sh
   ./install-hooks.sh
   ```

   This copies `hooks/notify-pane.sh` and `hooks/clear-pane.sh` to `~/.claude/hooks/`. The
   first time, it keeps the old `notify-pane.sh` as `notify-pane.sh.bak`.

6. Add this entry to `"hooks"` in `~/.claude/settings.json` (`install-hooks.sh` does not
   edit it):

   ```json
   "UserPromptSubmit": [
     {
       "hooks": [
         {
           "type": "command",
           "command": "/Users/johan.ruokangas/.claude/hooks/clear-pane.sh 2>/dev/null || true",
           "async": true
         }
       ]
     }
   ]
   ```

   The `Notification` entry stays as it is. It already runs
   `~/.claude/hooks/notify-pane.sh` for all notification types (empty `matcher`).

## Rebuild

Run `./build.sh` again. Permissions stay: notifications are kept per bundle id, and
"control Ghostty" survives a rebuild with the same certificate.

The certificate ends 2027-07-21. Renew it in Xcode (personal account) before that, and run
`./build.sh` again. Before that build, delete the old certificate in Keychain Access, and if
the ID in parentheses changed, update `cert_name` in `build.sh`. A new certificate may ask
"control Ghostty" once more.

After a macOS update, run tests B1 and B2 once.

## Tests

Run them on a throwaway tmux server (`tmux -L <name> -f /dev/null`), attached in its own
Ghostty window. Kill the server after.

- B1: `--notify` from a pane shows the title (Claude name, or session name), the subtitle
  `<session>:<w>.<p>`, the body and the icon, with no sound. It stays on screen.
- B2: click with another app in front, after the app has quit: the client moves to the
  pane, and the right Ghostty window comes to the front.
- B3: a second `--notify` for the same pane replaces the first.
- B4: two sessions give two stacks.
- B5: `--clear` removes the alert from the screen.
- B6: click for a closed pane: the client moves to the session. With no client attached,
  Ghostty still comes to the front.
- B7: rebuild and click again: no new Allow, no new "control Ghostty" prompt.
- B8: real hooks: a real Claude in a pane hits a permission prompt (alert comes), you type
  a prompt (alert goes), and a click jumps to it.
- B9: no message text in `~/Library/Logs/claude-panes.log`.
