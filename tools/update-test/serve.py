#!/usr/bin/env python3
"""The update host of the test: 127.0.0.1 only, any free port.  serve.py ROOT LOG PORTFILE
Serves ROOT/<name in ROOT/current>/<file>. ROOT/cut: the next archive download is cut in the middle, once."""
import http.server, os, sys

root, log, portfile = sys.argv[1:4]


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = os.path.basename(self.path.split("?")[0])
        with open(os.path.join(root, "current")) as f:
            case = f.read().strip()
        with open(log, "a") as f:
            f.write("%s %s\n" % (case, name))
        path = os.path.join(root, case, name)
        if not os.path.isfile(path):
            self.send_error(404)
            return
        with open(path, "rb") as f:
            data = f.read()
        cut = os.path.join(root, "cut")
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if name.endswith(".zip") and os.path.exists(cut):
            os.remove(cut)
            data = data[: len(data) // 2]
            self.close_connection = True
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(portfile + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(portfile + ".tmp", portfile)
server.serve_forever()
