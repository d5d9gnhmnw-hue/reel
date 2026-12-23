#!/usr/bin/env python3
"""Loopback stubs for tools/smoke.sh. Binds 127.0.0.1 only, picks a free port, prints "PORT n" and stays up until
SIGTERM or --lifetime seconds. Never contacts anything.

  smoke-stub.py live  FILE.ts   [--lifetime S]   GET /live.ts   sends FILE paced at real time (about 188 packets a tick), then ends
  smoke-stub.py static DIR      [--lifetime S]   GET /...       serves DIR (HLS playlists and segments, Range supported)
"""
import http.server, os, signal, socketserver, sys, threading, time

args = sys.argv[1:]
mode = args[0]
lifetime = float(args[args.index("--lifetime") + 1]) if "--lifetime" in args else 120.0


def announce(port):
    print("PORT %d" % port, flush=True)


class Quiet:
    def log_message(self, *a):
        pass


class Threaded(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def serve(handler):
    srv = Threaded(("127.0.0.1", 0), handler)
    announce(srv.server_address[1])
    threading.Timer(lifetime, lambda: os._exit(0)).start()
    signal.signal(signal.SIGTERM, lambda *a: os._exit(0))
    srv.serve_forever()


if mode == "live":
    data = open(args[1], "rb").read()

    class Live(Quiet, http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if not self.path.startswith("/live.ts"):
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "video/mp2t")
            self.send_header("Connection", "close")
            self.end_headers()
            # About 1.5 Mbit/s of real-time pacing is enough for a fixture; send 188*20 byte chunks and sleep to the file's own rate.
            rate = max(len(data) / float(os.environ.get("STUB_SECONDS", "6")), 1.0)
            sent = 0
            start = time.time()
            try:
                while sent < len(data):
                    chunk = data[sent:sent + 188 * 20]
                    self.wfile.write(chunk)
                    sent += len(chunk)
                    delay = start + sent / rate - time.time()
                    if delay > 0:
                        time.sleep(delay)
            except (BrokenPipeError, ConnectionResetError):
                pass

    serve(Live)

elif mode == "static":
    root = args[1]

    class Static(Quiet, http.server.SimpleHTTPRequestHandler):
        def __init__(self, *a, **k):
            super().__init__(*a, directory=root, **k)

        def end_headers(self):
            self.send_header("Accept-Ranges", "none")
            super().end_headers()

    serve(Static)

else:
    sys.exit("unknown mode")
