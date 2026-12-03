"""Loopback TCP listener that records every connection attempt.

Usage: python3 netlog.py <logfile> <portfile>
Binds 127.0.0.1 on a free port, writes the port to <portfile>, and appends one
line per accepted connection (peer + first bytes received) to <logfile>.
Every connection is answered with an HTTP 403 and closed, so a client using
this as its proxy fails fast instead of reaching the network.
"""
import socket
import sys
import threading
import time

log_path, port_path = sys.argv[1], sys.argv[2]
lock = threading.Lock()


def handle(conn, peer):
    try:
        conn.settimeout(2)
        try:
            data = conn.recv(512)
        except OSError:
            data = b""
        first = data.split(b"\r\n", 1)[0]
        with lock, open(log_path, "a") as log:
            log.write("%s %s:%d %r\n" % (time.strftime("%H:%M:%S"), peer[0], peer[1], first))
        conn.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    except OSError:
        pass
    finally:
        conn.close()


srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(64)
with open(port_path, "w") as f:
    f.write("%d\n" % srv.getsockname()[1])
while True:
    c, p = srv.accept()
    threading.Thread(target=handle, args=(c, p), daemon=True).start()
