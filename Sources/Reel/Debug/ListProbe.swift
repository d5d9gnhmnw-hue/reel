import AppKit
import SwiftUI

/// `--scale-bench FILE --phases k`: how many row bodies a SwiftUI List builds for 20,000 rows, with each of the modifiers the playlist panel uses
/// added one at a time (a probe for finding which one makes the list build every row).
@MainActor
enum ListProbe {
    static var bodies = 0
    @MainActor @Observable final class Tick { var n = 0 }

    struct Row: View {
        let url: URL
        var body: some View {
            ListProbe.bodies += 1
            return Text(url.lastPathComponent).frame(height: 48)
        }
    }

    struct FeatureRow: View {
        let url: URL
        let features: Int
        @Environment(\.reelA11y) private var a11y
        @Environment(\.hdrInterface) private var hdr
        var body: some View {
            let _ = ListProbe.bodies += 1
            let base = HStack(spacing: 8) {
                Image(systemName: "pause.fill").frame(width: 16)
                RoundedRectangle(cornerRadius: 4).frame(width: 64, height: 36)
                VStack(alignment: .leading, spacing: 2) { Text(url.lastPathComponent); Text("caption") }.frame(maxWidth: .infinity, alignment: .leading)
                Text("0:00").monospacedDigit().frame(width: 54, alignment: .trailing)
            }
            .frame(height: 48)
            Group {
                if features & 1 != 0 { base.task(id: url) { } } else { base }
            }
            .modifier(Opt(on: features & 2 != 0) { $0.accessibilityElement(children: .ignore).accessibilityLabel("x").accessibilityHint("y") })
            .modifier(Opt(on: features & 4 != 0) { $0.contentShape(Rectangle()).opacity(0.9) })
            .modifier(Opt(on: features & 8 != 0) { $0.foregroundStyle(.hdr(.primary)) })
        }
    }
    struct RowA: View { let url: URL; @Environment(\.reelA11y) private var a11y
        var body: some View { let _ = ListProbe.bodies += 1; Text(url.lastPathComponent).frame(height: 48) } }
    struct RowB: View { let url: URL; @Environment(\.hdrInterface) private var hdr
        var body: some View { let _ = ListProbe.bodies += 1; Text(url.lastPathComponent).frame(height: 48) } }
    struct RowC: View { let url: URL
        var body: some View { let _ = ListProbe.bodies += 1; HStack { Text(url.lastPathComponent) }.frame(height: 48) } }
    struct RowD: View { let url: URL
        var body: some View { let _ = ListProbe.bodies += 1; HStack { Image(systemName: "pause.fill"); Text(url.lastPathComponent) }.frame(height: 48) } }
    struct RowE: View { let url: URL
        var body: some View { let _ = ListProbe.bodies += 1; VStack(alignment: .leading) { Text(url.lastPathComponent) }.frame(maxWidth: .infinity, alignment: .leading).frame(height: 48) } }
    struct RowF: View { let url: URL
        var body: some View { let _ = ListProbe.bodies += 1; Text(url.lastPathComponent).font(.system(size: 13)).foregroundStyle(.hdr(.primary)).frame(height: 48) } }
    struct RowG: View { let url: URL
        var body: some View { let _ = ListProbe.bodies += 1; Text(url.lastPathComponent).frame(height: 48).task(id: url) { } } }
    struct RowH: View { let url: URL
        var body: some View { let _ = ListProbe.bodies += 1
            HStack(spacing: 8) {
                Image(systemName: "pause.fill").frame(width: 16)
                RoundedRectangle(cornerRadius: 4).frame(width: 64, height: 36)
                VStack(alignment: .leading, spacing: 2) { Text(url.lastPathComponent); Text("caption") }.frame(maxWidth: .infinity, alignment: .leading)
                Text("0:00").monospacedDigit().frame(width: 54, alignment: .trailing)
            }.frame(height: 48) } }
    struct RowI: View { let url: URL; let on = Bool.random()
        var body: some View { let _ = ListProbe.bodies += 1
            Group { if on { Text(url.lastPathComponent) } else { Text("x") } }.frame(height: 48) } }
    struct RowJ: View { let url: URL
        var body: some View { let _ = ListProbe.bodies += 1
            HStack(spacing: 8) {
                Image(systemName: "pause.fill").frame(width: 16)
                RoundedRectangle(cornerRadius: 4).frame(width: 64, height: 36)
            }.frame(height: 48) } }
    struct RowL: View { let url: URL; 
        var body: some View { let _ = ListProbe.bodies += 1
            HStack(spacing: 8) {
                Image(systemName: "pause.fill").frame(width: 16)
                RoundedRectangle(cornerRadius: 4).frame(width: 64, height: 36)
                VStack(alignment: .leading, spacing: 2) { Text(url.lastPathComponent); Text("caption") }.frame(maxWidth: .infinity, alignment: .leading)
                Text("0:00").monospacedDigit().frame(width: 54, alignment: .trailing)
            }.frame(height: 48).task(id: url) { } } }
    struct RowM: View { let url: URL; let sel = false
        var body: some View { let _ = ListProbe.bodies += 1
            HStack(spacing: 8) {
                Image(systemName: "pause.fill").frame(width: 16)
                RoundedRectangle(cornerRadius: 4).frame(width: 64, height: 36)
                VStack(alignment: .leading, spacing: 2) { Text(url.lastPathComponent); Text("caption") }.frame(maxWidth: .infinity, alignment: .leading)
                Text("0:00").monospacedDigit().frame(width: 54, alignment: .trailing)
            }.frame(height: 48).accessibilityElement(children: .ignore).accessibilityLabel("a").accessibilityHint("b").accessibilityAddTraits(sel ? .isSelected : []) } }
    struct RowN: View { let url: URL; 
        var body: some View { let _ = ListProbe.bodies += 1
            HStack(spacing: 8) {
                Image(systemName: "pause.fill").frame(width: 16)
                RoundedRectangle(cornerRadius: 4).frame(width: 64, height: 36)
                VStack(alignment: .leading, spacing: 2) { Text(url.lastPathComponent); Text("caption") }.frame(maxWidth: .infinity, alignment: .leading)
                Text("0:00").monospacedDigit().frame(width: 54, alignment: .trailing)
            }.frame(height: 48).opacity(0.9).contentShape(Rectangle()) } }
    struct RowO: View { let url: URL
        var body: some View { let _ = ListProbe.bodies += 1
            HStack(spacing: 8) {
                ZStack(alignment: .bottomLeading) {
                    RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.1))
                    if url.pathExtension == "zzz" { Image(systemName: "film") } else { Image(systemName: "music.note") }
                    if let f = Optional(url.pathExtension.count), f > 100 { Rectangle().frame(height: 3) }
                }.frame(width: 64, height: 36)
                Text(url.lastPathComponent)
            }.frame(height: 48) } }
    struct RowP: View { let url: URL
        var body: some View { let _ = ListProbe.bodies += 1
            HStack(spacing: 8) { Text(url.lastPathComponent) }.frame(height: 48).overlay(alignment: .topTrailing) { if url.pathExtension == "zzz" { Image(systemName: "film") } } } }
    struct Opt: ViewModifier {
        let on: Bool
        let apply: (AnyView) -> AnyView
        init(on: Bool, _ f: @escaping (AnyView) -> some View) { self.on = on; self.apply = { AnyView(f($0)) } }
        func body(content: Content) -> some View { if on { apply(AnyView(content)) } else { content } }
    }

    struct Probe: View {
        let urls: [URL]
        let variant: Int
        @State var selection = Set<URL>()
        let tick: Tick
        let model: PlayerModel
        var body: some View {
            let _ = tick.n
            let list = ForEach(urls, id: \.self) { url in
                variant >= 1 ? AnyView(Row(url: url).listRowSeparator(.hidden).listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)).id(url)) : AnyView(Row(url: url))
            }
            switch variant {
            case 0, 1: List { list }
            case 2: List { list.onMove(perform: { _, _ in }) }
            case 3: List { list.onMove(perform: { _, _ in }).dropDestination(for: URL.self) { _, _ in } }
            case 4: List(selection: $selection) { list }
            case 5: List(selection: $selection) { list }.contextMenu(forSelectionType: URL.self) { _ in Button("x") {} } primaryAction: { _ in }
            case 7: List { ForEach(urls, id: \.self) { url in PlaylistRow(url: url, isCurrent: false, isPlaying: false, isSelected: false) } }
            case 8: List { ForEach(urls, id: \.self) { url in PlaylistRow(url: url, isCurrent: false, isPlaying: false, isSelected: false).listRowSeparator(.hidden).id(url) } }.listStyle(.plain).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, PlaylistRow.height)
            case 9: PlaylistPanel(model: model)
            case 30: List { ForEach(urls, id: \.self) { RowA(url: $0) } }
            case 31: List { ForEach(urls, id: \.self) { RowB(url: $0) } }
            case 32: List { ForEach(urls, id: \.self) { RowC(url: $0) } }
            case 33: List { ForEach(urls, id: \.self) { RowD(url: $0) } }
            case 34: List { ForEach(urls, id: \.self) { RowE(url: $0) } }
            case 35: List { ForEach(urls, id: \.self) { RowF(url: $0) } }
            case 36: List { ForEach(urls, id: \.self) { RowG(url: $0) } }
            case 37: List { ForEach(urls, id: \.self) { RowH(url: $0) } }
            case 38: List { ForEach(urls, id: \.self) { RowI(url: $0) } }
            case 39: List { ForEach(urls, id: \.self) { RowJ(url: $0) } }
            case 40: List { ForEach(urls, id: \.self) { RowL(url: $0) } }
            case 41: List { ForEach(urls, id: \.self) { RowM(url: $0) } }
            case 42: List { ForEach(urls, id: \.self) { RowN(url: $0) } }
            case 43: List { ForEach(urls, id: \.self) { RowO(url: $0) } }
            case 44: List { ForEach(urls, id: \.self) { RowP(url: $0) } }
            case 10...25: List { ForEach(urls, id: \.self) { url in FeatureRow(url: url, features: variant - 10) } }
            default: List { list }.listStyle(.plain).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 48)
            }
        }
    }

    @MainActor @Observable final class Source { var urls: [URL] = []; var rows: [IDRow] = [] }
    struct IDRow: Identifiable, Hashable { let id: Int; let url: URL }
    @MainActor @Observable final class Selected { var set = Set<URL>() }
    struct DiffProbe: View {
        let source: Source
        let kind: Int
        var selected = Selected()
        var body: some View {
            switch kind {
            case 0: List { ForEach(source.urls, id: \.self) { url in Text(url.lastPathComponent).frame(height: 48) } }
            case 1: List { ForEach(source.rows) { row in Text(row.url.lastPathComponent).frame(height: 48) } }
            case 2: List { ForEach(source.rows.indices, id: \.self) { i in Text(source.rows[i].url.lastPathComponent).frame(height: 48) } }
            case 3: List(selection: Bindable(selected).set) { ForEach(source.rows.indices, id: \.self) { i in Text(source.rows[i].url.lastPathComponent).frame(height: 48).tag(source.rows[i].url) } }
            default: List(selection: Bindable(selected).set) { ForEach(source.urls, id: \.self) { url in Text(url.lastPathComponent).frame(height: 48) } }
            }
        }
    }

    /// How long one change of the whole data takes the main thread, for each way of giving the List its identity.
    static func diffCost() async {
        let urls = (0..<20_000).map { URL(fileURLWithPath: "/tmp/probe/Album \($0 / 100)/Track \($0).mp4") }
        var keep: [NSWindow] = []
        for (kind, name) in [(0, "ForEach over URLs, id \\.self"), (1, "ForEach over Identifiable rows with an Int id"), (2, "ForEach over indices"), (3, "indices + tag(url), selection Set<URL>"), (4, "URL ids, selection Set<URL>")] {
            let source = Source()
            source.urls = urls
            source.rows = urls.enumerated().map { IDRow(id: $0.offset, url: $0.element) }
            let selected = Selected()
            let host = NSHostingView(rootView: DiffProbe(source: source, kind: kind, selected: selected))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 330, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .seconds(2))
            var results: [String] = []
            if ProcessInfo.processInfo.environment["REEL_PROBE_SCROLL"] == "1", let sc = ScaleBenchList.scroll(in: host) {
                let h = (sc.documentView?.frame.height ?? 0) - sc.contentView.bounds.height
                for i in 0...300 { sc.contentView.scroll(to: NSPoint(x: 0, y: h * CGFloat(i) / 300)); sc.reflectScrolledClipView(sc.contentView); try? await Task.sleep(for: .milliseconds(8)) }
                sc.contentView.scroll(to: .zero); sc.reflectScrolledClipView(sc.contentView)
                try? await Task.sleep(for: .seconds(1))
                results.append("after a full scroll")
            }
            for round in 0..<3 {
                let meter = MainLoopGapMeter()
                meter.start()
                if round == 0 { source.urls = Array(urls.dropFirst(10)); source.rows = source.rows.dropFirst(10).map { $0 } }
                else if round == 1 { source.urls = urls.reversed(); source.rows = source.rows.reversed() }
                else { source.urls = Array(urls.prefix(400)); source.rows = Array(source.rows.prefix(400)) }
                try? await Task.sleep(for: .milliseconds(1200))
                let r = meter.stop()
                results.append(String(format: "%.0f ms", r.longest * 1000))
            }
            if kind >= 3 {
                let meter = MainLoopGapMeter(); meter.start()
                selected.set = Set(source.rows.map(\.url))
                try? await Task.sleep(for: .milliseconds(1500))
                let r1 = meter.stop()
                let meter2 = MainLoopGapMeter(); meter2.start()
                selected.set = []
                try? await Task.sleep(for: .milliseconds(1500))
                let r2 = meter2.stop()
                results.append(String(format: "select all %.0f ms, deselect %.0f ms", r1.longest * 1000, r2.longest * 1000))
            }
            print("diff probe: \(name): longest main-thread stretch for drop 10 rows / reverse / cut to 400 rows: \(results.joined(separator: " / "))")
            window.orderOut(nil); window.contentView = NSView(); keep.append(window)
        }
    }

    static func run() async {
        if ProcessInfo.processInfo.environment["REEL_PROBE"] == "diff" { await diffCost(); return }
        let urls = (0..<20_000).map { URL(fileURLWithPath: "/tmp/probe/Track \($0).mp4") }
        let names = ["plain List+ForEach", "+ rowInsets/separator/id", "+ onMove", "+ onMove + dropDestination", "+ selection binding", "+ contextMenu(forSelectionType)", "+ plain style/background/min height", "real PlaylistRow in a plain List", "real row + listStyle etc", "the whole PlaylistPanel"] + (0..<16).map { "feature row bits \($0)" } + Array(repeating: "-", count: 4) + ["RowA env a11y", "RowB env hdr", "RowC HStack", "RowD HStack+Image", "RowE VStack+maxWidth", "RowF font+hdr style", "RowG task", "RowH like FeatureRow bits 0", "RowI Group if", "RowJ Image+RoundedRectangle", "RowL task", "RowM accessibility", "RowN opacity+contentShape", "RowO ZStack with ifs", "RowP overlay if"]
        var keep: [NSWindow] = []
        for variant in 7...9 {
            let tick = Tick()
            let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
            model.playlist = Playlist.explicit(urls)
            bodies = 0; ListDiagnostics.rowBodies = 0
            let t0 = CFAbsoluteTimeGetCurrent()
            let host = NSHostingView(rootView: Probe(urls: urls, variant: variant, tick: tick, model: model))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 330, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            window.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .seconds(1.5))
            print(String(format: "  (%.0f ms to first draw and 1.5 s wait)", (CFAbsoluteTimeGetCurrent() - t0) * 1000))
            let first = bodies + ListDiagnostics.rowBodies
            bodies = 0; ListDiagnostics.rowBodies = 0
            tick.n += 1
            try? await Task.sleep(for: .seconds(1))
            let second = bodies + ListDiagnostics.rowBodies
            print("list probe: \(names[variant]): row bodies after the first draw \(first), after one unrelated change \(second)")
            window.orderOut(nil); window.contentView = NSView(); keep.append(window)
        }
    }
}
