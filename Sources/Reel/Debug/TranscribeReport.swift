import Foundation

/// `Reel --transcribe FILE [--locale xx-XX] [--from SECONDS] [--out PATH]`: runs the same pipeline as Subtitles ▸ Generate Subtitles… without a
/// window and prints the speed (times faster than playing the file), the number of cues and the cues. `--out` writes the cues as WebVTT (or
/// SubRip when the name ends in .srt). Nothing is saved in the app's folders: this is a check, not a generation.
enum TranscribeReport {
    struct Report {
        var lines: [String]
        var outcome: SubtitleGenerator.Outcome?
    }

    static func lines(for url: URL, locale requested: String?, from start: Double, transcriber: any SpeechTranscribing) async -> Report {
        var out = ["file: \(url.lastPathComponent)"]
        let supported = await transcriber.supportedLocales()
        let installed = await transcriber.installedLocales()
        var language: String?
        if requested == nil, let info = try? MediaProbe.probe(url) { language = (info.audioStreams.first(where: \.isDefault) ?? info.audioStreams.first)?.language }
        let locale: Locale
        if let requested {
            locale = Locale(identifier: requested)
        } else if let pick = SpeechLocalePicker.defaultLocale(trackLanguage: language, supported: supported, installed: installed) {
            locale = pick
        } else {
            out.append("failed: no language chosen; pass --locale xx-XX (supported: \(supported.map(\.identifier).sorted().joined(separator: ", ")))")
            return Report(lines: out, outcome: nil)
        }
        let isInstalled = SpeechLocalePicker.isInstalled(locale, in: installed)
        out.append("locale: \(locale.identifier(.bcp47)) (\(SpeechLocalePicker.displayName(locale))) · model \(isInstalled ? "installed" : "NOT installed")")
        guard isInstalled else {
            out.append("failed: the language model is not on this Mac (nothing is downloaded by this command)")
            return Report(lines: out, outcome: nil)
        }
        do {
            let generator = SubtitleGenerator(transcriber: transcriber)
            let outcome = try await generator.run(.init(url: url, audioStreamIndex: nil, locale: locale, startPosition: start)) { _ in }
            let p = outcome.progress
            out.append("audio: stream \(outcome.audioStreamIndex) (\(outcome.audioCodec)) · \(String(format: "%.1f", p.audioSeconds)) s of sound in \(String(format: "%.2f", p.elapsed)) s")
            out.append("speed: \(String(format: "%.1f", p.speed))× real time · words \(p.wordCount) · cues \(outcome.cues.count)")
            for (i, cue) in outcome.cues.enumerated() {
                out.append(String(format: "%3d  %@ --> %@  %@", i + 1, SubtitleExport.vttTime(cue.start), SubtitleExport.vttTime(cue.end), cue.text.replacingOccurrences(of: "\n", with: " / ")))
            }
            return Report(lines: out, outcome: outcome)
        } catch {
            out.append("failed: \(PlayerModel.plainWords(for: error))")
            return Report(lines: out, outcome: nil)
        }
    }

    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--transcribe"), i + 1 < args.count else { return false }
        let url = URL(fileURLWithPath: args[i + 1])
        func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let locale = option("--locale")
        let start = option("--from").flatMap(Double.init) ?? 0
        let out = option("--out")
        Task { @MainActor in
            let report = await lines(for: url, locale: locale, from: start, transcriber: GuardedSpeechTranscriber(SystemSpeechTranscriber()))
            print(report.lines.joined(separator: "\n"))
            var status: Int32 = report.outcome == nil ? 1 : 0
            if let out, let outcome = report.outcome {
                do {
                    try PlayerModel.write(outcome.cues, language: locale, to: URL(fileURLWithPath: out))
                    print("wrote \(out)")
                } catch {
                    print("could not write \(out): \(error.localizedDescription)")
                    status = 1
                }
            }
            exit(status)
        }
        return true
    }
}
