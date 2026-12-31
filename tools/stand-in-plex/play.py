"""Playing: the decision, the files with their ranges, and what a player reports back."""
import os
import re

from media import TYPES
from reply import container, error
from serving import Reply
from world import EPISODE_BASE

DECISIONS = {
    "1000": (1000, "Direct play OK", "directplay"),
    "convert": (1001, "Direct play not available; Conversion OK", "transcode"),
    "2000": (2000, "Stand-in: not enough bandwidth for any playback", None),
    "3000": (3000, "Stand-in: this file cannot be played directly", None),
    "4000": (4000, "Stand-in: conversion is not possible", None),
}


def serve_decision(app, request, groups):
    asked = request.query
    found = re.fullmatch(r"/library/metadata/(\d+)", asked.get("path", ""))
    title = app.world.find(found.group(1)) if found else None
    if not request.value("X-Plex-Client-Identifier"):
        return error(400, "X-Plex-Client-Identifier is missing")
    if not title or title[0] not in ("movie", "episode"):
        return error(400, "path must name a film or an episode")
    wanted = request.faults.get("decision", {}).get("code")
    if wanted is None:
        wanted = "1000" if asked.get("directPlay") == "1" else "convert"
    code, text, what = DECISIONS[wanted]
    item = app.items.make(*title, detail=())
    media, part = asked.get("mediaIndex", "0"), asked.get("partIndex", "0")
    for m, version in enumerate(item["Media"]):
        for p, piece in enumerate(version["Part"]):
            if what and media == str(m) and part == str(p):
                piece["decision"] = what  # not documented: the values of Part.decision
    value = {"size": 1, "generalDecisionCode": code, "generalDecisionText": text, "mdeDecisionCode": code,
             "mdeDecisionText": text, "availableBandwidth": 100000, "Metadata": [item] if what else []}
    if wanted == "1000":
        value.update(directPlayDecisionCode=1000, directPlayDecisionText=text)
    else:
        value.update(directPlayDecisionCode=3000, directPlayDecisionText="Stand-in: cannot direct play",
                     transcodeDecisionCode=1001 if wanted == "convert" else 4000, transcodeDecisionText=text)
    return container(request, app, value)


def serve_conversion(app, request, groups):
    return error(400, "the stand-in converts nothing; the request is counted")


def file_reply(request, path):
    """Range answers (not documented for Part.key, but every player depends on them) and the ways they go wrong."""
    size = os.path.getsize(path)
    content = TYPES.get(os.path.splitext(path)[1][1:].lower(), "application/octet-stream")
    faults = request.faults
    # "wronglength": the server takes the file for longer or shorter than it is. What it says is right by that length, and only
    # an answer that reaches the end has more or fewer bytes than it says.
    said = max(0, size + int(float(faults["wronglength"].get("by", 1000)))) if "wronglength" in faults else size
    start, end, status = 0, said - 1, 200
    ranges = "noranges" not in faults and "everything" not in faults
    asked = re.fullmatch(r"bytes=(\d*)-(\d*)", request.header("Range") or "")
    if ranges and asked and any(asked.groups()):
        first, last = asked.groups()
        if first:
            start, end = int(first), min(int(last), said - 1) if last else said - 1
        else:
            start = max(0, said - int(last))
        if start >= said or start > end:
            return Reply(416, kind=None, headers={"Content-Range": "bytes */%d" % said, "Accept-Ranges": "bytes"})
        status = 206
    reply = Reply(status, kind=content, headers={"Accept-Ranges": "bytes" if "noranges" not in faults else "none"})
    reply.file = (path, start, max(0, min(end, size - 1) - start + 1))
    reply.declared = end - start + 1
    if status == 206:
        reply.headers["Content-Range"] = "bytes %d-%d/%d" % (start, end, said)
    if "short" in faults:
        at = int(float(faults["short"].get("at", size // 2)))
        reply.cut = max(0, at - start)
        if reply.cut >= reply.length():
            reply.cut = None
    return reply


def part_of(app, part_id):
    number, rest = divmod(int(part_id), 100)
    title = app.world.find(str(number))
    if not title or title[0] not in ("movie", "episode"):
        return None, None
    return title[1], app.media.file_of_part(title[1], rest // 10, rest % 10)


def serve_part(app, request, groups):
    path = part_of(app, groups[0])[1]
    return file_reply(request, path) if path and os.path.isfile(path) else error(404, "no such file")


def serve_stream(app, request, groups):
    number, path = part_of(app, int(groups[0]) // 100)
    if not path or int(groups[0]) % 100 != 90 or not app.media.has_outside_subtitle(number):
        return error(404, "not an outside stream")
    return file_reply(request, app.media.subtitle)


def serve_index(app, request, groups):
    path = part_of(app, groups[0])[1]
    if not path:
        return error(404, "no such file")
    return Reply(200, app.pictures.picture(int(groups[1]) // 1000, 320, 180, True), "image/png")


# What a player reports

def known(app, key):
    title = app.world.find(key or "")
    return title and title[0] in ("movie", "episode")


def serve_timeline(app, request, groups):
    if request.method != "POST":
        return error(400, "POST")
    asked = request.query
    state, key = asked.get("state"), asked.get("ratingKey")
    if not request.value("X-Plex-Client-Identifier"):
        return error(400, "X-Plex-Client-Identifier is missing")
    if state not in ("playing", "paused", "buffering", "stopped") or not known(app, key):
        return error(400, "ratingKey and state are needed")
    session = request.value("X-Plex-Session-Identifier")
    if session:
        app.counts.session(session, state)
    place = asked.get("time", "")
    if place.isdigit():
        # not documented: the unit of "updated"; seconds are taken. No watched mark is set from a place.
        updated = asked.get("updated", "")
        app.marks.place(key, int(place), int(updated) if updated.isdigit() and int(updated) < 10**11 else None)
    value = {"size": 0}
    if "termination" in request.faults:
        value.update(terminationCode=2006, terminationText="Stand-in: the server's owner ended this playback.")
    return container(request, app, value)


def mark(app, request, watched):
    if request.method not in ("PUT", "GET", "POST"):
        return error(400, "PUT")
    kind, number = app.world.find(request.query.get("key") or "") or (None, None)
    if kind is None:
        return error(404, "no such title")
    if kind in ("movie", "episode"):
        keys = [request.query["key"]]
    else:
        # not documented: that a season or a show may be named here, and that all its episodes follow (api.md 5.2 names no kind)
        first = app.world.first_episode
        episodes = app.world.episodes_of_season(*number) if kind == "season" else range(first[number], first[number + 1])
        keys = [str(EPISODE_BASE + g) for g in episodes]
    for key in keys:
        app.marks.watched(key, watched)
    return Reply(200, kind=None)


def serve_scrobble(app, request, groups):
    return mark(app, request, True)


def serve_unscrobble(app, request, groups):
    return mark(app, request, False)


def serve_removeFromContinueWatching(app, request, groups):
    # not documented: PUT with ratingKey comes from open source (api.md 5.2); the spec only names the action.
    if request.method != "PUT":
        return error(400, "PUT")
    key = request.query.get("ratingKey")
    if not known(app, key):
        return error(404, "no such title")
    app.marks.hide(key)
    return Reply(200, kind=None)
