#!/usr/bin/env python3
"""The servers the integration test talks to, for a network namespace that has no way out.

- DNS on port 53: answers every query with the A record 1.1.1.1.
- HTTP on port 80: answers every GET with a short page.

Used by scripts/integration-test-firecracker.sh.
"""
import http.server
import socket
import struct
import threading


def serve_dns():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("0.0.0.0", 53))
    while True:
        query, addr = sock.recvfrom(512)
        if len(query) < 12:
            continue
        # The question is a list of labels that ends with a zero byte, then the type and the class.
        end = 12
        while end < len(query) and query[end] != 0:
            end += query[end] + 1
        end += 5
        if end > len(query):
            continue
        header = query[:2] + struct.pack(">HHHHH", 0x8180, 1, 1, 0, 0)
        # A pointer to the name in the question, type A, class IN, TTL 60, 4 bytes of data.
        answer = b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, 4) + bytes([1, 1, 1, 1])
        sock.sendto(header + query[12:end] + answer, addr)


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"fake internet\n"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


threading.Thread(target=serve_dns, daemon=True).start()
http.server.ThreadingHTTPServer(("0.0.0.0", 80), Handler).serve_forever()
