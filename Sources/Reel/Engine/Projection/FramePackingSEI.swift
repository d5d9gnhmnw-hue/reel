import CFFmpeg
import Foundation

/// Finds the frame packing arrangement SEI message of H.264 and HEVC (payload type 45): the stream itself says whether its pictures hold two eyes
/// side by side or over each other, and which eye comes first. Many 3D files carry only this (no container tag). Read from the first few packets,
/// no decoding; runs once at open on the detection's background task, and only for a file nothing else has described.
enum FramePackingSEI {
    struct Arrangement: Equatable {
        enum Kind: Equatable { case sideBySide, topBottom, other }
        var kind: Kind
        /// The right eye comes first in the picture (content interpretation 2).
        var rightFirst: Bool
    }

    /// Packets read at most, and bytes: a 3D file repeats the message with every key frame, so the first ones are enough.
    static let maxPackets = 40
    static let maxBytes = 4 << 20

    // MARK: Bitstream parsing (pure, tested on its own)

    /// The NAL units of one packet: Annex B (start codes) or length-prefixed with `lengthSize` bytes.
    static func nalUnits(in data: [UInt8], lengthSize: Int) -> [ArraySlice<UInt8>] {
        var units: [ArraySlice<UInt8>] = []
        guard data.count > 4 else { return units }
        let annexB = (data[0] == 0 && data[1] == 0 && data[2] == 1) || (data[0] == 0 && data[1] == 0 && data[2] == 0 && data[3] == 1)
        if annexB {
            var starts: [(code: Int, payload: Int)] = []
            var i = 0
            while i + 3 <= data.count {
                if data[i] == 0, data[i + 1] == 0, data[i + 2] == 1 { starts.append((i, i + 3)); i += 3 } else { i += 1 }
            }
            for (n, s) in starts.enumerated() {
                var end = n + 1 < starts.count ? starts[n + 1].code : data.count
                while end > s.payload, data[end - 1] == 0 { end -= 1 }
                if end > s.payload { units.append(data[s.payload..<end]) }
            }
        } else if (1...4).contains(lengthSize) {
            var p = 0
            while p + lengthSize <= data.count {
                var size = 0
                for k in 0..<lengthSize { size = (size << 8) | Int(data[p + k]) }
                p += lengthSize
                guard size > 0, p + size <= data.count else { break }
                units.append(data[p..<(p + size)])
                p += size
            }
        }
        return units
    }

    /// The bytes of a NAL unit's payload with the emulation prevention bytes (00 00 03) taken out.
    static func unescaped(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var zeros = 0
        for b in bytes {
            if zeros >= 2, b == 3 { zeros = 0; continue }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }

    /// The arrangement in one NAL unit (an SEI NAL: H.264 type 6, HEVC type 39), nil when it holds none.
    static func arrangement(inNAL nal: ArraySlice<UInt8>, hevc: Bool) -> Arrangement? {
        guard let first = nal.first else { return nil }
        let header = hevc ? 2 : 1
        if hevc { guard (first >> 1) & 0x3f == 39 else { return nil } } else { guard first & 0x1f == 6 else { return nil } }
        let body = unescaped(nal.dropFirst(header))
        var p = 0
        while p + 2 <= body.count {
            var type = 0
            while p < body.count, body[p] == 0xFF { type += 255; p += 1 }
            guard p < body.count else { return nil }
            type += Int(body[p]); p += 1
            var size = 0
            while p < body.count, body[p] == 0xFF { size += 255; p += 1 }
            guard p < body.count else { return nil }
            size += Int(body[p]); p += 1
            guard p + size <= body.count else { return nil }
            if type == 45 { return parse(Array(body[p..<(p + size)])) }
            p += size
            // The RBSP trailing bits end the message list.
            if p < body.count, body[p] == 0x80 { return nil }
        }
        return nil
    }

    /// frame_packing_arrangement_id ue(v), cancel flag, arrangement type u(7), quincunx u(1), content interpretation u(6).
    static func parse(_ payload: [UInt8]) -> Arrangement? {
        var bit = 0
        func read(_ n: Int) -> Int? {
            guard bit + n <= payload.count * 8 else { return nil }
            var v = 0
            for _ in 0..<n { v = (v << 1) | Int((payload[bit >> 3] >> UInt8(7 - (bit & 7))) & 1); bit += 1 }
            return v
        }
        var zeros = 0
        while let b = read(1), b == 0 { zeros += 1; if zeros > 31 { return nil } }
        guard zeros == 0 || read(zeros) != nil else { return nil }
        guard let cancel = read(1), cancel == 0, let type = read(7), read(1) != nil, let interpretation = read(6) else { return nil }
        switch type {
        case 3: return Arrangement(kind: .sideBySide, rightFirst: interpretation == 2)
        case 4: return Arrangement(kind: .topBottom, rightFirst: interpretation == 2)
        default: return Arrangement(kind: .other, rightFirst: false)
        }
    }

    // MARK: Reading a file

    /// Reads the first packets of the video stream `index` of an open file; nil when no message was found.
    static func scan(context: UnsafeMutablePointer<AVFormatContext>, streamIndex index: Int) -> Arrangement? {
        guard let streams = context.pointee.streams, let stream = streams[index] else { return nil }
        let parameters = stream.pointee.codecpar!
        let hevc = parameters.pointee.codec_id == AV_CODEC_ID_HEVC
        guard hevc || parameters.pointee.codec_id == AV_CODEC_ID_H264 else { return nil }
        var lengthSize = 4
        if let extra = parameters.pointee.extradata, parameters.pointee.extradata_size > 22, extra[0] == 1 {
            lengthSize = hevc ? Int(extra[21] & 3) + 1 : Int(extra[4] & 3) + 1
        }
        guard let packet = Packet() else { return nil }
        var seen = 0, bytes = 0
        while seen < maxPackets, bytes < maxBytes, av_read_frame(context, packet.pointer) >= 0 {
            defer { av_packet_unref(packet.pointer) }
            guard packet.streamIndex == index, let data = packet.pointer.pointee.data else { continue }
            let size = Int(packet.pointer.pointee.size)
            seen += 1; bytes += size
            let array = Array(UnsafeBufferPointer(start: data, count: size))
            for nal in nalUnits(in: array, lengthSize: lengthSize) {
                if let found = arrangement(inNAL: nal, hevc: hevc) { return found }
            }
        }
        return nil
    }
}
