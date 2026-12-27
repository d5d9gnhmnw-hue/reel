"""What was asked of the stand-in, so that a test can prove "no conversion", "never more than six", "quiet while idle"."""
import threading
import time
from collections import Counter, deque


class Counts:
    def __init__(self):
        self.lock = threading.Lock()
        self.open = set()
        self.reset()

    def reset(self):
        with self.lock:
            self.kinds = Counter()
            self.total = 0
            self.now = getattr(self, "now", 0)  # requests being answered stay counted across a reset
            self.peak = self.now
            self.canceled = 0
            self.bytes = 0
            self.wrong_token = 0
            self.account_token_at_server = 0
            self.trap = 0
            self.trap_with_token = 0
            self.sessions = {}  # session identifier -> last state on the timeline
            self.last = None
            self.requests = deque(maxlen=500)

    def begin(self, record):
        """`atOnce` is about the media server only. Quick answers can keep the peak below what the client had under way (README)."""
        with self.lock:
            self.kinds[record["kind"]] += 1
            self.total += 1
            self.last = time.monotonic()
            self.requests.append(record)
            self.open.add(id(record))
            if record["role"] == "server":
                self.now += 1
                self.peak = max(self.peak, self.now)

    def end(self, record):
        """May be called twice; the first counts."""
        with self.lock:
            if id(record) not in self.open:
                return
            self.open.discard(id(record))
            self.last = time.monotonic()
            if record["role"] == "server":
                self.now -= 1

    def add(self, name, amount=1):
        with self.lock:
            setattr(self, name, getattr(self, name) + amount)

    def session(self, identifier, state):
        with self.lock:
            self.sessions[identifier] = state

    def summary(self):
        with self.lock:
            return {
                "total": self.total, "kinds": dict(self.kinds), "atOnce": self.now, "peakAtOnce": self.peak,
                "conversions": self.kinds["conversion"], "canceled": self.canceled, "bytes": self.bytes,
                "wrongToken": self.wrong_token, "accountTokenAtServer": self.account_token_at_server,
                "trap": self.trap, "trapWithToken": self.trap_with_token,
                "sessions": len(self.sessions), "openSessions": sorted(k for k, v in self.sessions.items() if v != "stopped"),
                "idle": None if self.last is None else time.monotonic() - self.last,
            }

    def recent(self, count):
        with self.lock:
            return list(self.requests)[-count:] if count > 0 else []
