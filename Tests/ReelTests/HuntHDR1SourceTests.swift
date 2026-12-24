import XCTest
@testable import Reel

/// A new window, control or symbol cannot forget Interface HDR: these read the app's sources and name the line that has to change.
/// `// HDR-exempt: <reason>` on the line is for the few that are right without it.
final class HuntHDR1SourceTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Reel")
    /// The machinery itself.
    private static let machinery: Set<String> = ["HDRControls.swift", "HDRAccent.swift", "HDRRequest.swift", "HDRStyle.swift", "HDRWindowTitle.swift"]

    /// Every source file of the app's own interface (the debug tools draw samples).
    private func files() throws -> [(name: String, text: String)] {
        let all = try XCTUnwrap(FileManager.default.enumerator(at: Self.root, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
        let found = try all.filter { $0.pathExtension == "swift" && !$0.path.contains("/Debug/") && !Self.machinery.contains($0.lastPathComponent) }
            .map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
        XCTAssertGreaterThan(found.count, 150)
        return found
    }

    // MARK: Reading Swift, as far as it is needed here

    private struct Source {
        let name: String
        let text: [Character]
        init(name: String, text: String) { self.name = name; self.text = Array(text) }

        func line(of index: Int) -> Int { text[..<index].reduce(1) { $0 + ($1 == "\n" ? 1 : 0) } }
        func lineText(at index: Int) -> String {
            let start = text[..<index].lastIndex(of: "\n").map { $0 + 1 } ?? 0
            return String(text[start...].prefix { $0 != "\n" })
        }

        /// Where the string that opens at `i` ends (one past the closing quote).
        private func string(from i: Int) -> Int {
            if i + 2 < text.count, text[i + 1] == "\"", text[i + 2] == "\"" {
                var j = i + 3
                while j + 2 < text.count, !(text[j] == "\"" && text[j + 1] == "\"" && text[j + 2] == "\"") { j += 1 }
                return min(j + 3, text.count)
            }
            var j = i + 1
            while j < text.count, text[j] != "\"" {
                if text[j] == "\\", j + 1 < text.count, text[j + 1] == "(" { j = balanced(from: j + 1); continue }
                j += text[j] == "\\" ? 2 : 1
            }
            return min(j + 1, text.count)
        }

        /// One past the bracket that closes the one at `i`.
        func balanced(from i: Int) -> Int {
            var depth = 0, j = i
            while j < text.count {
                let c = text[j]
                if c == "\"" { j = string(from: j); continue }
                if c == "/", j + 1 < text.count, text[j + 1] == "/" { while j < text.count, text[j] != "\n" { j += 1 }; continue }
                if "({[".contains(c) { depth += 1 }
                if ")}]".contains(c) { depth -= 1; if depth == 0 { return j + 1 } }
                j += 1
            }
            return text.count
        }

        /// Past white space and comments; `lines` says whether a new line may be crossed.
        func skip(_ i: Int, lines: Bool = true) -> Int {
            var j = i
            while j < text.count {
                if text[j] == " " || (lines && text[j] == "\n") { j += 1 } else if lines, text[j] == "/", j + 1 < text.count, text[j + 1] == "/" { while j < text.count, text[j] != "\n" { j += 1 } } else { break }
            }
            return j
        }

        /// One past the call at `i` (the index of its bracket), trailing closures included.
        func call(from i: Int) -> Int {
            var end = balanced(from: i)
            while true {
                let next = skip(end, lines: false)
                if next < text.count, text[next] == "{" { end = balanced(from: next); continue }
                // A labeled closure: `label: {`.
                var j = next
                while j < text.count, text[j].isLetter { j += 1 }
                let brace = j < text.count && text[j] == ":" ? skip(j + 1, lines: false) : text.count
                if j > next, brace < text.count, text[brace] == "{" { end = balanced(from: brace); continue }
                return end
            }
        }

        /// The modifiers after a call that ends at `end`: name and full text of each.
        func modifiers(after end: Int) -> [(name: String, text: String)] {
            var found: [(String, String)] = [], at = skip(end)
            while at < text.count, text[at] == "." {
                var j = at + 1
                while j < text.count, text[j].isLetter || text[j].isNumber || text[j] == "_" { j += 1 }
                let name = String(text[(at + 1)..<j])
                if j < text.count, text[j] == "(" || text[j] == "{" { j = text[j] == "(" ? call(from: j) : balanced(from: j) } else if j + 1 < text.count, text[j] == " ", text[j + 1] == "{" { j = balanced(from: j + 1) }
                found.append((name, String(text[at..<j])))
                at = skip(j)
            }
            return found
        }

        /// Every call of a function or type named one of `names`: its start and its bracket.
        func calls(_ names: Set<String>) -> [(name: String, start: Int, open: Int)] {
            var found: [(String, Int, Int)] = [], i = 0
            while i < text.count {
                let c = text[i]
                if c == "/", i + 1 < text.count, text[i + 1] == "/" { while i < text.count, text[i] != "\n" { i += 1 }; continue }
                guard c.isLetter || c == "_" else { i += 1; continue }
                var j = i
                while j < text.count, text[j].isLetter || text[j].isNumber || text[j] == "_" { j += 1 }
                let word = String(text[i..<j])
                if names.contains(word), j < text.count, text[j] == "(" || (text[j] == " " && j + 1 < text.count && text[j + 1] == "{") {
                    let before = i > 0 ? text[i - 1] : " "
                    if before != ".", before != "\"" { found.append((word, i, text[j] == "(" ? j : j + 1)) }
                }
                i = j
            }
            return found
        }

        func isExempt(_ index: Int) -> Bool { lineText(at: index).contains("HDR-exempt: ") }
    }

    private func sources() throws -> [Source] { try files().map { Source(name: $0.name, text: $0.text) } }

    // MARK: Windows

    /// Every window's content, and every sheet and popover, gets the interface and with it the request to the display.
    func testEveryWindowSheetAndPopoverGetsInterfaceHDR() throws {
        let all = try sources()
        let roots = Set(all.filter { String($0.text).contains(".reelHDREnvironment(") }.map(\.name))
        var problems: [String] = [], hosts = 0
        // The views that take it themselves: `struct X: View` in a file whose body ends with it.
        func takesItItself(_ view: String) -> Bool {
            all.contains { source in roots.contains(source.name) && String(source.text).contains("struct \(view): View") && String(source.text).range(of: #"\n\s+\.reelHDREnvironment\("#, options: .regularExpression) != nil }
        }
        for source in all {
            let text = String(source.text)
            for name in [".sheet(", ".popover(", ".fullScreenCover(", ".inspector("] where text.contains(name) { problems.append("\(source.name): \(name) (use hdrSheet or hdrPopover)") }
            for call in source.calls(["NSHostingController", "NSHostingView"]) where call.open < source.text.count && source.text[call.open] == "(" {
                hosts += 1
                let content = String(source.text[call.open..<source.balanced(from: call.open)])
                if content.contains(".reelHDREnvironment(") || source.isExempt(call.start) { continue }
                let view = content.dropFirst("(rootView: ".count).prefix { $0.isLetter || $0.isNumber }
                // `view(...)` makes the root in the same file.
                if takesItItself(String(view)) || (view == "view" && roots.contains(source.name)) { continue }
                problems.append("\(source.name):\(source.line(of: call.start)): \(view) has no reelHDREnvironment()")
            }
        }
        XCTAssertGreaterThan(hosts, 14)
        XCTAssertEqual(problems, [], "A window, sheet or popover without Interface HDR stays at normal white and asks the display for nothing.")
    }

    // MARK: Controls

    /// A control the system draws, and that a window's defaults cannot reach, has `.hdrControl()` first in its chain.
    func testEverySystemControlFollowsInterfaceHDR() throws {
        var problems: [String] = [], checked = 0
        let always: Set<String> = ["Picker", "Slider", "Stepper", "TextField", "SecureField", "TextEditor", "DatePicker", "ColorPicker", "Link", "ShareLink", "Gauge", "DisclosureGroup"]
        let styled: [String: String] = ["Toggle": "toggleStyle", "ProgressView": "progressViewStyle", "Menu": "menuStyle", "Button": "buttonStyle"]
        for source in try sources() {
            // Menu bar and context menus are drawn by the system, whatever is asked for.
            for call in source.calls(always.union(styled.keys)) where !source.isExempt(call.start) {
                let end = source.text[call.open] == "(" ? source.call(from: call.open) : source.call(from: call.open)
                let modifiers = source.modifiers(after: end)
                let raised = modifiers.contains { $0.name == "hdrControl" }
                let whole = String(source.text[call.start..<end])
                if let style = styled[call.name] {
                    guard modifiers.contains(where: { $0.name == style }), !modifiers.contains(where: { $0.text.contains("(.plain)") }) else { continue }
                    checked += 1
                    if raised || modifiers.contains(where: { $0.text.contains("(.hdrGlass") }) || whole.contains("hdr.") { continue }
                } else {
                    checked += 1
                    if raised { continue }
                }
                problems.append("\(source.name):\(source.line(of: call.start)): \(call.name)")
            }
        }
        XCTAssertGreaterThan(checked, 80)
        XCTAssertEqual(problems, [], "Add .hdrControl() after the control (or use .hdrGlass and .hdrGlassProminent for a glass button).")
    }

    /// Dividers and symbols cannot go above white by themselves (see `HDRSymbol`).
    func testEverySymbolCanGoAboveWhite() throws {
        var problems: [String] = [], checked = 0
        for source in try sources() {
            for call in source.calls(["Image"]) where source.text[call.open] == "(" && !source.isExempt(call.start) {
                let end = source.balanced(from: call.open)
                guard String(source.text[call.open..<end]).hasPrefix("(systemName:") else { continue }
                checked += 1
                if source.modifiers(after: end).first?.name != "hdrSymbol" { problems.append("\(source.name):\(source.line(of: call.start))") }
            }
        }
        XCTAssertGreaterThan(checked, 50)
        XCTAssertEqual(problems, [], "Write Image(systemName: …).hdrSymbol(): a symbol made of several parts ends at normal white without it.")
    }

    /// A form's header and footer have a look of their own that no style of the window reaches.
    func testEveryFormHeaderAndFooterFollowsInterfaceHDR() throws {
        var problems: [String] = [], checked = 0
        for source in try sources() {
            let lines = String(source.text).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("Section(\""), !code.contains("HDR-exempt: ") { problems.append("\(source.name):\(i + 1): write Section(header: Text(…).hdrControl())") }
                guard code == "} footer: {" || code == "} header: {" else { continue }
                checked += 1
                let indent = line.prefix { $0 == " " }
                let body = lines[(i + 1)...].prefix { !$0.hasPrefix(indent + "}") }
                if !body.contains(where: { $0.contains(".foregroundStyle(") || $0.contains(".hdrControl(") }) { problems.append("\(source.name):\(i + 1)") }
            }
        }
        XCTAssertGreaterThan(checked, 30)
        XCTAssertEqual(problems, [], "Add .hdrControl() to the text (it keeps the look the form gives it).")
    }
}
