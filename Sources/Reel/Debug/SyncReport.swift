import Foundation

/// `Reel --sync-subtitles FILE (--subtitle PATH | --track N) [--locale xx-XX] [--audio-stream N] [--out PATH]`: runs the pipeline of Subtitles ▸ Sync Subtitles to
/// Sound… without a window. FILE is a video; `--subtitle` names a subtitle file, `--track N` the Nth subtitle track inside the video (from 1).
/// Prints the stretches listened to, the method, the places that agreed, the offset and rate, the distances, the confidence and the verdict;
/// `--out` writes the corrected subtitles as WebVTT or, when the name ends in .srt, SubRip (only when the finding is applied). Nothing is
/// downloaded and nothing is saved in the app's folders. Exit status 0 when the finding is applied or the subtitles are already in sync, 1 when it
/// is refused or fails.
enum SyncReport {
    struct Report {
        var lines: [String]
        var outcome: SubtitleSyncRunner.Outcome?
    }

    static func lines(file: URL, cues: [SyncCue], sourceName: String, locale requested: String?, audioStream: Int? = nil, transcriber: any SpeechTranscribing) async -> Report {
        var out = ["file: \(file.lastPathComponent)", "subtitles: \(sourceName) · \(cues.count) cues"]
        let supported = await transcriber.supportedLocales()
        let installed = await transcriber.installedLocales()
        var language: String?
        if requested == nil, let info = try? MediaProbe.probe(file) { language = (info.audioStreams.first(where: \.isDefault) ?? info.audioStreams.first)?.language }
        let locale: Locale
        if let requested { locale = Locale(identifier: requested) }
        else if let pick = SpeechLocalePicker.defaultLocale(trackLanguage: language, supported: supported, installed: installed) { locale = pick }
        else {
            out.append("failed: no spoken language chosen; pass --locale xx-XX (supported: \(supported.map(\.identifier).sorted().joined(separator: ", ")))")
            return Report(lines: out, outcome: nil)
        }
        guard SpeechLocalePicker.isInstalled(locale, in: installed) else {
            out.append("locale: \(locale.identifier(.bcp47)) · model NOT installed")
            out.append("failed: the language model is not on this Mac (nothing is downloaded by this command)")
            return Report(lines: out, outcome: nil)
        }
        out.append("locale: \(locale.identifier(.bcp47)) (\(SpeechLocalePicker.displayName(locale))) · model installed · nothing is downloaded")
        do {
            let outcome = try await SubtitleSyncRunner(transcriber: transcriber).run(.init(url: file, audioStreamIndex: audioStream, locale: locale, cues: cues)) { _, _ in }
            let r = outcome.result
            out.append("audio: stream \(outcome.audioStreamIndex) (\(outcome.audioCodec)) · listened to \(String(format: "%.0f", outcome.audioSeconds)) s of sound in \(outcome.windows.count) stretches (\(outcome.rounds) round\(outcome.rounds == 1 ? "" : "s")) in \(String(format: "%.2f", outcome.elapsed)) s")
            out.append("stretches: " + outcome.windows.map { String(format: "%.0f-%.0f (%d words)", $0.start, $0.end, $0.words.count) }.joined(separator: ", "))
            out.append("method: \(r.method.plainName)")
            if r.method == .words {
                out.append("places: \(r.inliers) of \(r.anchors) agree · stretches heard \(r.windowsHeard), agreeing \(r.windowsAgreeing)\(r.piecewise ? " · PIECEWISE (part of the file fits elsewhere)" : "")")
            } else {
                out.append(String(format: "overlap: %.0f%% of the subtitles' time falls on speech · %d cues", (r.overlap ?? 0) * 100, r.anchors))
            }
            out.append(String(format: "offset: %+.3f s (delay %+.1f s) · rate: %.5f%@", r.offset, r.delay, r.rate, r.snappedRatio.map { " (snapped to \($0))" } ?? ""))
            out.append(String(format: "residuals: median %.3f s, 90th percentile %.3f s · confidence: %@", r.medianResidual, r.residualP90, r.confidence.rawValue))
            switch r.verdict {
            case .apply: out.append("verdict: APPLY · \(r.summary)")
            case .alreadyInSync: out.append("verdict: ALREADY IN SYNC · \(r.summary)")
            case .refused(let why): out.append("verdict: REFUSED (\(why.rawValue)) · \(r.summary)")
            }
            return Report(lines: out, outcome: outcome)
        } catch {
            out.append("failed: \(PlayerModel.plainWords(for: error))")
            return Report(lines: out, outcome: nil)
        }
    }

    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--sync-subtitles"), i + 1 < args.count else { return false }
        func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let file = URL(fileURLWithPath: args[i + 1])
        let out = option("--out"), locale = option("--locale")
        let track = option("--track").flatMap(Int.init), subtitle = option("--subtitle")
        guard track != nil || subtitle != nil else { print("failed: --subtitle PATH or --track N is needed"); exit(2) }
        Task { @MainActor in
            do {
                let source = try TranslateReport.loadSource(file: file, track: track, subtitle: subtitle)
                let cues = source.cues.map { SyncCue(start: $0.start, end: $0.end, text: $0.text) }
                let report = await lines(file: file, cues: cues, sourceName: source.name, locale: locale, audioStream: option("--audio-stream").flatMap(Int.init), transcriber: GuardedSpeechTranscriber(SystemSpeechTranscriber()))
                print(report.lines.joined(separator: "\n"))
                var status: Int32 = 1
                if let result = report.outcome?.result, result.verdict == .apply || result.verdict == .alreadyInSync { status = 0 }
                if let out, let result = report.outcome?.result, result.verdict == .apply || result.verdict == .alreadyInSync {
                    let fixed = SubtitleSync.corrected(source.cues, offset: result.verdict == .apply ? result.offset : 0, rate: result.verdict == .apply ? result.rate : 1)
                    do { try PlayerModel.write(fixed, language: nil, to: URL(fileURLWithPath: out)); print("wrote \(out)") } catch { print("could not write \(out): \(error.localizedDescription)"); status = 1 }
                } else if out != nil { print("nothing written: the finding was not applied") }
                exit(status)
            } catch {
                print("failed: \(PlayerModel.translationWords(for: error))")
                exit(1)
            }
        }
        return true
    }
}
