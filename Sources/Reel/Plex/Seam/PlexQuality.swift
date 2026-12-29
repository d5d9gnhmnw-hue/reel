import Foundation

/// How large a picture is, in the words everybody uses. One rule for the wall, the filter and a film's page.
enum PlexQuality: String, Sendable, Codable, CaseIterable, Hashable {
    /// The best first, as in the menu.
    case uhd, hd1080, hd720, sd

    var words: String {
        switch self {
        case .uhd: "4K"
        case .hd1080: "1080p"
        case .hd720: "720p"
        case .sd: "SD"
        }
    }

    /// nil: no size is known. (A wide film has fewer lines than its name says: 3840 x 1600 is 4K. An upright one is meant like the same one lying down.)
    init?(width: Int, height: Int) {
        guard width > 0 || height > 0 else { return nil }
        let isUpright = width > 0 && height > width
        let (width, height) = isUpright ? (height, width) : (width, height)
        self = width >= 3200 || height >= 1800 ? .uhd : width >= 1800 || height >= 1000 ? .hd1080 : width >= 1200 || height >= 700 ? .hd720 : .sd
    }

    /// The server's own word for a file without a size: "4k", "1080", "720", "576", "sd".
    init?(word: String) {
        let word = word.lowercased()
        switch word {
        case "8k", "4k": self = .uhd
        case "2k": self = .hd1080
        case "sd": self = .sd
        default:
            guard let lines = Int(word.hasSuffix("p") ? String(word.dropLast()) : word), let found = PlexQuality(width: 0, height: lines) else { return nil }
            self = found
        }
    }
}

/// All that a title has: a film can be there in 4K and in 1080p, and a show has what its episodes have. Empty: not known.
struct PlexQualities: OptionSet, Sendable, Hashable {
    let rawValue: UInt8

    init(rawValue: UInt8) { self.rawValue = rawValue & 0xF }
    init(_ quality: PlexQuality) {
        rawValue = switch quality { case .sd: 1; case .hd720: 2; case .hd1080: 4; case .uhd: 8 }
    }

    func has(_ quality: PlexQuality) -> Bool { !isDisjoint(with: PlexQualities(quality)) }

    /// The best one.
    var best: PlexQuality? { PlexQuality.allCases.first(where: has) }
    /// For the order: 0 is not known, 4 is 4K.
    var rank: Int { UInt8.bitWidth - rawValue.leadingZeroBitCount }
}
