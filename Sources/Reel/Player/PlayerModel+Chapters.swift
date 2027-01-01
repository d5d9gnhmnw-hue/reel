import Foundation

extension PlayerModel {
    /// Seeks to the start of chapter `index` (zero-based) and says its name.
    func jumpToChapter(_ index: Int) {
        guard chapters.indices.contains(index) else { return }
        seek(to: Self.chapterPlace(chapters[index].start))
        flash(symbol: "list.bullet", text: chapters[index].displayTitle(index: index), spoken: ChapterList.spoken(index: index, in: chapters))
    }

    /// Where a jump to a chapter that begins at `start` goes: two milliseconds into it. MKV keeps picture times in whole milliseconds, and many chapter
    /// lists are cut down to them, so the picture of the new scene can begin up to a millisecond after its chapter, and the system's player wants a place a
    /// little behind it: the last picture of the scene before showed.
    static func chapterPlace(_ start: Double) -> Double { start > 0 ? start + 0.002 : 0 }

    /// The last chapter has no next one: nothing happens (the playlist is not advanced).
    func nextChapter() {
        guard let target = ChapterList.nextTarget(at: displayTime, in: chapters) else { return }
        jumpToChapter(target)
    }

    func previousChapter() {
        guard let target = ChapterList.previousTarget(at: displayTime, in: chapters) else { return }
        jumpToChapter(target)
    }

    var hasChapters: Bool { !chapters.isEmpty }
    /// Next Chapter has nowhere to go.
    var isInLastChapter: Bool { !chapters.isEmpty && currentChapterIndex == chapters.count - 1 }

    /// The chapter shown at `time` on the hover preview.
    func chapterTitle(at time: Double) -> String? {
        guard let index = ChapterList.index(at: time, in: chapters) else { return nil }
        return chapters[index].displayTitle(index: index)
    }

    /// "Chapter 4 of 12, The Heist" for the chapter playing now.
    var chapterSpokenDescription: String? {
        currentChapterIndex.map { ChapterList.spoken(index: $0, in: chapters) }
    }

    /// Statistics row: "4 of 12 · The Heist".
    var chapterStatisticsText: String? {
        guard let index = currentChapterIndex else { return nil }
        return "\(index + 1) of \(chapters.count) · \(chapters[index].displayTitle(index: index))"
    }

    /// Chapters reported by an engine, cleaned for the duration known now.
    func adoptChapters(from engine: PlaybackEngine) {
        let length = duration > 0 ? duration : engine.duration
        let list = ChapterList.normalized(sourceChapters(fromFile: engine.chapters, duration: length) ?? engine.chapters, duration: length)
        if chapters != list { chapters = list }
    }
}
