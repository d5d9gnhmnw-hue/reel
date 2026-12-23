import CFFmpeg
import Foundation

/// Reads what a file says about its own projection and 3D layout, from the container only (no decoding): MP4 and QuickTime boxes (Spherical Video
/// V2 `sv3d`/`st3d`, the V1 XML, Apple's `vexu` projection and view tags), Matroska/WebM projection and StereoMode through FFmpeg, and, last and
/// weakest, hints in the file name that agree with the picture's shape. Runs once, when a local file opens, off the main thread.
enum ProjectionDetector {
    /// What the container says. Slow only for a file whose `moov` box is huge (capped).
    static func detect(url: URL, width: Int, height: Int) -> ProjectionDetection {
        guard url.isFileURL else { return .none }
        var result = ProjectionDetection.none
        let ext = url.pathExtension.lowercased()
        if ["mp4", "m4v", "mov", "qt", "3gp", "m4a"].contains(ext) || looksLikeISOBMFF(url) {
            if let tags = MP4Tags.read(url) { result = tags.detection(width: width, height: height) }
        }
        if !result.found { result = ffmpegTags(url: url, width: width, height: height) ?? result }
        if !result.found { result = fileNameHint(url: url, width: width, height: height) ?? result }
        // A cube map in a layout the viewer cannot lay out (a 4:3 cross, say) would be drawn as a 3x2 sheet with the faces in the wrong places.
        if result.setup.kind == .cubemap, !CubemapSheet.Grid.isStandard(width: width, height: height) {
            result.setup.kind = .flat
            result.source = "cube map in a layout Reel cannot show (\(width)×\(height)); shown flat"
        }
        return result
    }

    private static func looksLikeISOBMFF(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 12), head.count >= 12 else { return false }
        return String(decoding: head[4..<8], as: UTF8.self) == "ftyp"
    }

    // MARK: Matroska and everything else, through FFmpeg

    static func ffmpegTags(url: URL, width: Int, height: Int) -> ProjectionDetection? {
        _ = FFmpeg.configure
        guard !Demuxer.isUnreadableSpecialFile(url) else { return nil }
        var options: OpaquePointer?
        av_dict_set(&options, "protocol_whitelist", "file", 0)
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        let status = avformat_open_input(&ctx, url.path, nil, &options)
        av_dict_free(&options)
        guard status >= 0, let context = ctx else { return nil }
        defer { var c: UnsafeMutablePointer<AVFormatContext>? = context; avformat_close_input(&c) }
        // Tags of the container header are enough (Matroska reads them with the tracks); no frames are decoded.
        guard let streams = context.pointee.streams else { return nil }
        for i in 0..<Int(context.pointee.nb_streams) {
            guard let stream = streams[i], stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO,
                  stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC == 0 else { continue }
            var detection = ProjectionDetection.none
            var projection: Int32 = 0
            var yaw = 0.0, pitch = 0.0
            if reel_stream_spherical(stream, &projection, &yaw, &pitch) != 0 {
                switch projection {
                case REEL_SPHERICAL_EQUIRECTANGULAR: detection.setup.kind = .equirect360
                case REEL_SPHERICAL_HALF_EQUIRECTANGULAR: detection.setup.kind = .equirect180
                case REEL_SPHERICAL_CUBEMAP: detection.setup.kind = .cubemap
                case REEL_SPHERICAL_FISHEYE: detection.setup.kind = .fisheye180
                default: break
                }
                if detection.setup.kind != .flat {
                    detection.source = "Matroska/FFmpeg projection tag"
                    detection.initialYawDegrees = yaw
                    detection.initialPitchDegrees = pitch
                }
            }
            var type: Int32 = 0, invert: Int32 = 0
            if reel_stream_stereo3d(stream, &type, &invert) != 0 {
                if type == REEL_STEREO3D_SIDEBYSIDE { detection.setup.layout = .sideBySide }
                else if type == REEL_STEREO3D_TOPBOTTOM { detection.setup.layout = .topBottom }
                if detection.setup.layout != .mono {
                    detection.setup.swapEyes = invert != 0
                    detection.source = detection.source ?? "Matroska/FFmpeg stereo tag"
                }
            }
            // Matroska StereoMode that FFmpeg left as a metadata tag.
            if detection.setup.layout == .mono, let tag = av_dict_get(stream.pointee.metadata, "stereo_mode", nil, 0) {
                let mode = String(cString: tag.pointee.value)
                switch mode {
                case "left_right": detection.setup.layout = .sideBySide
                case "right_left": detection.setup.layout = .sideBySide; detection.setup.swapEyes = true
                case "top_bottom": detection.setup.layout = .topBottom
                case "bottom_top": detection.setup.layout = .topBottom; detection.setup.swapEyes = true
                default: break
                }
                if detection.setup.layout != .mono { detection.source = detection.source ?? "Matroska stereo mode" }
            }
            if !detection.found, let packed = FramePackingSEI.scan(context: context, streamIndex: i), packed.kind != .other {
                detection.setup.layout = packed.kind == .sideBySide ? .sideBySide : .topBottom
                detection.setup.swapEyes = packed.rightFirst
                detection.source = "frame packing SEI (\(packed.kind == .sideBySide ? "side by side" : "top and bottom"))"
            }
            return detection.found ? detection : nil
        }
        return nil
    }

    // MARK: File name

    /// "_360", "_180", "_LR", "_SBS", "_TB", "3D-HSBS" and the like, trusted only when the picture's shape fits (2:1 for a 360 sphere, 1:1 for 180, …),
    /// because a name alone says nothing about a file that was merely named after a band.
    static func fileNameHint(url: URL, width: Int, height: Int) -> ProjectionDetection? {
        guard width > 0, height > 0 else { return nil }
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        let tokens = Set(name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let aspect = Double(width) / Double(height)
        var setup = ProjectionSetup.flat
        let has: (String...) -> Bool = { $0.contains { tokens.contains($0) } }
        let sbs = has("sbs", "lr", "hsbs", "fsbs", "3dh", "halfsbs", "fullsbs", "3dsbs")
        let tb = has("tb", "ou", "tab", "htb", "ftb", "3dv", "halftb", "overunder", "3dtb")
        let swapped = has("rl", "rlt")
        let sphere360 = has("360", "equirect", "equirectangular", "vr360", "360vr")
        let sphere180 = has("180", "vr180", "180x180", "180vr", "fisheye180")
        if sphere360 {
            // 2:1 mono, 1:1 top and bottom, 4:1 side by side.
            if tb, abs(aspect - 1) < 0.1 { setup.kind = .equirect360; setup.layout = .topBottom }
            else if sbs, abs(aspect - 4) < 0.25 { setup.kind = .equirect360; setup.layout = .sideBySide }
            else if abs(aspect - 2) < 0.1 { setup.kind = .equirect360 }
        } else if sphere180 {
            // 1:1 mono, 2:1 side by side, 1:2 top and bottom (a 180 degree half-sphere eye is square).
            if sbs, abs(aspect - 2) < 0.15 { setup.kind = .equirect180; setup.layout = .sideBySide }
            else if tb, abs(aspect - 0.5) < 0.1 { setup.kind = .equirect180; setup.layout = .topBottom }
            else if has("fisheye180"), abs(aspect - 1) < 0.1 { setup.kind = .fisheye180 }
            else if abs(aspect - 1) < 0.1 { setup.kind = .equirect180 }
        } else if sbs, aspect >= 3.0 || has("3d", "hsbs", "fsbs", "halfsbs", "fullsbs", "3dh", "3dsbs") {
            setup.layout = .sideBySide
        } else if tb, has("3d", "htb", "ftb", "halftb", "overunder", "3dv", "3dtb") {
            setup.layout = .topBottom
        }
        guard setup.rendersThroughProjection else { return nil }
        setup.swapEyes = swapped && setup.layout != .mono
        var detection = ProjectionDetection()
        detection.setup = setup
        detection.source = "file name"
        return detection
    }
}

/// The projection and stereo boxes of the first video track of an MP4 or QuickTime file.
struct MP4Tags: Equatable {
    var projectionBoxes: [String] = []
    var equirectBounds: (left: UInt32, right: UInt32)?
    var cubemap = false
    var yawDegrees = 0.0
    /// `st3d` stereo mode: 0 mono, 1 top and bottom, 2 left and right.
    var st3dMode: Int?
    /// Spherical Video V1 XML.
    var v1: V1?
    /// Apple's `vexu`: projection kind four-character code ("rect", "equi", "hequ", "fish"), frame packing ("side", "over"), and the eye views.
    var applePrji: String?
    var applePacking: String?
    var appleStereoFlags: UInt8?
    /// An `lhvC` box in the sample entry: the video has a second HEVC layer (MV-HEVC).
    var hasLayerConfig = false

    struct V1: Equatable {
        var projection = ""
        var stereo = ""
        var fullPanoWidth: Int?
        var croppedWidth: Int?
    }

    static func == (a: MP4Tags, b: MP4Tags) -> Bool {
        a.projectionBoxes == b.projectionBoxes && a.st3dMode == b.st3dMode && a.v1 == b.v1 && a.applePrji == b.applePrji
            && a.applePacking == b.applePacking && a.cubemap == b.cubemap && a.equirectBounds?.left == b.equirectBounds?.left
            && a.equirectBounds?.right == b.equirectBounds?.right
    }

    /// Both eyes are separate layers of the video (MV-HEVC spatial video), not packed into one frame.
    var hasSeparateEyeLayers: Bool { applePacking == nil && ((appleStereoFlags ?? 0) & 0b11 == 0b11 || hasLayerConfig) }

    func detection(width: Int, height: Int) -> ProjectionDetection {
        var d = ProjectionDetection.none
        var setup = ProjectionSetup.flat
        var sources: [String] = []
        if cubemap { setup.kind = .cubemap; sources.append("Spherical Video V2 (cbmp)") }
        else if let b = equirectBounds {
            // Bounds are the part of the sphere left out, as fractions of 2^32: a quarter off each side leaves a half sphere.
            let covered = 1.0 - (Double(b.left) + Double(b.right)) / 4_294_967_296.0
            setup.kind = covered <= 0.6 ? .equirect180 : .equirect360
            sources.append("Spherical Video V2 (sv3d)")
        } else if projectionBoxes.contains("sv3d") {
            setup.kind = .equirect360
            sources.append("Spherical Video V2 (sv3d)")
        }
        if let v1, setup.kind == .flat {
            switch v1.projection {
            case "equirectangular":
                // A cropped panorama that spans half of the full width is a 180 degree picture.
                if let full = v1.fullPanoWidth, let cropped = v1.croppedWidth, full > 0, Double(cropped) / Double(full) <= 0.6 { setup.kind = .equirect180 }
                else { setup.kind = .equirect360 }
            case "cubemap": setup.kind = .cubemap
            default: break
            }
            if setup.kind != .flat { sources.append("Spherical Video V1") }
        }
        if let prji = applePrji, setup.kind == .flat {
            switch prji {
            case "equi": setup.kind = .equirect360
            case "hequ": setup.kind = .equirect180
            case "fish": setup.kind = .fisheye180
            default: break
            }
            if setup.kind != .flat { sources.append("Apple projected media (prji)") }
        }
        switch st3dMode {
        case 1: setup.layout = .topBottom; sources.append("st3d")
        case 2: setup.layout = .sideBySide; sources.append("st3d")
        default: break
        }
        if setup.layout == .mono, let v1, setup.kind != .flat {
            if v1.stereo == "top-bottom" { setup.layout = .topBottom } else if v1.stereo == "left-right" { setup.layout = .sideBySide }
        }
        if setup.layout == .mono, let packing = applePacking {
            if packing == "side" { setup.layout = .sideBySide; sources.append("Apple frame packing") }
            else if packing == "over" { setup.layout = .topBottom; sources.append("Apple frame packing") }
        }
        if setup.layout == .mono, hasSeparateEyeLayers { setup.layout = .multiView; sources.append("MV-HEVC (two views)") }
        if let flags = appleStereoFlags, flags & 0b1000 != 0, setup.layout != .mono { setup.swapEyes = true }
        d.setup = setup
        d.initialYawDegrees = yawDegrees
        d.source = sources.isEmpty ? nil : sources.joined(separator: " + ")
        return d
    }

    // MARK: Reading

    static func read(_ url: URL) -> MP4Tags? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        // Find the moov box among the top-level boxes.
        var offset: UInt64 = 0
        var moov: (start: UInt64, size: UInt64)?
        while offset + 8 <= size {
            try? handle.seek(toOffset: offset)
            guard let head = try? handle.read(upToCount: 16), head.count >= 8 else { return nil }
            var boxSize = UInt64(head.u32(0))
            let type = head.fourCC(4)
            if boxSize == 1, head.count >= 16 { boxSize = head.u64(8) } else if boxSize == 0 { boxSize = size - offset }
            guard boxSize >= 8, boxSize <= size - offset else { return nil }   // a damaged size must not overflow the walk
            if type == "moov" { moov = (offset, boxSize); break }
            offset += boxSize
        }
        guard let moov, moov.size <= 64 << 20 else { return nil }
        try? handle.seek(toOffset: moov.start)
        guard let data = try? handle.read(upToCount: Int(moov.size)), data.count == Int(moov.size) else { return nil }
        return parse(moov: data)
    }

    /// Parses a whole `moov` box.
    static func parse(moov data: Data) -> MP4Tags? {
        func children(_ range: Range<Int>) -> [(type: String, body: Range<Int>)] {
            var out: [(String, Range<Int>)] = []
            var p = range.lowerBound
            while p + 8 <= range.upperBound {
                var size = Int(data.u32(p))
                let type = data.fourCC(p + 4)
                var header = 8
                if size == 1, p + 16 <= range.upperBound {
                    guard let wide = Int(exactly: data.u64(p + 8)) else { break }
                    size = wide; header = 16
                } else if size == 0 { size = range.upperBound - p }
                guard size >= header, size <= range.upperBound - p else { break }
                out.append((type, (p + header)..<(p + size)))
                p += size
            }
            return out
        }
        func child(_ range: Range<Int>, _ type: String) -> Range<Int>? { children(range).first { $0.type == type }?.body }

        guard data.count >= 16 else { return nil }
        let moovHeader = data.u32(0) == 1 ? 16 : 8
        let moovBody = moovHeader..<data.count
        for trak in children(moovBody) where trak.type == "trak" {
            guard let mdia = child(trak.body, "mdia"), let hdlr = child(mdia, "hdlr"), hdlr.count >= 12, data.fourCC(hdlr.lowerBound + 8) == "vide",
                  let minf = child(mdia, "minf"), let stbl = child(minf, "stbl"), let stsd = child(stbl, "stsd"), stsd.count >= 16 else { continue }
            var tags = MP4Tags()
            // V1 XML sits in the track itself.
            for uuid in children(trak.body) where uuid.type == "uuid" && uuid.body.count > 16 {
                let id = data[uuid.body.lowerBound..<(uuid.body.lowerBound + 16)]
                if id.map({ String(format: "%02x", $0) }).joined() == "ffcc8263f8554a938814587a02521fdd" {
                    let xml = String(decoding: data[(uuid.body.lowerBound + 16)..<uuid.body.upperBound], as: UTF8.self)
                    tags.v1 = parseV1(xml)
                    tags.projectionBoxes.append("uuid-v1")
                }
            }
            // The first sample entry; its fixed fields take 78 bytes after the 8-byte header, then its boxes follow.
            let entries = children((stsd.lowerBound + 8)..<stsd.upperBound)
            guard let entry = entries.first, entry.body.count > 78 else { return tags }
            let boxes = children((entry.body.lowerBound + 78)..<entry.body.upperBound)
            for box in boxes {
                switch box.type {
                case "sv3d":
                    tags.projectionBoxes.append("sv3d")
                    for inner in children(box.body) where inner.type == "proj" {
                        for p in children(inner.body) {
                            switch p.type {
                            case "prhd" where p.body.count >= 16: tags.yawDegrees = Double(Int32(bitPattern: data.u32(p.body.lowerBound + 4))) / 65536.0
                            case "equi" where p.body.count >= 20:
                                tags.equirectBounds = (left: data.u32(p.body.lowerBound + 12), right: data.u32(p.body.lowerBound + 16))
                            case "cbmp": tags.cubemap = true
                            default: break
                            }
                        }
                    }
                case "lhvC":
                    tags.hasLayerConfig = true
                    tags.projectionBoxes.append("lhvC")
                case "st3d" where box.body.count >= 5:
                    tags.st3dMode = Int(data[box.body.lowerBound + 4])
                    tags.projectionBoxes.append("st3d")
                case "vexu":
                    tags.projectionBoxes.append("vexu")
                    for inner in children(box.body) {
                        switch inner.type {
                        case "eyes":
                            if let stri = child(inner.body, "stri"), stri.count >= 5 { tags.appleStereoFlags = data[stri.lowerBound + 4] }
                        case "proj":
                            if let prji = child(inner.body, "prji"), prji.count >= 8 { tags.applePrji = data.fourCC(prji.lowerBound + 4) }
                        case "pack":
                            if let pkin = child(inner.body, "pkin"), pkin.count >= 8 { tags.applePacking = data.fourCC(pkin.lowerBound + 4) }
                        default: break
                        }
                    }
                default: break
                }
            }
            return tags
        }
        return nil
    }

    static func parseV1(_ xml: String) -> V1 {
        func value(_ tag: String) -> String? {
            guard let open = xml.range(of: "<GSpherical:\(tag)>"), let close = xml.range(of: "</GSpherical:\(tag)>", range: open.upperBound..<xml.endIndex) else { return nil }
            return String(xml[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var v1 = V1()
        v1.projection = value("ProjectionType") ?? ""
        v1.stereo = value("StereoMode") ?? ""
        v1.fullPanoWidth = value("FullPanoWidthPixels").flatMap { Int($0) }
        v1.croppedWidth = value("CroppedAreaImageWidthPixels").flatMap { Int($0) }
        return v1
    }
}

private extension Data {
    func u32(_ i: Int) -> UInt32 {
        guard i >= startIndex, i + 4 <= endIndex else { return 0 }
        return (UInt32(self[i]) << 24) | (UInt32(self[i + 1]) << 16) | (UInt32(self[i + 2]) << 8) | UInt32(self[i + 3])
    }
    func u64(_ i: Int) -> UInt64 { (UInt64(u32(i)) << 32) | UInt64(u32(i + 4)) }
    func fourCC(_ i: Int) -> String {
        guard i >= startIndex, i + 4 <= endIndex else { return "" }
        return String(decoding: self[i..<(i + 4)], as: UTF8.self)
    }
}
