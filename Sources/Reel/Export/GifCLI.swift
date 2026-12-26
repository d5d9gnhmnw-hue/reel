import Foundation

/// Reel --export-gif IN --out PATH [--from S] [--to S] [--width 320|480|640] [--fps 10|15|24] [--rotate D] [--flip-h] [--flip-v] [--crop X,Y,W,H]
///   [--adjust "contrast=1.2,..."] [--burn-subtitle N] [--burn-second-subtitle N]
///   Makes the animated GIF headlessly (range at most 30 s) and prints the size, the frames, the speed in x real time and whether VideoToolbox
///   decoded the pictures, then re-reads the new file (frame count, loop flag, canvas size).
enum GifCLI {
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--export-gif"), i + 1 < args.count else { return false }
        let source = URL(fileURLWithPath: args[i + 1])
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        var options = GifExporter.Options()
        options.width = value("--width").flatMap(Int.init) ?? 480
        options.frameRate = value("--fps").flatMap(Int.init) ?? 15
        options.start = value("--from").flatMap(Double.init) ?? 0
        options.end = value("--to").flatMap(Double.init) ?? (options.start + GifExporter.maximumSeconds)
        options.picture = ConvertPicture.parse(arguments: args)
        options.adjustments = VideoLook.parse(adjust: value("--adjust"), geometry: nil).activePicture
        options.burnStreams = [value("--burn-subtitle"), value("--burn-second-subtitle")].compactMap { $0.flatMap(Int.init) }
        let out = URL(fileURLWithPath: value("--out") ?? "reel.gif")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let info = try MediaProbe.probe(source, sharesNetworkSession: false)
                if let why = GifExporter.refusal(info: info, rangeStart: options.start, rangeEnd: options.end) { print("refused: \(why)"); exit(1) }
                let exporter = GifExporter(source: source, destination: out, options: options)
                let result = try exporter.run()
                print("gif: \(result.url.path)")
                print("size: \(result.bytes) bytes · \(result.frames) frames · \(result.width)x\(result.height)")
                if result.leftOutPictures { print("note: Damaged pictures were left out.") }
                print("speed: \(String(format: "%.1f", result.speed))x real time · decode: \(result.hardwareDecode ? "VideoToolbox (hardware)" : "software") · encode: software (GIF)")
                print("encoder: \(EncoderReport.video(encoder: "gif"))")
                if !exporter.pictureSummary.isEmpty { print("picture: \(exporter.pictureSummary)") }
                if let check = GifCheck.read(result.url) { print("reopened: \(check.frames) frames · loops \(check.loops ? "forever" : "once") · \(check.width)x\(check.height) · \(String(format: "%.2f", check.seconds)) s") }
                exit(0)
            } catch {
                print("failed: \(error.localizedDescription)")
                exit(1)
            }
        }
        return true
    }
}

/// Reads a GIF's structure back (frames, delays, loop extension) without decoding the pictures.
enum GifCheck {
    struct Facts { var frames: Int; var loops: Bool; var width: Int; var height: Int; var seconds: Double }

    static func read(_ url: URL) -> Facts? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count > 13, data.prefix(3) == Data("GIF".utf8) else { return nil }
        let bytes = [UInt8](data)
        let width = Int(bytes[6]) | Int(bytes[7]) << 8, height = Int(bytes[8]) | Int(bytes[9]) << 8
        var p = 13
        if bytes[10] & 0x80 != 0 { p += 3 * (1 << (Int(bytes[10] & 7) + 1)) }
        var frames = 0, loops = false, delay = 0
        func skipBlocks() { while p < bytes.count, bytes[p] != 0 { p += Int(bytes[p]) + 1 }; p += 1 }
        while p < bytes.count {
            switch bytes[p] {
            case 0x21:
                guard p + 2 < bytes.count else { return nil }
                let label = bytes[p + 1]
                if label == 0xF9, p + 5 < bytes.count { delay += Int(bytes[p + 4]) | Int(bytes[p + 5]) << 8 }
                if label == 0xFF, p + 3 < bytes.count, bytes[p + 2] == 11 { loops = true }
                p += 2
                skipBlocks()
            case 0x2C:
                frames += 1
                guard p + 9 < bytes.count else { return nil }
                let flags = bytes[p + 9]
                p += 10
                if flags & 0x80 != 0 { p += 3 * (1 << (Int(flags & 7) + 1)) }
                p += 1   // LZW minimum code size
                skipBlocks()
            case 0x3B: return Facts(frames: frames, loops: loops, width: width, height: height, seconds: Double(delay) / 100)
            default: return nil
            }
        }
        return nil
    }
}
