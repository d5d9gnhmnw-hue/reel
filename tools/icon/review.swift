// Icon review renders for Icon Composer documents, using the macOS 27 Liquid Glass renderer
// (ictool --design-generation 27). App icons are drawn at 80.5 % of their box, the margin macOS
// itself uses, so sizes and Dock rows compare fairly with system icons.
//
//   sheet one   <doc.icon> <out.png> [title]          six appearances, real sizes, Dock context
//   sheet board <out.png> <label=doc.icon> …            one row per candidate for side-by-side judging
//   sheet zoom  <doc.icon> <out.png>                    16/32 px true pixels, magnified
//   sheet check <doc.icon>                              validates: ictool renders all six + actool compiles for 27
import AppKit
import Foundation

let ictool: String = {
    for xcode in ["/Applications/Xcode.app", "/Applications/Xcode-beta.app"] {
        let path = xcode + "/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
        if FileManager.default.isExecutableFile(atPath: path) { return path }
    }
    fputs("error: Icon Composer's ictool not found (install Xcode)\n", stderr); exit(1)
}()
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("iconsheet-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let renditions = ["Default", "Dark", "TintedLight", "TintedDark", "ClearLight", "ClearDark"]
let artFraction: CGFloat = 0.805
var counter = 0

@discardableResult
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

/// Full-bleed render of the icon art at `px` pixels.
func render(_ doc: String, _ rendition: String, _ px: Int) -> NSImage? {
    counter += 1
    let file = tmp.appendingPathComponent("r\(counter).png")
    var a = [doc, "--export-image", "--output-file", file.path, "--platform", "macOS", "--rendition", rendition,
             "--width", "\(max(px, 8))", "--height", "\(max(px, 8))", "--scale", "1", "--design-generation", "27"]
    if rendition.hasPrefix("Tinted") { a += ["--tint-color", "0.58", "--tint-strength", "0.75"] }
    run(ictool, a)
    return NSImage(contentsOf: file)
}

/// Draws an app icon the way macOS lays one out in a square box: art at 80.5 %, centered,
/// rendered at its true pixel size so small sizes show real legibility.
func drawIcon(_ doc: String, _ rendition: String, box: NSRect) {
    let side = (box.width * artFraction).rounded()
    guard let img = render(doc, rendition, Int(side)) else { return }
    img.draw(in: NSRect(x: (box.midX - side / 2).rounded(), y: (box.midY - side / 2).rounded(), width: side, height: side))
}

func text(_ s: String, _ p: NSPoint, size: CGFloat = 13, weight: NSFont.Weight = .medium, color: NSColor = .darkGray) {
    (s as NSString).draw(at: p, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
}

func panel(_ r: NSRect, dark: Bool, radius: CGFloat = 14) {
    NSColor(white: dark ? 0.13 : 0.86, alpha: 1).setFill()
    NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
}

func systemIcon(_ path: String, dark: Bool, box: NSRect) {
    NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
        NSWorkspace.shared.icon(forFile: path).draw(in: box)
    }
}

func save(_ image: NSImage, _ out: String) {
    let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
    print("wrote \(out)")
}

let neighbors = ["/System/Applications/QuickTime Player.app", "/System/Applications/TV.app", "/System/Applications/Podcasts.app",
                 "/System/Applications/Music.app", "/System/Applications/Photos.app", "/Applications/Safari.app", "/System/Applications/Mail.app"]

func one(doc: String, out: String, title: String) {
    let W: CGFloat = 1500, H: CGFloat = 1130
    let image = NSImage(size: NSSize(width: W, height: H)); image.lockFocus()
    NSColor(white: 0.95, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: W, height: H).fill()
    text(title, NSPoint(x: 30, y: H - 46), size: 24, weight: .semibold, color: .black)
    for (i, r) in renditions.enumerated() {
        let x = 30 + CGFloat(i) * 243, y: CGFloat = H - 320
        let dark = r.hasSuffix("Dark")
        panel(NSRect(x: x, y: y, width: 235, height: 255), dark: dark)
        drawIcon(doc, r, box: NSRect(x: x + 5, y: y + 25, width: 225, height: 225))
        text(r, NSPoint(x: x + 10, y: y + 4), color: dark ? .lightGray : .darkGray)
    }
    for (band, dark) in [(0, false), (1, true)] {
        let x0: CGFloat = 30 + CGFloat(band) * 735, y: CGFloat = H - 650
        panel(NSRect(x: x0, y: y, width: 715, height: 310), dark: dark)
        var x = x0 + 18
        for s in [16, 32, 64, 128, 256] {
            drawIcon(doc, dark ? "Dark" : "Default", box: NSRect(x: x, y: y + 34, width: CGFloat(s), height: CGFloat(s)))
            text("\(s)", NSPoint(x: x, y: y + 10), size: 11, color: dark ? .lightGray : .darkGray)
            x += CGFloat(s) + 22
        }
    }
    text("Real pixel sizes (art at 80.5 % like macOS): list 16 · sidebar 32 · Dock 64–128 · Launchpad 256", NSPoint(x: 30, y: H - 675))
    for (band, dark) in [(0, false), (1, true)] {
        let y: CGFloat = 30 + CGFloat(1 - band) * 190
        panel(NSRect(x: 30, y: y, width: W - 60, height: 150), dark: dark, radius: 30)
        var x: CGFloat = 60
        for (i, path) in neighbors.enumerated() {
            if i == 3 { drawIcon(doc, dark ? "Dark" : "Default", box: NSRect(x: x, y: y + 15, width: 120, height: 120)); x += 140 }
            systemIcon(path, dark: dark, box: NSRect(x: x, y: y + 15, width: 120, height: 120)); x += 140
        }
    }
    text("Dock: QuickTime · TV · Podcasts · [this icon] · Music · Photos · Safari · Mail", NSPoint(x: 30, y: 375))
    image.unlockFocus(); save(image, out)
}

func board(out: String, entries: [(String, String)]) {
    let rowH: CGFloat = 250, W: CGFloat = 2060, H = CGFloat(entries.count) * rowH + 60
    let image = NSImage(size: NSSize(width: W, height: H)); image.lockFocus()
    NSColor(white: 0.95, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: W, height: H).fill()
    let heads = ["Default", "Dark", "TintedLight", "TintedDark", "ClearLight", "ClearDark"]
    for (i, h) in heads.enumerated() { text(h, NSPoint(x: 190 + CGFloat(i) * 215, y: H - 40)) }
    text("64 · 32 · 16 (light / dark)", NSPoint(x: 1490, y: H - 40)); text("Dock", NSPoint(x: 1800, y: H - 40))
    for (row, (label, doc)) in entries.enumerated() {
        let y = H - 60 - CGFloat(row + 1) * rowH
        text(label, NSPoint(x: 16, y: y + rowH / 2), size: 15, weight: .semibold, color: .black)
        for (i, r) in heads.enumerated() {
            let dark = r.hasSuffix("Dark"); let x = 180 + CGFloat(i) * 215
            panel(NSRect(x: x, y: y + 10, width: 205, height: 230), dark: dark)
            drawIcon(doc, r, box: NSRect(x: x + 2, y: y + 25, width: 200, height: 200))
        }
        for (band, dark) in [(0, false), (1, true)] {
            let x0: CGFloat = 1480 + CGFloat(band) * 150
            panel(NSRect(x: x0, y: y + 10, width: 142, height: 230), dark: dark)
            drawIcon(doc, dark ? "Dark" : "Default", box: NSRect(x: x0 + 39, y: y + 160, width: 64, height: 64))
            drawIcon(doc, dark ? "Dark" : "Default", box: NSRect(x: x0 + 55, y: y + 100, width: 32, height: 32))
            drawIcon(doc, dark ? "Dark" : "Default", box: NSRect(x: x0 + 63, y: y + 55, width: 16, height: 16))
        }
        for (band, dark) in [(0, false), (1, true)] {
            let y0 = y + 10 + CGFloat(1 - band) * 118
            panel(NSRect(x: 1790, y: y0, width: 255, height: 112), dark: dark, radius: 22)
            systemIcon("/System/Applications/Mail.app", dark: dark, box: NSRect(x: 1798, y: y0 + 16, width: 80, height: 80))
            drawIcon(doc, dark ? "Dark" : "Default", box: NSRect(x: 1878, y: y0 + 16, width: 80, height: 80))
            systemIcon("/System/Applications/Music.app", dark: dark, box: NSRect(x: 1958, y: y0 + 16, width: 80, height: 80))
        }
    }
    image.unlockFocus(); save(image, out)
}

/// The 16 and 32 px icons exactly as macOS rasterizes them (art at 80.5 %), magnified 8× and 4× with
/// nearest-neighbor so every real pixel is visible, in Default and Dark, on matching wallpaper.
func zoom(doc: String, out: String) {
    let W: CGFloat = 1100, H: CGFloat = 640
    let image = NSImage(size: NSSize(width: W, height: H)); image.lockFocus()
    NSColor(white: 0.95, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: W, height: H).fill()
    text("True pixels: 16 px ×8 and 32 px ×4 (nearest-neighbor)", NSPoint(x: 20, y: H - 34), size: 16, weight: .semibold, color: .black)
    for (col, rendition) in ["Default", "Dark"].enumerated() {
        let x0 = 20 + CGFloat(col) * 540
        panel(NSRect(x: x0, y: 20, width: 520, height: H - 70), dark: rendition == "Dark")
        for (row, size) in [16, 32].enumerated() {
            let art = Int((CGFloat(size) * artFraction).rounded())
            guard let img = render(doc, rendition, art), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            let magnify: CGFloat = size == 16 ? 8 : 4
            let boxSide = CGFloat(size) * magnify
            let box = NSRect(x: x0 + 260 - boxSide / 2, y: 40 + CGFloat(1 - row) * 280, width: boxSide, height: boxSide)
            let artSide = CGFloat(art) * magnify
            let ctx = NSGraphicsContext.current!.cgContext
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: (box.midX - artSide / 2).rounded(), y: (box.midY - artSide / 2).rounded(), width: artSide, height: artSide))
            text("\(rendition) \(size) px", NSPoint(x: x0 + 12, y: box.minY + 4), size: 12, color: rendition == "Dark" ? .lightGray : .darkGray)
        }
    }
    image.unlockFocus(); save(image, out)
}

func check(doc: String) -> Bool {
    var ok = true
    let json = URL(fileURLWithPath: doc).appendingPathComponent("icon.json")
    if let data = try? Data(contentsOf: json), (try? JSONSerialization.jsonObject(with: data)) != nil { print("icon.json: valid JSON") }
    else { print("FAIL icon.json: missing or invalid JSON"); ok = false }
    for r in renditions {
        counter += 1
        let file = tmp.appendingPathComponent("c\(counter).png")
        let (code, output) = run(ictool, [doc, "--export-image", "--output-file", file.path, "--platform", "macOS", "--rendition", r,
                                          "--width", "256", "--height", "256", "--scale", "1", "--design-generation", "27"])
        let rendered = FileManager.default.fileExists(atPath: file.path)
        let trimmed = output.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        if code != 0 || !rendered { ok = false; print("FAIL ictool \(r): exit \(code) \(trimmed)") }
        else if trimmed.count > 4 { print("note ictool \(r): \(trimmed.prefix(300))") }
    }
    let outDir = tmp.appendingPathComponent("actool"); try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let abs = URL(fileURLWithPath: doc).standardizedFileURL.path
    let (code, log) = run("/usr/bin/xcrun", ["actool", "--compile", outDir.path, "--platform", "macosx", "--minimum-deployment-target", "27.0",
                                             "--app-icon", URL(fileURLWithPath: abs).deletingPathExtension().lastPathComponent,
                                             "--include-all-app-icons", "--output-partial-info-plist", outDir.appendingPathComponent("p.plist").path,
                                             "--output-format", "human-readable-text", abs])
    let car = FileManager.default.fileExists(atPath: outDir.appendingPathComponent("Assets.car").path)
    let problems = log.split(separator: "\n").filter { $0.localizedCaseInsensitiveContains("error") || $0.localizedCaseInsensitiveContains("warning") }
    if code != 0 || !car { ok = false; print("FAIL actool (27.0): exit \(code) \(problems.prefix(5).joined(separator: " | "))") }
    else { print("actool (27.0): compiled Assets.car" + (problems.isEmpty ? "" : " — " + problems.prefix(5).joined(separator: " | "))) }
    print(ok ? "CHECK PASSED" : "CHECK FAILED")
    return ok
}

let a = CommandLine.arguments
switch a.count > 1 ? a[1] : "" {
case "one" where a.count >= 4: one(doc: a[2], out: a[3], title: a.count > 4 ? a[4] : URL(fileURLWithPath: a[2]).lastPathComponent)
case "board" where a.count >= 4:
    board(out: a[2], entries: a[3...].map { s in let p = s.split(separator: "=", maxSplits: 1).map(String.init); return (p[0], p.count > 1 ? p[1] : p[0]) })
case "check" where a.count >= 3: exit(check(doc: a[2]) ? 0 : 1)
case "zoom" where a.count >= 4: zoom(doc: a[2], out: a[3])
default: print("usage: sheet one DOC OUT [TITLE] | sheet board OUT LABEL=DOC… | sheet zoom DOC OUT | sheet check DOC"); exit(2)
}
