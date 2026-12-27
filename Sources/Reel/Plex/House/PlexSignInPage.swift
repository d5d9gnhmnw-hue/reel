import SwiftUI

// The window while there is no server to show: one centered column, 460 wide, with one button (design 5). The one question with two is the one about
// encryption.

struct PlexEntryView: View {
    let house: PlexHouse

    var body: some View {
        switch house.entry {
        case .opening: PlexLookingPage(waits: true)
        case .signIn(let problem): PlexSignInPage(problem: problem, isExpired: house.signIn == .expired) { house.startSignIn() }
        case .waiting(let page): PlexWaitingPage(code: page.flatMap(PlexHouse.code(of:)), canOpen: page != nil,
                                                 openAgain: { house.openBrowserAgain() }, cancel: { house.cancelSignIn() })
        case .looking: PlexLookingPage()
        case .choosing: PlexServerChooser(servers: house.servers, reaches: house.reaches) { house.use($0, justSignedIn: true) }
        case .noServer:
            PlexColumn(symbol: "server.rack", heading: "No server yet") {
                PlexText("You need a \(PlexFeature.service) Media Server, yours or a friend's.")
                PlexMainButton("Try Again") { house.connect() }
            }
            .overlay(alignment: .bottom) { PlexDetailLine().padding(.bottom, 24) }
        case .unencrypted(let server):
            PlexColumn(symbol: "lock.open", heading: "Without encryption?") {
                PlexText(PlexSignInPage.unencrypted(server.name))
                HStack(spacing: 12) {
                    PlexButton("Cancel", width: 180) { house.declineUnencrypted() }
                    PlexButton("Connect Without Encryption", width: 220) { house.allowUnencrypted(server) }
                }
                .padding(.top, 8)
            }
        case .failed(let error):
            PlexStatePage(error: error, words: house.pageWords(error), button: house.pageButton(error)) { house.actOnPage(error) }
        }
    }
}

struct PlexSignInPage: View {
    /// What went wrong the last time.
    var problem: PlexError?
    /// Somebody was signed in, and the account does not accept it any more.
    var isExpired = false
    let signIn: () -> Void

    static let needs = "You need a \(PlexFeature.service) Media Server, yours or a friend's."
    static let how = "Sign in with your \(PlexFeature.service) account. Your browser opens plex.tv. Reel never sees your password."
    static let tells = "Reel tells your server what you watch and where you stopped, so your other devices can go on from there."
    static let asks = "macOS asks whether Reel may use the local network. Please allow it, or your server at home looks as if it were far away."
    static let independent = "Reel is independent and not made or supported by \(PlexFeature.service)."

    static func unencrypted(_ server: String) -> String {
        "\(PlexError.plain(server) ?? "The server") cannot be reached with encryption from here. Reel can connect without it on your home network. "
            + "Anyone on this network could then read your access to the server."
    }

    /// One sentence for each way a sign-in fails. (`.signInExpired` comes from two sides: the browser page ran out, or a sign-in of old does not hold any more.)
    static func sentence(_ problem: PlexError, isExpired: Bool = false) -> String {
        switch problem {
        case .signInExpired: isExpired ? problem.sentence : "Signing in was not finished in time."
        case .busy: "The sign-in service is busy right now. Try again in a moment."
        case .certificateRefused, .certificateIncomplete: "macOS does not trust the certificate of the sign-in service."
        case .refused: "The sign-in service did not accept the request."
        default: problem.sentence
        }
    }

    var body: some View {
        PlexColumn(symbol: "server.rack", heading: "Watch from your server") {
            PlexText(Self.needs)
            PlexText(Self.how)
            PlexText(Self.tells)
            PlexText(Self.asks, quiet: true)
            // Always as high as two lines, so that nothing moves when something went wrong.
            Text(problem.map { Self.sentence($0, isExpired: isExpired) } ?? " ")
                .font(.callout)
                .foregroundStyle(.hdr(.orange))
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.center)
            PlexMainButton("Sign In with Browser", action: signIn)
            Text(Self.independent).font(.caption).foregroundStyle(.hdrSecondary).padding(.top, 8)
        }
        .overlay(alignment: .bottom) { if problem != nil { PlexDetailLine().padding(.bottom, 24) } }
    }
}

struct PlexWaitingPage: View {
    let code: String?
    let canOpen: Bool
    let openAgain: () -> Void
    let cancel: () -> Void
    @State private var spins = false

    var body: some View {
        PlexColumn(symbol: "safari", heading: "Sign in in your browser") {
            PlexText("Waiting for you to sign in in the browser…")
            ProgressView().controlSize(.small).opacity(spins ? 1 : 0)
                .task { try? await Task.sleep(for: .seconds(1)); spins = true }
            Text(code.map { "Sign-in code \($0)" } ?? " ")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.hdrTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            HStack(spacing: 12) {
                PlexButton("Open Browser Again", width: 180, action: openAgain).disabled(!canOpen)
                PlexButton("Cancel", width: 180, action: cancel)
            }
        }
    }
}

struct PlexLookingPage: View {
    /// The window has just opened: usually the server is there before anything has to be said.
    var waits = false
    @State private var spins = false

    var body: some View {
        PlexColumn(symbol: "server.rack", heading: "Looking for your server…") {
            ProgressView().controlSize(.regular).opacity(spins ? 1 : 0)
                .task { try? await Task.sleep(for: .seconds(1)); spins = true }
        }
        .opacity(waits && !spins ? 0 : 1)
    }
}

struct PlexServerChooser: View {
    let servers: [PlexServerInfo]
    let reaches: [PlexServerKey: String]
    let choose: (PlexServerInfo) -> Void

    var body: some View {
        PlexColumn(symbol: "server.rack", heading: "Choose a server") {
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(servers) { server in
                        Button { choose(server) } label: { row(server) }
                            .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: min(CGFloat(servers.count) * 56, 336))
        }
    }

    private func row(_ server: PlexServerInfo) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "server.rack").hdrSymbol().foregroundStyle(.hdrSecondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name).foregroundStyle(.hdrPrimary).lineLimit(1)
                Text("\(server.isOwned ? "Yours" : "Shared with you") · \(reaches[server.id] ?? "Looking…")")
                    .font(.caption).foregroundStyle(.hdrSecondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward").hdrSymbol().foregroundStyle(.hdrTertiary)
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(.hdrWhite(0.07), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }
}

// MARK: - The column

struct PlexColumn<Content: View>: View {
    let symbol: String
    let heading: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).hdrSymbol().font(.system(size: 40, weight: .light)).foregroundStyle(.hdrWhite(0.9)).frame(height: 52)
            Text(heading).font(.system(size: 28, weight: .semibold, design: .rounded)).foregroundStyle(.hdrWhite)
            content
        }
        .multilineTextAlignment(.center)
        .frame(width: 460)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PlexText: View {
    let words: String
    var quiet = false

    init(_ words: String, quiet: Bool = false) {
        self.words = words
        self.quiet = quiet
    }

    var body: some View {
        Text(words)
            .font(quiet ? .callout : .body)
            .foregroundStyle(.hdrSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The one button of a page: 220 wide whatever it says, the key Return.
struct PlexMainButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) { Text(title).frame(width: 200) }
            .buttonStyle(.hdrGlassProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
    }
}

struct PlexButton: View {
    let title: String
    let width: CGFloat
    let action: () -> Void

    init(_ title: String, width: CGFloat, action: @escaping () -> Void) {
        self.title = title
        self.width = width
        self.action = action
    }

    var body: some View {
        Button(action: action) { Text(title).frame(width: width - 24) }
            .buttonStyle(.hdrGlass)
            .controlSize(.large)
    }
}
