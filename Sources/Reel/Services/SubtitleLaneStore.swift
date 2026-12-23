import Foundation
import Observation

/// Subtitle and playlist settings that live outside `Preferences` (their own file keeps the shared preferences class small): the second
/// subtitle track's look, and the per-file text encoding memory.
@MainActor
@Observable
final class SecondSubtitleSettings {
    static let shared = SecondSubtitleSettings(defaults: StateIsolation.defaults)

    enum Position: String, CaseIterable, Identifiable {
        /// At the top of the picture.
        case top
        /// Stacked above the main track at the bottom.
        case aboveMain
        var id: String { rawValue }
        var label: String { self == .top ? "Top of the picture" : "Above the main track" }
    }

    static let scaleRange: ClosedRange<Double> = 0.5...1.6
    static let defaultScale = 0.85

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        position = Position(rawValue: defaults.string(forKey: "secondSubtitlePosition") ?? "") ?? .top
        scale = Preferences.number(defaults.object(forKey: "secondSubtitleScale"), default: Self.defaultScale, in: Self.scaleRange)
        textColor = SubtitleStyle.TextColor(rawValue: defaults.string(forKey: "secondSubtitleColor") ?? "") ?? .yellow
        background = SubtitleStyle.Background(rawValue: defaults.string(forKey: "secondSubtitleBackground") ?? "") ?? .box
    }

    var position: Position { didSet { defaults.set(position.rawValue, forKey: "secondSubtitlePosition") } }
    /// Its own size, as a share of the standard subtitle size (the main track's size slider does not move it).
    var scale: Double { didSet { defaults.set(scale, forKey: "secondSubtitleScale") } }
    var textColor: SubtitleStyle.TextColor { didSet { defaults.set(textColor.rawValue, forKey: "secondSubtitleColor") } }
    var background: SubtitleStyle.Background { didSet { defaults.set(background.rawValue, forKey: "secondSubtitleBackground") } }
    var style: SubtitleStyle { SubtitleStyle(textColor: textColor, background: background, bottomMargin: SubtitleStyle.defaultMargin) }

    var isDefault: Bool { position == .top && scale == Self.defaultScale && textColor == .yellow && background == .box }

    func reset() {
        position = .top; scale = Self.defaultScale; textColor = .yellow; background = .box
    }
}

extension Preferences {
    static let encodingMemoryCap = 200

    /// The text encoding the viewer chose for a subtitle file (Subtitles ▸ Text Encoding); nil means Automatic.
    func rememberedSubtitleEncoding(for url: URL) -> SubtitleTextEncoding? {
        guard url.isFileURL, let all = defaults.dictionary(forKey: "subtitleEncodings") as? [String: String] else { return nil }
        return SubtitleTextEncoding.named(all[url.standardizedFileURL.absoluteString])
    }

    /// Keeps (or, with nil, forgets) the choice for a subtitle file. The last 200 files are kept.
    func rememberSubtitleEncoding(_ encoding: SubtitleTextEncoding?, for url: URL) {
        guard url.isFileURL else { return }
        let key = url.standardizedFileURL.absoluteString
        var all = defaults.dictionary(forKey: "subtitleEncodings") as? [String: String] ?? [:]
        var order = defaults.stringArray(forKey: "subtitleEncodingsOrder") ?? []
        if let encoding {
            Self.insertCapped(key: key, value: encoding.id, into: &all, order: &order, cap: Self.encodingMemoryCap)
        } else {
            all.removeValue(forKey: key)
            order.removeAll { $0 == key }
        }
        defaults.set(all, forKey: "subtitleEncodings")
        defaults.set(order, forKey: "subtitleEncodingsOrder")
    }

    /// Language codes that rank the legacy encodings of a subtitle file: the viewer's subtitle language, then the system's.
    var encodingLanguageHints: [String] {
        var languages: [String] = []
        if preferredSubtitleLanguage != "off", !preferredSubtitleLanguage.isEmpty { languages.append(preferredSubtitleLanguage) }
        for tag in Locale.preferredLanguages.prefix(2) where !languages.contains(tag) { languages.append(tag) }
        return languages
    }
}
