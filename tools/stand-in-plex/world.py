"""The invented library, made by calculation: the same seed gives the same world, and no file is read."""
import bisect
import os

# Lane XP206: other sizes and a second server, by the environment of the test.
FILMS = int(os.environ.get("XP206_FILMS", 20000))
SHOWS = int(os.environ.get("XP206_SHOWS", 400))
EPISODES = int(os.environ.get("XP206_EPISODES", 50000))
LONG_SHOW = min(1000, EPISODES // 2)  # episodes of show 0
MACHINE, SERVER_NAME = os.environ.get("XP206_MACHINE", "stand-in-machine-0001"), os.environ.get("XP206_NAME", "Stand-in Server")
EPOCH = 1_766_000_000  # "now" of the invented world, so that nothing depends on the clock

FILM_BASE, SHOW_BASE, SEASON_BASE, EPISODE_BASE = 100000, 200000, 3000000, 4000000

FIRST = ("Amber Quiet Hollow Silver Distant Paper Northern Crooked Gentle Iron Velvet Second Winter Glass Copper Lonely "
         "Bright Salt Broken Little Patient Scarlet Open Far Old Sudden Green Hidden Slow White Painted Borrowed").split()
SECOND = ("Harbor Orchard Lantern Meridian Station River Atlas Window Ledger Garden Signal Tower Voyage Letter Summer "
          "Compass Bridge Field Mirror Engine Island Theater Arrow Meadow Parade Kettle Lighthouse Echo Ferry Almanac Kite Quarry").split()
PLACE = "Valmora Ostwick Brinley Tessaro Kaldhaven Morrow Pellington Sorrel".split()
# People: made of syllables that are nobody's name.
GIVEN = "Ada Bo Cleo Dov Edda Finn Gil Hedda Ilse Jory Kaj Lune Milo Nell Odo Pia Quin Rune Suri Tove".split()
NAME_HEADS = "Val Ost Tess Kald Quil Brell Murr Fesk Drav Selk Orv Nimm".split()
NAME_TAILS = "ovar umber ikka aldo enby orrin ettle unda iskane ophel astor eveld".split()
PEOPLE = len(GIVEN) * len(NAME_HEADS) * len(NAME_TAILS)
GENRES = ["Drama", "Comedy", "Documentary", "Thriller", "Animation", "Adventure", "Science Fiction", "Family"]
RATINGS = ["G", "PG", "PG-13", "R"]


def mix(*values):
    """A fixed hash (splitmix64); Python's own differs between runs."""
    x = 0x9E3779B97F4A7C15
    for v in values:
        x = (x ^ v) & 0xFFFFFFFFFFFFFFFF
        x = ((x ^ (x >> 30)) * 0xBF58476D1CE4E5B9) & 0xFFFFFFFFFFFFFFFF
        x = ((x ^ (x >> 27)) * 0x94D049BB133111EB) & 0xFFFFFFFFFFFFFFFF
        x ^= x >> 31
    return x


def pick(words, h, shift):
    return words[(h >> shift) % len(words)]


def person(number):
    rest, given = divmod(number, len(GIVEN))
    return "%s %s%s" % (GIVEN[given], NAME_HEADS[rest // len(NAME_TAILS)], NAME_TAILS[rest % len(NAME_TAILS)])


def sort_title(title):
    return title[4:] if title.startswith("The ") else title


class World:
    def __init__(self, seed, running_time=lambda number, invented: invented):
        """`running_time`: what a film or an episode says in place of the invented one (--real-durations)."""
        self.seed, self.running_time = seed, running_time
        self.gone = set()  # XP206: rating keys that were taken off the server
        self.late = {}  # episodes that arrived later: number -> their own fields
        self.films = [self._film(i) for i in range(FILMS)]
        self.shows = [self._show(s) for s in range(SHOWS)]
        counts = self._episode_counts()
        self.first_episode = [0]
        for n in counts:
            self.first_episode.append(self.first_episode[-1] + n)
        self.season_size = [int(os.environ.get("XP206_SEASON", 50)) if s == 0 else (8, 10, 13)[mix(seed, 9, s) % 3] for s in range(SHOWS)]

    def _name(self, h):
        form = h % 5
        if form == 0:
            return "The %s %s" % (pick(FIRST, h, 8), pick(SECOND, h, 20))
        if form == 1:
            return "%s of %s" % (pick(SECOND, h, 20), pick(PLACE, h, 32))
        return "%s %s" % (pick(FIRST, h, 8), pick(SECOND, h, 20))

    def _common(self, h):
        return {"year": 1950 + (h >> 40) % 77, "addedAt": EPOCH - mix(h, 1) % (3 * 365 * 86400),
                "updatedAt": EPOCH - mix(h, 2) % (90 * 86400), "genre": 1 + mix(h, 3) % len(GENRES),
                "rating": (mix(h, 4) % 90 + 10) / 10, "contentRating": pick(RATINGS, h, 5), "hash": h}

    def _film(self, i):
        h = mix(self.seed, 1, i)
        title = self._name(h)
        if i % 499 == 7:  # a long title
            title = (title + " and the " + self._name(mix(h, 7)) + ", ") * 8
        if i % 997 == 13:  # an empty one
            title = ""
        film = self._common(h)
        film.update(title=title, titleSort=sort_title(title),
                    duration=self.running_time(i, (70 + mix(h, 5) % 110) * 60000 + mix(h, 6) % 60000),
                    noPoster=i % 211 == 5, damaged=i % 1999 == 17)
        return film

    def _show(self, s):
        h = mix(self.seed, 2, s)
        title = "The Long Harbor" if s == 0 else self._name(h)
        show = self._common(h)
        show.update(title=title, titleSort=sort_title(title), duration=(22 + mix(h, 5) % 36) * 60000)
        return show

    def _episode_counts(self):
        rest, others = EPISODES - LONG_SHOW, SHOWS - 1
        if SHOWS < 1:
            return []
        counts = [rest // others + (1 if s < rest % others else 0) for s in range(others)]
        for pair in range(others // 2):  # unequal shows, same total
            d = mix(self.seed, 3, pair) % 60
            counts[2 * pair] += d
            counts[2 * pair + 1] -= d
        return [LONG_SHOW] + counts

    def episode_count(self, s):
        return self.first_episode[s + 1] - self.first_episode[s]

    def season_count(self, s):
        return (self.episode_count(s) + self.season_size[s] - 1) // self.season_size[s]

    def episodes_of_season(self, s, number):
        """Global episode numbers of season `number` (from 1)."""
        start = self.first_episode[s] + (number - 1) * self.season_size[s]
        return range(start, min(start + self.season_size[s], self.first_episode[s + 1]))

    def episode(self, g):
        s = self.show_of(g)
        n = g - self.first_episode[s]
        h = mix(self.seed, 4, g)
        title = self._name(h) if h % 3 else "Episode %d" % (n + 1)
        show = self.shows[s]
        e = self._common(h)
        e.update(title=title, titleSort=sort_title(title), duration=self.running_time(g, show["duration"] + mix(h, 5) % 120000),
                 year=show["year"], show=s, season=n // self.season_size[s] + 1, index=n % self.season_size[s] + 1)
        e.update(self.late.get(g, {}))
        return e

    def show_of(self, g):
        return bisect.bisect_right(self.first_episode, g) - 1

    def arrive(self, kind, title, when):
        """One more film, or one more episode of the last show (episodes are numbered through, so only the end has room)."""
        own = {"addedAt": when, "updatedAt": when}
        if title:
            own.update(title=title, titleSort=sort_title(title))
        if kind == "movie":
            film = self._film(len(self.films))
            film.update(own)
            self.films.append(film)
            return len(self.films) - 1
        g = self.first_episode[-1]
        self.late[g] = own
        self.first_episode[-1] = g + 1
        return g

    def credits(self, record):
        """Numbers of the people of a title: directors, writers, cast. Some titles name nobody."""
        found = record.get("credits")
        if found is None:
            h = record["hash"]
            draw = lambda role, count: list(dict.fromkeys(mix(h, role, k) % PEOPLE for k in range(count)))
            found = ([], [], []) if mix(h, 20) % 13 == 0 else (draw(21, 1 + h % 9 // 8), draw(22, 1 + h % 3), draw(23, 3 + h % 6))
            record["credits"] = found
        return found

    def find(self, rating_key):
        """('movie'|'show'|'season'|'episode', number) or None. A season's number is (show, season)."""
        if not (rating_key.isascii() and rating_key.isdigit() and len(rating_key) < 9):
            return None
        n = int(rating_key)
        if str(n) in self.gone:
            return None
        if FILM_BASE <= n < FILM_BASE + len(self.films):
            return "movie", n - FILM_BASE
        if SHOW_BASE <= n < SHOW_BASE + SHOWS:
            return "show", n - SHOW_BASE
        if SEASON_BASE <= n < SEASON_BASE + SHOWS * 100:
            s, number = divmod(n - SEASON_BASE, 100)
            if 1 <= number <= self.season_count(s):
                return "season", (s, number)
        if EPISODE_BASE <= n < EPISODE_BASE + self.first_episode[-1]:
            return "episode", n - EPISODE_BASE
        return None
