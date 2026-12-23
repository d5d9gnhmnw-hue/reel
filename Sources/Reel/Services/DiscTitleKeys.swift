import CryptoKit
import Foundation

/// The code that a disc title's bookmarks and generated and translated subtitles are stored under: the disc and the title, so that
/// titles do not share them, and a disc folder or a disc in a drive has them too.
enum DiscTitleKeys {
    private static let lock = NSLock()
    private static var mainTitles: [String: Int] = [:]

    /// Called as a disc is opened: the number "#title=N" stands for the main title, which has one code however it was chosen.
    static func noteMainTitle(_ number: Int?, of source: DiscSource) {
        lock.lock(); defer { lock.unlock() }
        mainTitles[source.identity] = number
    }

    private static func label(of url: URL, source: DiscSource) -> String {
        lock.lock(); defer { lock.unlock() }
        guard let number = DiscSelection.choice(from: url)?.title, number != mainTitles[source.identity] else { return "main" }
        return "title\(number)"
    }

    /// nil for a menu, and for a disc that cannot be looked at. Reads the disc's file list: call it off the main thread.
    static func key(for url: URL, source: DiscSource) -> String? {
        guard url.fragment?.hasPrefix("menu=") != true, let disc = DiscFingerprint.of(source.root) else { return nil }
        let digest = SHA256.hash(data: Data("reel-disc-title|\(disc)|\(label(of: url, source: source))".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Until 1.0.3 every title of a disc image was stored under the code of the image file. What is there now belongs to the main
    /// title: the old and the new code, nil for everything else.
    private static func codes(of url: URL) -> (old: String, new: String)? {
        guard url.isFileURL, let source = DiscDetector.detect(url), source.origin == .image, url.fragment?.hasPrefix("menu=") != true,
              label(of: url, source: source) == "main", let new = key(for: url, source: source),
              let old = GeneratedSubtitleStore.contentKey(for: source.root) else { return nil }
        return (old, new)
    }

    static func moveOldSubtitles(of url: URL, in store: GeneratedSubtitleStore) {
        guard let codes = codes(of: url), !store.contains(key: codes.new), let text = store.loadText(key: codes.old) else { return }
        if (try? store.saveText(text, key: codes.new)) != nil { store.remove(key: codes.old) }
    }

    static func moveOldTranslations(of url: URL, in store: GeneratedSubtitleStore) {
        guard let codes = codes(of: url) else { return }
        let old = TranslatedSubtitleKeys.prefix(fileKey: codes.old), new = TranslatedSubtitleKeys.prefix(fileKey: codes.new)
        for key in store.keys(withPrefix: old) {
            let renamed = new + key.dropFirst(old.count)
            guard !store.contains(key: renamed), let text = store.loadText(key: key) else { continue }
            if (try? store.saveText(text, key: renamed)) != nil { store.remove(key: key) }
        }
    }

    /// The old and new bookmark codes, for `BookmarkStore.move`. Call it off the main thread.
    static func oldBookmarkKeys(of url: URL) -> (old: String, new: String)? {
        codes(of: url).map { (BookmarkStore.key(forFileCode: $0.old), BookmarkStore.key(forFileCode: $0.new)) }
    }
}
