"""The role of plex.tv and clients.plex.tv (api.md 1.4, 1.5, 2.1)."""
import time

from serving import LOOPBACK, Reply
from world import MACHINE, SERVER_NAME


def kind(request):
    path, method = request.path, request.method
    if path == "/api/v2/pins" and method == "POST":
        return "pins"
    if path.startswith("/api/v2/pins/"):
        return "pinCheck"
    return {"/api/v2/user": "user", "/api/v2/resources": "resources", "/api/v2/users/signout": "signout"}.get(path, "other")


def pin_answer(app, number):
    pin = app.pins[number]
    return {"id": number, "code": pin["code"], "clientIdentifier": pin["client"],
            "authToken": app.account_token if pin["claimed"] else None}


def unauthorized():
    return Reply.json({"errors": [{"code": 1001, "message": "User could not be authenticated", "status": 401}]}, 401)


def answer(app, request):
    client = request.value("X-Plex-Client-Identifier")
    if request.kind == "other":
        return Reply.json({"errors": [{"code": 404, "message": "unknown"}]}, 404)
    if not client:
        return Reply.json({"errors": [{"code": 400, "message": "X-Plex-Client-Identifier is missing"}]}, 400)
    if request.kind == "pins":
        with app.lock:
            number = 1000 + len(app.pins)
            strong = request.query.get("strong") == "true"
            app.pins[number] = {"code": ("standincode%014d" % number) if strong else "A%03d" % (number % 1000),
                                "client": client, "claimed": False}
        return Reply.json(pin_answer(app, number), 201)
    if request.kind == "pinCheck":
        tail = request.parts[-1]
        pin = app.pins.get(int(tail)) if tail.isdigit() else None
        if not pin or pin["client"] != client:
            return Reply.json({"errors": [{"code": 1020, "message": "Code not found or expired", "status": 404}]}, 404)
        return Reply.json(pin_answer(app, int(tail)))
    if request.value("X-Plex-Token") != app.account_token:
        return unauthorized()
    if request.kind == "user":  # not documented: only the status is; the fields are for reading by eye
        return Reply.json({"id": 1, "uuid": "stand-in-user", "username": "stand-in-person", "title": "Stand-in Person"})
    if request.kind == "signout" and request.method == "DELETE":  # not documented: python-plexapi (api.md 1.5)
        app.account_token = app.new_token()
        app.pins.clear()
        return Reply(204, kind=None)
    if request.kind == "resources":
        # not documented: the shape of this list is python-plexapi's (api.md 2.1); connection fields are the spec's.
        connection = {"protocol": "https" if app.server.tls else "http", "address": LOOPBACK, "port": app.server.port,
                      "uri": app.server.url(), "local": True, "relay": False, "IPv6": False}
        found = [{"name": SERVER_NAME, "product": "Plex Media Server", "productVersion": "1.43.6.0",
                            "platform": "macOS", "clientIdentifier": MACHINE, "provides": "server",
                            "accessToken": app.server_token, "owned": True, "home": False, "presence": True,
                            "publicAddressMatches": True, "httpsRequired": False, "relay": False,
                            "dnsRebindingProtection": False, "natLoopbackSupported": True, "sourceTitle": None,
                            "lastSeenAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                            "connections": [connection]}]
        also = getattr(app, "also", None)  # XP206
        if also:
            port = int(also["url"].rsplit(":", 1)[1])
            found.append(dict(found[0], name=also["name"], clientIdentifier=also["machine"], accessToken=also["token"],
                              connections=[dict(connection, port=port, uri=also["url"])]))
        return Reply.json(found)
    return Reply.json({"errors": [{"code": 404, "message": "unknown"}]}, 404)
