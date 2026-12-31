"""Versions, parts and streams of a title, on top of the files that are served."""
import os

# What Reel's own fixtures hold (looked at with ffprobe). A file the test names and that is not here is taken for h264/aac.
KNOWN = {
    "pattern-h264-aac.mkv": dict(video="h264", audio="aac", seconds=6.021, subtitle=True),
    "pattern-h264-aac.mp4": dict(video="h264", audio="aac", seconds=6.0),
    "hdr10-pq.mkv": dict(video="hevc", audio="aac", seconds=6.021, depth=10, trc="smpte2084"),
    "hdr10-pq.mp4": dict(video="hevc", audio="aac", seconds=6.0, depth=10, trc="smpte2084"),
    "dv-p81-rpu.mkv": dict(video="hevc", audio=None, seconds=1.958, depth=10, trc="smpte2084", dovi=8, size=(640, 360), fps=24),
    "pattern-hevc10-ac3-vorbis.mkv": dict(video="hevc", audio="ac3", seconds=6.021, depth=10, channels=6),
    "hlg.mkv": dict(video="hevc", audio="aac", seconds=6.021, depth=10, trc="arib-std-b67"),
    "pattern-av1-opus.mkv": dict(video="av1", audio="opus", seconds=6.008),
}
DEFAULT = list(KNOWN)
KNOWN["way.mkv"] = dict(video="h264", audio="aac", seconds=60.0, subtitle=True, size=(1280, 720), fps=25, channels=2)   # made by HuntK207WayTests
# lane V206
for _kind in ("mkv", "mp4"):
    KNOWN["hunt10." + _kind] = dict(video="h264", audio="aac", seconds=120.0, subtitle=True, size=(1920, 1080), fps=25, channels=2)
    KNOWN["hunt2." + _kind] = dict(video="h264", audio="aac", seconds=60.0, subtitle=True, size=(1920, 1080), fps=25, channels=2)
    KNOWN["hunt4k." + _kind] = dict(video="hevc", audio="aac", seconds=60.0, subtitle=True, size=(3840, 2160), fps=25, channels=2, depth=10)
STAMP = 1700000000
TYPES = {"mkv": "video/x-matroska", "mp4": "video/mp4", "m4v": "video/mp4", "mov": "video/quicktime", "webm": "video/webm",
         "ts": "video/mp2t", "avi": "video/x-msvideo", "srt": "application/x-subrip", "vtt": "text/vtt", "ass": "text/x-ssa"}


def size_of(path):
    """0 for a film that was taken away while the server runs (Tests: HuntV206)."""
    return os.path.getsize(path) if os.path.exists(path) else 0


class Media:
    def __init__(self, files, subtitle, real_durations):
        fixtures = os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", "..", "Fixtures")
        paths = files or [os.path.join(fixtures, name) for name in DEFAULT]
        self.files = [os.path.abspath(p) for p in paths]
        self.subtitle = os.path.abspath(subtitle or os.environ.get("V206_SUBTITLE") or os.path.join(fixtures, "pattern.srt"))
        self.real_durations = real_durations
        for path in self.files + [self.subtitle]:
            if not os.path.isfile(path):
                raise SystemExit("no such file: " + path)

    def layout(self, number):
        """[[file, ...parts], ...versions] of film or episode `number`. Every 10th has two versions, every 100th two parts."""
        first = number % len(self.files)
        if number % 100 == 50:
            return [[first, first]]
        if number % 10 == 5:
            return [[first], [(first + 2) % len(self.files)]]
        return [[first]]

    def file_of_part(self, number, version, part):
        layout = self.layout(number)
        if version < len(layout) and part < len(layout[version]):
            return self.files[layout[version][part]]
        return None

    def has_outside_subtitle(self, number):
        return number % 3 == 0

    def info(self, file_number):
        return KNOWN.get(os.path.basename(self.files[file_number]), dict(video="h264", audio="aac", seconds=6.0))

    def running_time(self, number, invented):
        """What film or episode `number` says (ms): with --real-durations the sum of its first version's files."""
        if not self.real_durations:
            return invented
        return sum(int(self.info(f)["seconds"] * 1000) for f in self.layout(number)[0])

    def lengths(self, parts, duration):
        """The running time of each part; together that of the version."""
        if self.real_durations:
            return [int(self.info(f)["seconds"] * 1000) for f in parts]
        each = duration // len(parts)
        return [each] * (len(parts) - 1) + [duration - each * (len(parts) - 1)]

    def versions(self, rating_key, number, duration, with_streams):
        out = []
        for v, parts in enumerate(self.layout(number)):
            path = self.files[parts[0]]
            info = self.info(parts[0])
            lengths = self.lengths(parts, duration)
            container = os.path.splitext(path)[1][1:].lower()
            width, height = info.get("size", (1280, 720))
            media = {"id": int(rating_key) * 10 + v, "duration": sum(lengths), "container": container,
                     "bitrate": int(size_of(path) * 8 / info["seconds"] / 1000), "width": width, "height": height,
                     "videoResolution": str(height), "videoCodec": info["video"], "videoFrameRate": "%dp" % info.get("fps", 30),
                     "videoProfile": "main 10" if info.get("depth") == 10 else "main" if info["video"] != "h264" else "high",
                     "Part": []}
            if info["audio"]:
                media.update(audioCodec=info["audio"], audioChannels=info.get("channels", 1))
            for p, file_number in enumerate(parts):
                part_id = int(rating_key) * 100 + v * 10 + p
                file = self.files[file_number]
                name = "file." + container
                piece = {"id": part_id, "key": "/library/parts/%d/%d/%s" % (part_id, STAMP, name),
                         "file": "/stand-in/media/%s.%s" % (rating_key, container), "size": size_of(file),
                         "duration": lengths[p], "container": container}
                if with_streams:
                    piece["Stream"] = self.streams(part_id, number, info)
                media["Part"].append(piece)
            out.append(media)
        return out

    def streams(self, part_id, number, info):
        """`selected` is what this person has chosen on the server: mostly the first sound and no subtitle, not always (README)."""
        width, height = info.get("size", (1280, 720))
        hdr = info.get("trc") is not None
        video = {"id": part_id * 100, "streamType": 1, "index": 0, "codec": info["video"], "default": True,
                 "bitDepth": info.get("depth", 8), "chromaSubsampling": "4:2:0", "width": width, "height": height,
                 "frameRate": float(info.get("fps", 30)), "colorPrimaries": "bt2020" if hdr else "bt709",
                 "colorTrc": info.get("trc", "bt709"), "colorSpace": "bt2020nc" if hdr else "bt709",
                 "displayTitle": "Video"}
        if info.get("dovi"):
            # not documented: the DOVI names are python-plexapi's (api.md 4.1)
            video.update(DOVIPresent=True, DOVIProfile=info["dovi"], DOVILevel=6, DOVIVersion="1.0")
        streams = [video]
        if info["audio"]:
            # not documented: "channels" is not in api.md's list of stream fields
            chosen = {"id": part_id * 100 + 1, "streamType": 2, "index": 1, "codec": info["audio"], "default": True,
                      "channels": info.get("channels", 1), "language": "English",
                      "languageCode": "eng", "displayTitle": "English", "samplingRate": 48000}
            streams.append(chosen)
            if info.get("channels") == 6:
                second = {"id": part_id * 100 + 2, "streamType": 2, "index": 2, "codec": "vorbis", "language": "Deutsch",
                          "languageCode": "deu", "displayTitle": "Deutsch", "channels": 2}
                streams.append(second)
                if number % 16 == 13:
                    chosen = second
            chosen["selected"] = True
        if info.get("subtitle"):
            streams.append({"id": part_id * 100 + 3, "streamType": 3, "index": len(streams), "codec": "srt",
                            "language": "English", "languageCode": "eng", "displayTitle": "English"})
            if number % 16 == 8:
                streams[-1]["selected"] = True
        if self.has_outside_subtitle(number):
            extension = os.path.splitext(self.subtitle)[1][1:]
            streams.append({"id": part_id * 100 + 90, "streamType": 3, "codec": extension, "language": "Deutsch",
                            "languageCode": "deu", "displayTitle": "Deutsch (External)",
                            "key": "/library/streams/%d.%s" % (part_id * 100 + 90, extension)})
            if number % 12 == 9:
                streams[-1]["selected"] = True
            elif number % 12 == 3:
                # not documented: "forced" is not in api.md's list of stream fields (python-plexapi)
                streams[-1].update(selected=True, forced=True, displayTitle="Deutsch Forced (External)")
        return streams


def chapters_and_markers(duration, episode):
    """not documented: chapter and marker shapes are from open source (python-plexapi, api.md 4.6)."""
    at = lambda share: int(duration * share)
    chapters = [{"id": i + 1, "index": i + 1, "tag": "Chapter %d" % (i + 1), "startTimeOffset": at(i / 3),
                 "endTimeOffset": at((i + 1) / 3)} for i in range(3)]
    markers = []
    if episode:
        markers.append({"id": 1, "type": "intro", "startTimeOffset": at(0.1), "endTimeOffset": at(0.2)})
    # The spec lists "credit", its example says "credits": both are sent.
    markers.append({"id": 2, "type": "credits" if episode else "credit", "startTimeOffset": at(0.9),
                    "endTimeOffset": duration, "final": True})
    return chapters, markers
