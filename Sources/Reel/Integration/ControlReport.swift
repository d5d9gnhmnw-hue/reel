import AppKit
import Foundation

/// `Reel --control-report` prints what the outside doors (Shortcuts, AppleScript, reel:// links, Services, Handoff) accept and refuse, from this
/// build, with sample inputs that touch no real file of the owner's. Exits 1 when a refusal that must hold does not.
///
/// `Reel --control-host [SECONDS]` runs the app normally (windows, menus, scripting) for a test, on in-memory settings, and quits after SECONDS
/// (default 180). The AppleScript checks in tools/check-scripting.sh drive a copy of the app started this way.
@MainActor
enum ControlReport {
    static func runIfRequested(_ args: [String]) -> Bool {
        if let i = args.firstIndex(of: "--control-host") {
            let seconds = i + 1 < args.count ? Double(args[i + 1]) ?? 180 : 180
            // Not handled here: the app goes on starting up, with StateIsolation in force (the flag is listed there).
            DispatchQueue.main.asyncAfter(deadline: .now() + max(5, min(seconds, 3600))) { exit(0) }
            if let j = args.firstIndex(of: "--script-test"), j + 1 < args.count { ScriptTest.schedule(file: URL(fileURLWithPath: args[j + 1])) }
            return false
        }
        guard args.contains("--control-report") else { return false }
        let (text, failures) = report()
        print(text, terminator: "")
        exit(failures == 0 ? 0 : 1)
    }

    /// One line per sample: what the sample is, how each policy answers.
    struct Sample { let label: String; let input: String; let automation: Bool; let link: Bool }

    static func samples(folder: URL, home: URL) -> [Sample] {
        [
            Sample(label: "media file in Movies", input: home.appendingPathComponent("Movies/a.mkv").path, automation: true, link: true),
            Sample(label: "media file elsewhere", input: folder.appendingPathComponent("a.mkv").path, automation: true, link: false),
            Sample(label: "media file in a hidden folder", input: home.appendingPathComponent("Movies/.hidden/a.mkv").path, automation: true, link: false),
            Sample(label: "file in Library", input: home.appendingPathComponent("Library/a.mkv").path, automation: true, link: false),
            Sample(label: "text file in Movies", input: home.appendingPathComponent("Movies/notes.txt").path, automation: false, link: false),
            Sample(label: "system file", input: "/etc/passwd", automation: false, link: false),
            Sample(label: "missing file", input: folder.appendingPathComponent("nope.mkv").path, automation: false, link: false),
            Sample(label: "https address", input: "https://example.com/a.m3u8", automation: true, link: true),
            Sample(label: "rtsp address", input: "rtsp://192.168.1.5/cam", automation: true, link: true),
            Sample(label: "ftp address", input: "ftp://example.com/a.mp4", automation: true, link: false),
            Sample(label: "address with a login", input: "https://user:pw@example.com/a.mp4", automation: true, link: false),
            Sample(label: "javascript", input: "javascript:alert(1)", automation: false, link: false),
            Sample(label: "other host's file URL", input: "file://server/share/a.mkv", automation: false, link: false),
            Sample(label: "empty", input: "", automation: false, link: false),
            Sample(label: "5,000 characters", input: String(repeating: "a", count: 5000), automation: false, link: false),
        ]
    }

    static func report() -> (text: String, failures: Int) {
        var lines: [String] = []
        var failures = 0
        func add(_ s: String) { lines.append(s) }
        add("Reel outside control")
        add("  Shortcuts   \(ReelIntentCatalog.titles.count) actions, \(ReelIntentCatalog.shortcutPhraseCount) with spoken phrases")
        for title in ReelIntentCatalog.titles { add("    \(title)") }

        add("  AppleScript " + scriptingSummary())
        add("  Link        reel://open?file=…|url=…[&t=…]  reel://play?file=…|url=…[&t=…]   (hosts: \(ReelLink.hosts.sorted().joined(separator: ", ")); options: \(ReelLink.queryNames.sorted().joined(separator: ", ")))")
        add("  Services    Open in Reel (files, or selected text)")
        add("  Handoff     activity type \(ActivityDonation.activityType); a file on this Mac only, never a stream; \(ActivityDonation.isEnabled ? "on" : "off")")

        // Samples need real files for "exists" answers; they live in a scratch folder removed at exit.
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-control-report-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        let home = folder.appendingPathComponent("home", isDirectory: true)
        ScratchFiles.removeAtExit(folder)
        let fm = FileManager.default
        for dir in ["Movies/.hidden", "Library"] { try? fm.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true) }
        for name in ["Movies/a.mkv", "Movies/notes.txt", "Movies/.hidden/a.mkv", "Library/a.mkv"] { try? Data([0]).write(to: home.appendingPathComponent(name)) }
        try? Data([0]).write(to: folder.appendingPathComponent("a.mkv"))
        let resolvedHome = home.resolvingSymlinksInPath()
        let resolvedFolder = folder.resolvingSymlinksInPath()

        add("  Refusals (sample inputs; a refusal never repeats the input)")
        add("    " + "input".padding(toLength: 32, withPad: " ", startingAt: 0) + "automation".padding(toLength: 12, withPad: " ", startingAt: 0) + "link")
        for sample in samples(folder: resolvedFolder, home: resolvedHome) {
            let automation = OpenRequest.resolve(sample.input, policy: .automation, home: resolvedHome.path)
            let link = OpenRequest.resolve(sample.input, policy: .link, home: resolvedHome.path)
            let aOK = (try? automation.get()) != nil, lOK = (try? link.get()) != nil
            var note = ""
            if aOK != sample.automation || lOK != sample.link { failures += 1; note = "   <-- UNEXPECTED" }
            for case .failure(let why) in [automation, link] where !sample.input.isEmpty && why.reason.contains(sample.input) { failures += 1; note += "   <-- ECHOES THE INPUT" }
            add("    " + sample.label.padding(toLength: 32, withPad: " ", startingAt: 0) + (aOK ? "open" : "refused").padding(toLength: 12, withPad: " ", startingAt: 0) + (lOK ? "open" : "refused") + note)
        }

        add("  Links")
        let linkSamples: [(String, String, Bool)] = [
            ("open, https address", "reel://open?url=https%3A%2F%2Fexample.com%2Fa.mp4&t=90", true),
            ("play, file in Movies", "reel://play?file=\(resolvedHome.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")%2FMovies%2Fa.mkv", true),
            ("unknown action", "reel://delete?file=/tmp/a.mkv", false),
            ("unknown option", "reel://open?url=https://example.com/a.mp4&cmd=rm", false),
            ("both file and url", "reel://open?file=/tmp/a.mkv&url=https://example.com/a", false),
            ("repeated option", "reel://open?t=1&t=2&url=https://example.com/a", false),
            ("bad time", "reel://open?url=https://example.com/a&t=soon", false),
            ("relative time", "reel://open?url=https://example.com/a&t=%2B30", false),
            ("login in address", "reel://open?url=https://u:p@example.com/a", false),
            ("extra path", "reel://open/extra?url=https://example.com/a", false),
            ("no target", "reel://open", false),
        ]
        for (label, text, expected) in linkSamples {
            let ok: Bool
            if let url = URL(string: text) { ok = (try? ReelLink.parse(url, home: resolvedHome.path).get()) != nil } else { ok = false }
            var note = ""
            if ok != expected { failures += 1; note = "   <-- UNEXPECTED" }
            add("    " + label.padding(toLength: 32, withPad: " ", startingAt: 0) + (ok ? "accepted" : "refused") + note)
        }

        add("  Snapshot places (a new .png in the home folder or on a mounted disk; never over a file, never in Library or a hidden folder)")
        let snapSamples: [(String, URL?, Bool)] = [
            ("inside the home folder", resolvedHome.appendingPathComponent("Movies/new.png"), true),
            ("Library", resolvedHome.appendingPathComponent("Library/new.png"), false),
            ("hidden folder", resolvedHome.appendingPathComponent("Movies/.hidden/new.png"), false),
            ("same name as the video", resolvedHome.appendingPathComponent("Movies/a.mkv").deletingPathExtension().appendingPathExtension("png"), true),
            ("not a png", resolvedHome.appendingPathComponent("Movies/new.jpg"), false),
            ("system folder", URL(fileURLWithPath: "/System/new.png"), false),
        ]
        for (label, url, expected) in snapSamples {
            let ok = (try? SnapshotDestination.resolve(url, title: "x", seconds: 0, home: resolvedHome.path).get()) != nil
            var note = ""
            if ok != expected { failures += 1; note = "   <-- UNEXPECTED" }
            add("    " + label.padding(toLength: 32, withPad: " ", startingAt: 0) + (ok ? "allowed" : "refused") + note)
        }
        add(failures == 0 ? "All refusals hold." : "\(failures) UNEXPECTED answers.")
        return (lines.joined(separator: "\n") + "\n", failures)
    }

    /// What the dictionary in this build holds (read from Reel.sdef next to the app or in the project).
    static func scriptingSummary() -> String {
        let candidates = [Bundle.main.url(forResource: "Reel", withExtension: "sdef"), URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/Reel.sdef")]
        guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let doc = try? XMLDocument(contentsOf: url, options: []) else { return "dictionary not found next to this build" }
        let commands = (try? doc.nodes(forXPath: "//command/@name").compactMap(\.stringValue)) ?? []
        let props = (try? doc.nodes(forXPath: "//property/@name").compactMap(\.stringValue)) ?? []
        let classes = (try? doc.nodes(forXPath: "//class/@name").compactMap(\.stringValue)) ?? []
        return "\(commands.count) commands (\(commands.joined(separator: ", "))); classes \(classes.joined(separator: ", ")); \(props.count) properties"
    }
}


/// `--control-host … --script-test FILE`: runs AppleScript chunks (separated by lines of five dashes) inside the running app, each addressed to
/// the app itself, which goes through the real dictionary and command classes without any permission prompt (an app does not need permission to
/// script itself). Prints each result or error, then quits. A script that uses `do shell script`, `run script` or `load script` is refused: this is a
/// check of the dictionary, not a way to run commands. `-- wait N` as a chunk's first line waits N seconds before it (default 2).
@MainActor
enum ScriptTest {
    static func forbidden(_ source: String) -> Bool {
        let lower = source.lowercased()
        return ["do shell script", "run script", "load script", "osascript", "system events"].contains { lower.contains($0) }
    }

    static func schedule(file: URL) {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { print("script-test: cannot read the file"); exit(2) }
        let chunks = text.components(separatedBy: "\n-----\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            var failed = 0
            for (index, chunk) in chunks.enumerated() {
                var source = chunk
                var wait = 2.0
                if source.hasPrefix("-- wait "), let line = source.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first, let n = Double(line.dropFirst(8)) { wait = n }
                try? await Task.sleep(for: .seconds(wait))
                if forbidden(source) { print("[\(index + 1)] REFUSED (shell or script loading is not allowed here)"); failed += 1; continue }
                source = "tell current application\n" + source + "\nend tell"
                // On the main thread, as an app's own scripts run. (A command that waits for the main thread, such as snapshot, cannot finish here:
                // the caller is the main thread. Those are covered by direct handler tests.)
                var error: NSDictionary?
                let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
                let line: String
                if let error {
                    line = "[\(index + 1)] ERROR \(error[NSAppleScript.errorNumber] ?? "?"): \(error[NSAppleScript.errorMessage] ?? "")"
                } else {
                    line = "[\(index + 1)] => \(result?.stringValue ?? result.map { "\($0)" } ?? "missing")"
                }
                print(line); fflush(stdout)
            }
            for controller in WindowManager.shared.controllers { print("[window] status \(controller.model.status) hasMedia \(controller.model.hasMedia) engine \(String(describing: controller.model.engineKind)) time \(controller.model.currentTime)") }
            print("[handoff] donated \(ActivityDonation.shared.donations) time(s), \(ActivityDonation.shared.activeCount) active, type declared: \(ActivityDonation.isDeclared)")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }
}
