import Foundation

/// `Reel --translate-subtitles FILE --track N | --subtitle PATH --to xx [--from yy] [--out PATH]`: runs the pipeline of Subtitles ▸ Translate
/// Subtitles… without a window. FILE is a video (then `--track N` is its Nth subtitle track, counted from 1) or a subtitle file (then
/// `--subtitle` is not needed, or `--subtitle PATH` names it). Prints the language pair, whether the models are installed, whether it ran on
/// the device, the speed and the cues; `--out` writes them as WebVTT or, when the name ends in .srt, SubRip. Nothing is downloaded and
/// nothing is saved in the app's folders.
enum TranslateReport {
    struct Report {
        var lines: [String]
        var outcome: SubtitleTranslationRunner.Outcome?
    }

    static func lines(source: [GeneratedCue], sourceName: String, from requested: String?, trackLanguage: String?, to target: String, translator: any SubtitleTranslating) async -> Report {
        var out = ["source: \(sourceName) · \(source.count) cues"]
        let supported = await translator.supportedLanguages()
        var from = TranslationLanguages.match(requested, in: supported)
        var how = "given"
        if from == nil, requested == nil {
            from = TranslationLanguages.match(trackLanguage, in: supported)
            how = "from the track's language tag"
            if from == nil {
                from = TranslationLanguages.match(TranslationLanguages.detect(source.map(\.text)), in: supported)
                how = "detected from the text"
            }
        }
        guard let from else { out.append("failed: the source language is not one this Mac translates; pass --from xx (supported: \(supported.sorted().joined(separator: ", ")))"); return Report(lines: out, outcome: nil) }
        guard let to = TranslationLanguages.match(target, in: supported) else { out.append("failed: the target language \(target) is not one this Mac translates (supported: \(supported.sorted().joined(separator: ", ")))"); return Report(lines: out, outcome: nil) }
        let status = await translator.status(from: from, to: to)
        out.append("pair: \(from) (\(how)) -> \(to) · models \(status == .installed ? "installed" : (status == .needsDownload ? "NOT installed" : "not supported"))")
        guard status == .installed else {
            out.append("failed: this pair is not ready on this Mac (nothing is downloaded by this command)")
            return Report(lines: out, outcome: nil)
        }
        do {
            let outcome = try await SubtitleTranslationRunner(translator: translator).run(cues: source, from: from, to: to, playhead: 0) { _ in }
            let p = outcome.progress
            out.append("on device: \(outcome.onDevice ? "yes (the Translation framework has no server mode; a session made with installed models cannot download)" : "no")")
            out.append("speed: \(String(format: "%.1f", p.speed)) sentences/s · \(String(format: "%.1f", Double(outcome.cues.count) / max(p.elapsed, 0.001))) cues/s · \(String(format: "%.2f", p.elapsed)) s · \(outcome.requests) requests · untranslated \(outcome.untranslated)")
            for (i, cue) in outcome.cues.enumerated() {
                out.append(String(format: "%3d  %@ --> %@  %@", i + 1, SubtitleExport.vttTime(cue.start), SubtitleExport.vttTime(cue.end), cue.text.replacingOccurrences(of: "\n", with: " / ")))
            }
            return Report(lines: out, outcome: outcome)
        } catch {
            out.append("failed: \(PlayerModel.translationWords(for: error))")
            return Report(lines: out, outcome: nil)
        }
    }

    /// The cues and name of what the arguments point at.
    static func loadSource(file: URL, track: Int?, subtitle: String?) throws -> (cues: [GeneratedCue], name: String, language: String?) {
        func convert(_ cues: [SubtitleCue]) -> [GeneratedCue] { cues.compactMap { c in c.text.flatMap { $0.isEmpty ? nil : GeneratedCue(start: c.start, end: c.end, text: $0) } } }
        if let subtitle {
            let url = URL(fileURLWithPath: subtitle)
            return (convert(try SubtitleFile.load(url)), url.lastPathComponent, nil)
        }
        if let track {
            let info = try MediaProbe.probe(file)
            let streams = info.subtitleStreams
            guard track >= 1, track <= streams.count else { throw SubtitleTranslationError(message: "\(file.lastPathComponent) has \(streams.count) subtitle tracks; --track must be 1 to \(streams.count)") }
            let stream = streams[track - 1]
            return (convert(try SubtitleFile.loadEmbedded(of: file, streamIndex: stream.index)), "\(file.lastPathComponent) subtitle track \(track) (\(stream.displayName))", stream.language)
        }
        return (convert(try SubtitleFile.load(file)), file.lastPathComponent, nil)
    }

    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--translate-subtitles"), i + 1 < args.count else { return false }
        func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let file = URL(fileURLWithPath: args[i + 1])
        guard let target = option("--to") else { print("failed: --to xx is needed (the language to translate into)"); exit(2) }
        let from = option("--from"), out = option("--out")
        let track = option("--track").flatMap(Int.init)
        let subtitle = option("--subtitle")
        Task { @MainActor in
            do {
                let source = try loadSource(file: file, track: track, subtitle: subtitle)
                let report = await lines(source: source.cues, sourceName: source.name, from: from, trackLanguage: source.language, to: target, translator: GuardedSubtitleTranslator(SystemSubtitleTranslator()))
                print(report.lines.joined(separator: "\n"))
                var status: Int32 = report.outcome == nil ? 1 : 0
                if let out, let outcome = report.outcome {
                    do { try PlayerModel.write(outcome.cues, language: target, to: URL(fileURLWithPath: out)); print("wrote \(out)") } catch { print("could not write \(out): \(error.localizedDescription)"); status = 1 }
                }
                exit(status)
            } catch {
                print("failed: \(PlayerModel.translationWords(for: error))")
                exit(1)
            }
        }
        return true
    }
}
