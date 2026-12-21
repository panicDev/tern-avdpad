#!/usr/bin/env python3
"""End-to-end gate for the screen bridge: a real emulator, real frames.

Starts <bridge> serve, attaches one running AVD using the gRPC port and token the
emulator wrote to its discovery ini, opens the /<token>/ws/<id> socket and requires
at least one JPEG frame of a non-zero size.

The discovery ini only exists when the emulator was started with both -grpc and
-grpc-use-token, so a failure here with "no running AVD" usually means the launch
argv lost -grpc 0.

Usage: scripts/live-check.py [--bridge PATH] [--avd NAME] [--frames N] [--timeout S]
"""

import argparse
import base64
import glob
import json
import os
import socket
import struct
import subprocess
import sys
import tempfile
import time


def discovery_dirs():
    xdg = os.environ.get("XDG_RUNTIME_DIR")
    dirs = [os.path.join(xdg, "avd", "running")] if xdg else []
    dirs.append("/tmp/android-%s/avd/running" % (os.environ.get("USER") or "user"))
    return dirs


def running_devices():
    found = {}
    for d in discovery_dirs():
        for path in glob.glob(os.path.join(d, "pid_*.ini")):
            ini = {}
            with open(path, encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    if "=" in line:
                        k, v = line.split("=", 1)
                        ini[k.strip()] = v.strip()
            name = ini.get("avd.name") or ini.get("avd.id")
            console = ini.get("port.serial")
            port = ini.get("grpc.port")
            if not (name and console and port):
                continue
            found[name] = {
                "serial": "emulator-" + console,
                "grpc_port": int(port),
                "grpc_token": ini.get("grpc.token"),
                "pid": int(os.path.basename(path)[4:-4]),
            }
    return found


def ws_connect(host, port, path, timeout):
    sock = socket.create_connection((host, port), timeout=timeout)
    key = base64.b64encode(os.urandom(16)).decode()
    sock.sendall((
        "GET %s HTTP/1.1\r\nHost: %s:%d\r\nUpgrade: websocket\r\n"
        "Connection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n"
        % (path, host, port, key)
    ).encode())
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = sock.recv(4096)
        if not chunk:
            raise SystemExit("websocket handshake closed early")
        head += chunk
    status = head.split(b"\r\n", 1)[0]
    if b" 101 " not in status:
        raise SystemExit("websocket rejected: %s" % status.decode(errors="replace"))
    return sock, head.split(b"\r\n\r\n", 1)[1]


def read_frame(sock, buf):
    def need(n):
        nonlocal buf
        while len(buf) < n:
            chunk = sock.recv(65536)
            if not chunk:
                raise SystemExit("socket closed while reading a frame")
            buf += chunk

    need(2)
    opcode = buf[0] & 0x0F
    length = buf[1] & 0x7F
    offset = 2
    if length == 126:
        need(4)
        length = struct.unpack(">H", buf[2:4])[0]
        offset = 4
    elif length == 127:
        need(10)
        length = struct.unpack(">Q", buf[2:10])[0]
        offset = 10
    need(offset + length)
    payload = buf[offset:offset + length]
    buf = buf[offset + length:]
    return opcode, payload, buf


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bridge", default=os.path.join(
        os.environ.get("CARGO_TARGET_DIR", "/tmp/tern-avdpad-cargo-target"), "release", "tern-avdpad-bridge"))
    ap.add_argument("--avd")
    ap.add_argument("--frames", type=int, default=1)
    ap.add_argument("--timeout", type=float, default=40.0)
    args = ap.parse_args()

    if not os.access(args.bridge, os.X_OK):
        raise SystemExit("bridge not executable: %s (build it with scripts/build.sh)" % args.bridge)

    devices = running_devices()
    if args.avd:
        devices = {k: v for k, v in devices.items() if k == args.avd}
    if not devices:
        raise SystemExit(
            "no running AVD with a gRPC endpoint: start one with -grpc 0 -grpc-use-token")
    name, dev = sorted(devices.items())[0]
    adb = os.path.join(os.environ.get("ANDROID_HOME", ""), "platform-tools", "adb")

    with tempfile.TemporaryDirectory() as tmp:
        log = open(os.path.join(tmp, "bridge.log"), "w+")
        proc = subprocess.Popen(
            [args.bridge, "serve", "--port", "0", "--token", "livecheck", "--adb", adb],
            stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT, text=True)
        try:
            port = None
            deadline = time.time() + 20
            while time.time() < deadline:
                log.seek(0)
                for line in log.read().splitlines():
                    if '"ev":"ready"' in line:
                        port = json.loads(line)["port"]
                if port:
                    break
                time.sleep(0.2)
            if not port:
                raise SystemExit("bridge never reported ready")

            proc.stdin.write(json.dumps({
                "op": "attach", "id": "live", "name": name,
                "serial": dev["serial"], "grpc_port": dev["grpc_port"],
                "grpc_token": dev["grpc_token"],
            }) + "\n")
            proc.stdin.flush()

            sock, buf = ws_connect("127.0.0.1", port, "/livecheck/ws/live", 20)
            sock.settimeout(args.timeout)
            got = []
            while len(got) < args.frames:
                opcode, payload, buf = read_frame(sock, buf)
                if opcode == 0x8:
                    raise SystemExit("bridge closed the socket before a frame arrived")
                if opcode not in (0x1, 0x2) or len(payload) < 1024:
                    continue
                if payload[:2] != b"\xff\xd8":
                    raise SystemExit("frame is not a JPEG: %s" % payload[:4].hex())
                got.append(len(payload))
            sock.close()
        finally:
            proc.kill()
            log.seek(0)
            tail = log.read().strip().splitlines()[-4:]

    print("avd        %s (%s)" % (name, dev["serial"]))
    print("grpc       port %d, token %s…" % (dev["grpc_port"], (dev["grpc_token"] or "")[:8]))
    print("frames     %d, bytes %s" % (len(got), got))
    print("bridge     " + "\n           ".join(tail))


if __name__ == "__main__":
    main()
