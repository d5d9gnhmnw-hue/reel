"""Holds the world and what changed, counts each request, picks its faults and hands it to a role."""
import os
import ssl
import threading
import time

import account_api
import control
import server_api
from counts import Counts
from faults import Faults
from items import Items
from link import Link
import play
from marks import Marks
from media import Media
from pictures import Pictures
from query import BASES, Query
from serving import Door, Reply
from world import MACHINE, World

class App:
    def __init__(self, args, certificates):
        self.media = Media(args.media, args.subtitle, args.real_durations)
        self.world = World(args.seed, self.media.running_time)
        self.marks = Marks(self.world)
        self.arrivals = {"movie": 0, "show": 0}  # titles added to each library since the start
        self.items = Items(self.world, self.marks, self.media)
        self.query = Query(self.world, self.marks)
        self.pictures = Pictures()
        self.faults = Faults()
        self.counts = Counts()
        self.link = Link()
        self.web = os.environ.get("V206_WEB")
        self.certificates = certificates
        self.lock = threading.Lock()
        self.tokens_made = 0
        self.account_token = self.new_token()
        self.server_token = self.new_token()
        self.pins = {}
        tls = None
        if certificates:
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain(certificates["chain"], certificates["key"])
        self.server = Door(self, "server", tls)
        self.tv = Door(self, "tv")

    def new_token(self):
        with self.lock:
            self.tokens_made += 1
            return "STAND-IN-TOKEN-%d" % self.tokens_made

    def add(self, kind, title, days, count):
        """`count` new titles, dated `days` ago, the first of them the newest: their rating keys."""
        now, added = int(time.time()) - days * 86400, []
        with self.lock:
            for n in range(count):
                number = self.world.arrive(kind, title, now - n)
                self.query.arrived(kind, number)
                added.append(str(BASES[kind] + number))
            self.arrivals["movie" if kind == "movie" else "show"] += count
        return added

    def trap(self):
        """"Another host": the same machine under another name, where every visit is counted."""
        return "http://localhost:%d/stand-in/trap" % self.tv.port

    def start(self):
        self.server.listen()
        self.tv.listen()
        ready = {"ready": True, "server": self.server.url(), "tv": self.tv.url(), "accountToken": self.account_token,
                 "serverToken": self.server_token, "machineIdentifier": MACHINE}
        if self.certificates:
            ready["certificates"] = {k: self.certificates[k] for k in ("root", "link", "issuer")}
        return ready

    def arrive(self, request):
        api = server_api if request.role == "server" else account_api
        request.kind = "trap" if request.path == "/stand-in/trap" else api.kind(request)
        record = {"time": time.time(), "role": request.role, "kind": request.kind, "method": request.method,
                  "path": request.raw_path, "query": request.query, "headers": request.headers}
        self.counts.begin(record)
        request.faults = self.faults.take(request.role, request.kind, request.path)
        return record

    def route(self, request):
        if request.kind == "trap":
            self.counts.add("trap")
            if request.value("X-Plex-Token"):
                self.counts.add("trap_with_token")
            return Reply.json({})
        status = request.faults.get("status")
        if status:
            return error_reply(int(status["code"]), status)
        if request.faults.get("hostile", {}).get("kind") == "redirect":
            return Reply(302, headers={"Location": self.trap()})
        api = server_api if request.role == "server" else account_api
        if self.web and request.path.startswith("/web/") and ".." not in request.path:  # lane V206: plain files, for Open URL
            path = os.path.join(self.web, request.path[5:])
            if not os.path.isfile(path):
                return error_reply(404, {})
            reply = play.file_reply(request, path)
            if path.endswith(".m3u8"):
                reply.headers["Content-Type"] = "application/vnd.apple.mpegurl"
            return reply
        return api.answer(self, request)

    def control(self, request, door, connection):
        return control.answer(self, request, door, connection)


def error_reply(code, params):
    headers = {}
    if code in (429, 503):
        headers["Retry-After"] = str(int(float(params.get("retry", 2))))
    if code == 503:  # api.md 7.6
        return Reply.json({"Response": {"code": 503, "status": "Service Unavailable",
                                        "state": params.get("state", "genericStartup"), "phase": "startup", "step": 2,
                                        "totalSteps": 5, "progress": 40, "elapsed": 3}}, 503, headers)
    return Reply.json({"errors": [{"code": code, "message": "Stand-in: %d" % code, "status": code}]}, code, headers)
