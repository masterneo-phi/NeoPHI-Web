#!/usr/bin/env python3
"""phi_ws_bridge.py — WebSocket (wss) -> TCP bridge for phi_dm.

Python 3 standard library only. No pip packages required, so it runs
on old systems (e.g. old FreeBSD) as long as Python 3 is available.

Usage:
  phi_ws_bridge.py [--listen PORT] [--target HOST:PORT]
                   [--cert FILE --key FILE]

Defaults: listen 443 (TLS when --cert/--key are given), target
127.0.0.1:20017 (phi_dm). Without --cert it serves plain ws://,
which is for local testing only.
"""

import argparse
import base64
import hashlib
import socket
import ssl
import struct
import sys
import threading

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def log(msg):
    sys.stderr.write("phi_ws_bridge: %s\n" % msg)
    sys.stderr.flush()


def read_http_request(conn):
    """Read the HTTP upgrade request. Returns (headers_dict, leftover)."""
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = conn.recv(4096)
        if not chunk:
            return None, b""
        data += chunk
        if len(data) > 65536:
            return None, b""
    head, leftover = data.split(b"\r\n\r\n", 1)
    headers = {}
    for line in head.decode("latin-1").split("\r\n")[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()
    return headers, leftover


class WebSocket:
    def __init__(self, conn, initial=b""):
        self.conn = conn
        self.buf = initial
        self.send_lock = threading.Lock()

    def read_exact(self, n):
        while len(self.buf) < n:
            chunk = self.conn.recv(65536)
            if not chunk:
                raise ConnectionError("websocket closed")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def read_message(self):
        """Return one message payload, or None on close."""
        payload = b""
        while True:
            hdr = self.read_exact(2)
            fin = hdr[0] & 0x80
            opcode = hdr[0] & 0x0F
            masked = hdr[1] & 0x80
            length = hdr[1] & 0x7F
            if length == 126:
                length = struct.unpack(">H", self.read_exact(2))[0]
            elif length == 127:
                length = struct.unpack(">Q", self.read_exact(8))[0]
            mask = self.read_exact(4) if masked else None
            data = self.read_exact(length) if length else b""
            if mask:
                data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
            if opcode == 0x8:  # close
                return None
            if opcode == 0x9:  # ping -> pong
                self.send_frame(0xA, data)
                continue
            if opcode == 0xA:  # pong
                continue
            payload += data
            if fin:
                return payload

    def send_frame(self, opcode, data):
        hdr = bytearray([0x80 | opcode])
        n = len(data)
        if n < 126:
            hdr.append(n)
        elif n < 65536:
            hdr.append(126)
            hdr += struct.pack(">H", n)
        else:
            hdr.append(127)
            hdr += struct.pack(">Q", n)
        with self.send_lock:
            self.conn.sendall(bytes(hdr) + data)


def handle_client(raw_conn, addr, target):
    try:
        headers, leftover = read_http_request(raw_conn)
        if headers is None or "sec-websocket-key" not in headers:
            raw_conn.close()
            return
        accept = base64.b64encode(
            hashlib.sha1((headers["sec-websocket-key"] + GUID).encode()).digest()
        ).decode()
        raw_conn.sendall(
            (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                "Sec-WebSocket-Accept: %s\r\n\r\n" % accept
            ).encode()
        )
        ws = WebSocket(raw_conn, leftover)
        tcp = socket.create_connection(target)
        log("connected %s -> %s:%d" % (addr, target[0], target[1]))

        def ws_to_tcp():
            try:
                while True:
                    msg = ws.read_message()
                    if msg is None:
                        break
                    if msg:
                        tcp.sendall(msg)
            except (ConnectionError, OSError):
                pass
            finally:
                try:
                    tcp.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

        def tcp_to_ws():
            try:
                while True:
                    data = tcp.recv(65536)
                    if not data:
                        break
                    ws.send_frame(0x2, data)
            except (ConnectionError, OSError):
                pass
            finally:
                try:
                    raw_conn.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

        t = threading.Thread(target=tcp_to_ws, daemon=True)
        t.start()
        ws_to_tcp()
    except (ConnectionError, OSError) as e:
        log("session error %s: %s" % (addr, e))
    finally:
        try:
            raw_conn.close()
        except OSError:
            pass
        log("closed %s" % (addr,))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--listen", type=int, default=443)
    ap.add_argument("--target", default="127.0.0.1:20017")
    ap.add_argument("--cert", default="")
    ap.add_argument("--key", default="")
    args = ap.parse_args()

    host, port = args.target.rsplit(":", 1)
    target = (host, int(port))

    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("0.0.0.0", args.listen))
    server.listen(16)

    ctx = None
    if args.cert:
        # PROTOCOL_TLS_SERVER は Python 3.5.2+。古い環境向けに
        # フォールバックを用意する。
        proto = getattr(ssl, "PROTOCOL_TLS_SERVER", ssl.PROTOCOL_TLS)
        ctx = ssl.SSLContext(proto)
        ctx.load_cert_chain(args.cert, args.key or args.cert)
    log("listening on %d (%s) -> %s:%d" % (
        args.listen, "wss" if ctx else "ws", target[0], target[1]))

    while True:
        conn, addr = server.accept()
        if ctx:
            try:
                conn = ctx.wrap_socket(conn, server_side=True)
            except ssl.SSLError as e:
                log("tls error %s: %s" % (addr, e))
                conn.close()
                continue
        threading.Thread(target=handle_client, args=(conn, addr, target),
                         daemon=True).start()


if __name__ == "__main__":
    main()
