"""Watched marks and places: what the invented world starts with, and what requests changed."""
import threading
import time

from world import EPISODE_BASE, EPOCH, FILM_BASE, FILMS, mix

# films stopped part way, newest first; and the first episodes of the first shows
STARTED = (2, 11, 23, 37, 53, 71, 97, 101)
# shows whose last watched episode is finished, so that the next one is due: a whole first season, and two episodes
FINISHED = ((4, None), (5, 2))


def watched_at_start(number):
    """Every seventh film and show was watched long ago."""
    return number % 7 == 3


class Marks:
    def __init__(self, world):
        self.world = world
        self.lock = threading.Lock()
        self.changed = {}  # rating key -> (place ms, times watched, when)
        self.hidden = set()  # taken out of Continue Watching
        self.start = {}
        # Watched episodes of each show, kept up to date: a page of shows needs them all.
        self.seen = [world.episode_count(s) if watched_at_start(s) else 0 for s in range(len(world.shows))]
        for rank, i in enumerate(i for i in STARTED if i < len(world.films)):
            film = world.films[i]
            self.start[str(FILM_BASE + i)] = (film["duration"] * (rank + 2) // 12, 0, EPOCH - rank * 86400)
        for show in range(min(3, len(world.shows))):
            first = world.first_episode[show]
            self._begin(show, 3, EPOCH - show * 36000)
            self.start[str(EPISODE_BASE + first + 3)] = (world.episode(first + 3)["duration"] // 3, 0, EPOCH - show * 7200 - 100)
        for show, count in ((s, c) for s, c in FINISHED if s < len(world.shows)):
            self._begin(show, count or world.season_size[show], EPOCH - show * 40000)

    def _begin(self, show, count, when):
        """The first `count` episodes were watched, the last of them at `when` less an hour."""
        first = self.world.first_episode[show]
        for n in range(count):
            self.start[str(EPISODE_BASE + first + n)] = (0, 1, when - (count - n) * 3600)
        self.seen[show] += count

    def _get(self, rating_key):
        found = self.changed.get(rating_key) or self.start.get(rating_key)
        if found:
            return found
        n = int(rating_key)
        film = FILM_BASE <= n < FILM_BASE + FILMS and watched_at_start(n - FILM_BASE)
        if film or n >= EPISODE_BASE and watched_at_start(self.world.show_of(n - EPISODE_BASE)):
            return (0, 1, EPOCH - mix(n) % (200 * 86400))
        return (0, 0, 0)

    def get(self, rating_key):
        with self.lock:
            return self._get(rating_key)

    def _set(self, rating_key, value):
        before = self._get(rating_key)[1]
        self.changed[rating_key] = value
        n = int(rating_key)
        if n >= EPISODE_BASE:
            self.seen[self.world.show_of(n - EPISODE_BASE)] += bool(value[1]) - bool(before)

    def place(self, rating_key, place, when=None):
        with self.lock:
            self._set(rating_key, (place, self._get(rating_key)[1], int(when or time.time())))
            self.hidden.discard(rating_key)

    def watched(self, rating_key, yes):
        with self.lock:
            count = self._get(rating_key)[1]
            self._set(rating_key, (0, count + 1 if yes else 0, int(time.time()) if yes else 0))

    def hide(self, rating_key):
        with self.lock:
            self.hidden.add(rating_key)

    def started_shows(self):
        """Numbers of the shows with an episode that was stopped part way."""
        with self.lock:
            keys = [int(k) for k in set(self.start) | set(self.changed) if self._get(k)[0] > 0]
        return {self.world.show_of(n - EPISODE_BASE) for n in keys if n >= EPISODE_BASE}

    def continuing(self):
        """Rating keys with a place, and the next episode of a show whose last one is finished; the last watched first."""
        with self.lock:
            found, last, busy = [], {}, set()
            for key in set(self.start) | set(self.changed):
                place, watched, when = self._get(key)
                show = self.world.show_of(int(key) - EPISODE_BASE) if int(key) >= EPISODE_BASE else None
                if place > 0:
                    found.append((-when, key))
                    busy.add(show)
                elif watched and show is not None:
                    last[show] = max(last.get(show, (0, 0)), (when, int(key)))
            # not documented: whether a real server lists the next episode here, before it was begun
            for show, (when, number) in last.items():
                following = str(number + 1)
                if show not in busy and number + 1 - EPISODE_BASE < self.world.first_episode[show + 1] and not self._get(following)[1]:
                    found.append((-when, following))
            return [key for _, key in sorted(found) if key not in self.hidden]
