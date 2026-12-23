import XCTest
@testable import Reel

/// Mounting file shares from Browse Network. The real NetFS call and the system sign-in sheet are never reached here: a fake mounter stands in.
/// Nothing in this class touches a network.
@MainActor
final class ShareMountTests: XCTestCase {
    private final class FakeMounter: ShareMounter {
        var mounted: [URL] = []
        var outcome: ShareMountOutcome = .cancelled
        var cancels = 0
        func mount(_ url: URL, completion: @escaping @Sendable (ShareMountOutcome) -> Void) { mounted.append(url); completion(outcome) }
        func cancel() { cancels += 1 }
    }

    private func ok(_ text: String) -> (URL, Bool)? { if case .ok(let u, let s) = ShareURL.validate(text) { return (u, s) } else { return nil } }

    func testOnlyFileSharingSchemesAreAccepted() {
        XCTAssertEqual(ok("smb://nas.local/Movies")?.0.absoluteString, "smb://nas.local/Movies")
        XCTAssertEqual(ok("NFS://10.0.0.5/export/media")?.0.absoluteString, "nfs://10.0.0.5/export/media")
        XCTAssertEqual(ok("afp://studio/Share")?.0.host, "studio")
        XCTAssertEqual(ok("smb://[fe80::1]:445/x")?.0.port, 445)
        XCTAssertEqual(ok("smb://nas")?.0.path, "/")
        for refused in ["http://nas/x", "https://nas/x", "file:///etc", "ftp://nas", "rtsp://nas/x", "reel://open?u=smb://x", "javascript:alert(1)", "vnc://nas", "cifs://nas/x", "smb", "", "   ", "//nas/share", "nas.local/Movies"] {
            guard case .refused = ShareURL.validate(refused) else { XCTFail("\(refused) was accepted"); continue }
        }
    }

    func testLoginsInTheAddressAreDroppedAndNeverShown() throws {
        let (url, stripped) = try XCTUnwrap(ok("smb://alice:hunter2@nas.local/Movies"))
        XCTAssertTrue(stripped)
        XCTAssertEqual(url.absoluteString, "smb://nas.local/Movies")
        XCTAssertNil(url.user); XCTAssertNil(url.password)
        let (user, strippedUser) = try XCTUnwrap(ok("afp://bob@studio/Share"))
        XCTAssertTrue(strippedUser); XCTAssertEqual(user.absoluteString, "afp://studio/Share")
        let shown = ShareURL.display(try XCTUnwrap(URL(string: "smb://alice:hunter2@nas.local/Movies?pw=zzz#f")))
        XCTAssertFalse(shown.contains("hunter2")); XCTAssertFalse(shown.contains("alice")); XCTAssertFalse(shown.contains("zzz"))
        // A refusal never repeats the address (it could hold a password).
        if case .refused(let why) = ShareURL.validate("http://alice:hunter2@nas/x") { XCTAssertFalse(why.contains("hunter2")); XCTAssertFalse(why.contains("alice")) } else { XCTFail() }
    }

    func testOddCharactersAndEscapesAreRefused() {
        let bad = ["smb://nas.local/a\nb", "smb://nas.local/\u{202E}gpj", "smb://na s/x", "smb://nas.local/../etc", "smb://nas.local/a/../../b", "smb://nas.local/a%2F..%2Fb", "smb://nas.local/a%5Cb",
                   "smb://nas.local/%00", "smb://nas.local:99999/x", "smb://nas.local:0/x", "smb://nas.local/x?cmd=1", "smb://nas.local/x#frag", "smb://-bad/x", "smb://.bad/x",
                   "smb://nas;rm -rf/x", "smb://nas.local\\share", "smb://" , "smb:///share", "smb://" + String(repeating: "a", count: 300) + "/x", "smb://nas/" + String(repeating: "a", count: 3000)]
        for text in bad { if case .ok(let u, _) = ShareURL.validate(text) { XCTFail("\(text.prefix(60).debugDescription) accepted as \(u.absoluteString.prefix(60))") } }
        XCTAssertEqual(ok("smb://nas.local/%zz")?.0.path, "/%zz", "a stray percent sign is a literal name, escaped")
        XCTAssertNotNil(ok("smb://nas.local/My%20Movies/Season%201"), "ordinary encoded spaces are fine")
        XCTAssertNotNil(ok("smb://nas_1.home-lab.local/Zażółć"), "non-ASCII in the share path is fine")
    }

    func testOutcomesAreReadableAndSecretFree() {
        XCTAssertEqual(ShareMountOutcome.from(status: 0, mountpoints: ["/Volumes/Movies"]), .mounted([URL(fileURLWithPath: "/Volumes/Movies")]))
        XCTAssertEqual(ShareMountOutcome.from(status: EEXIST, mountpoints: ["/Volumes/Movies"]), .mounted([URL(fileURLWithPath: "/Volumes/Movies")]), "already mounted is fine")
        XCTAssertEqual(ShareMountOutcome.from(status: ECANCELED, mountpoints: []), .cancelled)
        XCTAssertEqual(ShareMountOutcome.from(status: -128, mountpoints: []), .cancelled)
        if case .failed(let why) = ShareMountOutcome.from(status: 0, mountpoints: []) { XCTAssertTrue(why.contains("no folder")) } else { XCTFail() }
        for status in [EAUTH, EACCES, ENOENT, EHOSTUNREACH, ETIMEDOUT, 12345] { if case .failed(let why) = ShareMountOutcome.from(status: status, mountpoints: []) { XCTAssertFalse(why.isEmpty) } else { XCTFail("status \(status)") } }
    }

    func testConnectMountsOnlyAValidShareAndOpensItsFolders() throws {
        let model = NetworkBrowserModel()
        let fake = FakeMounter()
        model.mounter = fake
        fake.outcome = .mounted([FileManager.default.temporaryDirectory])
        model.mountShare(URL(string: "smb://alice:hunter2@nas.local/Movies")!, name: "NAS")
        let end = Date().addingTimeInterval(5)
        while model.isMounting, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(fake.mounted.map(\.absoluteString), ["smb://nas.local/Movies"], "the fake mounter never saw the login")
        if case .volume = model.place {} else { XCTFail("the mounted share is browsed like a folder") }
        XCTAssertFalse(model.message?.contains("hunter2") ?? false)

        let refused = NetworkBrowserModel()
        let other = FakeMounter(); refused.mounter = other
        refused.mountShare(URL(string: "http://nas.local/x")!, name: "Web")
        refused.mountShare(URL(string: "file:///Volumes")!, name: "Local")
        XCTAssertTrue(other.mounted.isEmpty)
        XCTAssertTrue(refused.message?.contains("will not connect") == true)
        XCTAssertTrue(refused.isTop)
    }

    func testCancelledAndFailedMountsSayWhatHappenedAndStayAtTheTop() {
        for (outcome, word) in [(ShareMountOutcome.cancelled, "canceled"), (.failed("The server cannot be reached"), "cannot be reached")] {
            let model = NetworkBrowserModel()
            let fake = FakeMounter(); fake.outcome = outcome; model.mounter = fake
            model.mountShare(URL(string: "nfs://10.0.0.9/export")!, name: "Box")
            let end = Date().addingTimeInterval(5)
            while model.isMounting, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertTrue(model.message?.contains(word) == true, model.message ?? "nil")
            XCTAssertTrue(model.isTop)
        }
    }

    func testAShareAddressInAPlaylistOrStreamIsNeverMounted() {
        // A stream address with a file-sharing scheme is refused by the network policy; the mounter is only reachable from the Connect button.
        for text in ["smb://nas/x.mkv", "nfs://nas/x.mkv", "afp://nas/x.mkv"] {
            if let url = NetworkSource.parse(text), case .allowed = NetworkSource.decision(for: url) { XCTFail("\(text) would be opened as a stream") }
        }
        let source = (try? String(contentsOfFile: #filePath.replacingOccurrences(of: "Tests/ReelTests/ShareMountTests.swift", with: "Sources/Reel/App/WindowManager.swift"), encoding: .utf8)) ?? ""
        XCTAssertFalse(source.contains("NetFS"), "the window manager (playlists, reel:// links, drops) never mounts")
    }
}
