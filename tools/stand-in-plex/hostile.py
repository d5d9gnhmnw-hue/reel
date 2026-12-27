"""Answers a broken or unfriendly server might give (PLAN.md 4.1, "hostile data"). The first title of a page stays good."""
import json

from serving import Reply

BAD_IDS = ["../../../secret", "http://stand-in-elsewhere.invalid/x", "100000?X-Plex-Token=x", "100000%00"]
DEEP = "__stand_in_deep__"
NUMBERS = {"__stand_in_1e999__": "1e999", "__stand_in_minus__": "-1e999", "__stand_in_long__": "9" * 40}


def spoil(items, how, trap):
    """Changes some of `items` (title dictionaries) in place. A single title is changed itself."""
    victims = items[1:] or items
    if not victims:
        return
    nth = lambda i: victims[i % len(victims)]
    if how == "ids":
        for i, bad in enumerate(BAD_IDS):
            nth(i).update(ratingKey=bad, key="/library/metadata/" + bad)
    elif how == "titles":
        nth(0)["title"] = "Long " * 20000
        nth(1)["title"] = "Two\nlines\r\n\ttab \u202eright to left\u200f\u0007"
        nth(2)["summary"] = "word " * 20000
    elif how == "nesting":
        nth(0)["Extra"] = DEEP
    elif how == "key":
        victim = nth(0)
        victim.update(key=trap, thumb=trap, art=trap)
        for media in victim.get("Media", []):
            for part in media["Part"]:
                part["key"] = trap
                for stream in part.get("Stream", []):
                    if "key" in stream:
                        stream["key"] = trap
    elif how == "numbers":
        nth(0).update(duration="__stand_in_1e999__", year="__stand_in_minus__")
        nth(1).update(viewOffset="__stand_in_long__", addedAt=-1, index="__stand_in_1e999__")


def reply(container):
    """JSON with the things Python would not write itself."""
    text = json.dumps({"MediaContainer": container})
    if DEEP in text:
        text = text.replace('"%s"' % DEEP, "[" * 10000 + "]" * 10000)
    for marker, number in NUMBERS.items():
        text = text.replace('"%s"' % marker, number)
    return Reply(200, text.encode())
