import CFFmpeg
import XCTest
@testable import Reel

// MARK: - A drive or share that goes away (audit ENGINES 2)

/// The containers the app opens that FFmpeg reads. Each is made long enough that the demuxer is far from the end when the source dies.
enum E1Containers {
    static let video = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-b:v", "800k", "-g", "30", "-c:a", "aac"]
    static let all: [(name: String, args: [String])] = [
        ("mkv", video), ("webm", ["-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "800k", "-c:a", "libopus"]),
        ("mp4", video), ("mov", video), ("avi", ["-c:v", "mpeg4", "-b:v", "800k", "-c:a", "mp3"]), ("ts", video), ("m2ts", video),
        ("mpg", ["-c:v", "mpeg2video", "-b:v", "800k", "-c:a", "mp2"]), ("flv", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-b:v", "800k", "-c:a", "aac"]),
        ("wmv", ["-c:v", "wmv2", "-b:v", "800k", "-c:a", "wmav2"]), ("nut", video),
        ("ogv", ["-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "800k", "-c:a", "libopus", "-f", "ogg"]),
        ("mka", ["-vn", "-c:a", "flac"]), ("flac", ["-vn", "-c:a", "flac"]), ("wav", ["-vn", "-c:a", "pcm_s16le"]), ("mp3", ["-vn", "-c:a", "libmp3lame"]),
        ("ogg", ["-vn", "-c:a", "libopus"]), ("aiff", ["-vn", "-c:a", "pcm_s16be"]), ("m4a", ["-vn", "-c:a", "aac"]),
    ]

    static func make(_ container: (name: String, args: [String]), seconds: Double = 12) throws -> URL {
        try Fixtures.make("e1-drive.\(container.name)", container.args, seconds: seconds)
    }
}

/// Stands in for the drive: once `dead`, every read and seek of the file answers `code` (EIO).
private enum DeadDrive {
    typealias Read = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32
    typealias Seek = @convention(c) (UnsafeMutableRawPointer?, Int64, Int32) -> Int64
    nonisolated(unsafe) static var read: Read?
    nonisolated(unsafe) static var seek: Seek?
    nonisolated(unsafe) static var dead = false
    nonisolated(unsafe) static var code: Int32 = -5

    static func pull(_ demuxer: Demuxer, code: Int32 = -5) {
        DeadDrive.code = code
        let pb = demuxer.context.pointee.pb!
        read = pb.pointee.read_packet
        seek = pb.pointee.seek
        dead = true
        pb.pointee.read_packet = { opaque, buffer, size in DeadDrive.dead ? DeadDrive.code : DeadDrive.read!(opaque, buffer, size) }
        pb.pointee.seek = { opaque, offset, whence in DeadDrive.dead ? Int64(DeadDrive.code) : DeadDrive.seek!(opaque, offset, whence) }
    }
}

final class HuntE1DriveDemuxerTests: XCTestCase {
    /// Reads until the first answer that is not a packet; then 30 more answers.
    private func answers(of demuxer: Demuxer) -> (first: Int32?, later: [Int32?]) {
        func one() -> Int32? {
            switch demuxer.readPacket() {
            case .packet: return 0
            case .endOfStream: return nil
            case .failure(let code): return code
            }
        }
        var packets = 0
        var first: Int32? = 0
        while first == 0, packets < 100_000 { first = one(); packets += 1 }
        return (first, (0..<30).map { _ in one() })
    }

    /// Every container: a source that goes away is an I/O failure that stays one, never the end of the file.
    func testALostSourceIsNeverTheEndOfTheFile() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        var wrong: [String] = []
        for container in E1Containers.all {
            let url: URL
            do { url = try E1Containers.make(container) } catch { print("E1-DRIVE \(container.name): no fixture"); continue }
            let demuxer = try Demuxer(url: url)
            for _ in 0..<5 { _ = demuxer.readPacket() }
            DeadDrive.pull(demuxer)
            defer { DeadDrive.dead = false }
            let (first, later) = answers(of: demuxer)
            // The reader gives up after 20 failures in a row, so the failure has to repeat.
            let stays = later.allSatisfy { $0 != nil && $0 != 0 && ResilienceWording.isDriveGone(code: $0!) }
            let ok = first != nil && ResilienceWording.isDriveGone(code: first ?? 0) && stays
            print("E1-DRIVE \(container.name): first \(first.map(String.init) ?? "end"), later \(Set(later.map { $0.map(String.init) ?? "end" }))")
            if !ok { wrong.append(container.name) }
        }
        XCTAssertEqual(wrong, [], "these containers call a lost drive the end of the file")
    }

    /// A network share that goes away has other answers than a drive that is pulled: "timed out", "not connected", "stale". They are no end of the film either.
    func testAShareThatTimesOutIsNeverTheEndOfTheFile() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        var wrong: [String] = []
        for container in E1Containers.all where ["mkv", "mp4", "ts", "avi"].contains(container.name) {
            let url = try E1Containers.make(container)
            for code in [ETIMEDOUT, ENOTCONN, ESTALE, EHOSTDOWN, ENETDOWN, ECONNRESET, EAUTH] {
                let demuxer = try Demuxer(url: url)
                for _ in 0..<5 { _ = demuxer.readPacket() }
                DeadDrive.pull(demuxer, code: -code)
                defer { DeadDrive.dead = false }
                let (first, later) = answers(of: demuxer)
                if !([first] + later).allSatisfy({ $0 != nil && $0 != 0 && ResilienceWording.isDriveGone(code: $0!) }) { wrong.append("\(container.name) \(code)") }
            }
        }
        XCTAssertEqual(wrong, [], "these answers of a share are called the end of the file")
    }

    /// A file that really is cut short still ends as before, with no drive message.
    func testACutShortFileStillEnds() throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("e1-cut-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for container in E1Containers.all {
            guard let url = try? E1Containers.make(container) else { continue }
            let data = try Data(contentsOf: url)
            let cut = folder.appendingPathComponent("cut.\(container.name)")
            try data.prefix(data.count * 6 / 10).write(to: cut)
            guard let demuxer = try? Demuxer(url: cut) else { continue }   // an mp4 without its index does not open, as before
            var last: Int32?
            var reads = 0
            var failures = 0
            loop: while reads < 100_000 {
                reads += 1
                switch demuxer.readPacket() {
                case .packet: failures = 0
                case .endOfStream: last = nil; break loop
                case .failure(let code): last = code; failures += 1; if failures > 20 { break loop }
                }
            }
            XCTAssertFalse(last.map { ResilienceWording.isDriveGone(code: $0) } ?? false, "\(container.name): a short file is not a lost drive (\(last ?? 0))")
        }
    }
}

/// The whole player against a small disk image that is pulled while the film plays.
@MainActor
final class HuntE1DriveVolumeTests: XCTestCase {
    private func wait(_ timeout: Double, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !condition() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    private func pulled(_ ext: String, _ args: [String]) async throws {
        try reelSkipUnless(Fixtures.available, "Homebrew ffmpeg needed to build fixtures")
        let local = try Fixtures.make("e1-vol.\(ext)", args, seconds: 90)
        let work = try X5.scratch("e1-vol")
        defer { try? FileManager.default.removeItem(at: work) }
        let made = X5SmallVolume(megabytes: 60, in: work)
        let volume = try XCTUnwrap(made, "no disk image")
        defer { volume.detach() }
        let film = volume.mount.appendingPathComponent("film.\(ext)")
        let next = volume.mount.appendingPathComponent("next.\(ext)")
        try FileManager.default.copyItem(at: local, to: film)
        try FileManager.default.copyItem(at: local, to: next)
        let prefs = Preferences(defaults: MemoryDefaults())
        prefs.autoLoadSubtitles = false
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(film, playlist: Playlist.explicit([film, next]))
        await wait(15) { model.status == .ready && model.currentTime > 7 }
        try reelSkipUnless(model.status == .ready && model.currentTime > 7, "the film did not start")
        XCTAssertEqual(model.engineKind, .extended)
        volume.detach()
        await wait(20) { if case .failed = model.status { true } else { model.reachedEnd || model.url?.lastPathComponent == "next.\(ext)" } }
        print("E1-VOL \(ext): status \(model.status) reachedEnd \(model.reachedEnd) url \(model.url?.lastPathComponent ?? "-") saved \(prefs.savedPosition(for: film) ?? -1)")
        XCTAssertEqual(model.status, .failed(ResilienceWording.driveGone), ext)
        XCTAssertFalse(model.reachedEnd, "\(ext): the film did not finish")
        XCTAssertEqual(model.url?.lastPathComponent, "film.\(ext)", "the playlist does not move on")
        XCTAssertGreaterThan(prefs.savedPosition(for: film) ?? -1, 5, "\(ext): the place is kept")
    }

    func testAPulledDiskDoesNotEndAnMKV() async throws {
        try await pulled("mkv", E1Containers.video)
    }

    func testAPulledDiskDoesNotEndAWebM() async throws {
        try await pulled("webm", ["-c:v", "libvpx", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "800k", "-c:a", "libopus"])
    }
}
