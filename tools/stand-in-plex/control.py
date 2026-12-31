"""/stand-in/...: what a test says to the stand-in. Answered on both ports; the plex.tv port never goes away."""
import faults
from serving import Reply


def state(app):
    return {"server": app.server.url(), "listening": app.server.listening, "serverToken": app.server_token,
            "accountToken": app.account_token, "faults": app.faults.listing()}


def answer(app, request, door, connection):
    what = request.path[len("/stand-in/"):]
    query = dict(request.query)
    if what == "counts":
        return Reply.json(dict(app.counts.summary(), **state(app)))
    if what == "requests":
        last = query.get("last", "50")
        return Reply.json({"requests": app.counts.recent(int(last) if last.isdigit() else 50)})
    if what == "link":
        app.link.set(query.get("bits"), query.get("rtt"), query.get("hole"))
        return Reply.json(state(app))
    if what == "parts":  # every file request: what it asked for, what it got, when
        now = __import__("time").monotonic()
        with app.counts.lock:
            return Reply.json({"now": now, "parts": [
                {"path": r["path"], "range": next((v for k, v in r["headers"].items() if k.lower() == "range"), ""), "sent": r.get("sent", 0),
                 "ago": now - r.get("began", now), "took": r.get("ended", now) - r.get("began", now), "client": r.get("client", 0), "kind": r["kind"]}
                for r in app.counts.requests if r["role"] == "server"]})
    if what == "reset":
        app.counts.reset()
        app.faults.clear()
        app.server.listen()
        return Reply.json(state(app))
    if what == "claim":  # what the person does in the browser
        with app.lock:
            for number, pin in app.pins.items():
                if query.get("id") in (None, str(number)):
                    pin["claimed"] = True
        return Reply.json(state(app))
    if what == "remove":  # XP206: a title is taken off the server
        app.world.gone.add(query["key"])
        app.query.forget()
        app.arrivals[query.get("kind", "movie")] += 1
        return Reply.json(state(app))
    if what == "change":  # XP206: fields of a film or a show, for names and years no invented one has
        found = app.world.find(query.pop("key"))
        fields = {k: int(v) if v.lstrip("-").isdigit() and k in ("year", "duration", "addedAt") else v for k, v in query.items()}
        if "title" in fields:
            from world import sort_title
            fields.setdefault("titleSort", sort_title(fields["title"]))
        if "noPoster" in fields:
            fields["noPoster"] = True
        (app.world.films if found[0] == "movie" else app.world.shows)[found[1]].update(fields)
        app.query.forget()
        app.arrivals[found[0]] += 1
        return Reply.json(state(app))
    if what == "also":  # XP206: a second server of the same account: url=, token=, machine=, name=
        app.also = dict(query)
        return Reply.json(state(app))
    if what == "add":
        return add(app, query)
    if what == "fault":
        return fault(app, connection if door is app.server else None, query)
    return Reply.json({"error": "unknown: " + request.path}, 404)


def add(app, query):
    """Titles that have just arrived, or `days` ago."""
    kind, days, count = query.pop("kind", "movie"), query.pop("days", "0"), query.pop("count", "1")
    title = query.pop("title", None)
    if query or kind not in ("movie", "episode") or not days.isdigit() or not count.isdigit() or not 1 <= int(count) <= 1000:
        return Reply.json({"error": "add: kind=movie|episode, title=, days=, count=1...1000"}, 400)
    return Reply.json(dict(state(app), added=app.add(kind, title, int(days), int(count))))


def fault(app, own, query):
    """`own`: the connection that asks, when it asks on the media port; it stays open so that it can be answered."""
    name = query.pop("fault", None)
    if name == "off":
        only = query.pop("name", None)
        if query or only is not None and only not in faults.FAULTS:
            return Reply.json({"error": "off: name= one of " + ", ".join(faults.FAULTS)}, 400)
        back = only is None or only == "gone" and app.faults.has("gone")
        app.faults.clear(only)
        if back:  # not after another fault's end: a move may be under way
            app.server.listen()
        return Reply.json(state(app))
    wrong = app.faults.check(name, query)
    if wrong:
        return Reply.json({"error": wrong}, 400)
    if name == "revoke":
        app.server_token = app.new_token()
    elif name == "move":
        app.faults.clear("gone")  # what was asked last holds
        app.server.move(float(query.get("seconds", 0)), own)
    else:
        app.faults.add(name, query)
        if name == "gone":
            app.server.leave(own)
    return Reply.json(state(app))
