import CFFmpeg
import Foundation

/// How closed captions travel inside a video stream, and where to look for them in one compressed packet.
///
/// Broadcast recordings (and some MP4/MOV files) carry CEA-608/708 captions as ATSC A/53 "cc_data" inside the video itself:
/// an SEI message of type user_data_registered_itu_t_t35 (country 0xB5, provider 0x0031, "GA94", type 0x03) in H.264 and HEVC, or
/// user data (start code 0x000001B2, "GA94", type 0x03) in MPEG-2. Each cc_data triplet is three bytes: a marker/valid/type byte
/// (type 0 = field 1 pair, 1 = field 2 pair, 2 and 3 = CEA-708 packet data) and two data bytes.
///
/// This reads the bytes without decoding any picture, so the zero-copy VideoToolbox path stays untouched. It is bounded: a packet is
/// never read past its end, an SEI is read only up to `maximumSEIBytes`, and a packet that is not what it claims gives nothing.
enum CaptionCarrier: Equatable {
    case h264(nalLengthSize: Int?)     // nil = Annex B (start codes), as in MPEG-TS
    case hevc(nalLengthSize: Int?)
    case vvc(nalLengthSize: Int?)      // H.266: the same SEI message, two-byte NAL header, other type numbers
    case av1                           // ITU-T T.35 metadata OBUs
    case mpeg2                         // ATSC A/53 user data, the DVD form and SCTE 20

    /// The carrier for a video stream, or nil for codecs whose captions this reader does not know.
    static func make(parameters: UnsafeMutablePointer<AVCodecParameters>) -> CaptionCarrier? {
        let p = parameters.pointee
        let extra: [UInt8] = p.extradata != nil && p.extradata_size > 0 ? Array(UnsafeBufferPointer(start: p.extradata, count: Int(p.extradata_size))) : []
        return make(codecID: p.codec_id, extradata: extra)
    }

    static func make(codecID: AVCodecID, extradata: [UInt8]) -> CaptionCarrier? {
        switch codecID {
        case AV_CODEC_ID_H264:
            // avcC: version 1, then the length field's size in the low two bits of byte 4.
            if extradata.count >= 7, extradata[0] == 1 { return .h264(nalLengthSize: Int(extradata[4] & 3) + 1) }
            return .h264(nalLengthSize: nil)
        case AV_CODEC_ID_HEVC:
            if extradata.count >= 23, extradata[0] == 1 { return .hevc(nalLengthSize: Int(extradata[21] & 3) + 1) }
            return .hevc(nalLengthSize: nil)
        case AV_CODEC_ID_VVC:
            // vvcC: five reserved bits, then LengthSizeMinusOne in two bits.
            if extradata.count >= 4 { return .vvc(nalLengthSize: Int((extradata[0] >> 1) & 3) + 1) }
            return .vvc(nalLengthSize: nil)
        case AV_CODEC_ID_AV1:
            return .av1
        case AV_CODEC_ID_MPEG2VIDEO:
            return .mpeg2
        default:
            return nil
        }
    }
}

/// Counts caption data that announced more bytes than its packet holds (cut or flipped bytes): a sound stream never does that.
/// The reader skips such data and goes on; the count goes to the damage total shown in the statistics and the log.
final class CaptionDamageTally {
    var malformed = 0
}

enum CaptionBitstream {
    /// An SEI longer than this is not a caption SEI (a real one is under 150 bytes).
    static let maximumSEIBytes = 4096
    /// cc_count is five bits.
    static let maximumTriplets = 31
    /// An ordinary picture holds its captions in the first few hundred bytes; the scan of a packet gives up after this many NAL units.
    static let maximumNALUnits = 64

    /// Appends the cc_data triplets (3 bytes each, only those marked valid) found in one compressed video packet to `out`.
    /// Returns how many triplets were added.
    @discardableResult
    static func appendTriplets(from data: UnsafeBufferPointer<UInt8>, carrier: CaptionCarrier, to out: inout [UInt8], damage: CaptionDamageTally? = nil) -> Int {
        guard data.count >= 6 else { return 0 }
        switch carrier {
        case .h264(let length): return scanNALUnits(data, lengthSize: length, codec: .h264, to: &out, damage: damage)
        case .hevc(let length): return scanNALUnits(data, lengthSize: length, codec: .hevc, to: &out, damage: damage)
        case .vvc(let length): return scanNALUnits(data, lengthSize: length, codec: .vvc, to: &out, damage: damage)
        case .av1: return scanAV1(data, to: &out, damage: damage)
        case .mpeg2: return scanMPEG2UserData(data, to: &out, damage: damage)
        }
    }

    // MARK: H.264 / HEVC

    enum NALCodec { case h264, hevc, vvc }

    private static func scanNALUnits(_ data: UnsafeBufferPointer<UInt8>, lengthSize: Int?, codec: NALCodec, to out: inout [UInt8], damage: CaptionDamageTally?) -> Int {
        let hevc = codec != .h264
        var added = 0
        var units = 0
        func handle(_ start: Int, _ end: Int) -> Bool {      // false stops the scan
            guard end - start >= (hevc ? 3 : 2) else { return true }
            units += 1
            if units > maximumNALUnits { return false }
            let header = data[start]
            if codec == .hevc {
                let type = Int(header >> 1) & 0x3F
                // Prefix SEI (39) comes before the picture, suffix SEI (40) after it.
                if type == 39 || type == 40 { added += parseSEI(data, from: start + 2, to: end, to: &out, damage: damage) }
                return true
            }
            if codec == .vvc {
                // The type is in the top five bits of the second header byte; prefix SEI is 23, suffix SEI 24.
                let type = Int(data[start + 1] >> 3)
                if type == 23 || type == 24 { added += parseSEI(data, from: start + 2, to: end, to: &out, damage: damage) }
                return true
            }
            let type = Int(header & 0x1F)
            if type == 6 { added += parseSEI(data, from: start + 1, to: end, to: &out, damage: damage) }
            // An SEI belongs before the first slice of its picture: nothing after a slice is looked at.
            return !(type >= 1 && type <= 5)
        }
        if let lengthSize {
            var position = 0
            while position + lengthSize <= data.count {
                var length = 0
                for i in 0..<lengthSize { length = (length << 8) | Int(data[position + i]) }
                position += lengthSize
                guard length > 0, length <= data.count - position else { break }
                if !handle(position, position + length) { break }
                position += length
            }
        } else {
            var position = nextStartCode(data, from: 0)
            while let start = position {
                let next = nextStartCode(data, from: start)
                var end = next.map { $0 - 3 } ?? data.count        // up to the next start code's three bytes
                while end > start, next != nil, end < data.count, data[end - 1] == 0 { end -= 1 }   // a four-byte start code's leading zero
                if !handle(start, max(start, end)) { break }
                position = next
            }
        }
        return added
    }

    /// The index just after the next 00 00 01 at or after `from`, nil when there is none.
    private static func nextStartCode(_ data: UnsafeBufferPointer<UInt8>, from: Int) -> Int? {
        var i = from
        let limit = data.count - 3
        while i <= limit {
            if data[i + 2] > 1 { i += 3; continue }
            if data[i] == 0, data[i + 1] == 0, data[i + 2] == 1 { return i + 3 }
            i += 1
        }
        return nil
    }

    /// Reads the SEI messages of the NAL unit body `data[from..<end]` (emulation-prevention bytes removed first).
    private static func parseSEI(_ data: UnsafeBufferPointer<UInt8>, from: Int, to end: Int, to out: inout [UInt8], damage: CaptionDamageTally?) -> Int {
        guard from < end else { return 0 }
        var rbsp = [UInt8]()
        rbsp.reserveCapacity(min(end - from, maximumSEIBytes))
        var zeros = 0
        var i = from
        while i < end, rbsp.count < maximumSEIBytes {
            let b = data[i]
            if zeros >= 2, b == 3 { zeros = 0; i += 1; continue }
            rbsp.append(b)
            zeros = b == 0 ? zeros + 1 : 0
            i += 1
        }
        var added = 0
        var p = 0
        while p + 2 <= rbsp.count {
            var type = 0
            while p < rbsp.count, rbsp[p] == 0xFF { type += 255; p += 1 }
            guard p < rbsp.count else { break }
            type += Int(rbsp[p]); p += 1
            var size = 0
            while p < rbsp.count, rbsp[p] == 0xFF { size += 255; p += 1 }
            guard p < rbsp.count else { break }
            size += Int(rbsp[p]); p += 1
            // A message longer than the NAL unit that holds it. (An SEI cut at the 4,096-byte reading limit is not damage.)
            guard size <= rbsp.count - p else { if rbsp.count < maximumSEIBytes { damage?.malformed += 1 }; break }
            if type == 4 {                                  // user_data_registered_itu_t_t35
                rbsp.withUnsafeBufferPointer { buffer in
                    added += parseT35(UnsafeBufferPointer(rebasing: buffer[p..<(p + size)]), to: &out, damage: damage)
                }
            }
            p += size
            // The RBSP trailing bits (a single 0x80) end the NAL unit.
            if p < rbsp.count, rbsp[p] == 0x80, p + 1 >= rbsp.count { break }
        }
        return added
    }

    /// country 0xB5, provider 0x0031, "GA94", type 0x03, then the cc_data.
    private static func parseT35(_ payload: UnsafeBufferPointer<UInt8>, to out: inout [UInt8], damage: CaptionDamageTally?) -> Int {
        guard payload.count >= 9, payload[0] == 0xB5, payload[1] == 0x00, payload[2] == 0x31,
              payload[3] == 0x47, payload[4] == 0x41, payload[5] == 0x39, payload[6] == 0x34, payload[7] == 0x03 else { return 0 }
        return parseCCData(UnsafeBufferPointer(rebasing: payload[8...]), to: &out, damage: damage)
    }

    /// The part after user_data_type_code 0x03: flags (process_cc_data_flag 0x40, cc_count in the low five bits), one em_data byte,
    /// then cc_count triplets.
    private static func parseCCData(_ bytes: UnsafeBufferPointer<UInt8>, to out: inout [UInt8], damage: CaptionDamageTally?) -> Int {
        guard bytes.count >= 2, bytes[0] & 0x40 != 0 else { return 0 }
        let count = min(Int(bytes[0] & 0x1F), maximumTriplets)
        var added = 0
        for k in 0..<count {
            let at = 2 + k * 3
            guard at + 3 <= bytes.count else { damage?.malformed += 1; break }      // announces triplets the packet does not hold
            // Marker bits 0xF8 and the valid flag 0x04 (a triplet that is not valid carries nothing).
            guard bytes[at] & 0x04 != 0 else { continue }
            out.append(bytes[at]); out.append(bytes[at + 1]); out.append(bytes[at + 2])
            added += 1
        }
        return added
    }

    // MARK: AV1

    /// Metadata OBUs (type 5) of metadata type 4 (ITU-T T.35) with the ATSC payload. Packets of MP4 and Matroska use the low-overhead form: every OBU has a size.
    private static func scanAV1(_ data: UnsafeBufferPointer<UInt8>, to out: inout [UInt8], damage: CaptionDamageTally?) -> Int {
        var added = 0
        var position = 0
        var units = 0
        while position < data.count {
            units += 1
            if units > maximumNALUnits { break }
            let header = data[position]
            guard header & 0x80 == 0 else { break }                    // the forbidden bit
            let type = Int(header >> 3) & 0xF
            let hasExtension = header & 0x04 != 0, hasSize = header & 0x02 != 0
            var p = position + 1 + (hasExtension ? 1 : 0)
            guard hasSize, p < data.count else { break }              // without sizes the packet cannot be walked
            var size = 0, shift = 0
            var more = true
            while more, p < data.count, shift < 35 {
                let b = Int(data[p]); p += 1
                size |= (b & 0x7F) << shift; shift += 7
                more = b & 0x80 != 0
            }
            guard !more, size >= 0, size <= data.count - p else { damage?.malformed += 1; break }
            if type == 5, size > 1 {                                   // OBU_METADATA
                var q = p
                var kind = 0, kshift = 0
                var kmore = true
                while kmore, q < p + size, kshift < 35 { let b = Int(data[q]); q += 1; kind |= (b & 0x7F) << kshift; kshift += 7; kmore = b & 0x80 != 0 }
                if kind == 4, q < p + size {
                    var payloadEnd = p + size
                    while payloadEnd > q, data[payloadEnd - 1] == 0 { payloadEnd -= 1 }       // trailing bits: a 1 and zeros
                    if payloadEnd > q, data[payloadEnd - 1] == 0x80 { payloadEnd -= 1 }
                    added += parseT35(UnsafeBufferPointer(rebasing: data[q..<payloadEnd]), to: &out, damage: damage)
                }
            }
            position = p + size
        }
        return added
    }

    // MARK: MPEG-2

    /// User data (000001B2) between the picture header and its first slice: ATSC A/53 ("GA94"), the DVD form ("CC", 01, F8) or SCTE 20.
    private static func scanMPEG2UserData(_ data: UnsafeBufferPointer<UInt8>, to out: inout [UInt8], damage: CaptionDamageTally?) -> Int {
        var added = 0
        var position = nextStartCode(data, from: 0)
        var codes = 0
        var topFieldFirst = true
        while let start = position, start < data.count {
            codes += 1
            if codes > maximumNALUnits { break }
            let code = data[start]
            // Slices (01…AF) end the headers: nothing after the first one is looked at.
            if code >= 0x01 && code <= 0xAF { break }
            let next = nextStartCode(data, from: start)
            let end = min(next.map { $0 - 3 } ?? data.count, start + 1 + maximumSEIBytes)
            if code == 0xB5, end - start >= 5, data[start + 1] >> 4 == 8 {
                topFieldFirst = data[start + 4] & 0x80 != 0              // picture coding extension
            }
            if code == 0xB2, end - (start + 1) >= 3 {
                let body = UnsafeBufferPointer(rebasing: data[(start + 1)..<end])
                if body.count >= 8, body[0] == 0x47, body[1] == 0x41, body[2] == 0x39, body[3] == 0x34, body[4] == 0x03 {
                    added += parseCCData(UnsafeBufferPointer(rebasing: body[5...]), to: &out, damage: damage)
                } else if body.count >= 11, body[0] == 0x43, body[1] == 0x43, body[2] == 0x01, body[3] == 0xF8 {
                    added += parseDVD(body, to: &out)
                } else if body[0] == 0x03, body[1] & 0x7F == 0x01 {
                    added += parseSCTE20(UnsafeBufferPointer(rebasing: body[2...]), topFieldFirst: topFieldFirst, to: &out, damage: damage)
                }
            }
            position = next
        }
        return added
    }

    /// DVD user data: "CC" 01 F8, a flags byte, then groups of six bytes (a marker FF or FE and two caption bytes, twice). The count in the flags is
    /// often wrong, so groups are read while they look like groups. FF marks field 1, FE field 2.
    private static func parseDVD(_ body: UnsafeBufferPointer<UInt8>, to out: inout [UInt8]) -> Int {
        var added = 0
        var i = 5
        var groups = 0
        while i + 6 <= body.count, body[i] & 0xFE == 0xFE, groups < 15 {
            for k in 0..<2 {
                let marker = body[i + 3 * k]
                out.append(0xFC | (marker & 1 == 1 ? 0 : 1)); out.append(body[i + 3 * k + 1]); out.append(body[i + 3 * k + 2])
                added += 1
            }
            i += 6; groups += 1
        }
        return added
    }

    /// SCTE 20: five bits of count, then 26 bits per entry: priority (2), field number (2: 1 is the first field in time, 2 the second, 0 unused), line offset (5),
    /// two caption bytes sent least-significant bit first (8 each) and a marker bit. The first field in time is field 1 when the picture is top-field-first.
    private static func parseSCTE20(_ bytes: UnsafeBufferPointer<UInt8>, topFieldFirst: Bool, to out: inout [UInt8], damage: CaptionDamageTally?) -> Int {
        guard bytes.count >= 1 else { return 0 }
        var bit = 0
        func read(_ n: Int) -> Int? {
            guard bit + n <= bytes.count * 8 else { return nil }
            var value = 0
            for _ in 0..<n { value = (value << 1) | Int((bytes[bit >> 3] >> UInt8(7 - (bit & 7))) & 1); bit += 1 }
            return value
        }
        func reversed(_ v: Int) -> UInt8 { var r: UInt8 = 0; for k in 0..<8 where v & (1 << k) != 0 { r |= 0x80 >> UInt8(k) }; return r }
        guard let count = read(5) else { return 0 }
        var added = 0
        for _ in 0..<count {
            guard read(2) != nil, let field = read(2), read(5) != nil, let a = read(8), let b = read(8), read(1) != nil else { damage?.malformed += 1; break }
            guard field != 0 else { continue }
            var index = field == 2 ? 1 : 0
            if !topFieldFirst { index ^= 1 }
            out.append(0xFC | UInt8(index)); out.append(reversed(a)); out.append(reversed(b))
            added += 1
        }
        return added
    }
}

/// What a stretch of cc_data says about the captions a stream carries (for the menu).
struct CaptionPresence: Equatable {
    /// A field 1 pair was seen (CC1/CC2) / it was not a null pair.
    var field1Pairs = 0
    var field1Data = 0
    var field2Pairs = 0
    var field2Data = 0
    /// CEA-708 packet bytes (cc_type 2 and 3) that carry a service block.
    var dtvccBytes = 0
    /// Which 608 data channels carried something (XDS left out) and which 708 services sent blocks.
    private var tracker = Cea608ChannelTracker()
    private var scanner = DTVCCServiceScanner()
    /// Languages from the caption service descriptor of the stream's program map (MPEG-TS only), by service number.
    var serviceLanguages: [Int: String] = [:]

    static func == (a: CaptionPresence, b: CaptionPresence) -> Bool {
        a.field1Pairs == b.field1Pairs && a.field1Data == b.field1Data && a.field2Pairs == b.field2Pairs && a.field2Data == b.field2Data
            && a.dtvccBytes == b.dtvccBytes && a.serviceLanguages == b.serviceLanguages && a.channels == b.channels
    }

    var hasField1: Bool { field1Pairs > 0 }
    /// CC3/CC4 are listed only when something was really sent on field 2: many encoders send nulls on both fields forever.
    var hasField2: Bool { field2Data > 0 }
    var hasAny: Bool { hasField1 || hasField2 || !serviceNumbers.isEmpty }

    /// Damaged 708 packets seen while scanning.
    var damagedPackets: Int { scanner.damage }

    var serviceNumbers: [Int] { scanner.services.keys.filter { (1...6).contains($0) && (scanner.services[$0] ?? 0) > 0 }.sorted() }

    /// Every channel the menu offers, in menu order: 708 services first (Service 1 is the preferred default), then the 608 channels and text channels.
    var channels: [CaptionChannel] {
        var list: [CaptionChannel] = serviceNumbers.map { CaptionChannel.service($0) }
        if hasField1 { list.append(.cc(1)) }
        if tracker.count(field: 0, channel: 2, text: false) > 0 { list.append(.cc(2)) }
        if tracker.count(field: 1, channel: 1, text: false) > 0 { list.append(.cc(3)) }
        if tracker.count(field: 1, channel: 2, text: false) > 0 { list.append(.cc(4)) }
        for (index, key) in [(1, (0, 1)), (2, (0, 2)), (3, (1, 1)), (4, (1, 2))] where tracker.count(field: key.0, channel: key.1, text: true) > 0 { list.append(.text(index)) }
        return list
    }

    mutating func add(triplets: [UInt8]) {
        var i = 0
        while i + 3 <= triplets.count {
            let type = Int(triplets[i] & 3)
            let a = triplets[i + 1] & 0x7F, b = triplets[i + 2] & 0x7F
            let isNull = a == 0 && b == 0
            switch type {
            case 0: field1Pairs += 1; if !isNull { field1Data += 1 }; tracker.add(field: 0, triplets[i + 1], triplets[i + 2])
            case 1: field2Pairs += 1; if !isNull { field2Data += 1 }; tracker.add(field: 1, triplets[i + 1], triplets[i + 2])
            default: dtvccBytes += 1
            }
            i += 3
        }
        scanner.add(triplets: triplets)
    }
}
