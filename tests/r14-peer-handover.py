# R14 (audit finding 1): an unsigned process connects, hands its socket to a signed child (the
# app's own hook client) for the peer check at accept, then writes its own frame. The app must
# refuse it: it checks the peer again once the frame is in.
#   python3 -I r14-peer-handover.py <app socket> <app binary> <harness>
import os, signal, socket, subprocess, sys, time

sock_path, binary, harness = sys.argv[1], sys.argv[2], sys.argv[3]
# 16 signed, silent connections fill the app's slots, so our connection waits in the queue.
holder = subprocess.Popen([harness, "hold", sock_path, "16", "1.5"])
time.sleep(0.3)
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sock_path)
# The signed child reads from our socket: at accept, it is the socket's last user.
env = {k: v for k, v in os.environ.items() if k not in ("TMUX", "TMUX_PANE")}
child = subprocess.Popen([binary, "hook", "notify"], stdin=s.fileno(), stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, env=env)
time.sleep(0.3)
os.kill(child.pid, signal.SIGSTOP)  # keep it from reading the answer
holder.wait()  # the app timed the slots out at 1 s, accepted us and checked the peer: the child
try:
    s.sendall(b'{"v":1,"op":"diag"}\n')
except BrokenPipeError:
    print("closed before the frame (timing)")
    sys.exit(0)
s.settimeout(8)
try:
    answer = s.recv(200).decode(errors="replace")
except socket.timeout:
    answer = "no answer"
os.kill(child.pid, signal.SIGKILL)
child.wait()
if answer.startswith('{"ok":false,"error":"'):
    print(answer.split('"error":"')[1].split('"')[0])
elif answer and answer != "no answer":
    print("answered")  # the app acted on it (part of the answer may have gone to the child)
else:
    print(answer or "closed")
