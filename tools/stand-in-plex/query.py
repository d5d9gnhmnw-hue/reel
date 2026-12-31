"""Sorting and filtering of a library (api.md 3.4). The orders are worked out once and kept."""
import re
import threading
import time
from urllib.parse import unquote_plus

from world import EPISODE_BASE, FILM_BASE, SHOW_BASE

SORTS = ("titleSort", "title", "year", "addedAt", "updatedAt", "duration", "rating", "lastViewedAt")
BASES = {"movie": FILM_BASE, "show": SHOW_BASE, "episode": EPISODE_BASE}

# What each field can be asked, and the tests behind the text that stands before the last "=": "year>>=2000" is ">>".
# not documented: the names "unwatched", "inProgress", "director", "writer" and "actor".
FIELDS = {"year": "number", "rating": "number", "duration": "number", "addedAt": "date", "title": "text", "genre": "tag",
          "director": "tag", "writer": "tag", "actor": "tag", "unwatched": "yes or no", "inProgress": "yes or no"}
TESTS = {
    "number": {"": lambda v, w: v == w, "!": lambda v, w: v != w, ">>": lambda v, w: v > w, "<<": lambda v, w: v < w,
               ">": lambda v, w: v >= w, "<": lambda v, w: v <= w},
    "date": {">>": lambda v, w: v > w, "<<": lambda v, w: v < w},
    "text": {"": lambda v, w: w in v, "=": lambda v, w: v == w, "!": lambda v, w: w not in v, "!=": lambda v, w: v != w,
             "<": lambda v, w: v.startswith(w), ">": lambda v, w: v.endswith(w)},
    "tag": {"": lambda v, w: w in v, "!": lambda v, w: w not in v},
    "yes or no": {"": lambda v, w: v == w},
}
# Wishes about the form of the answer: they change no list, and api.md 3.5 calls them requests, not guarantees.
IGNORED = ("includeFields", "excludeFields", "includeElements", "excludeElements", "includeOptionalFields", "includeOptionalElements")


class Unknown(Exception):
    """Asked for something this server does not know. It says so: a list that looks right would hide the mistake."""


def conditions(raw_query):
    """[(field, operator, [value, ...])] of a query as it came. Names are decoded after they are cut out, so that "=" and ","
    inside a value stay what they are (not documented: that an encoded comma is no "or")."""
    found = []
    for piece in raw_query.split("&"):
        name, _, value = piece.partition("=")
        name = unquote_plus(name)
        if not name or name in ("sort", "type") or name in IGNORED or name.lower().startswith("x-plex-"):
            continue
        if value.startswith("="):  # "title==x" with a bare "="
            name, value = name + "=", value[1:]
        field, operator = re.fullmatch(r"([^<>=!]*)(.*)", name, re.DOTALL).groups()
        if field not in FIELDS:
            raise Unknown("no such filter: " + field)
        if operator not in TESTS[FIELDS[field]]:
            raise Unknown("%s is a %s and does not know %s=" % (field, FIELDS[field], operator))
        found.append((field, operator, [unquote_plus(v) for v in value.split(",")]))
    return found


def wanted_value(kind, text):
    if kind == "text":
        return text.lower()
    if kind == "yes or no" and text in ("0", "1"):
        return text == "1"
    relative = re.fullmatch(r"-(\d+)([wy])", text) if kind == "date" else None
    if relative:
        return time.time() - int(relative.group(1)) * {"w": 7, "y": 365}[relative.group(2)] * 86400
    if kind in ("number", "date", "tag") and re.fullmatch(r"-?\d+(\.\d+)?", text):
        return float(text)
    raise Unknown("not a %s: %s" % (kind, text))


class Query:
    def __init__(self, world, marks):
        self.world, self.marks = world, marks
        self.lock = threading.Lock()
        self.records = {}
        self.orders = {}
        self.order("movie", "titleSort")  # the first page is then a slice

    def source(self, kind):
        with self.lock:
            if kind not in self.records:
                if kind == "episode":
                    self.records[kind] = [self.world.episode(g) for g in range(self.world.first_episode[-1])]
                else:
                    self.records[kind] = self.world.films if kind == "movie" else self.world.shows
            return self.records[kind]

    def arrived(self, kind, number):
        """A title was added at the end of the world."""
        with self.lock:
            if kind == "episode" and kind in self.records:
                self.records[kind].append(self.world.episode(number))
            self.orders = {key: order for key, order in self.orders.items() if key[0] != kind}

    def forget(self):  # XP206
        with self.lock:
            self.orders = {}

    def order(self, kind, sort):
        """Numbers of all titles of a kind, sorted by "key[:desc][:nullsLast],..."."""
        records = self.source(kind)
        keys = []
        for part in sort.split(","):
            name, *flags = part.split(":")
            if name not in SORTS or not set(flags) <= {"desc", "nullsLast"}:
                raise Unknown("no such order: " + part)
            keys.append((name, "desc" in flags, "nullsLast" in flags))
        live = any(name == "lastViewedAt" for name, _, _ in keys)
        with self.lock:
            found = None if live else self.orders.get((kind, tuple(keys)))
        if found is not None:
            return found
        numbers = [n for n in range(len(records)) if str(BASES[kind] + n) not in self.world.gone]
        for name, descending, nulls_last in reversed(keys):
            if name == "lastViewedAt":
                seen = {n: self.marks.get(str(BASES[kind] + n))[2] for n in numbers}
                numbers.sort(key=seen.get, reverse=descending)
                if nulls_last:
                    numbers.sort(key=lambda n: seen[n] == 0)
            elif name in ("title", "titleSort"):
                numbers.sort(key=lambda n: records[n][name].lower(), reverse=descending)
            else:
                numbers.sort(key=lambda n: records[n][name], reverse=descending)
        if not live:
            with self.lock:
                if len(numbers) >= len(records) - len(self.world.gone):  # else a title arrived meanwhile
                    self.orders[(kind, tuple(keys))] = numbers
        return numbers

    def reader(self, kind, field):
        """What a title answers for a field."""
        records, marks = self.source(kind), self.marks
        if field == "unwatched":
            if kind == "show":  # by its episodes: not all of them were watched
                return lambda n: marks.seen[n] < self.world.episode_count(n)
            return lambda n: marks.get(str(BASES[kind] + n))[1] == 0
        if field == "inProgress":
            if kind == "show":  # begun, and not at its end
                started = marks.started_shows()
                return lambda n: n in started or 0 < marks.seen[n] < self.world.episode_count(n)
            return lambda n: marks.get(str(BASES[kind] + n))[0] > 0
        if field == "title":
            return lambda n: records[n]["title"].lower()
        if field == "genre":
            return lambda n: (records[n]["genre"],)
        if field in ("director", "writer", "actor"):
            role = ("director", "writer", "actor").index(field)
            return lambda n: [p + 1 for p in self.world.credits(records[n])[role]]
        return lambda n: records[n][field]

    def filtered(self, kind, numbers, asked):
        """`asked`: from conditions(). All of them hold; the values of one are joined by "or"."""
        for field, operator, values in asked:
            test = TESTS[FIELDS[field]][operator]
            wanted = [wanted_value(FIELDS[field], v) for v in values]
            join = all if operator.startswith("!") else any
            read = self.reader(kind, field)
            numbers = [n for n in numbers for v in (read(n),) if join(test(v, w) for w in wanted)]
        return numbers
