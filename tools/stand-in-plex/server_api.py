"""The role of the Plex media server: which path is what, and who may ask (api.md 2.4, 3, 4, 5). JSON only."""
import re

import browse
import play
from reply import error

ROUTES = (
    (r"/identity", "identity"), (r"/", "root"), (r"/media/providers", "providers"),
    (r"/library/sections/all", "sections"), (r"/library/sections/(\d+)", "section"),
    (r"/library/sections/(\d+)/all", "sectionAll"),
    (r"/library/metadata/[^/]+/(thumb|art)/\d+", "photo"), (r"/photo/:/transcode", "photo"),
    (r"/library/metadata/(.+)/children", "children"), (r"/library/metadata/(.+)/allLeaves", "allLeaves"),
    (r"/library/metadata/(.+)", "metadata"),
    (r"/hubs/continueWatching", "continueWatching"), (r"/hubs/continueWatching/items", "continueWatchingItems"),
    (r"/hubs/search", "search"),
    (r"/video/:/transcode/universal/decision", "decision"), (r"/video/:/transcode/universal/start.*", "conversion"),
    (r"/library/parts/(\d+)/indexes/sd/(\d+)", "index"), (r"/library/parts/(\d+)/\d+/[^/]+", "part"),
    (r"/library/streams/(\d+)\.\w+", "stream"),
    (r"/:/timeline", "timeline"), (r"/:/scrobble", "scrobble"), (r"/:/unscrobble", "unscrobble"),
    (r"/actions/removeFromContinueWatching", "removeFromContinueWatching"),
)
NEEDS_JSON = ("identity", "root", "providers", "sections", "section", "sectionAll", "metadata", "children", "allLeaves",
              "continueWatching", "continueWatchingItems", "search", "decision")


def match(path):
    for pattern, name in ROUTES:
        found = re.fullmatch(pattern, path)
        if found:
            return name, found.groups()
    return "other", ()


def kind(request):
    return match(request.path)[0]


def answer(app, request):
    name, groups = match(request.path)
    token = request.value("X-Plex-Token")
    if name != "identity" and token != app.server_token:
        if token:
            app.counts.add("wrong_token")
        if token == app.account_token:
            app.counts.add("account_token_at_server")
        return error(401, "Unauthorized")
    if name == "other":
        return error(404, "no such path")
    if name in NEEDS_JSON and "json" not in (request.header("Accept") or ""):
        return error(406, "a real server would answer XML here: send Accept: application/json")
    for module in (browse, play):
        serve = getattr(module, "serve_" + name, None)
        if serve:
            return serve(app, request, groups)
