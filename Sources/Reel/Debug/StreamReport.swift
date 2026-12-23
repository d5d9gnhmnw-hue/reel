import Darwin
import Foundation

/// `Reel --stream-test FILE [--encode] [--seconds N] [--paced] [--out DIR] [--rotate D] [--flip-h] [--flip-v] [--crop X,Y,W,H] [--adjust "..."]
///   [--burn-subtitle N] [--burn-second-subtitle N]`
/// Starts a stream of FILE on 127.0.0.1 (a random port and token, never reachable from the network), fetches the playlist and every segment
/// the way a player would, and prints what was produced: mode, segments, bytes, speed (media seconds per second), process CPU, and the encoder.
/// `--out DIR` also saves init.mp4 and the segments so they can be checked with ffprobe.
/// `Reel --stream-test fuzz [N]` throws N random and mutated requests at the parser and the router.
enum StreamReport {
    @MainActor
    static func runIfRequested(_ args: [String]) -> Bool {
        guard let i = args.firstIndex(of: "--stream-test"), i + 1 < args.count else { return false }
        if args[i + 1] == "fuzz" {
            let count = i + 2 < args.count ? Int(args[i + 2]) ?? 200_000 : 200_000
            print(StreamFuzz.run(iterations: count, seed: 4300).summary)
            exit(0)
        }
        let path = args[i + 1]
        let encode = args.contains("--encode")
        let paced = args.contains("--paced")
        let seconds = args.firstIndex(of: "--seconds").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 10
        let out = args.firstIndex(of: "--out").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let look = OutputPictureStage.Look(picture: ConvertPicture.parse(arguments: args), adjustments: VideoLook.parse(adjust: value("--adjust"), geometry: nil).activePicture)
        let burn = [value("--burn-subtitle"), value("--burn-second-subtitle")].compactMap { $0.flatMap(Int.init) }
        Task {
            await run(path: path, encode: encode, paced: paced, seconds: seconds, out: out, look: look, burn: burn)
            exit(0)
        }
        return true
    }

    private static func cpu() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(usage.ru_utime) + s(usage.ru_stime)
    }

    static func run(path: String, encode: Bool, paced: Bool, seconds: Double, out: String?, look: OutputPictureStage.Look = .init(), burn: [Int] = []) async {
        let url = URL(fileURLWithPath: path)
        do {
            let demuxer = try Demuxer(url: url, sharesNetworkSession: false)
            let gap = KeyPictureGap.measure(url: url, info: demuxer.info)
            if let gap { print("key pictures: \(gap.keyPictures) in \(String(format: "%.0f", gap.scannedSeconds)) s read · longest wait \(String(format: "%.1f", gap.longestGap)) s") }
            let plan = StreamPlan.make(info: demuxer.info, forceEncode: encode, look: look, burnStreams: burn, keyGap: gap)
            print("plan: \(plan.summary) \(plan.notes.joined(separator: " "))")
            if let v = demuxer.info.primaryVideo {
                let shown = OutputPictureStage.shownSize(sourceWidth: v.width, sourceHeight: v.height, sampleAspect: plan.changesPicture ? v.sampleAspectRatio : 1, picture: plan.look.picture)
                print("picture: \(v.width)x\(v.height) pixel shape \(String(format: "%.3f", v.sampleAspectRatio)) -> \(plan.changesPicture ? "\(shown.0)x\(shown.1) square pixels" : "unchanged")")
            }
            let cpuStart = cpu(), wallStart = Date()
            let session = try await StreamSession.startFile(url: url, plan: plan, host: "127.0.0.1", startAt: 0, paced: paced)
            guard let base = session.pageURL else { print("no address"); exit(1) }
            print("listening on \(base.host ?? ""):\(base.port ?? 0) (token \(base.pathComponents[2].prefix(6))…)")
            var fetched = Set<Int>()
            var bytes = 0
            let deadline = Date().addingTimeInterval(seconds + 30)
            var produced = 0.0
            var finalRound = false
            while Date() < deadline {
                if let (data, response) = try? await URLSession.shared.data(from: base.appendingPathComponent("index.m3u8")), (response as? HTTPURLResponse)?.statusCode == 200,
                   let text = String(data: data, encoding: .utf8) {
                    for line in text.split(separator: "\n") where line.hasPrefix("seg") {
                        guard let n = Int(line.dropFirst(3).dropLast(4)), !fetched.contains(n) else { continue }
                        if let (seg, r) = try? await URLSession.shared.data(from: base.appendingPathComponent(String(line))), (r as? HTTPURLResponse)?.statusCode == 200 {
                            fetched.insert(n); bytes += seg.count
                            if let out { try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true); try? seg.write(to: URL(fileURLWithPath: out + "/seg\(n).m4s")) }
                        }
                    }
                }
                let stats = session.productionStats
                produced = stats.producedSeconds
                if stats.finished || produced >= seconds { if finalRound { break }; finalRound = true }
                try? await Task.sleep(for: .milliseconds(200))
            }
            if let out, let (initData, _) = try? await URLSession.shared.data(from: base.appendingPathComponent("init.mp4")) {
                try? initData.write(to: URL(fileURLWithPath: out + "/init.mp4"))
            }
            let stats = session.productionStats
            let wall = Date().timeIntervalSince(wallStart), used = cpu() - cpuStart
            session.stop()
            print(String(format: "mode %@ · encoder %@ · decoder %@", stats.mode, stats.encoderName.isEmpty ? "none" : stats.encoderName, stats.decoderName.isEmpty ? "none" : stats.decoderName))
            print(String(format: "media %.1f s in %.2f s wall = %.1f× real time · %d segments · %.1f MB served (%d fetched)", stats.producedSeconds, wall, stats.producedSeconds / max(wall, 0.001), stats.segments, Double(bytes) / 1e6, fetched.count))
            print(String(format: "process CPU %.2f s = %.0f%% of one core over the run · frames encoded %d", used, used / max(wall, 0.001) * 100, stats.framesEncoded))
            print("encoder: \(EncoderReport.forStream(plan: plan, live: false, opened: stats.encoderName))")
            if let failure = stats.failure { print("failure: \(failure)") }
        } catch {
            print("failed: \(error.localizedDescription)")
        }
    }
}

/// Throws junk at the request parser and the router.
enum StreamFuzz {
    struct Result { var iterations = 0; var accepted = 0; var rejected = 0; var needMore = 0; var routed = 0; var longest = 0.0
        var summary: String { String(format: "fuzz: %d inputs · %d requests · %d rejected · %d incomplete · %d routed · slowest %.3f ms · no crash", iterations, accepted, rejected, needMore, routed, longest * 1000) } }

    static func run(iterations: Int, seed: UInt64) -> Result {
        var rng = SplitMix(seed: seed)
        var result = Result()
        let token = "0123456789abcdef0123456789abcdef"
        let seeds: [String] = [
            "GET /s/\(token)/index.m3u8 HTTP/1.1\r\nHost: x\r\n\r\n",
            "HEAD /s/\(token)/seg3.m4s HTTP/1.0\r\n\r\n",
            "GET /s/\(token)/../../etc/passwd HTTP/1.1\r\n\r\n",
            "GET /s/\(token)/%2e%2e/%2e%2e/etc/passwd HTTP/1.1\r\n\r\n",
            "POST / HTTP/1.1\r\nContent-Length: 4\r\n\r\nabcd",
            "GET //evil HTTP/1.1\r\n\r\n",
            "GET /s/\(token)/seg999999999999.m4s HTTP/1.1\r\n\r\n",
        ]
        for n in 0..<iterations {
            var bytes: [UInt8]
            switch n % 4 {
            case 0: bytes = (0..<Int(rng.next() % 400)).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
            case 1: bytes = Array(seeds[Int(rng.next() % UInt64(seeds.count))].utf8)
                for _ in 0..<Int(rng.next() % 6) where !bytes.isEmpty { bytes[Int(rng.next() % UInt64(bytes.count))] = UInt8(truncatingIfNeeded: rng.next()) }
            case 2: bytes = Array(seeds[Int(rng.next() % UInt64(seeds.count))].utf8.prefix(Int(rng.next() % 120)))
            default: bytes = Array(repeating: UInt8(ascii: "A"), count: Int(rng.next() % 20_000)) + Array("\r\n\r\n".utf8)
            }
            let t0 = DispatchTime.now().uptimeNanoseconds
            switch StreamRequestParser.parse(Data(bytes)) {
            case .needMore: result.needMore += 1
            case .rejected: result.rejected += 1
            case .request(let request):
                result.accepted += 1
                if StreamRouter.route(path: request.path, token: token) != nil { result.routed += 1 }
            }
            result.longest = max(result.longest, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9)
            result.iterations += 1
        }
        return result
    }

    struct SplitMix { var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 { state &+= 0x9E3779B97F4A7C15; var z = state; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) } }
}
