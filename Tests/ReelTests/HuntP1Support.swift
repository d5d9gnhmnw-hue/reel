import CFFmpeg
import Foundation
import XCTest
@testable import Reel

/// Lane P1: small films with one damaged number in them. All generated, nothing of a person's.
enum P1 {
    /// Four seconds of H.264 with sound, in clusters of half a second (each begins with a key picture's group or in the middle of one, as FFmpeg cuts them).
    static func film(_ name: String = "film.mkv", in folder: URL, bPictures: Int = 0, sound: [String] = ["-c:a", "aac"], soundFrom: Double = 0) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-itsoffset", "\(soundFrom)", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
                       "-t", "4", "-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "veryfast", "-g", "25", "-keyint_min", "25", "-sc_threshold", "0", "-bf", "\(bPictures)",
                       "-pix_fmt", "yuv420p"] + sound + ["-cluster_time_limit", "500", "-y", url.path])
        return url
    }

    /// `film` with `time` (milliseconds) as the time of one cluster, or with `pictureLasts` as the length of the first key picture from that cluster on.
    /// Without its index unless `indexed`, and without its length when a recording was cut off.
    static func damaged(_ film: URL, cluster which: Int, time: Int64? = nil, pictureLasts: Int64? = nil, keepsLength: Bool = true, indexed: Bool = false) throws -> URL {
        let file = try AdvO1Case.MKV(film)
        var body: [UInt8] = [], n = 0, lasts = pictureLasts
        func big(_ v: Int64) -> [UInt8] { (0..<8).reversed().map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
        // The index in front of the clusters, with their new places.
        var places: [Int: Int] = [:], indexAt: Int?
        func index() -> [UInt8] {
            let points = file.all(0x1C53_BB6B).flatMap(file.kids).filter { $0.id == 0xBB }.map { point -> [UInt8] in
                let kids = file.kids(point), track = kids.first { $0.id == 0xB7 }!, entries = file.kids(track)
                let old = file.segment.body.lowerBound + Int(file.number(entries.first { $0.id == 0xF1 }!))
                return AdvO1Case.el([0xBB], AdvO1Case.el([0xB3], file.bytes(kids.first { $0.id == 0xB3 }!))
                                    + AdvO1Case.el([0xB7], AdvO1Case.el([0xF7], file.bytes(entries.first { $0.id == 0xF7 }!)) + AdvO1Case.el([0xF1], big(Int64(places[old] ?? 0)))))
            }
            return AdvO1Case.el([0x1C, 0x53, 0xBB, 0x6B], points.flatMap { $0 })
        }
        for part in file.parts where ![0x114D_9B74, 0x1C53_BB6B, 0xEC, 0x1254_C367].contains(part.id) {
            if part.id == 0x1F43_B675 {
                if indexed, indexAt == nil { indexAt = body.count; body += index() }
                places[part.at] = body.count
            }
            guard part.id == 0x1F43_B675 || part.id == 0x1549_A966 else { body += file.data[part.at..<part.end]; continue }
            var inner: [UInt8] = []
            for kid in file.kids(part) where ![0xBF, 0xA7, 0xAB].contains(kid.id) && (keepsLength || kid.id != 0x4489) {
                if kid.id == 0xE7 {
                    inner += AdvO1Case.el([0xE7], n == which ? time.map(big) ?? file.bytes(kid) : file.bytes(kid))
                    n += 1
                } else if kid.id == 0xA3, n > which, let length = lasts, case var block = file.bytes(kid), block[0] == 0x81, block[3] & 0x80 != 0 {
                    // The same key picture as a block with a length of its own.
                    block[3] = 0
                    inner += AdvO1Case.el([0xA0], AdvO1Case.el([0xA1], block) + AdvO1Case.el([0x9B], big(length)))
                    lasts = nil
                } else { inner += file.data[kid.at..<kid.end] }
            }
            body += AdvO1Case.el(Array(file.data[part.at..<part.at + 4]), inner)
        }
        XCTAssertGreaterThan(n, which, "the test film has too few clusters")
        XCTAssertNil(lasts, "no key picture from that cluster on")
        if let indexAt { let new = index(); body.replaceSubrange(indexAt..<indexAt + new.count, with: new) }
        let url = film.deletingLastPathComponent().appendingPathComponent("damaged-\(UUID().uuidString.prefix(6)).mkv")
        try Data(Array(file.data[..<file.segment.at]) + AdvO1Case.el([0x18, 0x53, 0x80, 0x67], body)).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        if indexed { let cues = try AdvO1Case.MKV(url).wrongCues(); XCTAssertEqual(cues.wrong, 0); XCTAssertGreaterThan(cues.all, 2, "the test film has no index") }
        return url
    }

    /// An undamaged transport stream of four seconds with two pictures in each of its packets. Only the first of the two has a time, as in many broadcasts.
    static func twoPicturesInEachPacket(in folder: URL, bPictures: Int) throws -> URL {
        let plain = folder.appendingPathComponent("plain\(bPictures).ts"), url = folder.appendingPathComponent("pairs\(bPictures).ts")
        try X5.ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25", "-t", "4", "-c:v", "libx264", "-preset", "veryfast", "-g", "25", "-keyint_min", "25", "-sc_threshold", "0",
                       "-bf", "\(bPictures)", "-x264-params", "b-pyramid=0", "-pix_fmt", "yuv420p", "-y", plain.path])
        var bytes = [UInt8](try Data(contentsOf: plain)), pictures = 0
        for at in stride(from: 0, to: bytes.count, by: 188) where bytes[at + 1] & 0x40 != 0 {
            let hasField = bytes[at + 3] & 0x20 != 0
            let body = at + 4 + (hasField ? 1 + Int(bytes[at + 4]) : 0)
            guard body + 9 < at + 188, Array(bytes[body..<body + 4]) == [0, 0, 1, 0xE0] else { continue }
            pictures += 1
            guard pictures % 2 == 0 else { continue }
            // The second picture goes on in the packet of the first: its header becomes filling.
            let end = body + 9 + Int(bytes[body + 8])
            bytes[at + 1] &= ~0x40
            bytes[at + 3] |= 0x20
            for i in (hasField ? body : at + 6)..<end { bytes[i] = 0xFF }
            if !hasField || bytes[at + 4] == 0 { bytes[at + 5] = 0 }
            bytes[at + 4] = UInt8(end - at - 5)
        }
        XCTAssertEqual(pictures, 100, "one packet for each picture was expected")
        try Data(bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path)
        let times = try ffprobe(["-select_streams", "v:0", "-show_entries", "packet=pts,dts", "-of", "csv=p=0", url.path]).split(separator: "\n")
        XCTAssertEqual(times.count, 100)
        XCTAssertEqual(times.filter { $0.hasPrefix("N/A,N/A") }.count, 50, "every second picture has no time")
        let whole = try ffprobe(["-count_frames", "-select_streams", "v:0", "-show_entries", "stream=nb_read_frames", "-of", "csv=p=0", url.path])
        XCTAssertEqual(whole.split(whereSeparator: \.isWhitespace).first, "100", "the file is undamaged")
        return url
    }

    static func ffprobe(_ args: [String]) throws -> String {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe")
        p.arguments = ["-v", "error"] + args
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// The times of the pictures that can be decoded, in the order they are shown.
    static func pictures(_ url: URL) throws -> [Double] {
        try ffprobe(["-select_streams", "v:0", "-show_entries", "frame=pts_time", "-of", "csv=p=0", url.path]).split(separator: "\n").compactMap { Double($0.prefix { $0 != "," }) }
    }

    /// Pictures after `start` that do not follow the one before by a 25th of a second: a picture moved out of its place is shown in the wrong order.
    static func unevenAfter(_ start: Double, _ pictures: [Double]) -> Int {
        zip(pictures, pictures.dropFirst()).filter { $0 > start && abs($1 - $0 - 0.04) > 0.003 }.count
    }

    /// Where the last sound packet begins.
    static func soundEnd(_ url: URL) throws -> Double {
        try ffprobe(["-select_streams", "a:0", "-show_entries", "packet=pts_time", "-of", "csv=p=0", url.path]).split(separator: "\n").compactMap { Double($0.prefix { $0 != "," }) }.max() ?? 0
    }

    /// Times no film has: far past the end of the number, and far below zero (a cluster's time is read as a signed number).
    static let wild: [Int64] = [1_000_000_000_000_000_000, -8_200_000_000_000_000_000]
}
