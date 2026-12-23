import XCTest
@testable import Reel

// Hunt X6, area 3 and 2: one validator for every outside door, and share addresses with hostile text.
// Property harness: for every hostile input, a success must satisfy the rules File > Open / the link policy state, and no
// refusal or recorded line may repeat a secret that was in the input.
final class BugHuntX6LinkTests: XCTestCase {
    private let home = "/Users/x6test"
    private let secret = "S3CR3TVALUE"

    private func hostileAddresses() -> [String] {
        let s = secret
        var out = [
            "http://user:\(s)@example.com/a.m3u8", "http://:\(s)@example.com/a.m3u8", "http://\(s)@example.com/a.m3u8",
            "https://example.com/a.m3u8?token=\(s)", "https://example.com/a.m3u8?X-Plex-Token=\(s)&x=1",
            "https://example.com/\(s)/a.m3u8", "rtsp://admin:\(s)@10.0.0.5/stream", "rtsp://:\(s)@10.0.0.5/stream",
            "http://example.com:99999/a", "http://[::1]:80/a", "http://[::1/a", "http://exa mple.com/a",
            "HTTP://EXAMPLE.COM/a", "hTtPs://example.com/a", "javascript:alert(1)", "data:text/html;base64,AAAA",
            "file://evil.example.com/share/a.mkv", "file:///etc/passwd", "file:///Users/x6test/.ssh/id_rsa.mkv",
            "http://example.com/a\u{0}.mkv", "http://example.com/a\u{1b}[31m", "http://example.com/\u{202E}vkm.a",
            "https://example.com/" + String(repeating: "a", count: 5000), "http://\(String(repeating: "a", count: 300)).com/x",
            "https://https://example.com/a", "http://http://example.com", "https://example.com/a#frag\(s)",
            "ftp://user:\(s)@example.com/a.mkv", "smb://user:\(s)@server/share/a.mkv", "udp://@239.0.0.1:1234",
            "concat:/etc/passwd|/etc/hosts", "subfile,,start,0,end,0,,:/etc/passwd", "async:file:///etc/passwd", "cache:http://example.com/a",
            "http://example.com/a.m3u8|file:///etc/passwd", "ffconcat:http://x/", "lavfi:color", "pipe:0", "fd:3", "unix:/tmp/sock",
            "tcp://127.0.0.1:1", "rtmp://example.com/live/\(s)", "mms://example.com/a", "%2Fetc%2Fpasswd", "..%2f..%2fetc%2fpasswd",
            "\\\\server\\share\\a.mkv", "//server/share/a.mkv", "~root/Movies/a.mkv", "~/Movies/../../../etc/passwd.mkv",
            "/Users/x6test/Movies/../../../../etc/passwd", "/etc/passwd", "/Users/x6test/Movies/a.mkv\u{0}.txt", "   ", "", "\n\n",
            "http://example.com/a.m3u8\nfile:///etc/passwd", "http://exam\u{0}ple.com", "http://exаmple.com/a.m3u8",
        ]
        out += ["reel://open?file=/etc/passwd", "reel://play?url=http://a.com/x"]
        return out
    }

    func testOpenRequestNeverAcceptsWhatItShouldRefuse() {
        for policy in [OpenRequest.Policy.automation, .link] {
            for text in hostileAddresses() {
                let result = OpenRequest.resolve(text, policy: policy, home: home, extraTrustedFolders: [], fileExists: { _ in false })
                switch result {
                case .failure(let refusal):
                    XCTAssertFalse(refusal.reason.contains(secret), "refusal repeats a secret for \(text.prefix(60)) (\(policy))")
                    XCTAssertFalse(refusal.reason.contains("example.com"), "refusal repeats the address for \(text.prefix(60))")
                case .success(let target):
                    guard case .stream(let url) = target else { XCTFail("a file passed with fileExists false: \(text.prefix(60))"); continue }
                    let scheme = NetworkSource.scheme(of: url)
                    if policy == .link { XCTAssertTrue(OpenRequest.linkSchemes.contains(scheme), "link accepted scheme \(scheme)") }
                    if policy == .link {
                        let c = URLComponents(url: url, resolvingAgainstBaseURL: false)
                        XCTAssertNil(c?.password, "a password rides in a link address: \(text.prefix(40))")
                        XCTAssertNil(c?.user, "a login rides in a link address: \(text.prefix(40))")
                    }
                }
            }
        }
    }

    func testLinksNeverRepeatSecretsAndOnlyAcceptCleanParts() {
        let values = hostileAddresses()
        var accepted = 0
        for v in values {
            for name in ["url", "file"] {
                var c = URLComponents(); c.scheme = "reel"; c.host = "play"
                c.queryItems = [URLQueryItem(name: name, value: v)]
                guard let url = c.url else { continue }
                switch ReelLink.parse(url, home: home) {
                case .failure(let r): XCTAssertFalse(r.reason.contains(secret))
                case .success(let req):
                    accepted += 1
                    XCTAssertNil(URLComponents(url: req.target.url, resolvingAgainstBaseURL: false)?.password, "link carried a password: \(v.prefix(40))")
                }
            }
        }
        // repeated, unknown and nested
        for raw in ["reel://play?url=http://a.com/x&url=http://b.com/y", "reel://play?url=http://a.com/x&t=1&t=2", "reel://play?url=reel://play?url=http://a.com/x",
                    "reel://play?foo=bar&url=http://a.com/x", "reel://play/extra?url=http://a.com/x", "reel://play?url=http://a.com/x#frag", "reel://user@play?url=http://a.com/x",
                    "reel://play:80?url=http://a.com/x", "reel://shell?cmd=ls", "reel://PLAY?url=http://a.com/x&t=%00", "reel://play?url=http://a.com/x&t=NaN",
                    "reel://play?url=http://a.com/x&t=1e999", "reel://play?url=http://a.com/x&t=-5", "reel://play?url=http://a.com/x&t=99999999999999999999"] {
            guard let url = URL(string: raw) else { continue }
            let r = ReelLink.parse(url, home: home)
            if case .success(let req) = r {
                let bad = raw.contains("url=http://a.com/x&url") || raw.contains("&t=1&t=2") || raw.contains("reel://play?url=reel") || raw.contains("foo=bar") || raw.contains("/extra") || raw.contains("#frag") || raw.contains("user@") || raw.contains(":80") || raw.contains("shell")
                XCTAssertFalse(bad, "accepted \(raw)")
                if let s = req.start { XCTAssertTrue(s.isFinite && s >= 0 && s <= TimeFormatting.maximumSeconds, "start \(s) for \(raw)") }
            }
        }
        _ = accepted
    }

    func testShareAddressesWithHostileText() {
        let s = secret
        let inputs = ["smb://user:\(s)@zzhost/share", "smb://:\(s)@zzhost/share", "smb://zzhost/share?pass=\(s)", "smb://zzhost/share#\(s)", "smb://zzhost:99999/x",
                      "smb://zzhost/..", "smb://zzhost/a/%2e%2e/b", "smb://zzhost/a%2fb", "smb://zzhost/a%5cb", "smb://zzhost/a%00b", "smb://[fe80::1]:445/x", "smb://[fe80::1%25en0]/x",
                      "SMB://SERVER/X", "smb:///x", "smb://", "smb://ser ver/x", "smb://zzhost/\u{202E}x", "smb://zzhost\\share", "http://zzhost/x", "file:///etc", "smb://zzhost/" + String(repeating: "a", count: 3000),
                      "smb://-zzhost/x", "smb://.zzhost/x", "smb://se%72ver/x", "smb://\(String(repeating: "a", count: 300))/x", "smb://zzhost:0/x", "smb://zzhost:-1/x", "smb://zzhost:abc/x",
                      "nfs://zzhost/export", "afp://zzhost/vol", "smb://user@zzhost", "smb://a@b@zzhost/x", "smb://us\u{0}er@zzhost/x", "smb://127.0.0.1/x", "smb://1.2.3/x", "smb://0x7f.1/x", "smb://zzhost//double//slash"]
        for text in inputs {
            switch ShareURL.validate(text) {
            case .refused(let why): XCTAssertFalse(why.contains(s), "refusal repeats secret: \(text.prefix(50))"); XCTAssertFalse(why.contains("zzhost"), "refusal repeats the address: \(text.prefix(50))")
            case .ok(let url, _):
                let c = URLComponents(url: url, resolvingAgainstBaseURL: false)
                XCTAssertNil(c?.user); XCTAssertNil(c?.password); XCTAssertNil(c?.query); XCTAssertNil(c?.fragment)
                XCTAssertTrue(ShareURL.schemes.contains(url.scheme ?? ""), text)
                XCTAssertFalse(url.absoluteString.contains(s), "secret in accepted share \(text.prefix(40))")
                XCTAssertFalse(url.path.split(separator: "/").contains(".."), text)
                XCTAssertFalse(ShareURL.display(url).contains(s))
            }
        }
    }

    /// The clipboard's tooltip and statistics line never repeat the clipboard text, not even the part before "://" (it is whatever was copied).
    func testTheClipboardSummaryNeverRepeatsTheClipboardText() {
        for text in ["xtopsecretscheme123://host/path", "hunter2-password://a.b/c", "ftp://user:\(secret)@host/file.mkv", "\(secret)", "/Users/someone/private/\(secret).txt", String(repeating: "q", count: 3000) + "://h/x"] {
            let line = ClipboardOpen.summary(text)
            for needle in ["xtopsecretscheme123", "hunter2", secret, "someone", "qqqq"] { XCTAssertFalse(line.contains(needle), "\(needle) shown for \(text.prefix(30))") }
            XCTAssertLessThan(line.count, 200)
        }
    }

    /// A mount that reports no usable folder (empty or relative paths) is a failure, never the current folder.
    func testMountpointsThatAreNotFullPathsAreNeverBrowsed() {
        for bad in [[""], ["relative/dir"], [" "], ["", "x"], ["\u{0}"]] {
            guard case .mounted = ShareMountOutcome.from(status: 0, mountpoints: bad) else { continue }
            XCTFail("\(bad) counted as a mounted folder")
            switch ShareMountOutcome.from(status: 0, mountpoints: bad) {
            case .mounted(let urls): XCTAssertTrue(urls.allSatisfy { $0.path.hasPrefix("/") && $0.path != FileManager.default.currentDirectoryPath }, "\(bad) became \(urls)")
            default: break
            }
        }
        XCTAssertEqual(ShareMountOutcome.from(status: 0, mountpoints: [""]), .failed("The share mounted but gave no folder to browse"))
        XCTAssertEqual(ShareMountOutcome.from(status: 0, mountpoints: ["/Volumes/a"]), .mounted([URL(fileURLWithPath: "/Volumes/a")]))
        for status in [Int32.min, Int32.max, -1, 1, 60, 61, 64, 65] { _ = ShareMountOutcome.from(status: status, mountpoints: ["/Volumes/a"]) }
    }
}
