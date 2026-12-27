"""Looking around: the server, its libraries, lists of titles, hubs and pictures. What Plex does not document is marked."""
import re
from urllib.parse import quote

import query
from reply import container, error, machine
from serving import Reply
from world import EPISODE_BASE, SERVER_NAME

VERSION = "1.43.6.0"
LIBRARIES = {"1": ("movie", "Films"), "2": ("show", "Shows")}


def serve_identity(app, request, groups):
    return container(request, app, {"size": 0, "claimed": True, "machineIdentifier": machine(request), "version": VERSION})


def serve_root(app, request, groups):
    return container(request, app, {"size": 0, "friendlyName": SERVER_NAME, "machineIdentifier": machine(request),
                                    "version": VERSION, "myPlexSubscription": False, "transcoderVideo": True})


def serve_providers(app, request, groups):
    # not documented: api.md 3.2 names the features; the exact fields of each entry are not in it.
    keys = {"content": "/library/sections", "search": "/hubs/search", "timeline": "/:/timeline",
            "continuewatching": "/hubs/continueWatching", "actions": "/actions"}
    features = [{"type": t, "key": k} for t, k in keys.items()]
    features[2]["scrobbleKey"] = "/:/scrobble"
    return container(request, app, {"size": 1, "MediaProvider": [{
        "identifier": "com.plexapp.plugins.library", "title": "Library", "types": "video", "Feature": features}]})


def directory(app, key):
    """contentChangedAt goes up when a title is added (/stand-in/add), as a number of its own, not a time."""
    kind, title = LIBRARIES[key]
    return {"key": key, "title": title, "type": kind, "agent": "tv.plex.agents.none", "language": "en-US",
            "art": "/:/resources/art.png", "thumb": "/:/resources/thumb.png", "refreshing": False, "hidden": 0,
            "updatedAt": 1765990000, "scannedAt": 1765990000, "contentChangedAt": 4000 + app.arrivals[kind],
            "Location": [{"id": int(key), "path": "/stand-in/" + title}]}


def serve_sections(app, request, groups):
    return container(request, app, {"size": 2, "Directory": [directory(app, k) for k in LIBRARIES]})


def serve_section(app, request, groups):
    if groups[0] not in LIBRARIES:
        return error(404, "no such library")
    found = directory(app, groups[0])
    if request.query.get("includeDetails") == "1":
        # not documented: api.md gives the names Type, Filter, Sort and the sort fields, not where they sit.
        kind, title = LIBRARIES[groups[0]]
        sorts = [{"key": s, "descKey": s + ":desc", "title": s, "defaultDirection": "asc",
                  "firstCharacterKey": "/library/sections/%s/firstCharacters" % groups[0]} for s in query.SORTS]
        sorts[0]["default"] = "asc"
        filters = [{"filter": f, "filterType": t, "title": f, "type": "filter"}
                   for f, t in (("genre", "string"), ("year", "integer"), ("director", "string"), ("writer", "string"),
                                ("actor", "string"), ("unwatched", "boolean"), ("inProgress", "boolean"))]
        found["Type"] = [{"key": "/library/sections/%s/all?type=%d" % (groups[0], 1 if kind == "movie" else 2),
                          "type": kind, "title": title, "active": True, "Filter": filters, "Sort": sorts}]
    return container(request, app, {"size": 1, "Directory": [found]})


# Lists of titles

def number_of(request, name, fallback=None):
    value = request.value(name)
    return int(value) if value and value.isdigit() else fallback


def page(app, request, numbers, make, extra=None):
    """A page of `numbers`, both paging headers (api.md 3.5), and the ways paging goes wrong. A paged answer says its start and
    the total in two headers as well (the documentation: "A paginated response will include the headers")."""
    total = len(numbers)
    start = number_of(request, "X-Plex-Container-Start", 0)
    size = number_of(request, "X-Plex-Container-Size", total)
    mode = request.faults.get("paging", {}).get("mode")
    if mode == "ignored":
        shown = numbers
    elif mode == "samepage":
        shown = numbers[0:size]
    else:
        shown = numbers[start:start + size]
    value = dict(extra or {}, size=len(shown), Metadata=[make(n) for n in shown])
    if mode != "ignored":
        value.update(offset=start, totalSize=total)
    if mode == "nototal":
        del value["totalSize"]
    if mode == "wrongtotal":
        value["totalSize"] = max(0, total + int(float(request.faults["paging"].get("by", 1000))))
    reply = container(request, app, value)
    if mode != "ignored" and (request.value("X-Plex-Container-Start") or request.value("X-Plex-Container-Size")):
        reply.headers["X-Plex-Container-Start"] = str(start)
        if "totalSize" in value:
            reply.headers["X-Plex-Container-Total-Size"] = str(value["totalSize"])
    return reply


def serve_sectionAll(app, request, groups):
    if groups[0] not in LIBRARIES:
        return error(404, "no such library")
    first = LIBRARIES[groups[0]][0]
    kinds = {None: first, "1": "movie"} if first == "movie" else {None: first, "2": "show", "3": "season", "4": "episode"}
    kind = kinds.get(request.query.get("type"))
    try:
        if kind is None:
            raise query.Unknown("this library has no type " + request.query["type"])
        asked = query.conditions(request.raw_query)
        if kind == "season":
            if asked or "sort" in request.query:
                raise query.Unknown("seasons are not sorted or filtered here")
            numbers = [(s, n) for s in range(len(app.world.shows)) for n in range(1, app.world.season_count(s) + 1)]
        else:
            numbers = app.query.filtered(kind, app.query.order(kind, request.query.get("sort", "titleSort")), asked)
    except query.Unknown as unknown:
        return error(400, str(unknown))
    return page(app, request, numbers, lambda n: app.items.make(kind, n), {"librarySectionID": int(groups[0])})


def serve_metadata(app, request, groups):
    found = [app.world.find(k) for k in groups[0].split(",")]
    if not all(found):
        return error(404, "no such title")
    detail = [name for flag, name in (("includeChapters", "Chapter"), ("includeMarkers", "Marker"))
              if request.query.get(flag) == "1"]
    items = []
    for kind, number in found:
        item = app.items.make(kind, number, detail)
        if kind in ("movie", "episode") and "Media" not in item:
            item["Media"] = []
        items.append(item)
    return container(request, app, {"size": len(items), "Metadata": items})


def serve_children(app, request, groups):
    found = app.world.find(groups[0])
    if found and found[0] == "show":
        s = found[1]
        numbers = [(s, n) for n in range(1, app.world.season_count(s) + 1)]
        return page(app, request, numbers, app.items.season)
    if found and found[0] == "season":
        return page(app, request, app.world.episodes_of_season(*found[1]), app.items.episode)
    return error(404, "no children")


def serve_allLeaves(app, request, groups):
    found = app.world.find(groups[0])
    if not found or found[0] != "show":
        return error(404, "no such show")
    s = found[1]
    numbers = range(app.world.first_episode[s], app.world.first_episode[s + 1])
    return page(app, request, numbers, app.items.episode)


def hub(identifier, key, title, kind, items, limit):
    """`key` answers all of it, page by page ("When more is true fetch key", api.md 3.2)."""
    shown = items[:limit]
    return {"hubIdentifier": identifier, "key": key, "title": title, "type": kind, "size": len(shown), "more": len(items) > limit,
            "Metadata": shown}


def serve_continueWatching(app, request, groups):
    # not documented: what the key of this hub looks like. A client takes it from the answer, whatever it says.
    items = [app.items.make(*app.world.find(key)) for key in app.marks.continuing()]
    found = hub("home.continue", "/hubs/continueWatching/items", "Continue Watching", "mixed", items, number_of(request, "count", 20))
    return container(request, app, {"size": 1, "Hub": [found]})


def serve_continueWatchingItems(app, request, groups):
    return page(app, request, app.marks.continuing(), lambda key: app.items.make(*app.world.find(key)))


def serve_search(app, request, groups):
    text = request.query.get("query", "").lower()
    limit = number_of(request, "limit", 3)
    hubs = []
    for kind, title, library, number in (("movie", "Movies", 1, 1), ("show", "Shows", 2, 2), ("episode", "Episodes", 2, 4)):
        records = app.query.source(kind)
        matches = []
        if text:
            for n in app.query.order(kind, "titleSort"):
                if text in records[n]["title"].lower():
                    matches.append(n)
                    if len(matches) > limit:
                        break
        key = "/library/sections/%d/all?type=%d&title=%s" % (library, number, quote(text, safe=""))
        found = hub(kind, key, title, kind, matches, limit)
        found["Metadata"] = [app.items.make(kind, n) for n in found["Metadata"]]
        hubs.append(found)
    return container(request, app, {"size": len(hubs), "Hub": hubs})


# Pictures

def serve_photo(app, request, groups):
    path = request.path
    if path == "/photo/:/transcode":
        path = request.query.get("url", "")
    found = re.match(r"/library/metadata/(\d+)/(thumb|art)/", path)
    if not found or not app.world.find(found.group(1)):
        return error(404, "no such picture")  # also every address of another host: nothing is ever fetched
    number, wide = int(found.group(1)), found.group(2) == "art"
    still = not wide and number >= EPISODE_BASE
    width = number_of(request, "width", 1280 if wide else 416 if still else 380)
    height = number_of(request, "height", 720 if wide else 234 if still else 570)
    fault = request.faults.get("picture", {}).get("kind")
    if fault == "empty":
        return Reply(200, b"", "image/png")
    if fault == "html":
        return Reply(200, b"<!doctype html><title>Sign in</title><p>not a picture</p>", "text/html")
    if fault == "giant":
        return Reply(200, app.pictures.enormous(), "image/png")
    if fault == "huge":
        return Reply(200, app.pictures.huge(number, width, height), "image/png")
    # PNG also when jpg is asked: what decodes it looks at the bytes.
    return Reply(200, app.pictures.picture(number, width, height, wide), "image/png")
