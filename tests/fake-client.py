# A fake tmux client on a pty, attached to a throwaway server (no Ghostty window).
# It sends focus-out (ESC [O), then another process moves it with switch-client.
# tmux still marks it focused after attach and switch-client. Usage:
#   python3 -I fake-client.py <server name> <session> <target pane> <seconds>
import os, pty, select, subprocess, sys, time

name, session, target, seconds = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])
T = ["/opt/homebrew/bin/tmux", "-L", name]
pid, fd = pty.fork()
if pid == 0:
    os.environ.pop("TMUX", None)
    os.environ.pop("TMUX_PANE", None)
    os.environ["TERM"] = "xterm-256color"
    os.execv(T[0], T + ["attach", "-t", session])


def drain(t):
    end = time.time() + t
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try:
                os.read(fd, 65536)
            except OSError:
                return


def clients():
    return subprocess.run(T + ["list-clients", "-F", "#{client_pid} #{client_tty} #{client_flags} #{pane_id}"],
                          capture_output=True, text=True).stdout.strip()


drain(1.5)
tty = [l.split()[1] for l in clients().splitlines() if l.split()[0] == str(pid)][0]
os.write(fd, b"\x1b[O")
drain(0.5)
subprocess.run(T + ["switch-client", "-c", tty, "-t", target])
drain(0.5)
print("after switch-client:", clients(), flush=True)
drain(seconds)
os.kill(pid, 9)
