# Stand-in for Plex

A Plex media server and plex.tv, invented, on 127.0.0.1 only. For tests and measurements. Standard library only; it
contacts nothing. It is written from the documentation, so it can be wrong in the same way as Reel: only a real server
settles that.

## Start by hand

    python3 -I tools/stand-in-plex/stand_in.py

It prints one line of JSON: `server` and `tv` (two random ports), `accountToken`, `serverToken`, `machineIdentifier`
and, with TLS, the certificate files. It ends when the process that started it is gone, after `--seconds`, or on a
normal stop (Control-C, kill).

| Option | |
|---|---|
| `--seed N` | which world (default 1); the same seed gives the same one |
| `--media FILE` | served as media parts, repeatable (default: eight files of `Fixtures/`) |
| `--subtitle FILE` | the outside subtitle (default `Fixtures/pattern.srt`) |
| `--real-durations` | films and episodes say the running time of their file (default: invented, 70 to 180 minutes); places, chapters and sorting follow |
| `--tls full` / `--tls missing-link` | https for the media server, throwaway certificates (root, link, issuer, leaf; `missing-link` does not send the link) |
| `--seconds N` | time limit (default 900) |
| `--parent PID` | watch this process in place of the one that started it |

    curl -H 'Accept: application/json' -H 'X-Plex-Token: STAND-IN-TOKEN-2' -H 'X-Plex-Container-Start: 0' \
         -H 'X-Plex-Container-Size: 5' http://127.0.0.1:PORT/library/sections/1/all

The media server answers 401 without its current token (except `/identity`) and 406 to JSON paths without
`Accept: application/json`. Calls that carry the account token there are counted.

## The world

20,000 films (ids 100000...), 400 shows (200000...) with 50,000 episodes (4000000...), show 200000 with 1,000 of them;
seasons 3000000 + show x 100 + number. Every 10th title has two versions, every 100th two parts, every 3rd an outside
subtitle. Some titles are very long, empty, without a poster or "damaged" (fields of the wrong type: films
`i % 1999 == 17`). Pictures are PNG in the asked size, each title its own colors.

Every 7th film and show was watched long ago. Continue Watching holds eight films and three episodes with a place, and two
shows whose next episode is due (one of them after a whole season). All dates end in December 2025, so that nothing
depends on the clock: what is new comes with `/stand-in/add`.

Lists are as short as in the documentation's samples: streams (and people) are only in `/library/metadata/{ids}` and in the
decision. What this person has chosen on the server (`selected`), by the title's number, with the default files:

| Number | Chosen |
|---|---|
| most | the first sound, no subtitle |
| `% 16 == 13` (100029) | the second sound, German |
| `% 16 == 8` (100008) | the subtitle inside the file, English |
| `% 12 == 9` (100009) | the outside subtitle, German |
| `% 12 == 3` (100003) | the same, marked as forced |

A filter, an operator, an order or a `type` that this server does not know is answered with 400, never with a list that
looks right. It knows the operators of api.md 3.4, but not `push`, `pop`, `or`, `limit` and `group`.

## Control (both ports; the tv port never goes away)

`/stand-in/counts`, `/stand-in/requests?last=50` (headers included), `/stand-in/reset`, `/stand-in/claim` (approves a
sign-in code; `?id=` for one), `/stand-in/add`, `/stand-in/fault?...`. Control calls are neither counted nor faulted.

`/stand-in/add?kind=movie` puts a new title into the library, dated now, and raises the library's `contentChangedAt`.
`kind=episode` adds to the last show; `title=`, `days=n` (that long ago) and `count=n` (the first is the newest). The answer
names the rating keys in `added`.

`peakAtOnce` is about the media server only: the most requests it had in hand together. When answers are quick, that can be
fewer than the client had under way. Prove a limit ("never more than six") with `slow&delay=20`: then the number is exact.
`conversions` counts requests to start a conversion. `trap` counts visits to
"another host" (`http://localhost:<tv>/stand-in/trap`), where hostile answers and redirects point.

## Faults

`/stand-in/fault?fault=NAME&...`; `fault=off` clears all, `fault=off&name=NAME` one. Scope, for every fault but `gone`,
`move` and `revoke`: `path=/exact` or `path=/prefix*`, `next=n` (only the next n), `after=n` (let n pass first),
`role=server|tv`. `next` and `after` count only requests the fault can touch.

A fault is about the media server unless `role=tv` is said: `slow&delay=300` leaves plex.tv quick. (Status 498, 422 and
429 are the other way round.) A name, parameter or role that would do nothing is refused with 400.

| Fault | Parameters | Touches |
|---|---|---|
| `slow` | `delay=ms`, `jitter=ms`, `bits=per second` | all |
| `status` | `code=401,498,422,429,503`; `retry=s`; `state=genericStartup,databaseMigration` | all; 498, 422, 429 are plex.tv's unless `role=server` |
| `revoke` | none: a new server token at once, the old one gets 401 | action |
| `close`, `reset` | `bytes=n` (after n bytes of the body; without it, no answer) | all |
| `silent` | `seconds=60`, `bytes=n` | all |
| `move` | `seconds=n` until it listens on the new port | action |
| `gone` | none; back on the same port with `off`, on another one with `move`. Of `gone`, `move` and `off` the last one asked holds | media server |
| `noranges` | 200 and the whole file, `Accept-Ranges: none` | parts, subtitles |
| `everything` | 200 and the whole file, though it says it takes ranges | parts, subtitles |
| `wronglength` | `by=n`: it takes the file for n bytes longer (negative: shorter) than it is. The total is wrong, and an answer up to the end promises more than comes (negative: stops before the end) | parts, subtitles |
| `short` | `at=n`: the file ends there (default: half) | parts, subtitles |
| `paging` | `mode=ignored,nototal,wrongtotal,samepage`; `by=n` | lists |
| `picture` | `kind=huge` (10 MB), `empty`, `giant` (20,000 x 20,000), `html` | pictures |
| `hostile` | `kind=ids,titles,nesting,key,numbers,redirect` | lists and titles; `redirect` all |
| `stranger` | another `machineIdentifier` | `/identity`, `/` |
| `decision` | `code=2000,3000,4000,convert` | the decision |
| `termination` | the timeline's answer ends the playback | timeline |

## Assumed because not documented

Marked `not documented` in the code.

- The list of `/api/v2/resources` (python-plexapi); only the connection fields are from the spec.
- Sign-out: `DELETE /api/v2/users/signout` (python-plexapi). The fields of `/api/v2/user` are not read from anywhere.
- Where `Type`, `Filter` and `Sort` sit in a library's detail; the fields of a filter; of `/media/providers`.
- Chapters and markers, and the parameters that ask for them (python-plexapi); Dolby Vision's `DOVI*` names.
- The stream field `channels`; the values of `Part.decision`.
- `removeFromContinueWatching` as `PUT ?ratingKey=` (open source).
- Range answers on `Part.key`; the unit of `updated` (seconds); a place alone never marks a title watched.
- Pictures are PNG also when `format=jpg` is asked; preview pictures (`indexes/sd/{ms}`) are PNG too.
- Watched and started filters are `unwatched=1` and `inProgress=1`; a show is unwatched while one episode is, and in progress
  when it was begun and is not at its end. Filters for people are `director`, `writer` and `actor` (python-plexapi).
- `/:/scrobble` and `/:/unscrobble` with a season or a show mark all its episodes: the documentation names no kind.
- Continue Watching lists the next episode of a show, without a place, when the last one is finished.
- The `key` of a hub: here `/hubs/continueWatching/items` and, for a search, the library's own list with a `title` filter.
- The fields of a person (`id`, `tag`, and `role` for the character), `studio`, and `forced` at a stream (python-plexapi).
- An encoded comma in a filter's value is part of the text; a bare one means "or".
