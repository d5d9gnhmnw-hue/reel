import AVFoundation
import Foundation

/// `Reel --chapters FILE`: the chapters of a file as each engine reads them, after cleaning, so they can be checked
/// without opening a window. One block for the extended reader (FFmpeg) and one for the native one (AVFoundation).
enum ChapterReport {
    static func lines(for url: URL) async -> [String] {
        var out: [String] = ["file: \(url.lastPathComponent)"]
        do {
            let info = try MediaProbe.probe(url)
            out.append("extended (FFmpeg): \(info.chapters.count) chapter\(info.chapters.count == 1 ? "" : "s"), duration \(TimeFormatting.clock(info.duration, forceHours: info.duration >= 3600))")
            out += describe(info.chapters)
        } catch {
            out.append("extended (FFmpeg): could not read the file (\(error.localizedDescription))")
        }
        let asset = AVURLAsset(url: url)
        do {
            let duration = (try? await asset.load(.duration).seconds) ?? 0
            let groups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages)
            var raw: [ChapterInfo] = []
            for group in groups {
                var title: String?
                for item in group.items where item.commonKey == .commonKeyTitle { title = try? await item.load(.stringValue) }
                let end = group.timeRange.end.seconds
                raw.append(ChapterInfo(start: group.timeRange.start.seconds, end: end.isFinite ? end : group.timeRange.start.seconds, title: title))
            }
            let list = ChapterList.normalized(raw, duration: duration.isFinite ? duration : 0)
            out.append("native (AVFoundation): \(list.count) chapter\(list.count == 1 ? "" : "s") (\(raw.count) before cleaning)")
            out += describe(list)
        } catch {
            out.append("native (AVFoundation): cannot open this container, so the extended engine plays it (\(error.localizedDescription))")
        }
        return out
    }

    static func describe(_ chapters: [ChapterInfo]) -> [String] {
        chapters.enumerated().map { index, chapter in
            "  \(index + 1). \(TimeFormatting.clock(chapter.start, forceHours: true)) – \(TimeFormatting.clock(chapter.end, forceHours: true))  \(chapter.displayTitle(index: index))\(chapter.title == nil ? " (untitled)" : "")"
        }
    }

    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--chapters"), i + 1 < args.count else { return false }
        let url = URL(fileURLWithPath: args[i + 1])
        Task { @MainActor in
            print(await lines(for: url).joined(separator: "\n"))
            exit(0)
        }
        return true
    }
}
