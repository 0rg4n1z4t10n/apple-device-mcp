#!/usr/bin/env python3
"""Runs remote_mac against a stand-in for a Mac's Screen Sharing server: Apple's macOS account
sign-in (security type 30), raw and ZRLE pictures, pointer, keys and clipboard.

    e2e_fake_screensharing.py BINARY
"""
import hashlib
import json
import os
import secrets
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mcp_client import Client  # noqa: E402

PRIME = int(
    "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD"
    "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED"
    "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF", 16)
KEY_LEN = 128
W, H = 64, 48
USER, PASSWORD = "tester", "correct horse"
events = []


def recv(s, n):
    out = b""
    while len(out) < n:
        chunk = s.recv(n - len(out))
        if not chunk:
            raise EOFError
        out += chunk
    return out


def aes_decrypt(data, key):
    return subprocess.run(["openssl", "enc", "-d", "-aes-128-ecb", "-nopad", "-K", key.hex()],
                          input=data, capture_output=True, check=True).stdout


def picture():
    top = struct.pack(">HHHHi", 0, 0, W, H // 2, 0) + bytes([0, 0, 255, 0]) * (W * (H // 2))
    tiles = bytes([1, 255, 0, 0])
    z = zlib.compressobj()
    data = z.compress(tiles) + z.flush(zlib.Z_SYNC_FLUSH)
    bottom = struct.pack(">HHHHi", 0, H // 2, W, H // 2, 16) + struct.pack(">I", len(data)) + data
    return bytes([0, 0]) + struct.pack(">H", 2) + top + bottom


def serve(conn):
    conn.sendall(b"RFB 003.889\n")
    recv(conn, 12)
    conn.sendall(bytes([4, 30, 33, 35, 36]))
    chosen = recv(conn, 1)[0]
    events.append(("security", chosen))
    b = secrets.randbelow(PRIME - 2) + 1
    conn.sendall(struct.pack(">HH", 2, KEY_LEN) + PRIME.to_bytes(KEY_LEN, "big") + pow(2, b, PRIME).to_bytes(KEY_LEN, "big"))
    cipher = recv(conn, 128)
    client_pub = int.from_bytes(recv(conn, KEY_LEN), "big")
    key = hashlib.md5(pow(client_pub, b, PRIME).to_bytes(KEY_LEN, "big")).digest()
    plain = aes_decrypt(cipher, key)
    user = plain[:64].split(b"\0")[0].decode()
    password = plain[64:].split(b"\0")[0].decode()
    events.append(("login", user, password))
    if (user, password) != (USER, PASSWORD):
        reason = b"Authentication failed"
        conn.sendall(struct.pack(">II", 1, len(reason)) + reason)
        return
    conn.sendall(struct.pack(">I", 0))
    recv(conn, 1)
    name = b"Fake Mac"
    conn.sendall(struct.pack(">HH", W, H) + bytes([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
                 + struct.pack(">I", len(name)) + name)
    while True:
        t = recv(conn, 1)[0]
        if t == 0:
            recv(conn, 19)
        elif t == 2:
            _, n = struct.unpack(">BH", recv(conn, 3))
            events.append(("encodings", list(struct.unpack(f">{n}i", recv(conn, 4 * n)))))
        elif t == 3:
            recv(conn, 9)
            conn.sendall(picture())
        elif t == 4:
            down, _, key = struct.unpack(">BHI", recv(conn, 7))
            events.append(("key", down, key))
        elif t == 5:
            mask, x, y = struct.unpack(">BHH", recv(conn, 5))
            events.append(("pointer", mask, x, y))
        elif t == 6:
            _, n = struct.unpack(">3sI", recv(conn, 7))
            events.append(("clipboard", recv(conn, n).decode("latin-1")))
        else:
            raise ValueError(f"unknown message {t}")


def listen():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.bind(("127.0.0.1", 0))
    srv.listen(8)

    def loop():
        while True:
            conn, _ = srv.accept()
            def run(c=conn):
                try:
                    serve(c)
                except (EOFError, ConnectionError):
                    pass
                finally:
                    c.close()
            threading.Thread(target=run, daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()
    return srv.getsockname()[1]


def pixel_at(jpeg, x, y):
    tmp = tempfile.mkdtemp()
    src, dst = os.path.join(tmp, "a.jpg"), os.path.join(tmp, "a.bmp")
    open(src, "wb").write(jpeg)
    subprocess.run(["sips", "-s", "format", "bmp", src, "--out", dst], capture_output=True, check=True)
    bmp = open(dst, "rb").read()
    offset, = struct.unpack_from("<I", bmp, 10)
    width, height = struct.unpack_from("<ii", bmp, 18)
    bpp, = struct.unpack_from("<H", bmp, 28)
    row = (width * bpp // 8 + 3) & ~3
    yy = height - 1 - y if height > 0 else y
    o = offset + yy * row + x * bpp // 8
    b, g, r = bmp[o], bmp[o + 1], bmp[o + 2]
    return r, g, b


binary = sys.argv[1]
port = listen()
host = f"127.0.0.1:{port}"

r = subprocess.run([binary, "mac-login", host, USER, "--password-stdin"], input=PASSWORD + "\n", capture_output=True, text=True)
print(r.stdout, r.stderr)
assert r.returncode == 0 and "Signed in to Fake Mac" in r.stdout, "mac-login saves the account and signs in"

env = dict(os.environ, APPLE_DEVICE_MCP_XCRUN=os.path.join(os.path.dirname(os.path.abspath(__file__)), "fake_xcrun.py"),
           APPLE_DEVICE_MCP_SIMULATORS="off", APPLE_DEVICE_MCP_APPLETV_HELPER="off",
           APPLE_DEVICE_MCP_DATA=tempfile.mkdtemp())
c = Client([binary], env=env)
tools = [t["name"] for t in c.rpc("tools/list")["result"]["tools"]]
c.check("remote_mac" in tools, "remote_mac is listed")

r, t, _ = c.call("remote_mac", host=host, action="status")
status = json.loads(t[0])
c.check(not r["isError"] and status["signInSaved"] and any(s.startswith("30:") for s in status["signInMethods"]),
        f"status lists the sign-in methods and the saved sign-in: {status}")

events.clear()
r, t, imgs = c.call("remote_mac", host=host, action="screenshot", max_dimension=32)
c.check(not r["isError"] and imgs and "64x48, shown at 32x24" in " ".join(t), f"screenshot comes back scaled: {t}")
c.check(("security", 30) in events and ("login", USER, PASSWORD) in events, "it signs in with the macOS account, not a VNC password")
c.check(any(e[0] == "encodings" and 16 in e[1] and 0 in e[1] for e in events), "it asks for ZRLE and raw pictures")
if imgs:
    import base64
    jpeg = base64.b64decode(imgs[0]["data"])
    top, bottom = pixel_at(jpeg, 16, 4), pixel_at(jpeg, 16, 20)
    c.check(top[0] > 200 and top[2] < 60, f"the raw half is red ({top})")
    c.check(bottom[2] > 200 and bottom[0] < 60, f"the ZRLE half is blue ({bottom})")

events.clear()
r, t, _ = c.call("remote_mac", host=host, action="click", x=16, y=12)
c.check(not r["isError"] and ("pointer", 1, 32, 24) in events and ("pointer", 0, 32, 24) in events,
        f"a click lands at the screen pixel under the screenshot pixel: {events}")

events.clear()
r, t, _ = c.call("remote_mac", host=host, action="right_click", x=2, y=2)
c.check(not r["isError"] and ("pointer", 4, 4, 4) in events, "right_click uses the right button")

events.clear()
r, t, _ = c.call("remote_mac", host=host, action="key", key="c", modifiers=["command"])
keys = [e[1:] for e in events if e[0] == "key"]
c.check(keys == [(1, 0xFFEB), (1, ord("c")), (0, ord("c")), (0, 0xFFEB)], f"command-c presses and releases in order: {keys}")

events.clear()
r, t, _ = c.call("remote_mac", host=host, action="type", text="Hi\n")
keys = [e[1:] for e in events if e[0] == "key"]
c.check(keys == [(1, ord("H")), (0, ord("H")), (1, ord("i")), (0, ord("i")), (1, 0xFF0D), (0, 0xFF0D)], f"type sends each character: {keys}")

events.clear()
r, t, _ = c.call("remote_mac", host=host, action="scroll", direction="down", amount=3)
c.check(sum(1 for e in events if e[0] == "pointer" and e[1] == 16) == 3, "scroll sends wheel steps")

events.clear()
r, t, _ = c.call("remote_mac", host=host, action="clipboard", text="hello")
c.check(("clipboard", "hello") in events, "clipboard sets the remote clipboard")

events.clear()
r, t, _ = c.call("remote_mac", host=host, action="drag", x=0, y=0, to_x=10, to_y=10)
ptr = [e for e in events if e[0] == "pointer"]
c.check(not r["isError"] and ptr[1][1] == 1 and ptr[-1] == ("pointer", 0, 20, 20), "drag holds the button and lets go at the end")

r = subprocess.run([binary, "mac-login", host, USER, "--password-stdin"], input="wrong\n", capture_output=True, text=True)
c.check(r.returncode != 0 and "refused the sign-in" in r.stderr, f"a wrong password is refused: {r.stderr.strip()}")

r, t, _ = c.call("remote_mac", host="127.0.0.1:1", action="screenshot")
c.check(r["isError"], f"an unknown Mac fails with a reason: {' '.join(t)[:200]}")
c.finish()
