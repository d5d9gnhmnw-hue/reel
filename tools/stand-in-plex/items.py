"""Titles as the documentation names their fields (api.md 3.3).

`detail` is None in a list; for the title's own page it names the extras that were asked for. Only the page has streams and
people: the documentation's samples of lists have no Stream, and whether a list names people is not documented.
"""
from media import chapters_and_markers
from world import EPISODE_BASE, FILM_BASE, GENRES, SEASON_BASE, SECOND, SHOW_BASE, person, pick

TYPE_NUMBERS = {"movie": 1, "show": 2, "season": 3, "episode": 4}


class Items:
    def __init__(self, world, marks, media):
        self.world, self.marks, self.media = world, marks, media

    def _marked(self, item):
        place, watched, when = self.marks.get(item["ratingKey"])
        if place:
            item["viewOffset"] = place
        if watched:
            item["viewCount"] = watched
        if when:
            item["lastViewedAt"] = when
        return item

    def _common(self, kind, rating_key, source):
        path = "/library/metadata/" + rating_key
        return {"ratingKey": rating_key, "key": path, "type": kind, "title": source["title"], "titleSort": source["titleSort"],
                "year": source["year"], "addedAt": source["addedAt"], "updatedAt": source["updatedAt"],
                "summary": "An invented %s about %s." % (kind, source["title"] or "nothing"),
                "contentRating": source["contentRating"], "rating": source["rating"],
                "Genre": [{"id": source["genre"], "tag": GENRES[source["genre"] - 1]}],
                "thumb": "%s/thumb/%d" % (path, source["updatedAt"]), "art": "%s/art/%d" % (path, source["updatedAt"])}

    def _people(self, item, source):
        """Who made it, and what is said beside it."""
        h = source["hash"]
        # not documented: the entries' fields are taken to be a Genre's; "role" (the character) is python-plexapi's name.
        tags = lambda numbers: [{"id": n + 1, "tag": person(n)} for n in numbers]
        directors, writers, cast = map(tags, self.world.credits(source))
        for k, tag in enumerate(cast):
            tag["role"] = "The %s Keeper" % pick(SECOND, h, 3 * k)
        item.update({name: people for name, people in (("Director", directors), ("Writer", writers), ("Role", cast)) if people})
        if item["type"] != "episode":
            item["tagline"] = "Every %s has its %s." % (pick(SECOND, h, 11).lower(), pick(SECOND, h, 23).lower())
            item["studio"] = pick(SECOND, h, 29) + " Pictures"  # not documented: python-plexapi's name

    def _playable(self, item, number, source, detail, episode):
        item["Media"] = self.media.versions(item["ratingKey"], number, source["duration"], detail is not None)
        item["duration"] = source["duration"]
        if detail is not None:
            self._people(item, source)
        for name in detail or ():
            chapters, markers = chapters_and_markers(item["duration"], episode)
            item[name] = chapters if name == "Chapter" else markers
        return self._marked(item)

    def movie(self, i, detail=None):
        source = self.world.films[i]
        item = self._common("movie", str(FILM_BASE + i), source)
        if source["noPoster"]:
            del item["thumb"]
        item = self._playable(item, i, source, detail, False)
        if source["damaged"]:  # wrong types: a client leaves this one out and keeps the rest
            item.update(title=17, year="unknown", duration="long")
        return item

    def show(self, s, detail=None):
        source = self.world.shows[s]
        item = self._common("show", str(SHOW_BASE + s), source)
        item["key"] += "/children"
        item.update(duration=source["duration"], leafCount=self.world.episode_count(s), viewedLeafCount=self.marks.seen[s],
                    childCount=self.world.season_count(s))
        if detail is not None:
            self._people(item, source)
        return item

    def season(self, numbers, detail=None):
        s, number = numbers
        source = self.world.shows[s]
        rating_key = str(SEASON_BASE + s * 100 + number)
        item = self._common("season", rating_key, dict(source, title="Season %d" % number, titleSort="Season %02d" % number))
        episodes = self.world.episodes_of_season(s, number)
        item["key"] += "/children"
        item.update(index=number, parentRatingKey=str(SHOW_BASE + s), parentTitle=source["title"],
                    parentThumb="/library/metadata/%d/thumb/%d" % (SHOW_BASE + s, source["updatedAt"]),
                    leafCount=len(episodes),
                    viewedLeafCount=sum(1 for g in episodes if self.marks.get(str(EPISODE_BASE + g))[1]))
        return item

    def episode(self, g, detail=None):
        source = self.world.episode(g)
        s, number = source["show"], source["season"]
        show = self.world.shows[s]
        item = self._common("episode", str(EPISODE_BASE + g), source)
        stamp = show["updatedAt"]
        item.update(index=source["index"], parentIndex=number, parentRatingKey=str(SEASON_BASE + s * 100 + number),
                    parentTitle="Season %d" % number, grandparentRatingKey=str(SHOW_BASE + s), grandparentTitle=show["title"],
                    parentThumb="/library/metadata/%d/thumb/%d" % (SEASON_BASE + s * 100 + number, stamp),
                    grandparentThumb="/library/metadata/%d/thumb/%d" % (SHOW_BASE + s, stamp),
                    grandparentArt="/library/metadata/%d/art/%d" % (SHOW_BASE + s, stamp))
        return self._playable(item, g, source, detail, True)

    def make(self, kind, number, detail=None):
        return getattr(self, kind)(number, detail)
