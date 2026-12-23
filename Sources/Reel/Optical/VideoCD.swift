import CFFmpeg
import Darwin
import Foundation
import os

/// A Video CD or Super Video CD as a folder or mounted volume: MPEGAV/AVSEQ01.DAT … (VCD) or MPEG2/AVSEQ01.MPG … (SVCD), each a track of MPEG video.
enum VideoCD {
    static let maxTracks = 99

    static func detect(_ folder: URL) -> OpticalDisc? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        let lower = Dictionary(names.map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        // The disc root holds MPEGAV (VCD) or MPEG2 (SVCD); a folder opened one level down counts too.
        var candidates: [(VideoCDVariant, URL)] = []
        for variant in [VideoCDVariant.vcd, .svcd] {
            if let name = lower[variant.folder.lowercased()] { candidates.append((variant, folder.appendingPathComponent(name))) }
        }
        if let variant = [VideoCDVariant.vcd, .svcd].first(where: { folder.lastPathComponent.lowercased() == $0.folder.lowercased() }) { candidates.append((variant, folder)) }
        for (variant, dir) in candidates {
            guard let tracks = tracks(in: dir, variant: variant), !tracks.isEmpty else { continue }
            let root = dir == folder && folder.lastPathComponent.lowercased() == variant.folder.lowercased() ? folder.deletingLastPathComponent() : folder
            return OpticalDisc(kind: .videoCD(variant), root: root, name: OpticalMedia.displayText(root.lastPathComponent, fallback: variant.label), tracks: tracks, titleSource: "numbered tracks (Video CDs carry no titles)")
        }
        return nil
    }

    private static func tracks(in dir: URL, variant: VideoCDVariant) -> [OpticalDisc.Track]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        let wanted = variant == .vcd ? "dat" : "mpg"
        var found: [(Int, URL)] = []
        for name in names {
            let url = dir.appendingPathComponent(name)
            let upper = name.uppercased()
            guard url.pathExtension.lowercased() == wanted, upper.hasPrefix("AVSEQ"), OpticalMedia.isPlainFile(url) else { continue }
            let digits = upper.dropFirst(5).dropLast(4)        // AVSEQ + number + ".DAT": nothing else may sit in between
            guard !digits.isEmpty, digits.count <= 3, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(digits), n >= 1 else { continue }
            found.append((n, url))
        }
        found.sort { $0.0 < $1.0 }
        var seen = Set<Int>()
        return found.filter { seen.insert($0.0).inserted }.prefix(maxTracks).map { n, url in
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            // At normal speed a disc delivers 75 sectors a second.
            let seconds = bytes > 0 ? Double(max(0, bytes - 44) / Int64(VCDSectors.rawSize)) / 75 : nil
            return OpticalDisc.Track(number: n, title: "Track \(n)", url: url, seconds: seconds)
        }
    }
}

/// CD-XA sectors: how the data of a Video CD is stored in a file, and how to get the MPEG stream out of it. The parser never trusts the file: every
/// position is bounds-checked against the real size, a sector that does not look like one is replaced by zeros (the MPEG demuxer skips them) and counted.
enum VCDSectors {
    static let rawSize = 2352
    /// Bytes of MPEG data in one Mode 2 Form 2 sector (what a Video CD uses).
    static let payloadSize = 2324
    static let syncPattern: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]

    enum Layout: Equatable {
        /// The file is sectors from `offset` on, `count` of them (a RIFF "CDXA" file, or a raw 2352-byte image).
        case sectors(offset: Int64, count: Int64)
        /// Plain MPEG data (already without the framing): nothing to strip.
        case plain
        case unknown
    }

    /// Looks at the first bytes of a file (`head`) and its size.
    static func layout(head: [UInt8], fileSize: Int64) -> Layout {
        guard fileSize > 0 else { return .unknown }
        if head.count >= 12, Array(head[0..<12]) == syncPattern {
            return .sectors(offset: 0, count: fileSize / Int64(rawSize))
        }
        if head.count >= 12, head[0..<4].elementsEqual([0x52, 0x49, 0x46, 0x46]), head[8..<12].elementsEqual([0x43, 0x44, 0x58, 0x41]) {   // RIFF … CDXA
            var pos = 12
            for _ in 0..<8 {
                guard pos + 8 <= head.count else { break }
                let id = Array(head[pos..<pos + 4])
                let size = Int64(head[pos + 4]) | Int64(head[pos + 5]) << 8 | Int64(head[pos + 6]) << 16 | Int64(head[pos + 7]) << 24
                if id == [0x64, 0x61, 0x74, 0x61] {          // "data"
                    let start = Int64(pos + 8)
                    guard start < fileSize else { return .unknown }
                    let length = min(size, fileSize - start)
                    return .sectors(offset: start, count: max(0, length) / Int64(rawSize))
                }
                pos += 8 + Int(min(size, 1 << 20)) + Int(size & 1)
            }
            return .unknown
        }
        if head.count >= 4, head[0] == 0, head[1] == 0, head[2] == 1, head[3] == 0xBA || head[3] == 0xB3 { return .plain }
        return .unknown
    }

    enum Extracted: Equatable { case data(Range<Int>), damaged }

    /// The MPEG bytes of one raw sector (`sector` holds exactly 2352 bytes): the range of them, or `.damaged` when the sector is not a CD-XA data sector.
    static func extract(_ sector: UnsafeBufferPointer<UInt8>) -> Extracted {
        guard sector.count == rawSize else { return .damaged }
        for (i, b) in syncPattern.enumerated() where sector[i] != b { return .damaged }
        let mode = sector[15]
        if mode == 1 { return .data(16..<2064) }
        guard mode == 2 else { return .damaged }
        // The two copies of the sub-header must agree; the Form 2 bit (0x20) of the sub-mode says how much data there is.
        for i in 0..<4 where sector[16 + i] != sector[20 + i] { return .damaged }
        return sector[18] & 0x20 != 0 ? .data(24..<(24 + payloadSize)) : .data(24..<2072)
    }
}

/// The MPEG stream of a sector file, as a byte source for FFmpeg's MPEG demuxer: reads, seeks and its size follow the stripped data (2324 bytes per sector).
final class VCDSectorSource: @unchecked Sendable {
    private let fd: Int32
    private let layout: VCDSectors.Layout
    private let baseOffset: Int64
    let sectorCount: Int64
    private let interrupt: IOInterruptToken
    private let lock = NSLock()
    private var position: Int64 = 0
    /// Have a lock of their own: `lock` is held while the drive looks for a sector.
    private let counts = OSAllocatedUnfairLock(initialState: (damaged: 0, delivered: Int64(0)))
    private var cache: (index: Int64, data: [UInt8])?

    /// Nil when the file is not a sector file (plain MPEG, anything else, or unreadable).
    init?(url: URL, interrupt: IOInterruptToken) {
        guard url.isFileURL else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { Darwin.close(fd); return nil }
        var head = [UInt8](repeating: 0, count: 64)
        let n = pread(fd, &head, head.count, 0)
        guard n > 0, case .sectors(let offset, let count) = VCDSectors.layout(head: Array(head.prefix(n)), fileSize: Int64(st.st_size)), count > 0 else { Darwin.close(fd); return nil }
        self.fd = fd; layout = .sectors(offset: offset, count: count); baseOffset = offset; sectorCount = count; self.interrupt = interrupt
    }

    deinit { Darwin.close(fd) }

    var damagedSectors: Int { counts.withLock { $0.damaged } }
    var totalBytes: Int64 { sectorCount * Int64(VCDSectors.payloadSize) }
    var deliveredBytes: Int64 { counts.withLock { $0.delivered } }

    /// True when `url` looks like it could be a sector file by name (cheap: nothing is opened for other names).
    static func mightBeSectorFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        return ext == "dat" || ext == "mpg" || ext == "mpeg"
    }

    /// Up to `capacity` MPEG bytes from the read position; 0 at the end.
    func read(into buffer: UnsafeMutablePointer<UInt8>, capacity: Int) -> Int {
        if interrupt.isCancelled { return DiscStreamResult.interrupted }
        lock.lock(); defer { lock.unlock() }
        guard position >= 0, position < totalBytes else { return 0 }
        let index = position / Int64(VCDSectors.payloadSize)
        let within = Int(position % Int64(VCDSectors.payloadSize))
        let data = sectorData(index)
        let n = min(capacity, data.count - within)
        guard n > 0 else { return 0 }
        data.withUnsafeBufferPointer { _ = memcpy(buffer, $0.baseAddress! + within, n) }
        position += Int64(n)
        counts.withLock { $0.delivered += Int64(n) }
        return n
    }

    /// Tests only: called before every read of the disc (a sector the drive cannot get at is stood in for here).
    nonisolated(unsafe) static var beforeRead: (@Sendable () -> Void)?

    /// The 2324 bytes standing for sector `index`: its data, or zeros when the sector is damaged or short.
    private func sectorData(_ index: Int64) -> [UInt8] {
        if let cache, cache.index == index { return cache.data }
        var raw = [UInt8](repeating: 0, count: VCDSectors.rawSize)
        var out = [UInt8](repeating: 0, count: VCDSectors.payloadSize)
        let at = baseOffset + index * Int64(VCDSectors.rawSize)
        Self.beforeRead?()
        let got = pread(fd, &raw, raw.count, at)
        if got == raw.count {
            raw.withUnsafeBufferPointer { buf in
                switch VCDSectors.extract(buf) {
                case .data(let range):
                    let length = min(range.count, VCDSectors.payloadSize)
                    for i in 0..<length { out[i] = buf[range.lowerBound + i] }
                case .damaged:
                    counts.withLock { $0.damaged += 1 }
                }
            }
        } else {
            counts.withLock { $0.damaged += 1 }
        }
        cache = (index, out)
        return out
    }

    func seek(offset: Int64, whence: Int32) -> Int64 {
        if whence & 0x10000 != 0 { return totalBytes }
        lock.lock(); defer { lock.unlock() }
        var target: Int64
        switch whence & ~0x20000 {
        case SEEK_SET: target = offset
        case SEEK_CUR: target = Int64.saturatingSum(position, offset)
        case SEEK_END: target = Int64.saturatingSum(totalBytes, offset)
        default: return -1
        }
        target = min(max(0, target), totalBytes)
        position = target
        return target
    }
}

private let sectorRead: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32 = { opaque, buffer, size in
    guard let opaque, let buffer, size > 0 else { return Int32(truncatingIfNeeded: -22) }
    let n = Unmanaged<VCDSectorSource>.fromOpaque(opaque).takeUnretainedValue().read(into: buffer, capacity: Int(size))
    if n > 0 { return Int32(n) }
    return n == 0 ? Int32(truncatingIfNeeded: REEL_AVERROR_EOF) : Int32(truncatingIfNeeded: n)
}

private let sectorSeek: @convention(c) (UnsafeMutableRawPointer?, Int64, Int32) -> Int64 = { opaque, offset, whence in
    guard let opaque else { return -1 }
    return Unmanaged<VCDSectorSource>.fromOpaque(opaque).takeUnretainedValue().seek(offset: offset, whence: whence)
}

extension VCDSectorSource {
    /// An AVIOContext reading the stripped stream (the caller keeps `self` alive as long as the context lives; free it with `DiscAVIO.free`).
    func makeContext(bufferSize: Int = 64 * 1024) -> UnsafeMutablePointer<AVIOContext>? {
        guard let memory = av_malloc(bufferSize) else { return nil }
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        guard let context = avio_alloc_context(memory.assumingMemoryBound(to: UInt8.self), Int32(bufferSize), 0, opaque, sectorRead, nil, sectorSeek) else {
            av_free(memory)
            return nil
        }
        return context
    }
}
