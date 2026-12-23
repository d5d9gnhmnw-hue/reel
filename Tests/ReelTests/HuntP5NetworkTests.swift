import AppKit
import Network
import dnssd
import XCTest
@testable import Reel

/// Lane P5: a refused local network is named, and the rules for links hold for what a linked station playlist names. Everything stays on 127.0.0.1.
@MainActor
final class HuntP5NetworkTests: XCTestCase {
    func testARefusedLocalNetworkIsToldFromASearchThatFindsNothing() {
        XCTAssertEqual(CastDiscovery.isRefused(.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)))), true)
        XCTAssertEqual(CastDiscovery.isRefused(.ready), false)
        XCTAssertNil(CastDiscovery.isRefused(.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)))))
        XCTAssertNil(CastDiscovery.isRefused(.setup))
    }

    func testTheCastTabNamesThePermission() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        let cast = model.streamState.cast
        XCTAssertEqual(cast.previewNote(model: model), "")
        cast.isNetworkRefused = true
        XCTAssertTrue(cast.previewNote(model: model).contains("System Settings ▸ Privacy & Security ▸ Local Network"))
        XCTAssertLessThanOrEqual(height(cast.previewNote(model: model), size: NSFont.preferredFont(forTextStyle: .callout).pointSize, width: 420), 36, "the line has a fixed height")
        cast.apply([CastDevice(id: "1", name: "Living Room", model: "TV", endpoint: .hostPort(host: "127.0.0.1", port: 8009))])
        XCTAssertEqual(cast.previewNote(model: model), "", "a device was found, so the network is open")
    }

    func testBrowseNetworkNamesThePermissionWhenNothingIsFound() async throws {
        let model = NetworkBrowserModel()
        model.usesBonjour = false
        model.discover = { _ in [] }
        model.search()
        let end = Date().addingTimeInterval(5)
        while model.message == nil, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        let message = try XCTUnwrap(model.message)
        XCTAssertTrue(message.contains("System Settings ▸ Privacy & Security ▸ Local Network"), message)
        // The footer shows two lines beside its two buttons.
        let line = height("Ag", size: NSFont.preferredFont(forTextStyle: .footnote).pointSize, width: 398)
        XCTAssertLessThanOrEqual(height(message, size: NSFont.preferredFont(forTextStyle: .footnote).pointSize, width: 398), line * 2 + 1, "cut off")
    }

    private func height(_ text: String, size: CGFloat, width: CGFloat) -> CGFloat {
        let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size)])
        return string.boundingRect(with: NSSize(width: width, height: 1000), options: [.usesLineFragmentOrigin, .usesFontLeading]).height
    }

    // MARK: A station playlist from a link

    private func station(_ server: StubServer, naming address: String) -> URL {
        server.serve("/station.pls", data: Data("[playlist]\nFile1=\(address)\nNumberOfEntries=1\n".utf8), .init(contentType: "audio/x-scpls"))
        return server.base("/station.pls")
    }

    private func link(to address: URL) throws -> URL {
        var parts = URLComponents(string: "reel://play")!
        parts.queryItems = [URLQueryItem(name: "url", value: address.absoluteString)]
        return try XCTUnwrap(parts.url)
    }

    /// Opens a link as the system hands it over, and returns the window it went to once that has settled.
    private func follow(_ link: URL) async throws -> PlayerModel {
        let control = ExternalControl()
        XCTAssertTrue(control.openLink(link).succeeded)
        let model = try XCTUnwrap(WindowManager.shared.current)
        let end = Date().addingTimeInterval(8)
        while model.url == nil, !isFailed(model), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        return model
    }

    private func isFailed(_ model: PlayerModel) -> Bool { if case .failed = model.status { true } else { false } }
    private func failure(_ model: PlayerModel) -> String { if case .failed(let why) = model.status { why } else { "\(model.status)" } }

    func testAStationPlaylistFromALinkCannotLeadPastTheRulesForLinks() async throws {
        let server = try StubServer()
        defer { server.stop() }
        for (address, words) in [("udp://127.0.0.1:9", "http, https"), ("http://someone:secret@127.0.0.1:9/a.mp3", "login")] {
            let model = try await follow(link(to: station(server, naming: address)))
            XCTAssertTrue(failure(model).contains(words), "\(address): \(failure(model))")
            XCTAssertNotEqual(model.url?.scheme, "udp")
            XCTAssertNotEqual(model.url?.lastPathComponent, "a.mp3")
            model.windowController?.window?.close()
        }
    }

    /// The list cannot be read at first, and the second time it names an address a link may not open. Try Again on the "Can't Play" card and Play ask for the
    /// station again (lane P4): that try is held to the rules for links as well. Where Play asks for nothing, the link is followed once more.
    func testASecondTryOfALinkedStationKeepsTheRulesForLinks() async throws {
        let server = try StubServer()
        defer { server.stop() }
        for (path, address, words) in [("/udp.pls", "udp://127.0.0.1:9", "http, https"), ("/login.pls", "http://someone:secret@127.0.0.1:9/a.mp3", "login")] {
            let asked = StubServer.Counter()
            server.route(path) { [server] _, conn in
                if asked.next() == 1 { server.respond(conn, status: "503 Service Unavailable", type: "text/plain", text: ""); return }
                server.respond(conn, type: "audio/x-scpls", text: "[playlist]\nFile1=\(address)\nNumberOfEntries=1\n")
            }
            let request = try link(to: server.base(path))
            var model = try await follow(request)
            XCTAssertEqual(failure(model), "The server answered 503")
            let before = model.networkPlayback.openRequest
            model.togglePlayPause()
            let playAsks = model.networkPlayback.openRequest > before
            if !playAsks { model = try await follow(request) }
            var end = Date().addingTimeInterval(8)
            while failure(model).contains("503") || model.url == nil && !isFailed(model), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(asked.value, 2, "\(address): the station was not asked again")
            XCTAssertTrue(failure(model).contains(words), "\(address): \(failure(model))")
            XCTAssertNil(model.url, "\(address) was opened")
            if playAsks {   // the card of the refusal is about the station too, and gives the same answer again
                model.togglePlayPause()
                end = Date().addingTimeInterval(8)
                while asked.value < 3 || model.hud?.text?.contains("Reading") == true, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
                XCTAssertEqual(asked.value, 3, "\(address): the card of the refusal cannot be tried again")
                XCTAssertTrue(failure(model).contains(words), "\(address): \(failure(model))")
                XCTAssertNil(model.url, "\(address) was opened")
            }
            model.windowController?.window?.close()
        }
    }

    func testAStationPlaylistFromALinkStillPlays() async throws {
        let server = try StubServer()
        defer { server.stop() }
        server.serve("/song.mp4", data: try Data(contentsOf: X5.fixture("pattern-h264-aac.mp4")), .init(contentType: "video/mp4"))
        let model = try await follow(link(to: station(server, naming: server.base("/song.mp4").absoluteString)))
        XCTAssertEqual(model.url?.lastPathComponent, "song.mp4", failure(model))
        model.windowController?.window?.close()
    }

    /// The menu and scripts keep what they could do: only links are held to the stricter rules.
    func testTheSamePlaylistTypedIntoOpenURLIsNotRefused() async throws {
        let server = try StubServer()
        defer { server.stop() }
        server.serve("/song.mp4", data: try Data(contentsOf: X5.fixture("pattern-h264-aac.mp4")), .init(contentType: "video/mp4"))
        let song = server.base("/song.mp4").absoluteString.replacingOccurrences(of: "http://", with: "http://someone:secret@")
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        defer { model.close() }
        model.openNetworkStream(station(server, naming: song))
        let end = Date().addingTimeInterval(8)
        while model.url == nil, !isFailed(model), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.url?.lastPathComponent, "song.mp4", failure(model))
    }
}
