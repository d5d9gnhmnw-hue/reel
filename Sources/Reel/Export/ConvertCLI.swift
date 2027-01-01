import Foundation

/// Reel --convert IN --preset NAME [--from S] [--to S] [--keep-audio N,..] [--keep-subtitles N,..] [--burn-subtitle N]
///        [--quality 0...1] [--max-height H] [--max-fps N] [--tone-map] [--deinterlace [on|off|auto]] [--rotate D] [--flip-h] [--flip-v] [--crop X,Y,W,H]
///        [--adjust "contrast=1.2,..."] [--audio-language CODE] [--container mp4|mov|mkv] --out PATH
///   Converts headlessly and prints the plan (per track: copy or encode, which encoder, hardware or not), the speed in x real time,
///   the process CPU use, and the result of re-opening the new file.
/// Reel --convert IN --also FILE [--also FILE ...] --out-dir DIR --preset NAME ...   converts every file with the same choices and prints a summary.
/// Reel --convert-report IN --preset NAME ...     prints the plan only (nothing is written).
/// Names for --preset: keep, apple-hevc, apple-h264, smaller-1080, smaller-720, prores, aac, alac, flac, mp3, opus, audio-copy.
final class PrintClock: @unchecked Sendable { var value = 0.0 }

enum ConvertCLI {
    static func runIfRequested(_ args: [String]) -> Bool {
        let planOnly = args.firstIndex(of: "--convert-report")
        guard let i = planOnly ?? args.firstIndex(of: "--convert"), i + 1 < args.count else { return false }
        let source = URL(fileURLWithPath: args[i + 1])
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        func list(_ flag: String) -> [Int]? { value(flag).map { $0.split(separator: ",").compactMap { Int($0) } } }
        let presetName = value("--preset") ?? "keep"
        guard let preset = ConvertPreset.named(presetName) else {
            print("unknown preset \(presetName); choose one of: " + ConvertPreset.allCases.map(\.cliName).joined(separator: ", "))
            exit(2)
        }
        var request = ConvertRequest(source: source, destination: URL(fileURLWithPath: value("--out") ?? "/dev/null/none"), preset: preset)
        if let c = value("--container") { request.container = OutputContainer.allCases.first { $0.rawValue == c || $0.fileExtension == c } ?? .mp4 }
        request.quality = value("--quality").flatMap(Double.init) ?? 0.6
        request.maxHeight = value("--max-height").flatMap(Int.init)
        request.audioStreams = list("--keep-audio")
        request.subtitleStreams = list("--keep-subtitles")
        request.burnSubtitle = value("--burn-subtitle").flatMap(Int.init)
        request.from = value("--from").flatMap(Double.init)
        request.to = value("--to").flatMap(Double.init)
        request.picture = ConvertPicture.parse(arguments: args)
        // --adjust "contrast=1.2,saturation=1.3" (or none / one / all): the Video Adjustments the window would show, applied by the same stage.
        if let text = value("--adjust") {
            let look = VideoLook.parse(adjust: text, geometry: nil)
            request.adjustments = look.picture.isNeutral ? nil : look.picture
        }
        request.audioLanguage = value("--audio-language")
        request.maxFrameRate = value("--max-fps").flatMap(Double.init)
        if args.contains("--tone-map") { request.hdrHandling = .toneMap }
        // --deinterlace [on|off|auto]: a bare flag means on; with no flag the picture is checked and deinterlaced only when it really is interlaced.
        let deinterlaceWord = value("--deinterlace").map { $0.lowercased() }
        request.deinterlace = args.contains("--deinterlace") && deinterlaceWord != "off" && deinterlaceWord != "auto"
        request.deinterlaceAutomatic = !args.contains("--deinterlace") || deinterlaceWord == "auto"
        let planOnlyMode = planOnly != nil
        // --also FILE (repeat) with --out-dir DIR: the same choices for several files, one after the other, with a summary at the end.
        let also = args.indices.filter { args[$0] == "--also" && $0 + 1 < args.count }.map { URL(fileURLWithPath: args[$0 + 1]) }
        if !also.isEmpty, let dir = value("--out-dir") {
            let folder = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            DispatchQueue.global(qos: .userInitiated).async { exit(runBatch(template: request, sources: [source] + also, folder: folder, planOnly: planOnlyMode)) }
            return true
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let code = run(request, planOnly: planOnlyMode)
            exit(code)
        }
        return true
    }

    /// Every file with the same choices; a file that fails does not stop the others. Prints the summary the Conversions window shows.
    static func runBatch(template: ConvertRequest, sources: [URL], folder: URL, planOnly: Bool) -> Int32 {
        let planned = ConvertBatchPlanner.requests(template: template, sources: sources, folder: folder)
        var converted = 0
        var failed: [String] = []
        for item in planned.items {
            print("--- \(item.title)")
            if run(item.request, planOnly: planOnly) == 0 { converted += 1 } else { failed.append(item.title) }
        }
        var line = "batch: \(converted) of \(sources.count) converted"
        if !failed.isEmpty { line += " · failed: " + failed.joined(separator: ", ") }
        if !planned.skipped.isEmpty { line += " · not started: " + planned.skipped.map { "\($0.name) (\($0.reason))" }.joined(separator: "; ") }
        print(line)
        return failed.isEmpty && planned.skipped.isEmpty ? 0 : 1
    }

    static func describe(plan: ConvertPlan) -> String {
        var lines = ["plan: container=\(plan.container.title) (.\(plan.container.fileExtension)) duration=\(String(format: "%.2f", plan.duration))s estimated=\(ConvertEstimate.describe(bytes: plan.estimatedBytes))"]
        if let b = plan.blocker { lines.append("blocked: \(b)") }
        for t in plan.tracks {
            lines.append("  track \(t.sourceIndex) \(t.kind.rawValue): \(t.title) -> \(t.actionDescription)" + (t.note.map { " [\($0)]" } ?? ""))
        }
        for n in plan.notes { lines.append("note: \(n)") }
        return lines.joined(separator: "\n")
    }

    static func run(_ request: ConvertRequest, planOnly: Bool) -> Int32 {
        do {
            let info = try MediaProbe.forConverting(request.source)
            let stampBefore = ConvertVerify.SourceStamp(request.source)
            let size = (try? request.source.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: size)
            print("source: \(request.source.lastPathComponent) preset=\(request.preset.cliName)")
            print(describe(plan: plan))
            print("encoder: \(EncoderReport.forConvert(plan))")
            if planOnly { return plan.blocker == nil ? 0 : 1 }
            if plan.blocker != nil { return 1 }
            let converter = MediaConverter(request: request, info: info, plan: plan)
            let monitor = SystemMonitor()
            _ = monitor.sample()
            let started = Date()
            let last = PrintClock()
            converter.onProgress = { p in
                if p.wall - last.value >= 2 { last.value = p.wall; print(String(format: "  %.0f%% (%.1f of %.1f s) %.1fx", p.fraction * 100, p.seconds, p.total, p.speed)) }
            }
            var result = try converter.run()
            let cpu = monitor.sample().processCPU
            result.cpuPercent = cpu
            print(String(format: "result: wall=%.2fs media=%.2fs speed=%.1fx cpu=%.0f%% (of one core) size=%@", Date().timeIntervalSince(started), result.mediaSeconds, result.speed, cpu, ConvertEstimate.describe(bytes: result.bytes)))
            print("frames: \(result.videoFrames)")
            if result.leftOutPictures { print("note: Damaged pictures were left out.") }
            if let note = result.endsEarlyNote { print("note: " + note) }
            if let note = result.beganEarlierNote { print("note: " + note) }
            if result.rewroteSound { print("note: Some of the sound is missing in the original. There is silence there now, and that track was converted.") }
            if let d = result.hardwareDecode { print("hardware decode: \(d ? "yes" : "no")") }
            if let e = result.hardwareEncode { print("hardware encode: \(e ? "yes" : "no")") }
            if !result.pathDescription.isEmpty { print("path: \(result.pathDescription)") }
            if result.hardwareDecode != nil { print("zero-copy decode to encode: \(result.zeroCopy ? "yes" : "no")") }
            var checks = ConvertVerify.verify(plan: converter.plan, source: info, request: request, output: result.url, measuredSeconds: result.mediaSeconds)
            if let changed = ConvertVerify.sourceChangedCheck(before: stampBefore, source: request.source) { checks.append(changed) }
            if let missing = ConvertVerify.missingPartsCheck(result) { checks.append(missing) }
            let captions = ConvertCaptions.finish(info: info, convertPlan: plan, request: request, output: result.url)
            if let check = captions.check { checks.append(check) }
            if let note = captions.plan.note { print("captions: \(note)") }
            print("verification:")
            print(ConvertVerify.summary(checks))
            let failed = checks.filter { !$0.passed }
            print("verify: \(failed.isEmpty ? "PASS" : "FAIL (\(failed.count))")")
            return failed.isEmpty ? 0 : 1
        } catch {
            print("failed: \(error.localizedDescription)")
            return 1
        }
    }
}
