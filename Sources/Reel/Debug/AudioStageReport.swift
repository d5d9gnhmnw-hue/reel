import AudioToolbox
import AVFoundation
import Foundation

/// Command-line reports of the audio stage:
///   Reel --audio-passthrough-report        → every output device, the encoded formats it advertises, what the system can decode, and what Reel can pass on
///   Reel --audio-stage-report [FILE|OUT]   → CPU cost of each stage feature on stereo and 7.1 at 48 kHz (synthetic signal, one thread's CPU time),
///                                            and, for a media file, its loudness (tag or scan) the way Normalize Volume reads it; an argument that is
///                                            not an existing file is taken as the path to write the report to as well
enum AudioStageReport {
    static func runIfRequested(_ args: [String]) -> Bool {
        if args.contains("--audio-passthrough-report") {
            print(passThroughText(), terminator: "")
            exit(0)
        }
        if let i = args.firstIndex(of: "--audio-stage-report") {
            let operand = i + 1 < args.count && !args[i + 1].hasPrefix("--") ? args[i + 1] : nil
            let isFile = operand.map { FileManager.default.fileExists(atPath: $0) } ?? false
            var text = stageText(media: isFile ? operand.map { URL(fileURLWithPath: $0) } : nil)
            text += "\n"
            print(text, terminator: "")
            if let operand, !isFile { try? text.write(toFile: operand, atomically: true, encoding: .utf8) }
            exit(0)
        }
        return false
    }

    // MARK: Pass-through

    static func passThroughText() -> String {
        var lines = ["Audio pass-through report"]
        let decodable = AudioPassThrough.systemDecodableFormats()
        func has(_ id: UInt32) -> String { decodable.contains(id) ? "yes" : "no" }
        lines.append("System decoders (AudioToolbox kAudioFormatProperty_DecodeFormatIDs): AC-3 \(has(kAudioFormatAC3)) · E-AC-3 \(has(kAudioFormatEnhancedAC3)) · DTS \(has(EncodedAudioFormat.fourCC("dtsc"))) · DTS-HD \(has(EncodedAudioFormat.fourCC("dtsh"))) · MLP/TrueHD \(has(EncodedAudioFormat.fourCC("mlpa")))")
        let devices = AudioDeviceReader.outputDevicesWithRawFormats()
        lines.append("Output devices: \(devices.count)")
        for (device, raw) in devices {
            lines.append("  \(device.summary)\(device.isDefault ? " (system default)" : "")  uid=\(device.uid)")
            let encoded = device.encodedFormats.map(\.title)
            lines.append("    encoded formats the device advertises: " + (encoded.isEmpty ? "none" : encoded.joined(separator: ", ")))
            lines.append("    physical formats: " + (raw.isEmpty ? "(none listed)" : raw.joined(separator: "; ")))
            let status = AudioPassThrough.status(switchOn: true, device: device, codec: "eac3", downmixToStereo: false)
            lines.append("    Pass Through to Receiver for Dolby Digital Plus: " + (status.isEngaged ? "would be used" : "off (\(reason(status)))"))
        }
        lines.append("What Reel can send untouched: " + AudioPassThrough.sendable.map(\.title).sorted().joined(separator: ", ") + " (compressed packets handed to the system, which sends them on to a device that advertises the format).")
        lines.append("DTS, DTS-HD and Dolby TrueHD: not sent as they are. The system has no decoder for them, and packing them as IEC 61937 into an exclusive-mode output stream needs a device that lists an encoded format; none here does, so it could not be heard or checked.")
        lines.append("Sound through a real receiver has not been heard.")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func reason(_ status: AudioPassThrough.Status) -> String {
        switch status {
        case .unavailable(let why), .notThisTrack(let why): why
        default: ""
        }
    }

    // MARK: Stage cost

    struct Cost {
        var label: String
        var stereo: Double
        var surround: Double
    }

    /// Fills `count` frames of `channels` with a deterministic mix of a few sines and noise-like content.
    static func signal(channels: Int, frames: Int, rate: Double) -> [Float] {
        var out = [Float](repeating: 0, count: frames * channels)
        var seed: UInt32 = 12345
        for f in 0..<frames {
            for c in 0..<channels {
                seed = seed &* 1664525 &+ 1013904223
                let noise = Float(Int32(bitPattern: seed)) / Float(Int32.max) * 0.05
                let tone = Float(0.2 * sin(2 * Double.pi * (220 * Double(c + 1)) * Double(f) / rate))
                out[f * channels + c] = tone + noise
            }
        }
        return out
    }

    static func threadCPU() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
    }

    /// CPU seconds per second of audio, as a percentage of one core.
    static func cost(channels: Int, setup: (AudioStageControls, AudioStage) -> Void, seconds: Double = 20, rate: Double = 48_000) -> Double {
        let roles: AudioChannelRoles = channels == 8 ? .full(mask: 0x63F, channels: 8) : .stereo()
        let controls = AudioStageControls()
        let stage = AudioStage(sampleRate: rate, roles: roles, controls: controls)
        setup(controls, stage)
        let frames = Int(seconds * rate)
        var samples = signal(channels: channels, frames: frames, rate: rate)
        let start = threadCPU()
        samples.withUnsafeMutableBufferPointer { buffer in
            var at = 0
            while at < frames {
                let n = min(1024, frames - at)
                stage.process(interleaved: buffer.baseAddress! + at * channels, frames: n)
                at += n
            }
        }
        return (threadCPU() - start) / seconds * 100
    }

    static func costs() -> [Cost] {
        func eq(_ c: AudioStageControls) { c.apply(stereoMode: .stereo, equalizer: EqualizerPreset.rock.curve, normalize: false, passThrough: false) }
        let features: [(String, (AudioStageControls, AudioStage) -> Void)] = [
            ("everything off", { _, _ in }),
            ("stereo mode (mono)", { c, _ in c.apply(stereoMode: .mono, equalizer: .flat, normalize: false, passThrough: false) }),
            ("equalizer (Rock, 10 bands + preamp)", { c, _ in eq(c) }),
            ("normalize volume (meter + gain)", { c, _ in c.apply(stereoMode: .stereo, equalizer: .flat, normalize: true, passThrough: false); c.setNormalization(gainDB: -6) }),
            ("night mode", { _, s in s.dynamics.nightMode = true }),
            ("all of them", { c, s in c.apply(stereoMode: .mono, equalizer: EqualizerPreset.rock.curve, normalize: true, passThrough: false); c.setNormalization(gainDB: -6); s.dynamics.nightMode = true }),
        ]
        return (features + AudioEffectsReport.costFeatures).map { label, setup in
            Cost(label: label, stereo: cost(channels: 2, setup: setup), surround: cost(channels: 8, setup: setup))
        }
    }

    /// Allocations made on the processing thread, per feature, over 100 buffers of 7.1 after a warm-up. Needs an optimized build to mean anything:
    /// a debug build allocates inside unspecialized generic iterators. Nil when the system does not expose the allocation hook.
    static func allocationAudit() -> [(label: String, count: Int)]? {
        guard let hook = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return nil }
        let slot = hook.assumingMemoryBound(to: Optional<@convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void>.self)
        let features: [(String, (AudioEnhancementBox) -> Void)] = [
            ("everything off", { _ in }),
            ("stereo mode (mono)", { $0.stage.apply(stereoMode: .mono, equalizer: .flat, normalize: false, passThrough: false) }),
            ("equalizer", { $0.stage.apply(stereoMode: .stereo, equalizer: EqualizerPreset.rock.curve, normalize: false, passThrough: false) }),
            ("normalize volume", { $0.stage.apply(stereoMode: .stereo, equalizer: .flat, normalize: true, passThrough: false); $0.stage.setNormalization(gainDB: -3) }),
            ("night mode", { $0.nightMode = true }),
            ("dialogue boost", { $0.dialogueBoost = true }),
            ("volume boost", { $0.volumeBoost = 1.5 }),
            ("all of them", { $0.stage.apply(stereoMode: .swap, equalizer: EqualizerPreset.rock.curve, normalize: true, passThrough: false); $0.nightMode = true; $0.dialogueBoost = true; $0.volumeBoost = 1.5 }),
        ]
        var out: [(String, Int)] = []
        for (label, setup) in features + AudioEffectsReport.allocationFeatures {
            let box = AudioEnhancementBox()
            setup(box)
            let stage = AudioStage(sampleRate: 48_000, roles: .full(mask: 0x63F, channels: 8), controls: box.stage)
            box.sync(stage)
            var samples = signal(channels: 8, frames: 1024, rate: 48_000)
            samples.withUnsafeMutableBufferPointer { for _ in 0..<50 { stage.process(interleaved: $0.baseAddress!, frames: 1024) } }
            MallocCounter.reset(thread: pthread_self())
            slot.pointee = { type, _, _, _, _, _ in MallocCounter.note(type) }
            samples.withUnsafeMutableBufferPointer { for _ in 0..<100 { stage.process(interleaved: $0.baseAddress!, frames: 1024) } }
            slot.pointee = nil
            out.append((label, MallocCounter.count))
        }
        return out
    }

    static var buildKind: String {
        #if DEBUG
        "debug build"
        #else
        "release build"
        #endif
    }

    static func stageText(media: URL?) -> String {
        var lines = ["Audio stage report",
                     "Order: stereo mode → equalizer + preamp → Karaoke → Stereo Widener → Crossfeed → normalization gain → Compressor → dialogue boost → night mode compressor → volume boost → limiter",
                     "CPU per second of audio at 48 kHz, as % of one core (this thread's CPU time over 20 s of synthetic sound, 1024-frame buffers):"]
        lines[2] += " [\(buildKind)]"
        for c in costs() {
            lines.append("  " + c.label.padding(toLength: 38, withPad: " ", startingAt: 0) + String(format: " stereo %6.3f%%   7.1 %6.3f%%", c.stereo, c.surround))
        }
        lines.append("")
        lines.append("Allocations on the audio thread (100 buffers of 7.1 after warm-up) [\(buildKind)]:")
        if let audit = allocationAudit() {
            for a in audit { lines.append("  " + a.label.padding(toLength: 38, withPad: " ", startingAt: 0) + " \(a.count)") }
        } else {
            lines.append("  not available on this system")
        }
        lines.append(AudioEffectsReport.measurementText())
        if let media {
            lines.append("")
            lines.append("Loudness of \(media.lastPathComponent):")
            do {
                let scanner = try LoudnessScanner(url: media, streamIndex: nil)
                let tagged = scanner.run(skipScanIfTagged: false)
                if let tag = tagged.tag { lines.append(String(format: "  tag: %@ → %.1f LUFS", tag.source, tag.lufs)) } else { lines.append("  tag: none") }
                if let lufs = Loudness.integrated(tagged.blocks) {
                    lines.append(String(format: "  scanned: %.1f LUFS from %.0f s of sound (%d blocks) in %.2f s", lufs, tagged.scannedSeconds, tagged.blocks.count, tagged.elapsed))
                    for target in AudioSettings.targetChoices {
                        lines.append(String(format: "  gain to reach %@: %+.1f dB", AudioSettings.targetTitle(target) as NSString, Loudness.gain(target: target, measured: lufs)))
                    }
                } else {
                    lines.append("  scanned: nothing above the silence gate (\(tagged.blocks.count) blocks)")
                }
            } catch {
                lines.append("  could not be read: \(error.localizedDescription)")
            }
        }
        return lines.joined(separator: "\n")
    }
}


/// Counts allocations made by one thread through `malloc_logger` (the hook `malloc_history` uses). Only the thread that called `reset` is counted.
enum MallocCounter {
    nonisolated(unsafe) static var count = 0
    nonisolated(unsafe) static var thread: pthread_t?

    static func reset(thread: pthread_t) { count = 0; self.thread = thread }

    static func note(_ type: UInt32) {
        // stack_logging_type_alloc = 2 (a realloc carries both alloc and dealloc bits); frees alone are not counted.
        guard type & 2 != 0, let thread, pthread_equal(pthread_self(), thread) != 0 else { return }
        count += 1
    }
}
