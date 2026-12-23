import Foundation

/// The `reel://` address scheme. A link can come from any web page or app, so it is parsed strictly, opens only what `OpenRequest` allows from a
/// link, and never does anything but open and start a video.
///
///   reel://open?file=/Users/me/Movies/a.mkv&t=90      a file in a place you chose, from 1:30
///   reel://play?url=https://example.com/a.m3u8        a web or rtsp address (no login in it)
///
/// `open` resumes where the video stopped unless `t` is given; `play` starts at `t`, or at the beginning without it.
struct LinkRequest: Equatable {
    var target: OpenRequest.Target
    /// Seconds to start at, or nil.
    var start: Double?
}

enum ReelLink {
    static let scheme = "reel"
    static let hosts: Set<String> = ["open", "play"]
    static let queryNames: Set<String> = ["file", "url", "t"]
    /// The longest link looked at; a path of 4096 bytes is up to three times that when percent-encoded.
    static let maximumLength = 13_000

    static func isReelLink(_ url: URL) -> Bool { url.scheme?.lowercased() == scheme }

    static func parse(_ url: URL, home: String = NSHomeDirectory(), extraTrustedFolders: [URL] = []) -> Result<LinkRequest, OpenRequest.Refusal> {
        func refuse(_ reason: String) -> Result<LinkRequest, OpenRequest.Refusal> { .failure(.init(reason: reason)) }
        guard isReelLink(url) else { return refuse("That is not a Reel link.") }
        guard url.absoluteString.utf8.count <= maximumLength else { return refuse("That link is too long.") }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return refuse("That link is not valid.") }
        guard parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil else { return refuse("That link has parts Reel does not accept.") }
        guard let host = parts.host?.lowercased(), hosts.contains(host) else { return refuse("Reel links can open or play. That link asks for something else.") }
        guard parts.path.isEmpty || parts.path == "/" else { return refuse("That link has parts Reel does not accept.") }
        let items = parts.queryItems ?? []
        var seen = Set<String>()
        var values: [String: String] = [:]
        for item in items {
            guard queryNames.contains(item.name) else { return refuse("That link has options Reel does not know.") }
            guard seen.insert(item.name).inserted else { return refuse("That link repeats an option.") }
            guard let value = item.value, !value.isEmpty else { return refuse("That link has an empty option.") }
            values[item.name] = value
        }
        let subject: String
        switch (values["file"], values["url"]) {
        case (let file?, nil):
            guard file.hasPrefix("/") else { return refuse("The file in a link must be a full path.") }
            subject = file
        case (nil, let address?):
            guard let separator = address.range(of: "://") else { return refuse("The address in a link must start with http://, https:// or rtsp://.") }
            guard OpenRequest.linkSchemes.contains(address[..<separator.lowerBound].lowercased()) else {
                return refuse("Links can open web (http, https) and rtsp addresses only. Use File ▸ Open URL for other kinds.")
            }
            subject = address
        case (nil, nil): return refuse("That link names no file or address.")
        case (.some, .some): return refuse("A link names either a file or an address, not both.")
        }
        var start: Double?
        if let t = values["t"] {
            guard case .absolute(let seconds)? = TimeExpression.parse(t) else { return refuse("The time in a link must be like 90 or 1:30.") }
            start = seconds
        } else if host == "play" {
            start = 0
        }
        switch OpenRequest.resolve(subject, policy: .link, home: home, extraTrustedFolders: extraTrustedFolders) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let target): return .success(LinkRequest(target: target, start: start))
        }
    }
}

extension ExternalControl {
    /// Handles a `reel://` link. Nothing is opened unless the whole link passes.
    func openLink(_ url: URL) -> ControlOutcome {
        let home = home, extra = extraTrustedFolders()
        let file = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "file" }?.value
        return decide("link", via: .link, file: file, { ReelLink.parse(url, home: home, extraTrustedFolders: extra).map(Checked.init) }, start)
    }

    /// A request that passed, and whether it names a playlist (which has no start time).
    struct Checked {
        var request: LinkRequest
        var isList: Bool

        init(_ request: LinkRequest) {
            self.request = request
            isList = PlaylistFile.isPlaylistFile(request.target.url)
        }
    }

    func start(_ checked: Checked) -> ControlOutcome {
        let url = checked.request.target.url
        if !url.isFileURL, StreamResolver.needsResolving(url) {
            openStationList(url, checked.isList ? nil : checked.request.start)
        } else if let seconds = checked.request.start, !checked.isList {
            openAtTime(checked.request.target.url, seconds)
        } else {
            openTargets([checked.request.target.url])
        }
        return .done("Opening in Reel.")
    }
}
