import AppKit
import Foundation

extension PlayerModel {
    // MARK: Statistics

    /// Rows for the Playback Statistics panel while a music file is open: format, picture, hand-over, ReplayGain.
    var musicStatisticsRows: [(label: String, value: String)] {
        guard isAudioOnly else { return [] }
        var rows: [(String, String)] = []
        if let line = musicFormatLine { rows.append(("Music", line)) }
        if let art = music.art {
            let size = "\(Int(art.originalSize.width))×\(Int(art.originalSize.height))"
            let shown = "\(art.image.width)×\(art.image.height)"
            rows.append(("Cover art", "\(art.source) · \(size)" + (size == shown ? "" : " → \(shown)")))
        } else if music.loadedFor != nil {
            rows.append(("Cover art", "none found"))
        }
        let prefs = MusicPreferences.shared
        var join = prefs.crossfade > 0 ? "Crossfade \(Int(prefs.crossfade)) s" : (prefs.gapless ? "Gapless" : "Off")
        if let last = music.gapless.lastJoin { join += " · last: \(last)" }
        if let skew = music.gapless.lastSkew { join += String(format: " (%+.0f ms)", skew * 1000) }
        if music.gapless.joins > 0 { join += " · \(music.gapless.joins) so far" }
        rows.append(("Track join", join))
        let gain = music.tags.replayGain
        if !gain.isEmpty {
            var parts: [String] = []
            if let t = gain.trackGain { parts.append(String(format: "track %+.1f dB", t)) }
            if let a = gain.albumGain { parts.append(String(format: "album %+.1f dB", a)) }
            // One loudness path: Audio ▸ Normalize Volume reads these same tags (taking the one Audio ▸ Music asks for) and applies the gain; nothing is applied from here.
            let mode = prefs.replayGainMode
            var line = parts.joined(separator: " · ")
            if let db = gain.gainDB(for: mode) {
                let usedOther = (mode == .track && gain.trackGain == nil) || (mode == .album && gain.albumGain == nil)
                line += String(format: " · %@ mode takes %@ %+.1f dB", mode.rawValue, usedOther ? "the other tag," : "its tag,", db)
            }
            let used = preferences.audio.normalizeVolume ? "used by Normalize Volume" : "read; Normalize Volume is off"
            rows.append(("ReplayGain", line + " (\(used))"))
        }
        if let lyrics = music.lyrics { rows.append(("Lyrics", (music.lyricsSource ?? "") + (lyrics.isSynced ? " · synced, \(lyrics.lines.count) lines" : " · plain"))) }
        if let cue = music.cue { rows.append(("CUE sheet", "\(cue.tracks.count) tracks · \(music.cueSource ?? "")")) }
        return rows
    }

    // MARK: Window size

    /// View ▸ Mini Player: a small window with the picture, the title and the controls.
    func setMiniPlayerSize() {
        guard let window = windowController?.window, !window.styleMask.contains(.fullScreen) else { return }
        window.contentAspectRatio = .zero
        resizeContent(window, to: NSSize(width: 420, height: 270))
    }

    func setStandardMusicSize() {
        guard let window = windowController?.window, !window.styleMask.contains(.fullScreen) else { return }
        window.contentAspectRatio = .zero
        resizeContent(window, to: NSSize(width: 640, height: 400))
    }

    var isMiniPlayerSize: Bool {
        guard let window = windowController?.window else { return false }
        return window.contentRect(forFrameRect: window.frame).width <= 480
    }

    private func resizeContent(_ window: NSWindow, to size: NSSize) {
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let clamped = NSSize(width: max(window.minSize.width, min(size.width, screen.width)), height: max(window.minSize.height, min(size.height, screen.height)))
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: clamped))
        frame.origin = NSPoint(x: window.frame.midX - frame.width / 2, y: window.frame.maxY - frame.height)
        frame.origin.x = max(screen.minX, min(frame.origin.x, screen.maxX - frame.width))
        frame.origin.y = max(screen.minY, min(frame.origin.y, screen.maxY - frame.height))
        window.setFrame(frame, display: true, animate: false)
    }

    // MARK: Shuffle whole albums

    /// With Shuffle on and Shuffle Whole Albums chosen, the queue plays whole albums in track order, albums in random order.
    /// Every song is opened for its tags, so that happens in its drive's line: a share that takes its time or is gone never holds the window, and
    /// the order arrives when the tags have (the queue is shuffled by song until then).
    func applyAlbumShuffle() {
        guard MusicPreferences.shared.shuffleByAlbum, playlist.isShuffled, playlist.count > 1, MusicOrder.isAllAudio(playlist.items), playlist.count <= MusicOrder.maxFiles else { return }
        let items = playlist.items, rest = playlist.shuffleQueue
        guard let first = rest.first else { return }
        let answer = DriveQuestions.ask(about: first.path) { () -> [URL] in
            let deadline = Date().addingTimeInterval(MusicOrder.timeLimit)
            var generator = SystemRandomNumberGenerator()
            return MusicOrder.albumShuffled(rest, tags: { url in
                guard Date() < deadline else { return nil }
                DriveQuestions.looking(at: url)
                return MusicOrder.tags(of: url)
            }, using: &generator)
        }
        if let ordered = answer.now() {
            playlist.replaceShuffleQueue(ordered)
            return
        }
        Task { [weak self] in
            guard let ordered = await answer.later(within: DriveQuestions.limit), let self else { return }
            // Still the same list, shuffled, with nothing to play that the order does not know.
            guard MusicPreferences.shared.shuffleByAlbum, self.playlist.isShuffled, self.playlist.items == items, Set(self.playlist.shuffleQueue).isSubset(of: rest) else { return }
            self.playlist.replaceShuffleQueue(ordered)
        }
    }

    /// With Repeat All and Shuffle on, a finished round starts the next one: the queue is empty when the last song of a round ends. The new round is
    /// grouped by album again when Shuffle Whole Albums is on (it used to be shuffled by song from the second round on).
    func prepareNextShuffleRound() {
        guard MusicPreferences.shared.shuffleByAlbum, playlist.beginNextShuffleRound() else { return }
        applyAlbumShuffle()
    }

    // MARK: Books

    /// A book (M4B, genre audiobook, over two hours of sound) starts at the speed it was last listened at.
    func applyBookSpeed() {
        guard let url, let info else { return }
        guard info.isAudioOnly, BookSpeed.isBook(url: url, info: info, tags: music.tags) else { return restoreSpeedFromBeforeBook() }
        guard MusicPreferences.shared.remembersBookSpeed else { return }
        if music.speedBeforeBook == nil { music.speedBeforeBook = music.speedAtOpen ?? rate }
        if let saved = BookSpeed.speed(for: url), saved != rate { rate = saved }
    }

    /// What comes after a book goes on at the speed from before it. A series' own speed for this file has been set already and wins;
    /// the speed that comes back was not chosen now, so no series takes note of it.
    private func restoreSpeedFromBeforeBook() {
        guard let before = music.speedBeforeBook else { return }
        music.speedBeforeBook = nil
        if preferences.carrySeriesSpeed, seriesCarry?.rate != nil { return }
        applyingSeriesRate = true
        rate = before
        applyingSeriesRate = false
    }

    /// The speed the song after the playing one starts at: the speed from before the book, when a song follows a book.
    func speedForNextSong(_ url: URL, info: MediaInfo) -> Float {
        guard let before = music.speedBeforeBook, !BookSpeed.isBook(url: url, info: info, tags: MusicTags(info.tags)) else { return rate }
        return before
    }

    /// Called when the speed changes: remember it for a book.
    func rememberBookSpeed() {
        guard MusicPreferences.shared.remembersBookSpeed, status == .ready, let url, let info, info.isAudioOnly, BookSpeed.isBook(url: url, info: info, tags: music.tags) else { return }
        BookSpeed.remember(rate, for: url)
    }
}
