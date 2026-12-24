import Darwin
import Foundation
import XCTest
@testable import Reel

/// Security pass, lane SEC3, the checker's part: names the first round did not cover, viewers who share an address, and devices that
/// send this Mac elsewhere. Every test of a fault failed before its fix; testADeviceMayMoveItsDescriptionWithinItself keeps what already worked.
final class HuntSEC3CheckTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-sec3c-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

    // MARK: Names

    private func isHidden(_ name: String) throws -> Bool {
        let file = scratch.appendingPathComponent(name)
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data()), "could not be created")
        defer { try? FileManager.default.removeItem(at: file) }
        return try URL(fileURLWithPath: file.path).resourceValues(forKeys: [.isHiddenKey]).isHidden == true
    }

    /// However the front of a title is written, no recording, conversion or picture made from it is hidden.
    func testNoTitleMakesAHiddenFile() throws {
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        for front in [".", "..", " .", ". .", ".\u{0301}", ".\u{FE0F}", ".\u{20E3}", ".\u{034F}.", "\u{0301}.\u{0301} .", "\u{3000}.\u{2003}."] {
            let title = front + "Evening News"
            for name in [ConvertNaming.sanitized(title) + ".mkv", ConvertNaming.recordingBase(title, date: date) + ".mkv",
                         FrameExporter.fileName(title: title, seconds: 5, ext: "png"), PlayerModel.liveFrameName(title: title, date: date)] {
                XCTAssertFalse(try isHidden(name), "hidden: \(name.debugDescription)")
                XCTAssertTrue(name.contains("Evening News"), name)
            }
        }
        // What stands inside a name stays, dots and accents too.
        for name in ["É.t.é", "e\u{0301}tude", "Vol. 1", "日本.語", "한국어 뉴스", "Ti\u{1EC7}ng Vi\u{1EC7}t"] { XCTAssertEqual(ConvertNaming.sanitized(name), name) }
    }

    /// The file system counts a letter with its accents, or a Korean syllable, as the parts it is made of.
    func testLongKoreanAndVietnameseTitlesStillMakeAFile() throws {
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        for letter in ["\u{AC01}", "\u{1EC7}", "\u{E9}", "\u{390}"] {
            let title = String(repeating: letter, count: 300)
            let base = ConvertNaming.recordingBase(title, date: date)
            XCTAssertNotNil(base.range(of: #" \d{4}-\d\d-\d\d at \d\d\.\d\d\.\d\d$"#, options: .regularExpression), "the date was cut off")
            XCTAssertTrue(base.hasPrefix(String(repeating: letter, count: 40)))
            let part = ConvertNaming.uniqueURL(in: scratch, base: base + " part 02", ext: "mkv")
            XCTAssertTrue(part.lastPathComponent.contains(" part 02"))
            XCTAssertTrue(FileManager.default.createFile(atPath: part.path, contents: Data([1])), "a recording of this title could not be created")
            // The hidden name a conversion writes under is longer.
            let film = ConvertNaming.uniqueURL(in: scratch, base: title, ext: "mkv")
            let hidden = scratch.appendingPathComponent(".\(film.lastPathComponent).reel-partial-01234567")
            XCTAssertTrue(FileManager.default.createFile(atPath: hidden.path, contents: Data([1])), "a conversion of this title could not start")
        }
    }

    /// A title is worked on once, not once more for every dot in front of it: a tag can be megabytes long, and the name is made on the main thread.
    func testAHugeTitleTakesNoTime() {
        for title in [String(repeating: ".", count: 1_500_000) + "x", "." + String(repeating: "\u{3000}", count: 700_000) + "x", "e" + String(repeating: "\u{0301}", count: 500_000)] {
            let started = Date()
            _ = ConvertNaming.recordingBase(title)
            XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        }
    }

    /// A finished conversion is saved beside a link that leads nowhere, never lost because of it, and nothing is written where the link points.
    func testAConversionToANameThatIsALinkToNowhereIsStillSaved() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/pattern-h264-aac.mp4")
        let elsewhere = scratch.appendingPathComponent("elsewhere", isDirectory: true), folder = scratch.appendingPathComponent("folder", isDirectory: true)
        for made in [elsewhere, folder] { try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true) }
        let asked: [(String, Replaceable?)] = [("Asked.mkv", nil), ("Free.mkv", .nothing)]
        for (name, replaceable) in asked {
            let link = folder.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: elsewhere.appendingPathComponent(name).path)
            var request = ConvertRequest(source: source, destination: link, preset: .keepQuality)
            request.container = .matroska
            request.replaceable = replaceable
            let info = try MediaProbe.probe(source)
            let plan = ConvertPlanner.plan(info: info, request: request, sourceBytes: nil)
            XCTAssertFalse(plan.reencodesVideo)
            let result = try MediaConverter(request: request, info: info, plan: plan).run()
            XCTAssertEqual(result.url.lastPathComponent, name.replacingOccurrences(of: ".mkv", with: " 2.mkv"))
            XCTAssertGreaterThan(result.bytes, 1000)
            XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), "the link itself is left alone")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("partial") }, [])
    }

    // MARK: The stream server's places

    /// The share per address is for those who do not know the stream's address. Viewers who do (several players behind one router, two browsers on one
    /// computer) are not held to it, and silent connections still are.
    func testViewersWhoKnowTheAddressAreNotHeldToTheShare() async throws {
        let store = StreamStore()
        store.setInitialization(Data(repeating: 1, count: 100))
        store.append(segment: Data(repeating: 7, count: 3_000_000), duration: 2)
        let server = StreamServer(store: store)
        try await server.start(host: "127.0.0.1")
        defer { server.stop() }
        server.setPerAddressLimit(StreamServer.maximumPerAddress)
        var fds: [Int32] = []
        defer { fds.forEach { close($0) } }
        // As many as the share, each busy with a large piece.
        for _ in 0..<StreamServer.maximumPerAddress {
            let fd = HuntX2StreamTests.connectRaw(port: server.port, receiveBuffer: 4096)
            XCTAssertGreaterThanOrEqual(fd, 0)
            let request = "GET /s/\(server.token)/seg0.m4s HTTP/1.1\r\nHost: x\r\n\r\n"
            _ = request.withCString { send(fd, $0, strlen($0), 0) }
            fds.append(fd)
        }
        try await Task.sleep(for: .milliseconds(300))
        var request = URLRequest(url: server.pageURL!.appendingPathComponent("init.mp4"))
        request.timeoutInterval = 3
        let answer = try? await URLSession.shared.data(for: request).0
        XCTAssertEqual(answer?.count, 100, "one more viewer at the same address is turned away")
        // The silent ones, and those with a wrong address, are held to the share as before.
        let before = server.counters.refused
        for number in 0..<(StreamServer.maximumPerAddress + 3) {
            let fd = HuntX2StreamTests.connectRaw(port: server.port)
            if number % 2 == 0 { _ = "GET /s/wrong".withCString { send(fd, $0, strlen($0), 0) } }
            fds.append(fd)
        }
        let deadline = Date().addingTimeInterval(4)
        while server.counters.refused < before + 3, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(server.counters.refused, before + 3)
    }

    /// The counting behind it: a place given up by a viewer who was let off the share does not give the address a place too many.
    func testTheShareIsCountedRightWhenViewersComeAndGo() {
        var admission = StreamAdmission<Int>(total: 10, perAddress: 2)
        XCTAssertTrue(admission.admit(1, from: "a")); XCTAssertTrue(admission.admit(2, from: "a")); XCTAssertFalse(admission.admit(3, from: "a"))
        admission.knowsTheAddress(1); admission.knowsTheAddress(1); admission.knowsTheAddress(99)
        XCTAssertTrue(admission.admit(3, from: "a")); XCTAssertFalse(admission.admit(4, from: "a"))
        admission.release(1); admission.release(1)
        XCTAssertFalse(admission.admit(4, from: "a"))
        XCTAssertEqual(admission.count, 2)
        admission.release(2)
        XCTAssertTrue(admission.admit(4, from: "a"))
        // In all there are never more than the total, also of viewers who know the address.
        admission.knowsTheAddress(3); admission.knowsTheAddress(4)
        for id in 10..<40 { if admission.admit(id, from: "a") { admission.knowsTheAddress(id) } }
        XCTAssertEqual(admission.count, 10)
    }

    // MARK: Devices on the network

    private static let description = "<root><device><friendlyName>TV</friendlyName><serviceList><service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType><controlURL>/c</controlURL></service>"
        + "<service><serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType><controlURL>/c</controlURL></service></serviceList></device></root>"

    /// Answers one search on 127.0.0.1 with `location`; returns the port to search on.
    private func searchAnswer(_ location: URL) -> UInt16 {
        let udp = socket(AF_INET, SOCK_DGRAM, 0)
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(udp, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(udp, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(udp, $0, &length) } }
        let answer = Data("HTTP/1.1 200 OK\r\nLOCATION: \(location.absoluteString)\r\nST: \(DLNARenderer.target)\r\nUSN: uuid:tv\r\n\r\n".utf8)
        Thread {
            var buffer = [UInt8](repeating: 0, count: 2048)
            var from = sockaddr_in(); var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(udp, &buffer, buffer.count, 0, $0, &fromLength) } }
            if n > 0 { answer.withUnsafeBytes { bytes in _ = withUnsafePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(udp, bytes.baseAddress, answer.count, 0, $0, fromLength) } } } }
            Darwin.close(udp)
        }.start()
        return UInt16(bigEndian: address.sin_port)
    }

    /// A device that answers the search must describe itself from its own address: it cannot make this Mac ask another one, such as a service only this Mac can reach.
    func testADeviceCannotSendThisMacToAnotherAddress() async throws {
        let other = try StubServer(), device = try StubServer()
        defer { other.stop(); device.stop() }
        other.route("/") { _, connection in
            connection.send("HTTP/1.1 200 OK\r\nContent-Length: \(Self.description.utf8.count)\r\nConnection: close\r\n\r\n\(Self.description)"); connection.close()
        }
        device.route("/") { _, connection in
            connection.send("HTTP/1.1 307 Moved\r\nLocation: http://localhost:\(other.port)/only-for-this-mac\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"); connection.close()
        }
        let location = device.base("/desc.xml")
        let found = await DLNARenderer.discover(address: "127.0.0.1", port: searchAnswer(location), seconds: 1)
        XCTAssertFalse(device.requests.isEmpty, "the device itself is asked")
        XCTAssertEqual(found.count, 0)
        XCTAssertEqual(other.requests.count, 0, "the search for a TV was sent on to another address")
        let described = try? await ContentDirectory.describe(SSDP.Response(location: location, usn: "u", server: nil, target: nil))
        XCTAssertNil(described)
        XCTAssertEqual(other.requests.count, 0, "the look at a media library was sent on to another address")
        let library = ContentDirectory.Device(name: "x", location: location, controlURL: device.base("/c"))
        _ = try? await ContentDirectory.browse(library)
        XCTAssertEqual(other.requests.count, 0, "a question to a media library was sent on to another address")
    }

    /// Moving within the device, as some do ("/desc" to "/desc.xml"), still works.
    func testADeviceMayMoveItsDescriptionWithinItself() async throws {
        let device = try StubServer()
        defer { device.stop() }
        device.route("/") { request, connection in
            if request.path.hasPrefix("/real.xml") {
                connection.send("HTTP/1.1 200 OK\r\nContent-Length: \(Self.description.utf8.count)\r\nConnection: close\r\n\r\n\(Self.description)")
            } else {
                connection.send("HTTP/1.1 302 Found\r\nLocation: /real.xml\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            }
            connection.close()
        }
        let found = await DLNARenderer.discover(address: "127.0.0.1", port: searchAnswer(device.base("/desc")), seconds: 1)
        XCTAssertEqual(found.map(\.name), ["TV"])
    }
}
