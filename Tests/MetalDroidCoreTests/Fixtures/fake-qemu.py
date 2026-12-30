#!/usr/bin/python3
"""Test double for qemu-system-aarch64. It runs no guest. It speaks the QMP and RFB
protocols so the process, control and display code can be tested without QEMU."""
import json, os, socket, struct, sys, threading, time

a = sys.argv[1:]
if a == ["--version"]: print("fake-qemu (test double, not QEMU)"); sys.exit()
if a[:1] == ["-device"] and a[1] == "help": print('name "virtio-multitouch-pci", bus PCI'); sys.exit()
if a[:1] == ["-device"] or a[:1] == ["-display"]: print("none"); sys.exit()

opt = lambda f: a[a.index(f) + 1]
W, H = 360, 640
events = os.environ.get("FAKE_QEMU_EVENTS")

def listen(path):
    s = socket.socket(socket.AF_UNIX); s.bind(path); s.listen(1); return s
qmp, vnc = listen(opt("-qmp").split(":")[1].split(",")[0]), listen(opt("-vnc").split(":")[1])
print("fake serial line", flush=True)
print("fake stderr line", file=sys.stderr, flush=True)

def frame(t):
    """Vertical gradient with a bar that moves, so motion and orientation are visible."""
    bar = (t * 8) % H
    return b"".join((bytes((255, 255, 255, 0)) if bar <= y < bar + 24 else bytes((y * 255 // H, 0, 255 - y * 255 // H, 0))) * W for y in range(H))

def exact(c, n):
    b = b""
    while len(b) < n:
        d = c.recv(n - len(b))
        if not d: raise EOFError
        b += d
    return b

def display():
    c, _ = vnc.accept()
    c.sendall(b"RFB 003.008\n"); exact(c, 12); c.sendall(b"\x01\x01"); exact(c, 1); c.sendall(bytes(4)); exact(c, 1)
    c.sendall(struct.pack(">HH", W, H) + bytes(16) + struct.pack(">I", 4) + b"fake")
    t = 0
    try:
        while True:
            m = exact(c, 1)[0]
            if m == 0: exact(c, 19)
            elif m == 2: exact(c, struct.unpack(">xH", exact(c, 3))[0] * 4)
            elif m == 3:
                exact(c, 9)
                c.sendall(b"\0\0" + struct.pack(">H", 1) + struct.pack(">HHHHi", 0, 0, W, H, 0) + frame(t))
                t += 1; time.sleep(1 / 30)
    except (EOFError, OSError): pass
threading.Thread(target=display, daemon=True).start()

c, _ = qmp.accept()
f = c.makefile("rw")
f.write('{"QMP": {}}\n'); f.flush()
for line in f:
    m = json.loads(line)
    if events: open(events, "a").write(line)
    if m["execute"] == "quit": break
    if "id" in m: f.write(json.dumps({"return": {}, "id": m["id"]}) + "\n"); f.flush()
