import CDisc
import Foundation

/// Command-line views of the disc support:
///   Reel --disc-probe PATH       → the guarded helper's check (prints one line of JSON; exit 0 only when the structure parsed)
///   Reel --disc-info PATH [--title N] → what Reel sees on a disc: kind, name, titles, streams, chapters, protection, decode path
@MainActor
enum DiscReport {
    static func runIfRequested(_ args: [String]) -> Bool {
        if let i = args.firstIndex(of: "--disc-probe"), i + 1 < args.count {
            probe(URL(fileURLWithPath: args[i + 1]))
        }
        if let i = args.firstIndex(of: "--disc-dump"), i + 2 < args.count {
            dump(URL(fileURLWithPath: args[i + 1]), to: URL(fileURLWithPath: args[i + 2]), title: args.firstIndex(of: "--title").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil })
        }
        if let i = args.firstIndex(of: "--disc-info"), i + 1 < args.count {
            let title = args.firstIndex(of: "--title").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil }
            info(URL(fileURLWithPath: args[i + 1]), title: title)
        }
        return false
    }

    /// The helper process: parse the structure, print what was found. A crash or a hang here is caught by the parent.
    static func probe(_ url: URL) -> Never {
        // A crash of the libraries ends only this process, and quietly: otherwise macOS opens a "Problem Report for Reel" while Reel runs on.
        for signal in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] { Darwin.signal(signal) { _ in _exit(70) } }
        guard var source = DiscDetector.detect(url) else { print("{\"titles\":0}"); exit(0) }
        var report = DiscProbeReport(kind: source.kind, label: nil, titles: 0)
        if source.kind == nil, let found = DiscDetector.classify(image: source.root) {
            source.kind = found.kind
            report.kind = found.kind
            report.label = found.label
        }
        switch source.kind {
        case .dvd:
            if let structure = try? DVDStructure(path: source.root.path) { report.titles = structure.titles().count }
        case .bluray:
            // A protected disc is not looked into (BlurayDisc): it passes as a disc here, and opening it says in plain words why it does not play.
            if BlurayDisc.isProtected(root: source.root.path) {
                report.titles = 1
            } else if let bd = try? BlurayDisc.open(source.root.path) {
                report.titles = BlurayStream.listTitles(bd).count
                bd_close(bd)
            }
        case nil:
            break
        }
        let data = (try? JSONEncoder().encode(report)) ?? Data("{\"titles\":0}".utf8)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
        exit(report.titles > 0 ? 0 : 3)
    }

    static func info(_ url: URL, title: Int?) -> Never {
        guard let detected = DiscDetector.detect(url) else { print("not a disc: \(url.path)"); exit(2) }
        do {
            DiscGuard.helperExecutable = nil
            let source = try DiscGuard.resolve(detected)
            guard let kind = source.kind else { print("not a disc: \(url.path)"); exit(2) }
            if let title { DiscSelection.set(DiscSelection.Choice(title: title), for: source) }
            let stream: DiscStream
            switch kind {
            case .dvd: stream = try DVDStream(source: source, mode: .title(title ?? 0))
            case .bluray: stream = try BlurayStream(source: source, playlist: title)
            }
            defer { stream.close() }
            print("disc: \(kind.libraryLabel) · \(stream.layout.discName) · \(source.origin.rawValue)")
            print("protection: none found")
            if let dvd = stream as? DVDStream {
                let menus = dvd.menus
                let names = [menus.root ? "disc menu" : nil, menus.title ? "title menu" : nil, menus.goUp ? "go up" : nil].compactMap { $0 }
                print("menus: " + (names.isEmpty ? "none" : names.joined(separator: ", ")))
            }
            print("titles:")
            for t in stream.titles {
                let flags = [t.isMain ? "main" : nil, t.caution.map { "not offered first: \($0)" }].compactMap { $0 }.joined(separator: ", ")
                print(String(format: "  %@  %@  %d chapters  %d angles  %@", t.label, Self.clock(t.duration), t.chapterCount, t.angleCount, flags))
            }
            let layout = stream.layout
            print("playing: \(layout.title.label) · \(Self.clock(layout.duration))")
            for s in layout.streams {
                var line = "  \(s.kind.rawValue) \(s.codec) id=0x\(String(s.streamID, radix: 16))"
                if let l = s.language { line += " lang=\(l)" }
                if s.channels > 0 { line += " \(s.channels)ch" }
                if s.width > 0 { line += " \(s.width)x\(s.height)" }
                if let d = s.dynamicRange { line += " \(d)" }
                if s.isForced { line += " forced" }
                print(line)
            }
            print("chapters: " + layout.chapters.map { String(format: "%.2f", $0.start) }.joined(separator: " "))
            exit(0)
        } catch {
            print("failed: \(error.localizedDescription)")
            exit(1)
        }
    }

    /// `--disc-dump PATH OUT [--title N]`: writes the byte stream the demuxer would be fed (to check it against the disc's own files).
    static func dump(_ url: URL, to out: URL, title: Int?) -> Never {
        do {
            DiscGuard.helperExecutable = nil
            guard let stream = try DiscRouter.openStream(for: url, interrupt: IOInterruptToken()) else { print("not a disc"); exit(2) }
            defer { stream.close() }
            FileManager.default.createFile(atPath: out.path, contents: nil)
            let handle = try FileHandle(forWritingTo: out)
            var buffer = [UInt8](repeating: 0, count: 32768)
            var total = 0
            let token = IOInterruptToken()
            while true {
                let n = buffer.withUnsafeMutableBufferPointer { stream.read(into: $0.baseAddress!, capacity: 32768, interrupt: token) }
                if n <= 0 { break }
                try handle.write(contentsOf: buffer[0..<n])
                total += n
            }
            try handle.close()
            print("wrote \(total) bytes")
            exit(0)
        } catch {
            print("failed: \(error.localizedDescription)")
            exit(1)
        }
    }

    static func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }
}
