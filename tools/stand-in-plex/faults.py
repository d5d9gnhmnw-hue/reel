"""The faults of PLAN.md 4.1, switched on and off at /stand-in/fault. No others, and none that would do nothing."""
import math
import threading

LISTINGS = ("sections", "sectionAll", "metadata", "children", "allLeaves", "continueWatching", "continueWatchingItems", "search")
# name: the kinds of request it can touch (None: any). "next" and "after" count only those.
FAULTS = {
    "slow": None,          # delay=ms, jitter=ms, bits=per second
    "status": None,        # code=401|498|422|429|503; retry=seconds; state=genericStartup|databaseMigration; role=server|tv
    "close": None,         # bytes=n: after n bytes of the body; without it, instead of an answer
    "reset": None,         # as close, with a TCP reset
    "silent": None,        # seconds=60; bytes=n
    "gone": None,          # the media server stops listening until switched off
    "noranges": ("part", "stream"),
    "everything": ("part", "stream"),   # 200 with the whole file, though it says it takes ranges
    "wronglength": ("part", "stream"),  # by=n bytes too long (negative: too short)
    "short": ("part", "stream"),        # at=n: the file ends there
    "paging": LISTINGS,    # mode=ignored|nototal|wrongtotal|samepage
    "picture": ("photo",),  # kind=huge|empty|giant|html
    "hostile": LISTINGS,   # kind=ids|titles|nesting|key|numbers|redirect
    "stranger": ("identity", "root"),
    "decision": ("decision",),          # code=2000|3000|4000|convert
    "termination": ("timeline",),
}
ACTIONS = ("revoke", "move")  # happen once, when asked
CHOICES = {
    ("status", "code"): ("401", "498", "422", "429", "500", "503"),
    ("status", "state"): ("genericStartup", "databaseMigration"),
    ("paging", "mode"): ("ignored", "nototal", "wrongtotal", "samepage"),
    ("picture", "kind"): ("huge", "empty", "giant", "html"),
    ("hostile", "kind"): ("ids", "titles", "nesting", "key", "numbers", "redirect"),
    ("decision", "code"): ("2000", "3000", "4000", "convert"),
}
REQUIRED = (("status", "code"), ("paging", "mode"), ("picture", "kind"), ("hostile", "kind"), ("decision", "code"))
NUMBERS = ("delay", "jitter", "bits", "retry", "bytes", "seconds", "by", "at", "after", "next")
KNOWS = {  # the parameters of each fault; the rest know none
    "slow": ("delay", "jitter", "bits"), "status": ("code", "retry", "state"), "close": ("bytes",), "reset": ("bytes",),
    "silent": ("seconds", "bytes"), "move": ("seconds",), "wronglength": ("by",), "short": ("at",), "paging": ("mode", "by"),
    "picture": ("kind",), "hostile": ("kind",), "decision": ("code",),
}
SCOPE = ("path", "next", "after", "role")  # which requests; the listener itself (gone, move) and "revoke" have none
UNSCOPED = ACTIONS + ("gone",)


class Faults:
    def __init__(self):
        self.lock = threading.Lock()
        self.active = []

    def check(self, name, params):
        """An error text, or None."""
        if name not in FAULTS and name not in ACTIONS:
            return "no such fault: " + str(name)
        for key, value in params.items():
            if key not in KNOWS.get(name, ()) + (() if name in UNSCOPED else SCOPE):
                return "%s does not know %s" % (name, key)
            if key in NUMBERS:
                try:
                    good = math.isfinite(float(value)) and (key != "next" or float(value) >= 1)
                except ValueError:
                    good = False
                if not good:
                    return "not a number for %s: %s" % (key, value)
            elif key == "role" and value not in ("server", "tv"):
                return "role must be server or tv"
            elif key == "role" and value == "tv" and FAULTS[name] and params.get("kind") != "redirect":
                return "%s is a fault of the media server" % name
            elif key == "path" and not value.startswith("/"):
                return "path must begin with /"
            elif (name, key) in CHOICES and value not in CHOICES[(name, key)]:
                return "%s must be one of %s" % (key, ", ".join(CHOICES[(name, key)]))
        for fault, key in REQUIRED:
            if name == fault and key not in params:
                return "%s needs %s=" % (fault, key)
        if name == "slow" and not set(params) & set(KNOWS["slow"]):
            return "slow needs delay=, jitter= or bits="
        return None

    def add(self, name, params):
        role = params.get("role")  # the media server, unless plex.tv is named or meant
        if role is None:
            role = "tv" if name == "status" and params["code"] in ("498", "422", "429") else "server"
        entry = {"name": name, "params": params, "role": role, "path": params.get("path"),
                 "after": int(float(params.get("after", 0))), "next": int(float(params["next"])) if "next" in params else None}
        with self.lock:
            self.active.append(entry)

    def clear(self, name=None):
        with self.lock:
            self.active = [f for f in self.active if name is not None and f["name"] != name]

    def has(self, name):
        with self.lock:
            return any(f["name"] == name for f in self.active)

    def take(self, role, kind, path):
        """The faults that apply to this request, {name: params}; counts "after" and "next" down."""
        found = {}
        with self.lock:
            for f in self.active:
                kinds = FAULTS[f["name"]]
                if f["name"] == "gone" or f["role"] != role:
                    continue
                if kinds and kind not in kinds and not (f["params"].get("kind") == "redirect"):
                    continue
                wanted = f["path"]
                if wanted and not (path.startswith(wanted[:-1]) if wanted.endswith("*") else path == wanted):
                    continue
                if f["after"] > 0:
                    f["after"] -= 1
                    continue
                if f["next"] is not None:
                    f["next"] -= 1
                found[f["name"]] = f["params"]
            self.active = [f for f in self.active if f["next"] is None or f["next"] > 0]
        return found

    def listing(self):
        with self.lock:
            return [{"name": f["name"], "role": f["role"], **f["params"]} for f in self.active]
