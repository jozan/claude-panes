# A tmux server that accepts and never answers. Usage: python3 -I fake-tmux.py <socket> <seconds>
import socket, sys, time, os
p = sys.argv[1]
try: os.unlink(p)
except FileNotFoundError: pass
s = socket.socket(socket.AF_UNIX); s.bind(p); s.listen(64)
held = []
end = time.time() + float(sys.argv[2])
s.settimeout(0.5)
while time.time() < end:
    try: c, _ = s.accept(); held.append(c)   # accept and never answer
    except socket.timeout: pass
os.unlink(p)
