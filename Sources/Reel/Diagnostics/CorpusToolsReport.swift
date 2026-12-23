import AppKit
import CryptoKit
import Darwin
import Foundation

/// `Reel --corpus-tools-report DIR`: runs every file of a broken-file corpus (tools/make-broken-corpus.py) through the Media Info report,
/// Edit Details (on a copy, with checksums) and the Library's poster maker, each file in its own child process (`--corpus-tools-one FILE`),
/// and prints one line per file. A file passes when nothing crashes or hangs, a refused edit gives one plain sentence and leaves the file
/// byte for byte as it was (and no leftover hidden copy), and an edit that goes ahead leaves a file that opens.
@MainActor
enum CorpusToolsReport {
    static func runIfRequested(_ args: [String]) -> Bool {
        if let i = args.firstIndex(of: "--corpus-tools-one"), i + 1 < args.count {
            let url = URL(fileURLWithPath: args[i + 1])
            Task { @MainActor in
                await one(url)
                exit(0)
            }
            return true
        }
        if let i = args.firstIndex(of: "--corpus-tools-report"), i + 1 < args.count {
            let directory = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            let limit = args.firstIndex(of: "--timeout").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 90
            Task.detached { runAll(directory: directory, timeout: limit) }
            return true
        }
        return false
    }

    // MARK: Child

    private static func sha(_ url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "unreadable" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func one(_ source: URL) async {
        var fields: [String] = []
        // 1. The Media Info report.
        let t0 = Date()
        if let info = try? MediaProbe.probe(source) {
            let text = MediaInfoText.make(info: info, details: MediaDetails.load(source, captions: true), engine: nil, decoding: nil, hardware: nil, speed: nil)
            fields.append("info=ok lines=\(text.split(separator: "\n").count)")
        } else {
            fields.append("info=refused")
        }
        fields.append(String(format: "infoms=%.0f", Date().timeIntervalSince(t0) * 1000))

        // 2. Edit Details, on a copy in a private folder.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("reel-corpus-tools-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent(source.lastPathComponent)
        try? FileManager.default.copyItem(at: source, to: copy)
        let before = sha(copy)
        let t1 = Date()
        do {
            let prepared = try MetadataWriter.prepare(url: copy, changes: [("title", "Corpus Test")], cover: .keep)
            try MetadataWriter.commit(prepared)
            let reopened = (try? MediaProbe.probe(copy)) != nil
            fields.append("edit=\(reopened ? "done" : "BROKEN-RESULT")")
        } catch {
            let reason = error.localizedDescription
            let untouched = sha(copy) == before
            let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0 != source.lastPathComponent }
            let plain = !reason.isEmpty && reason.count <= 200 && !["error -", "averror", "osstatus", "error domain", "code=", "(-", "libav", "invalid argument", "ffmpeg", "cannot allocate", "\n"].contains { reason.lowercased().contains($0) }
            fields.append("edit=refused untouched=\(untouched ? "yes" : "NO") leftovers=\(leftovers.count) plain=\(plain ? "yes" : "NO")")
            fields.append("reason=\"\(reason)\"")
        }
        fields.append(String(format: "editms=%.0f", Date().timeIntervalSince(t1) * 1000))

        // 3. The Library's picture, bounded.
        let posters = LibraryPosters(directory: folder.appendingPathComponent("posters", isDirectory: true))
        let attributes = try? FileManager.default.attributesOfItem(atPath: source.path)
        let file = LibraryFile(path: source.path, folderID: UUID(), relativeDirectory: "", name: source.lastPathComponent,
                               size: (attributes?[.size] as? Int64) ?? 0, modified: Date(), added: Date())
        let t2 = Date()
        let made = await withTaskGroup(of: Bool?.self) { group -> Bool? in
            group.addTask { await posters.poster(for: file).image != nil }
            group.addTask { try? await Task.sleep(for: .seconds(30)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        fields.append("poster=\(made == nil ? "TIMEOUT" : (made! ? "made" : "none"))")
        fields.append(String(format: "posterms=%.0f", Date().timeIntervalSince(t2) * 1000))
        print("TOOLS " + fields.joined(separator: " "))
    }

    // MARK: Parent

    nonisolated static func runAll(directory: URL, timeout: Double) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        var bad = 0
        var tally: [String: Int] = [:]
        for name in names {
            let (ok, line) = runChild(file: directory.appendingPathComponent(name), timeout: timeout)
            if !ok { bad += 1 }
            let key = line.contains("edit=done") ? "edited" : line.contains("edit=refused") ? "refused" : "other"
            tally[key, default: 0] += 1
            print("\(ok ? "ok  " : "BAD ") \(name) · \(line)")
            fflush(stdout)
        }
        print("corpus tools: \(names.count) files, \(bad) not acceptable · " + tally.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        exit(bad == 0 ? 0 : 1)
    }

    nonisolated static func runChild(file: URL, timeout: Double) -> (Bool, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0].hasPrefix("/") ? CommandLine.arguments[0] : (Bundle.main.executablePath ?? CommandLine.arguments[0]))
        process.arguments = ["--corpus-tools-one", file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        var collected = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue(label: "corpus.tools.read").async { collected = pipe.fileHandleForReading.readDataToEndOfFile(); readDone.signal() }
        do { try process.run() } catch { return (false, "could not start: \(error.localizedDescription)") }
        var hung = false
        if done.wait(timeout: .now() + timeout) == .timedOut {
            hung = true
            kill(process.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 5)
        }
        _ = readDone.wait(timeout: .now() + 5)
        if hung { return (false, "HANG after \(Int(timeout)) s") }
        if process.terminationReason == .uncaughtSignal { return (false, "CRASH signal \(process.terminationStatus)") }
        let text = String(decoding: collected, as: UTF8.self)
        guard let line = text.split(separator: "\n").last(where: { $0.hasPrefix("TOOLS ") }).map(String.init) else { return (false, "NO-RESULT exit \(process.terminationStatus)") }
        let body = String(line.dropFirst(6))
        let leftovers = body.contains("leftovers=") && !body.contains("leftovers=0")
        let acceptable = !leftovers && !["untouched=NO", "plain=NO", "BROKEN-RESULT", "TIMEOUT"].contains { body.contains($0) }
        return (acceptable, body)
    }
}
