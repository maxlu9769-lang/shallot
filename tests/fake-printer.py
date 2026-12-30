#!/usr/bin/env python3
"""A stand-in for a P1S on the local network, to test connecting without a printer.

  tests/fake-printer.py [port]        address 127.0.0.1, any serial number, access code 12345678

CODE sets another access code, MODEL another printer ("N1" is an A1 mini), REMAIN the
percentage left on the first spool of 1000 g.

Speaks just enough of the LAN protocol (MQTT 3.1.1 over TLS): login, status, model and
pings. It prints one line per event. Start a print and it only says so.
"""
import json, os, socket, ssl, subprocess, sys, tempfile, threading, time

CODE = os.environ.get("CODE", "12345678")
STATUS = {"print": {"command": "push_status", "gcode_state": "IDLE", "nozzle_temper": 25.0, "nozzle_target_temper": 0.0, "bed_temper": 24.0,
                    "bed_target_temper": 0.0, "nozzle_diameter": "0.4", "spd_lvl": 2, "cooling_fan_speed": "0",
                    "lights_report": [{"node": "chamber_light", "mode": "on"}],
                    "ams": {"ams": [{"id": "0", "tray": [{"id": "0", "tray_type": "PLA", "tray_color": "FFFFFFFF", "tray_weight": "1000", "remain": int(os.environ.get("REMAIN", "80"))},
                                                          {"id": "1", "tray_type": "PETG", "tray_color": "2850E0FF", "remain": 40}, {"id": "2"}, {"id": "3"}]}]}}}
VERSION = {"info": {"command": "get_version", "module": [{"name": "ota", "project_name": os.environ.get("MODEL", "C12")}]}}


def log(*text): print(time.strftime("%T"), *text, flush=True)


def packet(kind, body):
    head, n = bytes([kind]), len(body)
    while True:
        n, digit = divmod(n, 128)
        head += bytes([digit | (128 if n else 0)])
        if not n: return head + body


def serve(conn, peer):
    f, topic = conn.makefile("rb"), b""
    def send(message): conn.sendall(packet(0x30, len(topic).to_bytes(2, "big") + topic + json.dumps(message).encode()))
    try:
        while True:
            first = f.read(1)
            if not first: break
            n, shift = 0, 0
            while True:
                b = f.read(1)[0]; n |= (b & 127) << shift; shift += 7
                if b < 128: break
            body, kind = f.read(n), first[0] & 0xF0
            if kind == 0x10:
                fields, i = [], 10
                while i < len(body): m = int.from_bytes(body[i:i + 2], "big"); fields.append(body[i + 2:i + 2 + m].decode()); i += 2 + m
                ok = fields[-1] == CODE
                log("login", fields[0], "accepted" if ok else "refused")
                conn.sendall(packet(0x20, bytes([0, 0 if ok else 5])))
                if not ok: break
            elif kind == 0x80:
                m = int.from_bytes(body[2:4], "big"); topic = body[4:4 + m]
                conn.sendall(packet(0x90, body[:2] + b"\0"))
            elif kind == 0xC0: conn.sendall(packet(0xD0, b""))
            elif kind == 0x30:
                m = int.from_bytes(body[:2], "big"); message = json.loads(body[2 + m:])
                if "pushing" in message: send(STATUS)
                elif message.get("info", {}).get("command") == "get_version": send(VERSION)
                else: log("command", json.dumps(message, ensure_ascii=False)[:300])
    except (OSError, IndexError): pass
    log("gone")
    conn.close()


folder = tempfile.mkdtemp()
subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=fake-printer",
                "-keyout", f"{folder}/key", "-out", f"{folder}/cert"], check=True, stderr=subprocess.DEVNULL)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(f"{folder}/cert", f"{folder}/key")
listener = socket.create_server(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 8883))
log("ready")
while True:
    raw, peer = listener.accept()
    try: conn = context.wrap_socket(raw, server_side=True)
    except (ssl.SSLError, OSError) as error: log("no TLS:", error); continue
    threading.Thread(target=serve, args=(conn, peer), daemon=True).start()
