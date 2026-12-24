#if DEBUG
// Compiled into debug builds only (tests, captures). A release build has no loopback server at all.
import AppKit
import ScreenCaptureKit
import SwiftUI

/// `Reel --snapshot DIR VIDEO --network-only [--prefix NAME]`: the network windows and sheets with a loopback stub for
/// everything they talk to (a radio station with song titles that hangs up once, a DLNA server, a podcast feed, a login
/// page). Generated fixtures only; nothing leaves this Mac.
extension DebugCommands {
    static func captureNetwork(into dir: URL, file: URL?, prefix: String) async {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("reel-network-snapshot-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let tone = scratch.appendingPathComponent("tone.mp3")
        let made = Process()
        made.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        made.arguments = ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=330:sample_rate=44100", "-t", "150", "-c:a", "libmp3lame", "-b:a", "64k", tone.path]
        try? made.run(); made.waitUntilExit()
        guard let mp3 = try? Data(contentsOf: tone), let server = try? StubServer() else { print("network: could not prepare the fixtures"); return }
        defer { server.stop() }
        func name(_ s: String) -> URL { dir.appendingPathComponent("\(prefix)-\(s).png") }
        let host = "127.0.0.1:\(server.port)"

        // The stub world.
        server.serveICY("/radio", data: mp3, metaint: 4096, titles: ["Rosa Alba - Night Train", "The Quiet Hours - Glass Harbor", "Mira Kell - Slow Light"], pace: 0.45, endFirstConnectionAfter: 9)
        server.serve("/episode", data: mp3)
        server.protect("/secure.mp3", user: "reel", password: "demo", digest: false) { _, conn in server.respond(conn, type: "audio/mpeg", body: mp3) }
        server.route("/feed.xml") { _, conn in
            var items = ""
            let titles = ["Why Buffers Matter", "Reading a Network Trace", "Live Radio, Explained", "Mailbag: Your Questions"]
            for (i, t) in titles.enumerated() {
                items += "<item><title>\(t)</title><pubDate>\(["Tue, 15 Dec 2026 08:00:00 +0000", "Tue, 08 Dec 2026 08:00:00 +0000", "Tue, 01 Dec 2026 08:00:00 +0000", "Tue, 24 Nov 2026 08:00:00 +0000"][i])</pubDate><itunes:duration>\(["42:10", "1:03:20", "28:05", "35:00"][i])</itunes:duration><guid>ep-\(i)</guid><description>Episode \(titles.count - i) of the demo cast.</description><enclosure url=\"http://\(host)/episode\(i).mp3\" length=\"1000\" type=\"audio/mpeg\"/></item>"
            }
            server.respond(conn, type: "application/rss+xml", text: "<?xml version=\"1.0\"?><rss version=\"2.0\" xmlns:itunes=\"http://www.itunes.com/dtds/podcast-1.0.dtd\"><channel><title>The Demo Cast</title><itunes:author>Reel</itunes:author>\(items)</channel></rss>")
        }
        server.route("/desc.xml") { _, conn in
            server.respond(conn, type: "text/xml", text: "<?xml version=\"1.0\"?><root xmlns=\"urn:schemas-upnp-org:device-1-0\"><device><friendlyName>Living Room Server</friendlyName><manufacturer>Example Co</manufacturer><modelName>MiniMedia 3</modelName><serviceList><service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType><controlURL>/ctl</controlURL></service></serviceList></device></root>")
        }
        server.route("/ctl") { request, conn in
            let body = String(decoding: request.body, as: UTF8.self)
            let object = body.components(separatedBy: "<ObjectID>").dropFirst().first?.components(separatedBy: "</ObjectID>").first ?? "0"
            func folder(_ id: String, _ title: String, _ n: Int) -> String { "<container id=\"\(id)\" parentID=\"0\" childCount=\"\(n)\"><dc:title>\(title)</dc:title><upnp:class>object.container.storageFolder</upnp:class></container>" }
            func item(_ id: String, _ title: String, _ kind: String, _ duration: String) -> String { "<item id=\"\(id)\"><dc:title>\(title)</dc:title><upnp:class>object.item.\(kind)Item</upnp:class><res protocolInfo=\"http-get:*:audio/mpeg:*\" duration=\"\(duration)\">http://\(host)/episode9.mp3</res></item>" }
            let inner: String
            switch object {
            case "movies": inner = item("m1", "Harbor Lights (2019)", "video", "1:48:12") + item("m2", "Paper Moon (1973)", "video", "1:42:00") + item("m3", "The Long Wait (2021)", "video", "2:05:30")
            case "music": inner = item("a1", "Night Train", "audio", "0:03:41") + item("a2", "Glass Harbor", "audio", "0:04:12")
            default: inner = folder("movies", "Movies", 3) + folder("music", "Music", 2) + item("n1", "Home Video 2024", "video", "0:12:09")
            }
            let didl = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">\(inner)</DIDL-Lite>"
            let escaped = didl.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            let count = inner.components(separatedBy: "<dc:title>").count - 1
            server.respond(conn, type: "text/xml", text: "<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body><u:BrowseResponse xmlns:u=\"urn:schemas-upnp-org:service:ContentDirectory:1\"><Result>\(escaped)</Result><NumberReturned>\(count)</NumberReturned><TotalMatches>\(count)</TotalMatches></u:BrowseResponse></s:Body></s:Envelope>")
        }

        // Settings ▸ Network.
        do {
            let settings = NSHostingController(rootView: SettingsView(pane: .network))
            let window = NSWindow(contentViewController: settings)
            window.title = "Settings"
            window.isReleasedWhenClosed = false
            window.styleMask.remove(.resizable)
            window.center(); window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .seconds(1))
            await capture(window, to: name("settings"))
            window.close()
        }

        // File ▸ Open URL… with recent streams and a pasted address.
        StreamHistory.shared.clear()
        for u in ["https://stream.example.com/lofi.mp3", "rtsp://camera.local:554/live", "https://example.com/show/index.m3u8?token=abc"] { if let url = URL(string: u) { StreamHistory.shared.note(url) } }
        let stage = WindowManager.shared.newWindow()
        stage.window?.makeKeyAndOrderFront(nil)
        stage.window?.setContentSize(NSSize(width: 640, height: 360))
        stage.window?.center()
        try? await Task.sleep(for: .seconds(1))
        if let stageWindow = stage.window {
            let alert = OpenStreamSheet.makeAlert(pasteboardText: "http://\(host)/radio").alert
            alert.beginSheetModal(for: stageWindow, completionHandler: { _ in })
            try? await Task.sleep(for: .seconds(1))
            await captureWithSheet(stageWindow, to: name("open-url"))
            if let sheet = stageWindow.attachedSheet { stageWindow.endSheet(sheet, returnCode: .alertThirdButtonReturn) }
        }
        stage.window?.close()
        let hint = OpenStreamSheet.hint(for: "srt://camera.local:9000")
        print("network: hint for srt:// = \(hint.message) canOpen=\(hint.canOpen)")

        // Browse Network…: first use, then the lists, then inside a folder.
        let browser = NetworkBrowserModel()
        browser.usesBonjour = false
        browser.discover = { _ in
            guard let url = URL(string: "http://\(host)/desc.xml"), let data = try? await StreamResolver.fetch(url), let device = ContentDirectory.device(from: data, location: url) else { return [] }
            return [device]
        }
        let browserHost = NSHostingController(rootView: NetworkBrowserView(model: browser))
        browserHost.sizingOptions = []
        let bw = NSWindow(contentRect: NSRect(origin: .zero, size: NetworkBrowserView.size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        bw.isReleasedWhenClosed = false
        bw.title = "Network"; bw.appearance = NSAppearance(named: .darkAqua); bw.contentViewController = browserHost
        bw.setContentSize(NetworkBrowserView.size); bw.center(); bw.makeKeyAndOrderFront(nil)
        try? await Task.sleep(for: .seconds(1))
        await capture(bw, to: name("browser-intro"))
        browser.explained = true
        browser.showServices([
            NetworkBrowserModel.Service(name: "Studio NAS", kind: .smb, endpoint: .service(name: "Studio NAS", type: "_smb._tcp", domain: "local", interface: nil)),
            NetworkBrowserModel.Service(name: "Garage Camera", kind: .rtsp, endpoint: .service(name: "Garage Camera", type: "_rtsp._tcp", domain: "local", interface: nil)),
        ])
        browser.start()
        try? await Task.sleep(for: .seconds(2.5))
        await capture(bw, to: name("browser"))
        if let device = browser.servers.first {
            browser.enter(device: device)
            try? await Task.sleep(for: .seconds(1.5))
            if let movies = browser.rows.first(where: { $0.title == "Movies" }) {
                browser.enter(row: movies)
                try? await Task.sleep(for: .seconds(1.5))
            }
            await capture(bw, to: name("browser-folder"))
        } else { print("network: the stub server was not found") }
        browser.stop(); bw.close()

        // File ▸ Open Other ▸ Podcast Feed….
        let store = PodcastStore(defaults: MemoryDefaults(), secrets: nil)
        let podcasts = PodcastModel(store: store)
        PodcastWindow.show(model: podcasts)
        podcasts.newAddress = "http://\(host)/feed.xml"
        podcasts.subscribe()
        try? await Task.sleep(for: .seconds(2))
        await capture(PodcastWindow.current, to: name("podcasts"))
        PodcastWindow.current?.close()

        // A radio station in a player window: statistics rows, the song in the title, then the connection drops once.
        let controller = WindowManager.shared.newWindow()
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.setContentSize(NSSize(width: 760, height: 460))
        controller.window?.center()
        let model = controller.model
        model.showsStatistics = true
        model.openNetworkStream(URL(string: "http://\(host)/radio")!)
        try? await Task.sleep(for: .seconds(5))
        print("network: window title = \(controller.window?.title ?? "-") · rows = \(model.networkStatisticsRows.map { "\($0.0): \($0.1)" })")
        await capture(controller.window, to: name("radio"))
        var seenReconnecting = false
        for _ in 0..<200 {
            try? await Task.sleep(for: .seconds(0.15))
            if let t = model.hud?.text, t.contains("Reconnecting") || t.contains("Connection dropped") { seenReconnecting = true; break }
        }
        if seenReconnecting { await capture(controller.window, to: name("reconnecting")) }
        print("network: reconnecting message seen = \(seenReconnecting)")
        try? await Task.sleep(for: .seconds(4))
        print("network: after the retry: status = \(model.status), reconnects = \(model.networkSession?.snapshot().reconnects ?? -1)")

        // A server that wants a login: the sheet over the window.
        model.open(URL(string: "http://\(host)/secure.mp3")!)
        for _ in 0..<20 {
            try? await Task.sleep(for: .seconds(0.5))
            if controller.window?.attachedSheet != nil { break }
        }
        if let sheet = controller.window?.attachedSheet {
            await captureWithSheet(controller.window!, to: name("login"))
            sheet.isReleasedWhenClosed = false
            controller.window?.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        } else { print("network: no login sheet appeared") }
        controller.window?.close()
    }

    /// A window and the sheet on it, as the screen shows them (a sheet is its own window, which a capture of the parent leaves out).
    static func captureWithSheet(_ window: NSWindow, to url: URL) async {
        let scale = window.backingScaleFactor
        guard let screen = window.screen, let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return }
        let ids = Set(([window] + window.sheets).map { CGWindowID($0.windowNumber) })
        let f = window.frame
        let source = CGRect(x: f.minX - screen.frame.minX, y: screen.frame.maxY - f.maxY, width: f.width, height: f.height)
        let image: CGImage? = await timeboxed(seconds: 10) { () -> CGImage? in
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let display = content.displays.first(where: { $0.displayID == number }) else { return nil }
            let windows = content.windows.filter { ids.contains($0.windowID) }
            guard !windows.isEmpty else { return nil }
            let filter = SCContentFilter(display: display, including: windows)
            let config = SCStreamConfiguration()
            config.sourceRect = source
            config.width = Int(source.width * scale)
            config.height = Int(source.height * scale)
            config.showsCursor = false
            return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
        guard let image, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { print("capture: no picture of \(url.lastPathComponent)"); return }
        try? data.write(to: url)
        print("wrote \(url.lastPathComponent) (\(image.width)×\(image.height))")
    }
}
#endif
