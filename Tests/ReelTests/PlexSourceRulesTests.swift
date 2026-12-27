import XCTest
@testable import Reel

/// Lane PX-HOUSE: what no file of the feature may do, read from the sources.
final class PlexSourceRulesTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel") }

    /// The feature's files, and the two views of this lane outside its folder.
    private func files() throws -> [(name: String, lines: [String])] {
        let inside = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent("Plex"), includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        let all = inside.filter { $0.pathExtension == "swift" } + ["Views/WelcomeView.swift", "Views/HDRWindowTitle.swift"].map { root.appendingPathComponent($0) }
        let found = try all.map { (name: $0.lastPathComponent, lines: try String(contentsOf: $0, encoding: .utf8).components(separatedBy: "\n")) }
        XCTAssertGreaterThan(found.count, 25, "the scan must really read the sources")
        return found
    }

    private func offending(_ pattern: String, skip: Set<String> = []) throws -> [String] {
        let expression = try NSRegularExpression(pattern: pattern)
        var found: [String] = []
        for file in try files() where !skip.contains(file.name) {
            for (number, line) in file.lines.enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                if expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil { found.append("\(file.name):\(number + 1)") }
            }
        }
        return found
    }

    func testNoWebViewAnywhere() throws {
        XCTAssertEqual(try offending(#"import WebKit|WKWebView|\bWebView\("#), [])
    }

    func testSettingsGoThroughReelsOwnStore() throws {
        XCTAssertEqual(try offending(#"UserDefaults\.standard|@AppStorage"#), [])
    }

    /// An address may carry the sign-in: nothing is printed or logged. (The report's refusal prints a fixed sentence.)
    func testNothingIsPrintedOrLogged() throws {
        XCTAssertEqual(try offending(#"\bNSLog\(|\bos_log\(|\bLogger\(|\bprint\(|\bdump\("#, skip: ["PlexReport.swift"]), [])
    }

    /// People read "Xelp Streaming". "Plex" is written only where it names the account, the server program or the company (PX-RULES).
    func testNoVisibleTextSaysPlex() throws {
        let allowed: Set<String> = [
            "Plex",                 // PlexFeature.service: the one place the sign-in page takes the word from
            "Plex/Certificates",    // a folder on the disk
            "Plex secrets",         // the Keychain's name for the sign-in
        ]
        let expression = try NSRegularExpression(pattern: #""((?:[^"\\]|\\.)*)""#)
        let word = try NSRegularExpression(pattern: #"(?<!X-)\bPlex\b"#)
        var found: [String] = []
        for file in try files() {
            for (number, line) in file.lines.enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for match in expression.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    let text = (line as NSString).substring(with: match.range(at: 1))
                    if word.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil, !allowed.contains(text) { found.append("\(file.name):\(number + 1) \(text)") }
                }
            }
        }
        XCTAssertEqual(found, [])
    }
}
