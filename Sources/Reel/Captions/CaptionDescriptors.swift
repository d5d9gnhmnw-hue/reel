import Foundation

/// Reads the ATSC caption service descriptor (A/65, tag 0x86) from the program map of a transport stream, which is where a broadcast names the language
/// of each CEA-708 service. Only the start of a local file is read (the tables repeat many times a second); nothing is decoded.
enum CaptionDescriptors {
    /// Language codes (ISO 639-2, such as "eng") by 708 service number, for the first program that has the descriptor on a video stream. Empty for other containers.
    static func serviceLanguages(url: URL, limit: Int = 1 << 20) -> [Int: String] {
        guard url.isFileURL, let handle = try? FileHandle(forReadingFrom: url) else { return [:] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit), data.count >= 188 * 4 else { return [:] }
        return serviceLanguages(inTransportStream: [UInt8](data))
    }

    static func serviceLanguages(inTransportStream bytes: [UInt8]) -> [Int: String] {
        guard bytes.count >= 188 * 2, bytes[0] == 0x47 else { return [:] }
        var pmtPIDs: [Int] = []
        // Find the packet size by the sync byte pattern (188 only: M2TS with its extra four bytes is not handled).
        var position = 0
        func section(of pid: Int, from start: Int) -> [UInt8]? {
            var offset = start
            while offset + 188 <= bytes.count {
                if bytes[offset] != 0x47 { return nil }
                let p = (Int(bytes[offset + 1] & 0x1F) << 8) | Int(bytes[offset + 2])
                if p == pid, bytes[offset + 1] & 0x40 != 0 {
                    var payload = offset + 4
                    if bytes[offset + 3] & 0x20 != 0 { payload += 1 + Int(bytes[offset + 4]) }
                    guard payload < offset + 188 else { offset += 188; continue }
                    let pointer = Int(bytes[payload])
                    let begin = payload + 1 + pointer
                    guard begin + 3 <= offset + 188 else { offset += 188; continue }
                    let length = (Int(bytes[begin + 1] & 0x0F) << 8) | Int(bytes[begin + 2])
                    guard begin + 3 + length <= offset + 188, length >= 9 else { offset += 188; continue }   // sections that spill into a second packet are not read
                    return Array(bytes[begin..<(begin + 3 + length)])
                }
                offset += 188
            }
            return nil
        }
        guard let pat = section(of: 0, from: position), pat[0] == 0x00 else { return [:] }
        var i = 8
        while i + 4 <= pat.count - 4 {
            let program = (Int(pat[i]) << 8) | Int(pat[i + 1])
            let pid = (Int(pat[i + 2] & 0x1F) << 8) | Int(pat[i + 3])
            if program != 0 { pmtPIDs.append(pid) }
            i += 4
        }
        position = 0
        for pid in pmtPIDs.prefix(4) {
            guard let pmt = section(of: pid, from: 0), pmt[0] == 0x02, pmt.count >= 16 else { continue }
            let programInfo = (Int(pmt[10] & 0x0F) << 8) | Int(pmt[11])
            var j = 12 + programInfo
            while j + 5 <= pmt.count - 4 {
                let streamType = pmt[j]
                let info = (Int(pmt[j + 3] & 0x0F) << 8) | Int(pmt[j + 4])
                let end = min(pmt.count - 4, j + 5 + info)
                if [0x1B, 0x24, 0x02, 0x80, 0x33].contains(streamType) {
                    let found = parseDescriptors(Array(pmt[(j + 5)..<end]))
                    if !found.isEmpty { return found }
                }
                j = end
            }
        }
        return [:]
    }

    /// The caption service descriptor inside a descriptor loop: a count, then per service six bytes (language, digital flag and service number, flags).
    static func parseDescriptors(_ loop: [UInt8]) -> [Int: String] {
        var out: [Int: String] = [:]
        var i = 0
        while i + 2 <= loop.count {
            let tag = loop[i], length = Int(loop[i + 1])
            let end = i + 2 + length
            guard end <= loop.count else { break }
            if tag == 0x86, length >= 1 {
                let count = Int(loop[i + 2] & 0x1F)
                var k = i + 3
                for _ in 0..<count {
                    guard k + 6 <= end else { break }
                    let language = String(decoding: loop[k..<(k + 3)], as: UTF8.self)
                    let digital = loop[k + 3] & 0x80 != 0
                    let number = Int(loop[k + 3] & 0x3F)
                    if digital, number > 0, language.allSatisfy({ $0.isLetter }) { out[number] = language.lowercased() }
                    k += 6
                }
            }
            i = end
        }
        return out
    }

    /// The name a menu shows for an ISO 639-2 code ("eng" -> "English"), nil when the system does not know it.
    static func languageName(_ code: String) -> String? {
        guard let name = Locale.current.localizedString(forLanguageCode: code), name.caseInsensitiveCompare(code) != .orderedSame else { return nil }
        return name
    }
}
