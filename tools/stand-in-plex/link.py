"""Lane V206: the way between the server and the Mac. One rate for everything that goes over it, a round trip, new connections that begin slowly, and holes.
Asked for at /stand-in/link?bits=&rtt=ms&hole=seconds ; everything 0: the loopback as it is."""
import select
import socket
import threading
import time

FIRST = 14600  # what a connection may send before the first answer comes back


class Link:
    def __init__(self):
        self.lock = threading.Lock()
        self.bits = self.rtt = 0.0
        self.free = self.closed_until = 0.0

    def set(self, bits=None, rtt=None, hole=None):
        with self.lock:
            if bits is not None:
                self.bits = float(bits)
            if rtt is not None:
                self.rtt = float(rtt) / 1000
            if hole is not None:
                self.closed_until = time.monotonic() + float(hole)

    def slot(self, size):
        """When these bytes will have arrived."""
        with self.lock:
            now = time.monotonic()
            begin = max(now, self.free, self.closed_until)
            self.free = begin + (size * 8 / self.bits if self.bits else 0)
            return self.free

    def open(self):
        return time.monotonic() >= self.closed_until


class Way:
    """One connection on the link: how much it may send in a round trip, and when it last did."""

    def __init__(self, link):
        self.link, self.window, self.sent, self.since, self.last = link, FIRST, 0, 0.0, None

    def before_answer(self):
        """The request goes there and the first byte comes back; a new connection had to be made first."""
        trips = 2 if self.last is None else 1
        if self.last is None or time.monotonic() - self.last > 1:
            self.window, self.sent = FIRST, 0
        self.last = self.since = time.monotonic()
        return trips * self.link.rtt

    def until(self, size):
        link = self.link
        now = time.monotonic()
        if link.rtt and link.bits and self.window < 2 * link.bits * link.rtt / 8:
            if self.sent >= self.window:
                wait = self.since + link.rtt
                self.window, self.sent, self.since = self.window * 2, 0, max(now, wait)
                if wait > now:
                    time.sleep(wait - now)
            self.sent += size
        self.last = max(time.monotonic(), link.slot(size))
        return self.last
