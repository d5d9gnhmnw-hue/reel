import Foundation

/// How a video with more than two channels is folded for a stereo listener. Chosen per video (Audio ▸ Downmix) and remembered with the file.
/// Automatic leaves the choice to Settings (the "Downmix surround audio to stereo" switch) and, with it off, keeps every channel.
enum DownmixMode: String, CaseIterable, Codable, Sendable {
    case automatic, stereo, surroundCompatible, night

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .stereo: "Stereo"
        case .surroundCompatible: "Dolby Surround-Compatible Stereo"
        case .night: "Night Downmix"
        }
    }

    /// What the choice does, in one plain sentence (the menu's help and the statistics line).
    var explanation: String {
        switch self {
        case .automatic: "Every channel is kept unless Settings asks for stereo."
        case .stereo: "Folded to plain stereo (center and surrounds at -3 dB, no bass channel), peak-limited."
        case .surroundCompatible: "Folded to stereo with the surround channels encoded so a Dolby Pro Logic II receiver can bring them back."
        case .night: "Folded to plain stereo with Night Mode's loudness evening switched on for this video."
        }
    }

    /// Whether this mode folds to two channels whatever Settings say.
    var forcesStereo: Bool { self != .automatic }
    /// Night Mode's evening is part of this mode.
    var turnsNightOn: Bool { self == .night }
    /// libswresample's `matrix_encoding` value: 0 none, 2 Dolby Pro Logic II.
    var matrixEncoding: Int64 { self == .surroundCompatible ? 2 : 0 }
}
