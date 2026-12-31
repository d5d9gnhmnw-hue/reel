import AppKit
import CoreGraphics
import Foundation
import MediaPlayer

/// Everything the player knows about the music file that is playing: tags, picture, lyrics, CUE sheet. Lives in `PlayerModel.music`.
struct MusicState {
    var tags = MusicTags([:])
    var art: CoverArt.Art?
    var backdrop: ArtBackdrop?
    var lyrics: Lyrics?
    /// "embedded", or the .lrc file's name.
    var lyricsSource: String?
    var cue: CueSheet?
    var cueSource: String?
    /// The lyrics column of the Now Playing view is open (View ▸ Show Lyrics).
    var showsLyrics = false
    /// A CUE sheet the viewer opened (album.cue): used for the file it names even when the names differ.
    var pendingCue: (sheet: CueSheet, source: String)?
    /// The file whose context this is (a late result for another file is dropped).
    var loadedFor: URL?
    /// The folder the picture was found in, so the next track of the same album keeps it while its own is looked up.
    var artFolder: URL?

    /// The speed the window had before a book set its own; what comes after the book goes back to it.
    var speedBeforeBook: Float?
    /// The speed the window had when this file was opened (the speed of its series is set before anybody knows whether it is a book).
    var speedAtOpen: Float?

    /// The next track, open and waiting (gapless and crossfade).
    var gapless = GaplessSlot()

    var hasLyrics: Bool { lyrics != nil }
}

extension PlayerModel {
    /// Called when a file opens: forget the last file's tags and lyrics; the picture stays while the next file is in the same folder.
    func resetMusic(for url: URL) {
        var next = MusicState()
        next.showsLyrics = MusicPreferences.shared.showsLyrics
        next.gapless = music.gapless
        next.speedBeforeBook = music.speedBeforeBook
        next.speedAtOpen = rate
        if music.artFolder == url.deletingLastPathComponent() { next.art = music.art; next.backdrop = music.backdrop; next.artFolder = music.artFolder }
        music = next
    }

    /// Reads tags (already in the probe), the picture, the lyrics and any CUE sheet of the file that just became ready.
    /// Everything slow runs off the main thread; a result for a file that is no longer open is dropped.
    func loadMusicContext() {
        guard let url, let info, info.isAudioOnly else { return }
        let tags = MusicTags(info.tags)
        music.tags = tags
        music.loadedFor = url
        music.cueSource = nil
        applyLyrics(Lyrics.parse(tags.lyrics ?? ""), source: "embedded", requireStamps: true)
        let generation = loadGeneration
        let hasEmbeddedPicture = info.streams.contains { $0.isAttachedPicture }
        let cueText = tags.cueSheet
        let pending = music.pendingCue
        music.pendingCue = nil
        Task.detached(priority: .utility) {
            let art = CoverArt.load(for: url, hasEmbedded: hasEmbeddedPicture)
            let backdrop = art.flatMap { ArtBackdrop.make(from: $0.image) }
            var found: (CueSheet, String)? = pending.map { ($0.sheet, $0.source) }
            var lyricsFile: (Lyrics, String)?
            if url.isFileURL {
                lyricsFile = Self.sidecarLyrics(for: url)
                if found != nil {
                } else if let side = CueSheet.sidecar(for: url), let data = try? Data(contentsOf: side, options: .mappedIfSafe), let sheet = CueSheet.parse(data: data) {
                    found = (sheet, side.lastPathComponent)
                } else if let cueText, let sheet = CueSheet.parse(cueText) {
                    found = (sheet, "embedded")
                }
            }
            let cue = found
            let lyricsHit = lyricsFile
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation, self.music.loadedFor == url else { return }
                if let art {
                    self.music.art = art
                    self.music.backdrop = backdrop
                    self.music.artFolder = url.deletingLastPathComponent()
                } else {
                    self.music.art = nil
                    self.music.backdrop = nil
                    self.music.artFolder = nil
                }
                if let (lyrics, source) = lyricsHit { self.applyLyrics(lyrics, source: source, requireStamps: false) }
                if let (sheet, source) = cue { self.adoptCue(sheet, source: source) }
                NowPlayingController.shared.update(for: self)
            }
        }
    }

    /// The .lrc file beside a track (same base name, or the only .lrc in the folder named like it), read with the same encoding
    /// detection the CUE parser uses. Blocking: off the main thread.
    nonisolated static func sidecarLyrics(for url: URL) -> (Lyrics, String)? {
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent.lowercased()
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return nil }
        let candidates = entries.filter { $0.pathExtension.lowercased() == "lrc" }
        let hit = candidates.first { $0.deletingPathExtension().lastPathComponent.lowercased() == base }
            ?? candidates.first { $0.deletingPathExtension().lastPathComponent.lowercased().hasPrefix(base + ".") }
        guard let hit, let data = try? Data(contentsOf: hit, options: .mappedIfSafe), data.count <= 512 * 1024, let text = CueSheet.text(from: data) else { return nil }
        let lyrics = Lyrics.parse(text)
        return lyrics.lines.isEmpty && lyrics.plain.isEmpty ? nil : (lyrics, hit.lastPathComponent)
    }

    /// Lyrics from the file's tag (or an .lrc file): synced lines become a subtitle track named "Lyrics" (so the Subtitles menu, the
    /// transcript panel and the highlight all work as for any subtitle), plain text shows as a page in the Now Playing view.
    func applyLyrics(_ lyrics: Lyrics, source: String, requireStamps: Bool) {
        guard !lyrics.plain.isEmpty || lyrics.isSynced else { return }
        music.lyrics = lyrics
        music.lyricsSource = source
        guard lyrics.isSynced, let url else { return }
        let id = "lyrics:\(url.absoluteString)"
        guard !externalSubtitles.contains(where: { $0.id == id }) else { return }
        let track = SubtitleTrack()
        track.add(lyrics.cues(trackDuration: duration > 0 ? duration : nil))
        externalSubtitles.append(ExternalSubtitle(id: id, url: url, track: track, title: "Lyrics"))
    }

    /// A CUE sheet for the file that is open: its tracks become the file's chapters, so Next / Previous Chapter, the chapter menu and
    /// the timeline marks work, and the Now Playing view shows the title and artist of the track playing.
    func adoptCue(_ sheet: CueSheet, source: String) {
        let name = url?.lastPathComponent
        let ownFile = sheet.files.first(where: { ($0 as NSString).lastPathComponent.caseInsensitiveCompare(name ?? "") == .orderedSame })
            ?? (sheet.files.count == 1 ? sheet.files.first : nil)
        guard let ownFile else { return }
        let list = ChapterList.normalized(sheet.chapters(forFile: ownFile, duration: duration), duration: duration)
        guard list.count > 1 else { return }
        music.cue = sheet
        music.cueSource = source
        chapters = list
    }

    // MARK: What the Now Playing view and the system card show

    /// The CUE track playing now, when the open file has a sheet.
    var currentCueTrack: CueSheet.Track? {
        guard let cue = music.cue, let index = currentChapterIndex, chapters.indices.contains(index) else { return nil }
        let name = url?.lastPathComponent ?? ""
        let ownFile = cue.files.first(where: { ($0 as NSString).lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }) ?? (cue.files.count == 1 ? cue.files.first : nil)
        // The chapter list is sorted and merged, so the track is found by where the chapter starts, not by its position.
        return CueSheet.track(forChapterStart: chapters[index].start, in: cue, file: ownFile)
    }

    /// What a station says it plays now; the tags it began with are those of its first song.
    fileprivate var stationSong: String? { _ = stationTitles; return Self.streamTitle(for: url) }
    var musicTitle: String { currentCueTrack?.title ?? stationSong ?? music.tags.title ?? title }
    var musicArtist: String? { stationSong != nil ? nil : currentCueTrack?.performer ?? music.cue?.performer ?? music.tags.artist ?? music.tags.albumArtist }
    var musicAlbum: String? { stationSong != nil ? nil : music.cue?.title ?? music.tags.album }
    /// "Track 3 of 9 · 2024".
    var musicDetail: String? {
        guard stationSong == nil else { return nil }
        var tags = music.tags
        if let cue = currentCueTrack, let sheet = music.cue {
            tags.track = cue.number
            tags.trackTotal = sheet.tracks.count
            tags.year = tags.year ?? sheet.date.flatMap { MusicTags.year(from: $0) }
            tags.disc = nil
        }
        return tags.detailLine
    }
    var musicFormatLine: String? { info.flatMap(MusicFormat.line(for:)) }
}

extension PlayerModel: ReplayGainSource {
    var replayGain: ReplayGainInfo {
        var gain = music.tags.replayGain
        if gain.isEmpty, let info { gain = MusicTags(info.tags).replayGain }
        if gain.isEmpty, let cue = music.cue {
            gain = ReplayGainInfo(trackGain: MusicTags.decibels(cue.rem["replaygain_album_gain"]), trackPeak: MusicTags.number(cue.rem["replaygain_album_peak"]),
                                  albumGain: MusicTags.decibels(cue.rem["replaygain_album_gain"]), albumPeak: MusicTags.number(cue.rem["replaygain_album_peak"]))
        }
        return gain
    }
}

/// The system's Now Playing card for music: title, artist, album, track number and the picture.
@MainActor
enum MusicNowPlaying {
    /// macOS tells artwork objects apart by identity: a new one is encoded and sent again, and this is called every second.
    private static var made: (image: CGImage, artwork: MPMediaItemArtwork)?

    static func apply(to info: inout [String: Any], model: PlayerModel) {
        info[MPMediaItemPropertyTitle] = model.musicTitle
        if let artist = model.musicArtist { info[MPMediaItemPropertyArtist] = artist } else { info[MPMediaItemPropertyArtist] = nil }
        if let album = model.musicAlbum { info[MPMediaItemPropertyAlbumTitle] = album }
        if model.stationSong == nil {   // (a station's tags are those of its first song)
            if let genre = model.music.tags.genre { info[MPMediaItemPropertyGenre] = genre }
            if let track = model.currentCueTrack?.number ?? model.music.tags.track { info[MPMediaItemPropertyAlbumTrackNumber] = track }
            if let total = model.music.cue?.tracks.count ?? model.music.tags.trackTotal { info[MPMediaItemPropertyAlbumTrackCount] = total }
        }
        if let image = model.music.art?.image {
            if made?.image !== image {
                let size = CGSize(width: image.width, height: image.height)
                made = (image, MPMediaItemArtwork(boundsSize: size) { _ in NSImage(cgImage: image, size: size) })
            }
            info[MPMediaItemPropertyArtwork] = made?.artwork
        }
    }
}

extension PlayerModel {
    /// Opening a .cue file: one audio file → that file with the sheet's tracks as chapters; several files → the files as a playlist.
    func openCue(_ cue: FileLook.Cue, autoplay: Bool) {
        if cue.sheet.files.count == 1 {
            open(cue.files[0], autoplay: autoplay, word: .known(cue.first[0]))
            music.pendingCue = (cue.sheet, cue.name)
        } else {
            open(cue.files[0], playlist: .explicit(cue.files), autoplay: autoplay, word: .known(cue.first[0]))
        }
    }

    /// Whether the lyrics column replaces the subtitle line at the bottom of the window.
    var showsLyricsColumn: Bool { isAudioOnly && music.showsLyrics && music.hasLyrics }

    func toggleLyrics() {
        music.showsLyrics.toggle()
        MusicPreferences.shared.showsLyrics = music.showsLyrics
    }
}
