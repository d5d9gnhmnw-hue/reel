import AVFoundation
import CFFmpeg
import CoreMedia
import XCTest
@testable import Reel

/// Bug hunt 17 (0.1.18 stabilization): the audio path and the app-shell leftovers.
/// What this file can and cannot show: channel order and levels are checked in the decoded buffers (one tone per
/// channel, found per output channel with a Goertzel filter); nothing here is played through speakers.
enum AudioMatrixSupport {
    /// One tone per native channel index (bit order of the FFmpeg and CoreAudio channel masks).
    static let frequencies: [Double] = [440, 554, 659, 110, 784, 880, 1319, 1480, 988, 1109, 1568, 1760, 1976, 2093, 2349, 2637, 2794, 3136]

    struct Decoded {
        var rate: Int32 = 0
        var channels = 0
        var mask: UInt64 = 0
        var samples: [Float] = []       // interleaved
        var firstStart: Double?
        var lastEnd: Double = 0
        var frames: Int { channels > 0 ? samples.count / channels : 0 }
        var seconds: Double { rate > 0 ? Double(frames) / Double(rate) : 0 }
    }

    /// Everything the first audio stream of a file produces through `AudioDecoder`.
    static func decode(_ url: URL, preferStereo: Bool = false) throws -> Decoded {
        let demuxer = try Demuxer(url: url)
        guard let stream = demuxer.info.audioStreams.first?.index else { throw FFmpegError(-1, "no audio stream") }
        demuxer.setActiveStreams([stream])
        let decoder = try AudioDecoder(parameters: demuxer.codecParameters(stream), timeBase: demuxer.timeBase(stream),
                                       startOffsetSeconds: demuxer.startOffsetSeconds, preferStereo: preferStereo)
        var out = Decoded()
        func drain() {
            while true {
                switch decoder.receive() {
                case .sample(let o):
                    out.rate = decoder.sampleRate; out.channels = Int(decoder.channels); out.mask = decoder.channelMask
                    if out.firstStart == nil { out.firstStart = o.start.seconds }
                    out.lastEnd = o.end.seconds
                    guard let block = CMSampleBufferGetDataBuffer(o.sampleBuffer) else { continue }
                    let length = CMBlockBufferGetDataLength(block)
                    var data = [UInt8](repeating: 0, count: length)
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &data)
                    data.withUnsafeBytes { out.samples.append(contentsOf: $0.bindMemory(to: Float.self)) }
                case .needsInput, .endOfStream, .failure: return
                }
            }
        }
        loop: while true {
            switch demuxer.readPacket() {
            case .packet(let p):
                if p.streamIndex == stream { _ = decoder.send(p); drain() }
            case .endOfStream, .failure: break loop
            }
        }
        _ = decoder.send(nil); drain()
        return out
    }

    /// Amplitude of `frequency` in one channel of interleaved samples (Goertzel), ignoring the first and last 10 %.
    static func amplitude(_ d: Decoded, channel: Int, frequency: Double) -> Double {
        let n = d.frames
        guard n > 100, frequency < Double(d.rate) / 2 else { return 0 }
        let lo = n / 10, hi = n - n / 10
        let w = 2 * Double.pi * frequency / Double(d.rate)
        let coeff = 2 * cos(w)
        var s1 = 0.0, s2 = 0.0
        for i in lo..<hi {
            let s = Double(d.samples[i * d.channels + channel]) + coeff * s1 - s2
            s2 = s1; s1 = s
        }
        let power = s1 * s1 + s2 * s2 - coeff * s1 * s2
        return 2 * sqrt(max(power, 0)) / Double(hi - lo)
    }

    /// "bit:amplitude" of the strongest tone in each channel, for failure messages.
    static func toneMap(_ d: Decoded) -> String {
        (0..<d.channels).map { ch in
            let best = frequencies.enumerated().map { ($0.offset, amplitude(d, channel: ch, frequency: $0.element)) }.max { $0.1 < $1.1 }!
            return String(format: "%d:%.2f", best.0, best.1)
        }.joined(separator: " ")
    }

    static func setBits(_ mask: UInt64) -> [Int] { (0..<18).filter { mask & (1 << UInt64($0)) != 0 } }

    static func mask(of layoutName: String) -> UInt64? {
        var layout = AVChannelLayout()
        guard av_channel_layout_from_string(&layout, layoutName) == 0 else { return nil }
        defer { av_channel_layout_uninit(&layout) }
        return withUnsafePointer(to: &layout) { reel_channel_mask($0) }
    }
}


/// Per-channel tone fixtures made with the Homebrew ffmpeg (the same dependency the other test files use).
enum AudioFixtureMaker {
    private static let lock = NSLock()
    private static var made: [String: URL] = [:]
    /// FFmpeg's channel names in mask-bit order.
    static let channelNames = ["FL", "FR", "FC", "LFE", "BL", "BR", "FLC", "FRC", "BC", "SL", "SR", "TC", "TFL", "TFC", "TFR", "TBL", "TBC", "TBR"]

    @discardableResult
    static func run(_ tool: String, _ args: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// One sine per channel of `layout`, tone chosen by the channel's native index (see `AudioMatrixSupport.frequencies`),
    /// encoded with `codec` into `ext`. Nil when the installed encoder does not take the combination.
    static func tones(_ name: String, codec: [String], layout: String, rate: Int, ext: String, seconds: Double = 0.5) -> URL? {
        lock.lock(); defer { lock.unlock() }
        let file = "\(name)__\(layout.replacingOccurrences(of: "(", with: "_").replacingOccurrences(of: ")", with: ""))__\(rate).\(ext)"
        if let url = made[file] { return url }
        guard let mask = AudioMatrixSupport.mask(of: layout) else { return nil }
        let bits = AudioMatrixSupport.setBits(mask)
        try? FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        let url = Fixtures.dir.appendingPathComponent(file)
        var args = ["-hide_banner", "-loglevel", "error", "-y"]
        for bit in bits { args += ["-f", "lavfi", "-i", "sine=f=\(Int(AudioMatrixSupport.frequencies[bit])):r=\(rate):d=\(seconds + 0.3)"] }
        let filter: String
        if bits.count == 1 {
            filter = "[0:a]aformat=channel_layouts=\(layout),volume=2.4[a]"
        } else {
            let map = bits.enumerated().map { "\($0.offset).0-\(channelNames[$0.element])" }.joined(separator: "|")
            filter = (0..<bits.count).map { "[\($0):a]" }.joined() + "join=inputs=\(bits.count):channel_layout=\(layout):map=\(map),volume=2.4[a]"
        }
        args += ["-filter_complex", filter, "-map", "[a]"] + codec + ["-t", "\(seconds)", url.path]
        guard run(Fixtures.ffmpeg, args), (try? url.checkResourceIsReachable()) == true else { return nil }
        made[file] = url
        return url
    }
}
// MARK: - The system's own Dolby decode (what the renderer does with the compressed path) against libavcodec PCM

import AudioToolbox

enum SystemDolbyDecode {
    final class Feed {
        var packets: [[UInt8]]
        var index = 0
        var current: [UInt8] = []
        var description = AudioStreamPacketDescription()
        let channels: UInt32
        init(packets: [[UInt8]], channels: UInt32) { self.packets = packets; self.channels = channels }
    }

    /// Decodes AC-3 / E-AC-3 packets with the AudioToolbox converter, the decoder the renderer uses, to interleaved float
    /// in the layout `tag` names (the layout the engine declares to the renderer).
    static func decode(packets: [[UInt8]], codec: AudioFormatID, rate: Double, channels: UInt32, framesPerPacket: UInt32, tag: AudioChannelLayoutTag) -> [Float]? {
        var input = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: codec, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: framesPerPacket,
                                                mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        var output = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                 mBytesPerPacket: channels * 4, mFramesPerPacket: 1, mBytesPerFrame: channels * 4, mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
        var converter: AudioConverterRef?
        guard AudioConverterNew(&input, &output, &converter) == noErr, let converter else { return nil }
        defer { AudioConverterDispose(converter) }
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = tag
        let size = UInt32(MemoryLayout<AudioChannelLayout>.size)
        _ = AudioConverterSetProperty(converter, kAudioConverterInputChannelLayout, size, &layout)
        _ = AudioConverterSetProperty(converter, kAudioConverterOutputChannelLayout, size, &layout)

        let feed = Feed(packets: packets, channels: channels)
        var out: [Float] = []
        let chunk = 4096
        var buffer = [Float](repeating: 0, count: chunk * Int(channels))
        while true {
            var frames = UInt32(chunk)
            let status: OSStatus = buffer.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                return AudioConverterFillComplexBuffer(converter, { _, count, data, descriptions, user in
                    let feed = Unmanaged<Feed>.fromOpaque(user!).takeUnretainedValue()
                    guard feed.index < feed.packets.count else { count.pointee = 0; return -1 }
                    feed.current = feed.packets[feed.index]; feed.index += 1
                    feed.description = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(feed.current.count))
                    count.pointee = 1
                    feed.current.withUnsafeMutableBytes { p in
                        data.pointee.mNumberBuffers = 1
                        data.pointee.mBuffers = AudioBuffer(mNumberChannels: feed.channels, mDataByteSize: UInt32(p.count), mData: p.baseAddress)
                    }
                    withUnsafeMutablePointer(to: &feed.description) { descriptions?.pointee = $0 }
                    return noErr
                }, Unmanaged.passUnretained(feed).toOpaque(), &frames, &list, nil)
            }
            if frames > 0 { out.append(contentsOf: buffer[0..<Int(frames) * Int(channels)]) }
            if status != noErr || frames == 0 { break }
        }
        return out
    }
}


// MARK: - Channel order, level and duration through the real decoder

/// One tone per channel, through `AudioDecoder` (what the extended engine plays for everything except Dolby): every
/// output channel must carry the tone of the same input position, nothing may exceed full scale, the rate and the
/// duration must match. Channel order is verified in decoded buffers only; nothing here is played through speakers.
@MainActor
final class BugHunt17AudioChannelTests: XCTestCase {
    private struct Case {
        let name: String
        let codec: [String]
        let ext: String
        let layout: String
        let rate: Int
        var outputRate: Int? = nil
        var minimumTone = 0.1
    }

    private func check(_ c: Case, file: StaticString = #filePath, line: UInt = #line) throws {
        guard let url = AudioFixtureMaker.tones(c.name, codec: c.codec, layout: c.layout, rate: c.rate, ext: c.ext) else {
            throw reelSkip("this ffmpeg cannot encode \(c.name) \(c.layout) \(c.rate)")
        }
        let label = "\(c.name) \(c.layout) \(c.rate) Hz .\(c.ext)"
        let bits = AudioMatrixSupport.setBits(AudioMatrixSupport.mask(of: c.layout) ?? 0)
        let d = try AudioMatrixSupport.decode(url)
        XCTAssertEqual(Int(d.rate), c.outputRate ?? c.rate, "\(label): rate", file: file, line: line)
        XCTAssertEqual(d.channels, bits.count, "\(label): channel count", file: file, line: line)
        XCTAssertEqual(d.seconds, 0.5, accuracy: 0.12, "\(label): duration", file: file, line: line)
        XCTAssertLessThanOrEqual(d.samples.map { abs($0) }.max() ?? 0, 1.0, "\(label): clipping", file: file, line: line)
        guard d.channels == bits.count else { return }
        // Output channel i carries input channel `order[i]`: FFmpeg's order, except for the layouts whose CoreAudio tag orders
        // the channels differently (6.1 with a back center, 7.1: sides before rears), which Reel puts into the tag's order.
        let order = SurroundLayout.resolve(mask: AudioMatrixSupport.mask(of: c.layout) ?? 0, channels: bits.count).permutation
        for i in 0..<bits.count {
            let bit = bits[order.isEmpty ? i : order[i]]
            let own = AudioMatrixSupport.amplitude(d, channel: i, frequency: AudioMatrixSupport.frequencies[bit])
            let others = bits.filter { $0 != bit }.map { AudioMatrixSupport.amplitude(d, channel: i, frequency: AudioMatrixSupport.frequencies[$0]) }.max() ?? 0
            XCTAssertGreaterThan(own, c.minimumTone, "\(label): output channel \(i) lost the tone of input \(AudioFixtureMaker.channelNames[bit])", file: file, line: line)
            XCTAssertLessThan(others, own * 0.25, "\(label): output channel \(i) carries another channel's tone", file: file, line: line)
        }
    }

    func testPCMInEveryEncodingAndLayout() throws {
        var cases: [Case] = []
        for (codec, name) in [("pcm_s16le", "pcm16"), ("pcm_s24le", "pcm24"), ("pcm_s32le", "pcm32"), ("pcm_f32le", "pcmf32"), ("pcm_f64le", "pcmf64"), ("pcm_u8", "pcmu8")] {
            for layout in (name == "pcm16" ? ["mono", "stereo", "5.1", "7.1"] : ["stereo", "5.1"]) { cases.append(Case(name: name, codec: ["-c:a", codec], ext: "wav", layout: layout, rate: 48000, minimumTone: name == "pcmu8" ? 0.05 : 0.1)) }
        }
        // 4.0, 5.0 (back), 5.1 (side), 6.1, hexagonal and 7.1(wide): the layouts with unusual positions.
        for layout in ["4.0", "quad", "5.0", "5.1(side)", "6.1", "hexagonal", "7.1(wide)"] {
            cases.append(Case(name: "pcm16", codec: ["-c:a", "pcm_s16le"], ext: "wav", layout: layout, rate: 48000))
        }
        for (codec, name) in [("pcm_s24be", "pcm24be"), ("pcm_f64be", "pcmf64be")] {
            cases.append(Case(name: name, codec: ["-c:a", codec], ext: "mov", layout: "5.1", rate: 48000))
        }
        for c in cases { try check(c) }
    }

    func testEverySampleRateFrom8To192KHz() throws {
        for rate in [8000, 11025, 22050, 32000, 44100, 48000, 88200, 96000, 176400, 192000] {
            try check(Case(name: "pcm16", codec: ["-c:a", "pcm_s16le"], ext: "wav", layout: "stereo", rate: rate))
            if rate != 11025 && rate != 32000 { try check(Case(name: "flac16", codec: ["-c:a", "flac"], ext: "flac", layout: "stereo", rate: rate)) }
        }
    }

    func testCompressedCodecsKeepChannelOrderInEveryContainer() throws {
        var cases: [Case] = []
        let flac24 = ["-c:a", "flac", "-sample_fmt", "s32", "-bits_per_raw_sample", "24"]
        for layout in ["mono", "5.1", "7.1"] { cases.append(Case(name: "flac24", codec: flac24, ext: "mkv", layout: layout, rate: 48000)) }
        for layout in ["mono", "stereo"] { cases.append(Case(name: "alac", codec: ["-c:a", "alac"], ext: "m4a", layout: layout, rate: 44100)) }
        for ext in ["m4a", "mkv", "ts"] {
            for layout in (ext == "m4a" ? ["mono", "5.0", "5.1(side)", "7.1"] : ["stereo", "5.1(side)"]) {
                cases.append(Case(name: "aac", codec: ["-c:a", "aac", "-b:a", "256k"], ext: ext, layout: layout, rate: 48000))
            }
        }
        for rate in [8000, 22050, 44100] {
            cases.append(Case(name: "mp3", codec: ["-c:a", "libmp3lame", "-b:a", "96k"], ext: "mp3", layout: "stereo", rate: rate))
        }
        cases.append(Case(name: "mp3", codec: ["-c:a", "libmp3lame", "-b:a", "96k"], ext: "mp3", layout: "mono", rate: 44100))
        for ext in ["avi", "ts"] { cases.append(Case(name: "mp3", codec: ["-c:a", "libmp3lame", "-b:a", "128k"], ext: ext, layout: "stereo", rate: 44100)) }
        for layout in ["mono", "5.0", "5.1"] {
            for ext in ["ts"] { cases.append(Case(name: "ac3", codec: ["-c:a", "ac3", "-b:a", "448k"], ext: ext, layout: layout, rate: 48000)) }
            cases.append(Case(name: "eac3", codec: ["-c:a", "eac3", "-b:a", "448k"], ext: "mkv", layout: layout, rate: 48000))
        }
        cases.append(Case(name: "dts", codec: ["-c:a", "dca", "-strict", "-2", "-b:a", "768k"], ext: "mkv", layout: "5.0", rate: 48000))
        cases.append(Case(name: "dts", codec: ["-c:a", "dca", "-strict", "-2", "-b:a", "768k"], ext: "dts", layout: "stereo", rate: 48000))
        // The DTS encoder low-passes the LFE channel hard (the tone arrives at a fifth of its level); order is what is checked.
        cases.append(Case(name: "dts", codec: ["-c:a", "dca", "-strict", "-2", "-b:a", "768k"], ext: "mkv", layout: "5.1", rate: 48000, minimumTone: 0.02))
        for layout in ["5.1"] {
            for rate in [48000, 96000] { cases.append(Case(name: "truehd", codec: ["-c:a", "truehd", "-strict", "-2"], ext: "mkv", layout: layout, rate: rate)) }
        }
        for layout in ["mono", "5.1", "7.1"] {
            cases.append(Case(name: "opus", codec: ["-c:a", "libopus", "-b:a", "256k"], ext: "mkv", layout: layout, rate: 48000))
        }
        // Opus always decodes at 48 kHz, whatever rate the encoder was given.
        cases.append(Case(name: "opus", codec: ["-c:a", "libopus", "-b:a", "64k"], ext: "mkv", layout: "stereo", rate: 16000, outputRate: 48000))
        cases.append(Case(name: "vorbis", codec: ["-c:a", "vorbis", "-strict", "-2", "-b:a", "128k"], ext: "ogg", layout: "stereo", rate: 44100))
        cases.append(Case(name: "vorbis", codec: ["-c:a", "vorbis", "-strict", "-2", "-b:a", "128k"], ext: "webm", layout: "stereo", rate: 44100))
        cases.append(Case(name: "wmav2", codec: ["-c:a", "wmav2", "-b:a", "128k"], ext: "wma", layout: "stereo", rate: 44100))
        for c in cases { try check(c) }
    }

    /// HE-AAC and HE-AAC v2 (made with Apple's afconvert; ffmpeg here has no SBR encoder): sample rate is the SBR output
    /// rate, the length is right, and the signal is there.
    func testHighEfficiencyAAC() throws {
        let afconvert = "/usr/bin/afconvert"
        guard FileManager.default.isExecutableFile(atPath: afconvert) else { throw reelSkip("no afconvert") }
        guard let wav = AudioFixtureMaker.tones("hesource", codec: ["-c:a", "pcm_s16le"], layout: "stereo", rate: 48000, ext: "wav", seconds: 1.0) else { throw reelSkip("no ffmpeg") }
        for (format, name, bitrate) in [("aach@48000", "he1", "64000"), ("aacp@48000", "he2", "32000")] {
            let out = Fixtures.dir.appendingPathComponent("\(name).m4a")
            try? FileManager.default.removeItem(at: out)
            guard AudioFixtureMaker.run(afconvert, [wav.path, out.path, "-f", "m4af", "-d", format, "-b", bitrate]) else { throw reelSkip("afconvert refused \(format)") }
            let d = try AudioMatrixSupport.decode(out)
            XCTAssertEqual(d.rate, 48000, name)
            XCTAssertEqual(d.channels, 2, name)
            XCTAssertEqual(d.seconds, 1.0, accuracy: 0.12, name)
            XCTAssertLessThanOrEqual(d.samples.map { abs($0) }.max() ?? 0, 1.0, name)
            XCTAssertGreaterThan(AudioMatrixSupport.amplitude(d, channel: 0, frequency: 440), 0.1, "\(name): left tone")
            if name == "he1" { XCTAssertGreaterThan(AudioMatrixSupport.amplitude(d, channel: 1, frequency: 554), 0.1, "\(name): right tone") }
        }
    }

    /// Stereo downmix of 5.1: every source channel but the LFE reaches the proper side. (A mix with every channel loud at once
    /// used to pass full scale; the peak limiter that fixes it is covered in AudioOutputTests.)
    func testDownmixPutsEachChannelOnItsSide() throws {
        guard let url = AudioFixtureMaker.tones("pcm16", codec: ["-c:a", "pcm_s16le"], layout: "5.1(side)", rate: 48000, ext: "wav") else { throw reelSkip("no ffmpeg") }
        let d = try AudioMatrixSupport.decode(url, preferStereo: true)
        XCTAssertEqual(d.channels, 2)
        let f = AudioMatrixSupport.frequencies
        func a(_ ch: Int, _ bit: Int) -> Double { AudioMatrixSupport.amplitude(d, channel: ch, frequency: f[bit]) }
        XCTAssertGreaterThan(a(0, 0), 0.2); XCTAssertLessThan(a(1, 0), 0.02, "front left stays left")
        XCTAssertGreaterThan(a(1, 1), 0.2); XCTAssertLessThan(a(0, 1), 0.02, "front right stays right")
        XCTAssertGreaterThan(a(0, 2), 0.1); XCTAssertGreaterThan(a(1, 2), 0.1, "center on both sides")
        XCTAssertGreaterThan(a(0, 9), 0.1); XCTAssertLessThan(a(1, 9), 0.02, "left surround stays left")
        XCTAssertGreaterThan(a(1, 10), 0.1); XCTAssertLessThan(a(0, 10), 0.02, "right surround stays right")
    }
}

// MARK: - The system Dolby decoder against libavcodec PCM

/// The compressed Dolby path hands the renderer a channel layout tag and leaves the decoding to the system. The system's
/// own decoder (AudioToolbox, driven here exactly the way the tag declares) must put each channel where the PCM path does,
/// at the same level.
@MainActor
final class BugHunt17DolbyLayoutTests: XCTestCase {
    private func packets(_ url: URL) throws -> (raw: [[UInt8]], format: DolbyAudioFormat) {
        let demuxer = try Demuxer(url: url)
        let stream = try XCTUnwrap(demuxer.info.audioStreams.first?.index)
        demuxer.setActiveStreams([stream])
        var raw: [[UInt8]] = []
        var first: DolbyAudioFormat?
        loop: while true {
            switch demuxer.readPacket() {
            case .packet(let p):
                guard p.streamIndex == stream else { continue }
                let bytes = Array(UnsafeBufferPointer(start: p.pointer.pointee.data, count: Int(p.pointer.pointee.size)))
                raw.append(bytes)
                if first == nil { first = bytes.withUnsafeBufferPointer { DolbyAudioFormat.parse($0) } }
            default: break loop
            }
        }
        return (raw, try XCTUnwrap(first))
    }

    func testSystemDecoderAndPCMPathAgreeOnChannelOrderAndLevel() throws {
        for (codec, encoder) in [("ac3", "ac3"), ("eac3", "eac3")] {
            for layout in ["mono", "stereo", "3.0", "quad(side)", "5.0", "5.1"] {
                guard let url = AudioFixtureMaker.tones(codec, codec: ["-c:a", encoder, "-b:a", "448k"], layout: layout, rate: 48000, ext: "mkv") else {
                    throw reelSkip("no \(codec) \(layout)")
                }
                let label = "\(codec) \(layout)"
                let (raw, format) = try packets(url)
                guard let tag = format.layoutTag else { XCTFail("\(label): no system layout tag"); continue }
                let system = try XCTUnwrap(SystemDolbyDecode.decode(packets: raw, codec: format.audioFormatID, rate: Double(format.sampleRate),
                                                                     channels: UInt32(format.channelCount), framesPerPacket: UInt32(format.framesPerSyncframe), tag: tag),
                                           "\(label): the system decoder refused the stream")
                var s = AudioMatrixSupport.Decoded()
                s.rate = Int32(format.sampleRate); s.channels = format.channelCount; s.samples = system
                let pcm = try AudioMatrixSupport.decode(url)
                XCTAssertEqual(pcm.channels, s.channels, label)
                let bits = AudioMatrixSupport.setBits(AudioMatrixSupport.mask(of: layout) ?? 0)
                for (i, bit) in bits.enumerated() where i < min(s.channels, pcm.channels) {
                    let f = AudioMatrixSupport.frequencies[bit]
                    let viaPCM = AudioMatrixSupport.amplitude(pcm, channel: i, frequency: f)
                    let viaSystem = AudioMatrixSupport.amplitude(s, channel: i, frequency: f)
                    XCTAssertGreaterThan(viaPCM, 0.2, "\(label): the PCM path lost channel \(i)")
                    XCTAssertEqual(viaSystem, viaPCM, accuracy: viaPCM * 0.25, "\(label): channel \(i) on the system path (tag \(String(tag, radix: 16))) is not the PCM path's tone and level: \(AudioMatrixSupport.toneMap(s))")
                }
            }
        }
    }
}

// MARK: - Odd audio streams, rates, volume, audio-only files (real engines)

@MainActor
class BugHunt17AudioBase: XCTestCase {
    final class Events: PlaybackEngineDelegate {
        var reachedEnd = false
        var failure: Error?
        func engineDidBecomeReady(_ engine: PlaybackEngine) {}
        func engine(_ engine: PlaybackEngine, timeDidChange time: Double) {}
        func engine(_ engine: PlaybackEngine, playbackStateDidChange isPlaying: Bool) {}
        func engineDidReachEnd(_ engine: PlaybackEngine) { reachedEnd = true }
        func engine(_ engine: PlaybackEngine, didFail error: Error) { failure = error }
        func engineTracksDidChange(_ engine: PlaybackEngine) {}
    }

    func spin(_ seconds: Double, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func ffmpeg(_ args: [String]) throws {
        try FileManager.default.createDirectory(at: Fixtures.dir, withIntermediateDirectories: true)
        XCTAssertTrue(AudioFixtureMaker.run(Fixtures.ffmpeg, ["-hide_banner", "-loglevel", "error", "-y"] + args), "ffmpeg \(args.joined(separator: " "))")
    }

    /// A short H.264 + AAC file (or a variant) in the per-process fixture folder, built once per name.
    func make(_ name: String, seconds: Double = 3, audio: [String] = ["-f", "lavfi", "-i", "sine=f=440:r=48000"], codec: [String] = ["-c:a", "aac"],
              before: [String] = [], extra: [String] = [], video: Bool = true) throws -> URL {
        let url = Fixtures.dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var args: [String] = []
        if video { args += ["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25"] }
        args += before + audio
        if video { args += ["-c:v", "libx264", "-preset", "ultrafast", "-g", "25", "-pix_fmt", "yuv420p"] }
        args += codec + extra + ["-t", "\(seconds)", url.path]
        try ffmpeg(args)
        return url
    }

    func prefs(_ mode: EngineSelector.Mode) -> Preferences {
        let p = Preferences(defaults: MemoryDefaults())
        p.engineMode = mode
        p.resumePlayback = false
        p.queueNextEpisodes = false
        p.autoAdvance = false
        return p
    }
}

@MainActor
final class BugHunt17OddStreamTests: BugHunt17AudioBase {
    /// Plays a file start to end on the extended engine; returns what the engine saw.
    private func playThrough(_ url: URL, limit: Double = 12) throws -> (events: Events, engine: HybridEngine, firstAudio: Double?, buffers: Int) {
        let events = Events()
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.delegate = events
        engine.load()
        spin(5) { engine.diagnostics.audioBuffers > 0 || engine.firstAudioTimestamp != nil }
        engine.play()
        spin(limit) { events.reachedEnd || events.failure != nil }
        return (events, engine, engine.firstAudioTimestamp, engine.diagnostics.audioBuffers)
    }

    func testAudioThatStartsLateEndsEarlyOrJumpsStillPlaysToTheEnd() throws {
        let late = try make("late-audio.mkv", seconds: 2.5, before: ["-itsoffset", "1.0"])
        let early = try make("early-audio.mkv", seconds: 2.5, audio: ["-f", "lavfi", "-i", "sine=f=440:r=48000:d=1.0"], codec: ["-c:a", "aac"])
        let base = try make("gap-base.mkv", seconds: 3)
        let gap = Fixtures.dir.appendingPathComponent("gap-audio.mkv")
        if !FileManager.default.fileExists(atPath: gap.path) { try ffmpeg(["-i", base.path, "-c", "copy", "-bsf:a", "setts=ts=TS+gte(N\\,100)*1000", gap.path]) }

        let l = try playThrough(late)
        XCTAssertTrue(l.events.reachedEnd, "late audio: the file reaches its end")
        XCTAssertNil(l.events.failure)
        XCTAssertEqual(try XCTUnwrap(l.firstAudio), 1.0, accuracy: 0.1, "late audio: first buffer sits at its own timestamp, not at 0")
        l.engine.shutdown()

        let e = try playThrough(early)
        XCTAssertTrue(e.events.reachedEnd, "audio that ends early: the file still reaches its end (video carries on)")
        XCTAssertNil(e.events.failure)
        XCTAssertGreaterThan(e.engine.currentTime, 2.5)
        e.engine.shutdown()

        let g = try playThrough(gap)
        XCTAssertTrue(g.events.reachedEnd, "audio with a timestamp jump reaches the end")
        XCTAssertNil(g.events.failure)
        // 3 s of audio is about 141 AAC frames; a stalled feeder after the jump would leave about half.
        XCTAssertGreaterThan(g.buffers, 125, "audio kept flowing past the jump")
        g.engine.shutdown()
    }

    func testAudioParametersChangingMidStreamKeepPlaying() throws {
        let p1 = Fixtures.dir.appendingPathComponent("param-1.ts"), p2 = Fixtures.dir.appendingPathComponent("param-2.ts")
        let joined = Fixtures.dir.appendingPathComponent("param-change.ts")
        if !FileManager.default.fileExists(atPath: joined.path) {
            try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25", "-f", "lavfi", "-i", "sine=f=440:r=48000", "-t", "2", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-ac", "2", p1.path])
            try ffmpeg(["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25", "-f", "lavfi", "-i", "sine=f=660:r=44100", "-t", "2", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac", "-ac", "1", p2.path])
            var data = try Data(contentsOf: p1); data.append(try Data(contentsOf: p2)); try data.write(to: joined)
        }
        let r = try playThrough(joined)
        XCTAssertNil(r.events.failure, "a change of rate and channels mid-stream is not a failed file")
        XCTAssertTrue(r.events.reachedEnd)
        // 2 s at 48 kHz stereo + 2 s at 44.1 kHz mono: about 94 + 87 AAC frames.
        XCTAssertGreaterThan(r.buffers, 160, "audio kept flowing after the format changed")
        r.engine.shutdown()
    }
}

@MainActor
final class BugHunt17RateTests: BugHunt17AudioBase {
    /// The clock runs at the requested rate with audio and video flowing, at the speeds the menu offers.
    func testClockAudioAndVideoKeepPaceAtEverySpeed() throws {
        let url = try make("rates.mkv", seconds: 10)
        for rate: Float in [0.5, 2, 4] {
            let engine = try HybridEngine(url: url, options: EngineOptions())
            engine.load()
            spin(5) { engine.diagnostics.videoFrames > 1 && engine.diagnostics.audioBuffers > 1 }
            engine.rate = rate
            engine.play()
            spin(3) { engine.currentTime > 0.2 * Double(rate) }
            let t0 = engine.currentTime, wall0 = Date(), audio0 = engine.diagnostics.audioBuffers, video0 = engine.diagnostics.videoFrames
            spin(0.9)
            let elapsed = Date().timeIntervalSince(wall0)
            let advanced = engine.currentTime - t0
            XCTAssertEqual(advanced / elapsed, Double(rate), accuracy: Double(rate) * 0.2, "\(rate)×: the clock runs at the requested speed")
            XCTAssertGreaterThan(engine.diagnostics.audioBuffers, audio0, "\(rate)×: audio keeps arriving")
            XCTAssertGreaterThan(engine.diagnostics.videoFrames, video0, "\(rate)×: video keeps arriving")
            XCTAssertEqual(engine.stallProbes.audio + engine.stallProbes.video, 0, "\(rate)×: a healthy renderer needs no stall probes")
            engine.shutdown()
        }
    }

    /// After many seeks the first audio buffer of the new position sits at the first picture's time (the timestamps are
    /// what keeps lip sync; the renderer's clock does the rest).
    func testAudioAndVideoRestartTogetherAfterFiftySeeks() throws {
        let url = try make("seeks.mkv", seconds: 12)
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 1 }
        engine.play()
        var worst = 0.0, measured = 0
        var generator = SystemRandomNumberGenerator()
        for i in 0..<50 {
            let target = Double.random(in: 0.5..<10.5, using: &generator)
            engine.seek(to: target)
            spin(1.5) { (engine.firstFrameSpan?.start ?? -1) >= 0 && abs((engine.firstAudioTimestamp ?? -9) - target) < 1.2 && abs((engine.firstFrameSpan?.start ?? -9) - target) < 1.2 }
            if let video = engine.firstFrameSpan?.start, let audio = engine.firstAudioTimestamp, abs(audio - target) < 1.2, abs(video - target) < 1.2 {
                worst = max(worst, abs(audio - video)); measured += 1
            }
            if i % 10 == 9 { spin(0.2) }
        }
        XCTAssertGreaterThan(measured, 40, "most seeks produced a measurable first picture and first audio buffer")
        XCTAssertLessThan(worst, 0.12, "first audio buffer and first picture land within a video frame or a buffer of each other")
        engine.shutdown()
    }
}

@MainActor
final class BugHunt17VolumeTests: BugHunt17AudioBase {
    /// Volume and mute belong to the window, not to a file or an engine: they hold across opening other files, across the
    /// native and extended engines, and across the Dolby system-to-PCM fallback (which builds a fresh audio renderer).
    func testVolumeAndMuteSurviveFileChangesEngineSwitchesAndTheDolbyFallback() throws {
        let native = try make("vol-native.mp4", seconds: 3)
        let extended = try make("vol-extended.mkv", seconds: 3)
        let audioOnly = try make("vol-audio.m4a", seconds: 3, video: false)
        let preferences = prefs(.automatic)
        let model = PlayerModel(preferences: preferences)
        model.volume = 0.3
        for url in [native, extended, audioOnly] {
            model.isMuted = false
            model.open(url, autoplay: false)
            spin(10) { model.status == .ready }
            XCTAssertEqual(model.status, .ready, url.lastPathComponent)
            XCTAssertEqual(try XCTUnwrap(model.engine).volume, 0.3, accuracy: 0.001, "\(url.lastPathComponent): volume carried to the new engine")
            XCTAssertFalse(try XCTUnwrap(model.engine).isMuted)
            model.isMuted = true
            XCTAssertTrue(try XCTUnwrap(model.engine).isMuted)
            XCTAssertEqual(model.volume, 0.3, accuracy: 0.001, "muting does not touch the volume")
            // Unmuting by raising the volume (the 0.1.3 rule), then the next file starts from the model's state.
            model.volume = 0.6
            XCTAssertFalse(model.isMuted)
            XCTAssertEqual(try XCTUnwrap(model.engine).volume, 0.6, accuracy: 0.001)
            model.volume = 0.3
        }
        model.isMuted = true
        model.open(extended, autoplay: false)
        spin(10) { model.status == .ready }
        XCTAssertTrue(try XCTUnwrap(model.engine).isMuted, "a muted window stays muted for the next file")
        model.shutdown()

        // The Dolby fallback swaps the renderer: volume and mute must come along.
        let dolby = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/dolby-ac3-51.mkv")
        let engine = try HybridEngine(url: dolby, options: EngineOptions())
        engine.volume = 0.4
        engine.isMuted = true
        engine.simulateSystemAudioFailure = true
        engine.load()
        spin(6) { engine.audioPathReport.contains("decoded to PCM") }
        engine.play()
        spin(1)
        XCTAssertTrue(engine.audioPathReport.contains("decoded to PCM"), engine.audioPathReport)
        XCTAssertEqual(engine.volume, 0.4, accuracy: 0.001)
        XCTAssertTrue(engine.isMuted)
        engine.shutdown()
    }
}

@MainActor
final class BugHunt17AudioOnlyTests: BugHunt17AudioBase {
    private func ready(_ url: URL, _ mode: EngineSelector.Mode) -> PlayerModel {
        let model = PlayerModel(preferences: prefs(mode))
        model.open(url, autoplay: false)
        spin(10) { model.status == .ready }
        return model
    }

    /// Seeking to the very end of an audio-only file ends it cleanly on both engines, and Play afterwards starts over.
    func testSeekToTheEndOfAnAudioOnlyFileEndsCleanlyAndPlayRestarts() throws {
        let files: [(EngineSelector.Mode, String, [String])] = [(.native, "only-native.m4a", ["-c:a", "aac"]), (.extended, "only-extended.ogg", ["-c:a", "libopus"]),
                                                                  (.extended, "only-flac.flac", ["-c:a", "flac"]), (.native, "only-wav.wav", ["-c:a", "pcm_s16le"])]
        for (mode, name, codec) in files {
            let url = try make(name, seconds: 3, codec: codec, video: false)
            let model = ready(url, mode)
            XCTAssertEqual(model.status, .ready, name)
            model.play()
            spin(2) { model.currentTime > 0.3 }
            model.seek(to: model.duration)
            spin(4) { !model.isPlaying }
            XCTAssertFalse(model.isPlaying, "\(name): seeking to the end stops playback")
            XCTAssertGreaterThan(model.currentTime, model.duration - 0.6, "\(name): the clock sits at the end")
            model.togglePlayPause()   // the Play button and the space bar
            spin(4) { model.currentTime < 1 && model.isPlaying }
            XCTAssertTrue(model.isPlaying, "\(name): Play after the end starts again")
            spin(2) { model.currentTime > 0.5 }
            XCTAssertGreaterThan(model.currentTime, 0.4, "\(name): and the clock moves")
            XCTAssertLessThan(model.currentTime, 2.6, name)
            model.shutdown()
        }
    }

    /// A–B loop on audio-only files wraps to A every time.
    func testABLoopOnAnAudioOnlyFile() throws {
        for (mode, name, codec) in [(EngineSelector.Mode.native, "loop-native.m4a", ["-c:a", "aac"]), (.extended, "loop-extended.ogg", ["-c:a", "libopus"])] {
            let url = try make(name, seconds: 6, codec: codec, video: false)
            let model = ready(url, mode)
            model.seek(to: 1); spin(0.3)
            model.setLoopStart()
            model.seek(to: 2); spin(0.3)
            model.setLoopEnd()
            XCTAssertTrue(model.abLoop.isActive, name)
            model.seek(to: 1.5); spin(0.3)
            model.play()
            var previous = model.currentTime, wraps = 0, high = 0.0, low = 99.0
            let end = Date().addingTimeInterval(7)
            while Date() < end, wraps < 2 {
                spin(0.02)
                let now = model.currentTime
                if now < previous - 0.4 { wraps += 1; low = min(low, now) }
                high = max(high, now)
                previous = now
            }
            XCTAssertGreaterThanOrEqual(wraps, 2, "\(name): the loop keeps wrapping")
            XCTAssertGreaterThan(low, 0.7, "\(name): a wrap lands on A, not on the start of the file")
            XCTAssertLessThan(high, 2.7, "\(name): playback does not run on past B")
            XCTAssertTrue(model.isPlaying, name)
            model.shutdown()
        }
    }
}

@MainActor
final class BugHunt17DelayLimitTests: BugHunt17AudioBase {
    /// The largest delays the menu offers (+-5 s): playback must start at once and carry on, video and audio, past the
    /// point where the shifted audio comes due. Audio that plays earlier than the picture needs the demuxer to read that
    /// far ahead of the video; a video packet queue shorter than that left the start waiting out its 1.5 s preroll deadline
    /// with the clock standing still (and again after every seek).
    func testAudioDelayAtItsLimitsStartsAtOnceAndNeverStallsPlayback() throws {
        let url = try make("delay-limits.mkv", seconds: 12)
        for delay in [5.0, -5.0] {
            let events = Events()
            let engine = try HybridEngine(url: url, options: EngineOptions())
            engine.delegate = events
            engine.audioDelay = delay
            engine.load()
            spin(5) { engine.diagnostics.videoFrames > 1 }
            engine.play()
            let started = Date()
            spin(4) { engine.currentTime > 0.15 }
            XCTAssertLessThan(Date().timeIntervalSince(started), 0.9, "delay \(delay): the clock starts without waiting out the preroll deadline")
            let framesBefore = engine.diagnostics.videoFrames
            var lastMove = Date(), longest = 0.0
            var lastTime = engine.currentTime
            let end = Date().addingTimeInterval(2.5)
            while Date() < end, !events.reachedEnd {
                spin(0.05)
                let now = engine.currentTime
                if now > lastTime + 0.02 { longest = max(longest, Date().timeIntervalSince(lastMove)); lastMove = Date(); lastTime = now }
            }
            XCTAssertGreaterThan(engine.currentTime, 2.0, "delay \(delay): the clock kept running")
            XCTAssertLessThan(longest, 0.6, "delay \(delay): the clock never stood still")
            XCTAssertGreaterThan(engine.diagnostics.videoFrames, framesBefore + 30, "delay \(delay): video kept being delivered")
            XCTAssertEqual(engine.stallProbes.video, 0, "delay \(delay): video renderer never starved")
            XCTAssertNil(events.failure)
            XCTAssertNotNil(engine.firstAudioTimestamp, "delay \(delay): audio reached the renderer")
            // After a seek the same holds.
            engine.seek(to: 7)
            let seekStarted = Date()
            spin(4) { engine.currentTime > 7.15 }
            XCTAssertLessThan(Date().timeIntervalSince(seekStarted), 1.0, "delay \(delay): playback resumes at once after a seek")
            engine.shutdown()
        }
    }
}

@MainActor
final class BugHunt17TrackSwitchTests: BugHunt17AudioBase {
    /// Five audio tracks that differ in codec, channel count and sample rate (AAC stereo 48 kHz, FLAC 5.1 96 kHz, MP3 mono 22.05 kHz,
    /// Dolby Digital 5.1, Opus stereo): switching between them at 1.25x keeps the position, the clock and the sound going.
    func testSwitchingBetweenTracksOfDifferentFormatsAtOnePointTwoFiveTimesSpeed() throws {
        let url = Fixtures.dir.appendingPathComponent("five-tracks.mkv")
        if !FileManager.default.fileExists(atPath: url.path) {
            var args = ["-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25"]
            for f in [440, 554, 659, 784, 880] { args += ["-f", "lavfi", "-i", "sine=f=\(f):r=48000"] }
            args += ["-map", "0:v"] + (1...5).flatMap { ["-map", "\($0):a"] }
            args += ["-c:v", "libx264", "-preset", "ultrafast", "-g", "25",
                     "-c:a:0", "aac", "-ac:a:0", "2",
                     "-c:a:1", "flac", "-ac:a:1", "6", "-ar:a:1", "96000",
                     "-c:a:2", "libmp3lame", "-ac:a:2", "1", "-ar:a:2", "22050",
                     "-c:a:3", "ac3", "-ac:a:3", "6",
                     "-c:a:4", "libopus", "-ac:a:4", "2", "-t", "6", url.path]
            try ffmpeg(args)
        }
        let events = Events()
        let engine = try HybridEngine(url: url, options: EngineOptions())
        engine.delegate = events
        engine.load()
        spin(5) { engine.diagnostics.videoFrames > 1 && engine.diagnostics.audioBuffers > 1 }
        engine.rate = 1.25
        engine.play()
        spin(2) { engine.currentTime > 0.3 }
        let ids = engine.audioTracks.map(\.id)
        XCTAssertEqual(ids.count, 5)
        for id in ids + [ids[0], ids[3], ids[1]] {
            let before = engine.currentTime
            engine.selectAudioTrack(id)
            spin(3) { (engine.firstAudioTimestamp ?? -9) >= before - 0.5 && engine.diagnostics.audioBuffers > 2 }
            let first = try XCTUnwrap(engine.firstAudioTimestamp, id)
            XCTAssertEqual(first, before, accuracy: 1.2, "\(id): the new track starts where the old one was (\(engine.audioPathReport))")
            XCTAssertEqual(engine.selectedAudioTrackID, id)
            let buffers = engine.diagnostics.audioBuffers, time = engine.currentTime
            spin(0.6)
            XCTAssertGreaterThan(engine.currentTime, time + 0.4, "\(id): the clock keeps running")
            XCTAssertGreaterThan(engine.diagnostics.audioBuffers, buffers, "\(id): audio keeps arriving")
            XCTAssertTrue(engine.isPlaying, id)
            XCTAssertNil(events.failure, "\(id): \(String(describing: events.failure))")
            if engine.currentTime > 4.5 { engine.seek(to: 0.5); spin(0.5) }
        }
        engine.shutdown()
    }
}

// MARK: - Open Recent and the volume that comes back

@MainActor
final class BugHunt17RecentTests: XCTestCase {
    private func scratch() throws -> URL {
        let dir = Fixtures.dir.appendingPathComponent("bh17-recent-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A file on a volume that is not mounted is only hidden; the entry stays, and the file is listed again when the
    /// volume is back (simulated by a folder that disappears and returns), also when the app was launched while it was away.
    func testAFileOnAnUnmountedVolumeIsOnlyHiddenAndReturnsWithTheVolume() throws {
        let volume = try scratch().appendingPathComponent("Volumes-Movies", isDirectory: true)
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        let away = volume.appendingPathComponent("away.mkv")
        let here = try scratch().appendingPathComponent("here.mkv")
        for url in [away, here] { try Data("x".utf8).write(to: url) }

        // 1. The session that opened the file while the volume was there.
        let session = RecentFiles(stored: [])
        session.note(away); session.note(here)
        XCTAssertEqual(session.existingURLs, [here, away])
        let hidden = volume.deletingLastPathComponent().appendingPathComponent("Volumes-Movies-unmounted")
        try FileManager.default.moveItem(at: volume, to: hidden)
        XCTAssertEqual(session.existingURLs, [here], "hidden while the volume is away")
        XCTAssertEqual(session.urls, [here, away], "but not removed from the list")
        try FileManager.default.moveItem(at: hidden, to: volume)
        XCTAssertEqual(session.existingURLs, [here, away], "back with the volume")

        // 2. A launch while the volume is away: the stored list still names the file; it is listed once the volume is back.
        try FileManager.default.moveItem(at: volume, to: hidden)
        let relaunched = RecentFiles(stored: [here, away])
        XCTAssertEqual(relaunched.existingURLs, [here])
        try FileManager.default.moveItem(at: hidden, to: volume)
        XCTAssertEqual(relaunched.existingURLs, [here, away], "a volume mounted after launch brings its files back without a relaunch")
    }

    /// The welcome window lists recent files too; it must read the same filtered list as the menu, not the stored one.
    func testNoViewReadsTheUnfilteredRecentList() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Reel")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        for file in files where file.lastPathComponent != "RecentFiles.swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("recents.urls") || text.contains("RecentFiles.shared.urls"), "\(file.lastPathComponent) lists files that may be gone")
        }
    }
}

@MainActor
final class BugHunt17NativeHangTests: BugHunt17AudioBase {
    /// An audio-only MP4 holding MP3 (AVFoundation opens it and then never says ready or failed): the player stays on
    /// "loading" for good. A native engine that is silent for too long hands the file to the extended engine, which plays it.
    func testAFileAVFoundationNeverOpensFallsBackToTheExtendedEngine() throws {
        let url = try make("mp3-only.mp4", seconds: 3, audio: ["-f", "lavfi", "-i", "sine=f=440:r=44100"], codec: ["-ac", "2", "-c:a", "libmp3lame"], video: false)
        NativeEngine.silenceLimit = 1.5   // the shipped limit is 6 s
        defer { NativeEngine.silenceLimit = 6 }
        // Automatic no longer hands such a file to AVFoundation at all (HuntP7FilesTests), so this asks for it.
        let model = PlayerModel(preferences: prefs(.native))
        model.isMuted = true
        model.open(url, autoplay: true)
        spin(14) { model.status == .ready && model.currentTime > 0.3 }
        XCTAssertEqual(model.status, .ready, "an MP3-only MP4 opens")
        XCTAssertEqual(model.engineKind, .extended, "by way of the extended engine, since AVFoundation never answers")
        XCTAssertGreaterThan(model.currentTime, 0.3, "and plays")
        model.shutdown()
    }
}
