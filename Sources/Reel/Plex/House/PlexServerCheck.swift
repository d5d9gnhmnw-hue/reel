import AppKit
import SwiftUI

/// Help, Check This Server: for somebody whose server does not do what it should. Runs only when the person asks (PlexSelfCheck), and copies nothing before they have read it.
struct PlexCheckMenuItem: View {
    var body: some View {
        let house = PlexHouse.shared
        // (Shown only where somebody has signed in: for everybody else it would be a riddle.)
        if house.wasSignedIn {
            let why = PlexServerCheck.reason(house)
            Button("Check This Server…") { PlexServerCheck.show(house) }.disabled(why != nil).help(why ?? "")
        }
    }
}

@MainActor
@Observable
final class PlexServerCheck {
    enum State: Equatable { case checking, done(String), nothing(String) }

    private(set) var state = State.checking
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored weak var window: NSWindow?

    static let explains = "Reel opens one film the way it would play it, reads only, and writes down what it found. No name, no title, no address and no access data are in the text."

    static func reason(_ house: PlexHouse) -> String? {
        guard house.front != nil || !house.windows.isEmpty else { return MenuReasons.noPlexWindow }
        guard house.showsServer, let desk = house.desk, house.client(of: desk.server.id) is PlexServerClient else { return MenuReasons.notConnected }
        return nil
    }

    /// The sheet over the window of the server.
    static func show(_ house: PlexHouse) {
        guard reason(house) == nil, let window = house.front ?? house.windows.last, window.attachedSheet == nil, let desk = house.desk,
              let client = house.client(of: desk.server.id) as? PlexServerClient else { return }
        let check = PlexServerCheck()
        let page = NSHostingController(rootView: PlexServerCheckView(check: check).preferredColorScheme(.dark).reelA11yEnvironment().reelHDREnvironment())
        let sheet = NSPanel(contentViewController: page)
        sheet.title = "Server check"
        sheet.setContentSize(PlexServerCheckView.size)
        sheet.appearance = NSAppearance(named: .darkAqua)
        check.window = sheet
        window.beginSheet(sheet) { _ in check.work?.cancel() }
        check.work = Task {
            await check.run(client: client, server: desk.server, libraries: house.libraries) { await title(house, window, desk) }
        }
    }

    /// The title that is selected or shown; of a show its first episode; else the first film of the library in front, else the newest of any.
    static func title(_ house: PlexHouse, _ window: PlexWindow, _ desk: PlexDesk) async -> PlexItemID? {
        func film(of id: PlexItemID, _ kind: PlexKind) async -> PlexItemID? {
            guard kind == .show || kind == .season else { return id }
            return (try? await desk.queries.episodes(of: id))?.first?.id
        }
        switch window.navigation.place {
        case .film(let id): return id
        case .show(let id): if let found = await film(of: id, .show) { return found }
        default: break
        }
        let catalog = PlexCommands.catalog(window)
        if let title = PlexCommands.selected(window).first ?? catalog?.title(at: 0), let found = await film(of: title.id, title.kind) { return found }
        for library in house.libraries {
            if let title = (try? await desk.queries.newest(in: library, limit: 1))?.first, let found = await film(of: title.id, title.kind) { return found }
        }
        return nil
    }

    /// (`PlexSelfCheck` takes out by itself what the server says of the title. The names around it are only known here.)
    func run(client: PlexServerClient, server: PlexServerInfo, libraries: [PlexLibrary], title: @MainActor () async -> PlexItemID?) async {
        guard let item = await title() else {
            if !Task.isCancelled { state = .nothing("There is no film or episode to check with. Open a library that has one, then try again.") }
            return
        }
        let names = [server.name] + server.connections.flatMap { [$0.address, $0.uri.host() ?? ""] } + libraries.map(\.title)
        let text = await PlexSelfCheck.run(client, item: item, secretNames: names)
        if !Task.isCancelled { state = .done(text) }
    }

    func copy() {
        guard case .done(let text) = state else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    #if DEBUG
    /// A capture's own text.
    func show(_ text: String) { state = .done(text) }
    #endif

    func close() {
        guard let window else { return }
        if let parent = window.sheetParent { parent.endSheet(window) } else { window.close() }
    }
}

/// Always the same size, while it works and with the text.
struct PlexServerCheckView: View {
    static let size = NSSize(width: 620, height: 480)

    let check: PlexServerCheck
    @State private var isCopied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Check This Server").font(.headline).foregroundStyle(.hdrPrimary)
            Text(PlexServerCheck.explains).foregroundStyle(.hdrSecondary).fixedSize(horizontal: false, vertical: true)
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(.hdrWhite(0.06))
                switch check.state {
                case .checking:
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.regular)
                        Text("Checking… This can take a minute.").foregroundStyle(.hdrSecondary)
                    }
                case .nothing(let words):
                    Text(words).foregroundStyle(.hdrPrimary).multilineTextAlignment(.center).padding(24)
                case .done(let text):
                    ScrollView {
                        Text(text)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.hdrPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 8) {
                Text(isCopied ? "Copied. Paste it wherever you want to send it." : " ").font(.callout).foregroundStyle(.hdrSecondary)
                Spacer(minLength: 0)
                Button { check.copy(); isCopied = true } label: { Text("Copy").frame(width: 80) }.hdrControl().disabled(!isDone)
                Button { check.close() } label: { Text("Done").frame(width: 80) }.hdrControl().keyboardShortcut(.cancelAction)
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: Self.size.width, height: Self.size.height)
    }

    private var isDone: Bool { if case .done = check.state { true } else { false } }
}
