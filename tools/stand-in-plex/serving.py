"""HTTP on 127.0.0.1: one Door per role, connections that stay open, and the faults that act on the wire."""
import json
import os
import random
import select
import socket
import ssl
import struct
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qsl, unquote, urlsplit

from link import Way

LOOPBACK = "127.0.0.1"


class Request:
    def __init__(self, role, method, target, headers):
        split = urlsplit(target)
        self.role, self.method, self.raw_path = role, method, split.path
        self.path = unquote(split.path)
        self.parts = [unquote(p) for p in split.path.split("/")[1:]]
        self.raw_query = split.query
        self.query = dict(parse_qsl(split.query, keep_blank_values=True))
        self.headers = dict(headers)
        self._lower = {k.lower(): v for k, v in self.headers.items()}
        self.faults = {}
        self.kind = "other"

    def header(self, name):
        return self._lower.get(name.lower())

    def value(self, name):
        """A header, or the same name in the query (api.md 1.1)."""
        return self.header(name) or self.query.get(name)


class Reply:
    def __init__(self, status=200, body=b"", kind="application/json", headers=None):
        self.status, self.body = status, body
        self.headers = {"Content-Type": kind} if kind else {}
        self.headers.update(headers or {})
        self.file = None      # (path, start, length) in place of body
        self.declared = None  # Content-Length, when it is not the body's
        self.cut = None       # stop after this many body bytes ...
        self.then = "close"   # ... and close, reset or stay silent

    @staticmethod
    def json(value, status=200, headers=None):
        return Reply(status, json.dumps(value).encode(), headers=headers)

    def length(self):
        return self.file[2] if self.file else len(self.body)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True
    timeout = float(os.environ.get("V206_IDLE", 120))  # an idle connection kept open

    def log_message(self, *arguments):
        pass

    def do_GET(self):
        self.serve()

    do_POST = do_PUT = do_DELETE = do_HEAD = do_GET

    def serve(self):
        length = self.headers.get("Content-Length", "0")
        if length.isdigit() and int(length):
            self.rfile.read(min(int(length), 1 << 20))
        request = Request(self.server.door.role, self.command, self.path, self.headers.items())
        app = self.server.door.app
        if request.path.startswith("/stand-in/") and request.path != "/stand-in/trap":
            self.send(app.control(request, self.server.door, self.connection), None)  # neither counted nor faulted
            return
        record = app.arrive(request)
        record.update(sent=0, began=time.monotonic(), client=self.client_address[1])
        self.record = record
        try:
            if app.link.rtt or not app.link.open():
                if not hasattr(self, "way"):
                    self.way = Way(app.link)
                    self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
                self.wait(self.way.before_answer())
                while not app.link.open():
                    if not self.wait(0.05):
                        raise BrokenPipeError
            self.answer(app, request, lambda: app.counts.end(record))
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError, socket.timeout):
            app.counts.add("canceled")
            self.close_connection = True
        finally:
            record["ended"] = time.monotonic()
            app.counts.end(record)

    def answer(self, app, request, done):
        faults = request.faults
        slow = faults.get("slow", {})
        delay = float(slow.get("delay", 0)) + random.uniform(0, float(slow.get("jitter", 0)))
        if delay and not self.wait(delay / 1000):
            app.counts.add("canceled")
            return
        for name in ("close", "reset", "silent"):
            if name in faults and "bytes" not in faults[name]:
                self.fail(name, faults[name])
                return
        reply = app.route(request)
        for name in ("close", "reset", "silent"):
            if name in faults:
                reply.cut, reply.then = int(float(faults[name]["bytes"])), name
        self.send(reply, app.counts, float(slow.get("bits", 0)), faults.get("silent", {}), done)

    def wait(self, seconds):
        """False when the client gave up meanwhile."""
        end = time.monotonic() + seconds
        while True:
            left = end - time.monotonic()
            if left <= 0:
                return True
            if select.select([self.connection], [], [], min(left, 0.2))[0]:
                return False  # readable while we owe an answer: the client closed

    def fail(self, how, params):
        self.close_connection = True
        if how == "silent":
            self.wait(float(params.get("seconds", 60)))
        elif how == "reset":
            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            os.close(self.connection.detach())

    def send(self, reply, counts, bits=0, silent=None, done=lambda: None):
        """`done` is called before the last bytes leave: the client's next request must not find this one still counted."""
        declared = reply.length() if reply.declared is None else reply.declared
        self.send_response(reply.status)
        for name, value in reply.headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(declared))
        if declared != reply.length() or reply.cut is not None:
            self.close_connection = True
        if self.close_connection:
            self.send_header("Connection", "close")
        limit = reply.length() if reply.cut is None else min(reply.cut, reply.length())
        if self.command == "HEAD" or limit == 0 and reply.cut is None:
            done()
        self.end_headers()
        if self.command == "HEAD":
            return
        sent = 0
        way = getattr(self, "way", None)
        for piece in self.pieces(reply, limit, 16384 if bits or way else 1 << 18):
            # Before a piece, never after the last one: then the client owes nothing, and its next request on this connection
            # would look like "gone".
            if bits and not self.wait(len(piece) * 8 / bits):
                raise BrokenPipeError
            if way:
                arrives = way.until(len(piece))
                while not way.link.open():  # a hole: what is under way waits
                    if not self.wait(0.05):
                        raise BrokenPipeError
                left = arrives - time.monotonic()
                if left > 0 and not self.wait(left):
                    raise BrokenPipeError
            sent += len(piece)
            if counts:
                self.record["sent"] += len(piece)
            if counts:
                counts.add("bytes", len(piece))
            if sent >= limit and reply.cut is None:
                done()
            self.wfile.write(piece)
        if reply.cut is not None:
            self.fail(reply.then, silent or {})

    def pieces(self, reply, limit, size):
        if reply.file is None:
            for at in range(0, limit, size):
                yield reply.body[at:min(at + size, limit)]
            return
        path, start, _ = reply.file
        with open(path, "rb") as f:
            f.seek(start)
            while limit > 0:
                piece = f.read(min(size, limit))
                if not piece:
                    return
                limit -= len(piece)
                yield piece


class Server(ThreadingHTTPServer):
    daemon_threads = True
    block_on_close = False
    request_queue_size = 128

    def __init__(self, door, port):
        super().__init__((LOOPBACK, port), Handler, bind_and_activate=False)
        self.door = door
        self.open = set()
        self.lock = threading.Lock()
        self.server_bind()  # bound, not listening: on macOS a connection gets no answer until listen()

    def verify_request(self, request, address):
        return address[0] == LOOPBACK

    def finish_request(self, request, address):
        if self.door.tls:
            request.settimeout(30)
            request = self.door.tls.wrap_socket(request, server_side=True)  # here, so that no handshake holds up another
        with self.lock:
            self.open.add(request)
        try:
            super().finish_request(request, address)
        finally:
            with self.lock:
                self.open.discard(request)
            if self.door.tls:
                request.close()

    def handle_error(self, request, address):
        error = sys.exc_info()[1]
        if not isinstance(error, (OSError, ssl.SSLError, ValueError)):
            sys.stderr.write("stand-in: %r\n" % error)

    def drop(self, keep=None):
        with self.lock:
            connections = [c for c in self.open if c is not keep]
        for c in connections:
            try:
                socket.socket.shutdown(c, socket.SHUT_RDWR)
            except OSError:
                pass


class Door:
    """A listener that can go away and come back, on the same port or another."""

    def __init__(self, app, role, tls=None):
        self.app, self.role, self.tls = app, role, tls
        self.server = Server(self, 0)
        self.port = self.server.server_address[1]
        self.listening = False
        self.timer = None  # of a move that is under way
        self.lock = threading.RLock()

    def url(self):
        return "%s://%s:%d" % ("https" if self.tls else "http", LOOPBACK, self.port)

    def settle(self):
        """Whatever is asked now replaces a move that is still under way."""
        if self.timer:
            self.timer.cancel()
            self.timer = None

    def listen(self):
        with self.lock:
            self.settle()
            if self.listening:
                return
            if self.server is None:
                try:
                    self.server = Server(self, self.port)
                except OSError:
                    self.server = Server(self, 0)
                    self.port = self.server.server_address[1]
            self.server.server_activate()
            threading.Thread(target=self.server.serve_forever, args=(0.05,), daemon=True).start()
            self.listening = True

    def leave(self, keep=None):
        """Stops listening and drops every connection but `keep`."""
        with self.lock:
            self.settle()
            if not self.listening:
                return
            server, self.server, self.listening = self.server, None, False
            server.shutdown()
            server.server_close()
            server.drop(keep)

    def move(self, seconds, keep=None):
        """Away now, back on another port after `seconds`. The new port is known at once."""
        with self.lock:
            fresh = Server(self, 0)  # taken before the old one is freed, so it cannot be the same port
            self.leave(keep)
            if self.server:  # the port of an earlier move, never used
                self.server.server_close()
            self.server, self.port = fresh, fresh.server_address[1]
            if seconds <= 0:
                self.listen()
                return

            def arrive():
                with self.lock:
                    if self.timer is timer:  # it may have run out while something else was asked
                        self.listen()

            timer = self.timer = threading.Timer(seconds, arrive)
            timer.daemon = True
            timer.start()
