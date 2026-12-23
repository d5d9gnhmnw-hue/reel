import AppKit
import XCTest
@testable import Reel

// Lane U: AppleScript dictionary and handlers, reel:// links, Services, Handoff donations, Open Recent. The osascript round trip itself needs an
// Automation permission a test run cannot grant; the handlers are driven directly, and the dictionary is checked
// against the code that implements it.

private let projectRoot: URL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

// MARK: - The dictionary matches the code

final class ScriptingDictionaryTests: XCTestCase {
    private func sdef() throws -> XMLDocument {
        try XMLDocument(contentsOf: projectRoot.appendingPathComponent("Resources/Reel.sdef"), options: [])
    }

    func testEveryCocoaClassAndKeyInTheDictionaryExists() throws {
        let doc = try sdef()
        for node in try doc.nodes(forXPath: "//cocoa/@class") {
            let name = try XCTUnwrap(node.stringValue)
            XCTAssertNotNil(NSClassFromString(name), "the dictionary names class \(name), which does not exist")
        }
        for (classPath, type): (String, AnyClass) in ([("//class[@name='application']", NSApplication.self as AnyClass), ("//class[@name='player']", ReelScriptPlayer.self as AnyClass)] as [(String, AnyClass)]) {
            for property in try doc.nodes(forXPath: "\(classPath)/property") {
                guard let element = property as? XMLElement, let key = try element.nodes(forXPath: "cocoa/@key").first?.stringValue else { XCTFail("property without a key"); continue }
                XCTAssertTrue(type.instancesRespond(to: Selector(key)), "\(key) is not implemented on \(type)")
                if element.attribute(forName: "access")?.stringValue != "r" {
                    let setter = "set" + key.prefix(1).uppercased() + key.dropFirst() + ":"
                    XCTAssertTrue(type.instancesRespond(to: Selector(setter)), "\(setter) is not implemented on \(type)")
                }
            }
            for element in try doc.nodes(forXPath: "\(classPath)/element/cocoa/@key") {
                XCTAssertTrue(type.instancesRespond(to: Selector(element.stringValue ?? "")), "element key \(element.stringValue ?? "")")
            }
        }
        XCTAssertTrue(NSApplication.instancesRespond(to: NSSelectorFromString("valueInScriptingPlayersWithUniqueID:")), "players need a lookup by id")
    }

    func testEveryCommandIsHandled() throws {
        let doc = try sdef()
        let ours = try doc.nodes(forXPath: "//command[cocoa/@class='ReelScriptCommand']/@name").compactMap(\.stringValue)
        XCTAssertEqual(Set(ours), ReelScriptCommand.handledCommands)
        for expected in ["play", "pause", "playpause", "stop", "seek", "step", "next", "previous", "snapshot", "open", "open address"] {
            XCTAssertNotNil(try doc.nodes(forXPath: "//command[@name='\(expected)']").first, "missing command \(expected)")
        }
        // The dictionary has no shell, script or file-reading command.
        for banned in ["do shell script", "run script", "read", "write", "delete", "move", "duplicate"] {
            XCTAssertTrue(try doc.nodes(forXPath: "//command[@name='\(banned)']").isEmpty, banned)
        }
    }

    func testInfoPlistNamesTheDictionaryAndTheDoors() throws {
        let plist = try XCTUnwrap(NSDictionary(contentsOf: projectRoot.appendingPathComponent("Resources/Info.plist")) as? [String: Any])
        XCTAssertEqual(plist["NSAppleScriptEnabled"] as? Bool, true)
        XCTAssertEqual(plist["OSAScriptingDefinition"] as? String, "Reel.sdef")
        XCTAssertTrue(FileManager.default.fileExists(atPath: projectRoot.appendingPathComponent("Resources/Reel.sdef").path))
        let schemes = (plist["CFBundleURLTypes"] as? [[String: Any]])?.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        XCTAssertEqual(schemes, ["reel"])
        XCTAssertEqual(plist["NSUserActivityTypes"] as? [String], [ActivityDonation.activityType])
        let services = try XCTUnwrap(plist["NSServices"] as? [[String: Any]])
        XCTAssertFalse(services.isEmpty)
        for service in services {
            XCTAssertEqual((service["NSMenuItem"] as? [String: String])?["default"], "Open in Reel")
            XCTAssertEqual(service["NSMessage"] as? String, "openInReel")
            XCTAssertTrue(ReelServices.instancesRespond(to: NSSelectorFromString("openInReel:userData:error:")))
        }
    }

    func testBuildScriptCopiesTheDictionaryAndCheckBundleLooksForIt() throws {
        let build = try String(contentsOf: projectRoot.appendingPathComponent("build-app.sh"), encoding: .utf8)
        XCTAssertTrue(build.contains("Resources/Reel.sdef"))
        let check = try String(contentsOf: projectRoot.appendingPathComponent("tools/check-bundle.sh"), encoding: .utf8)
        XCTAssertTrue(check.contains("Reel.sdef"))
    }

    func testEveryNewFlagIsListedInStateIsolation() {
        for flag in ["--control-report", "--control-host", "--script-test"] { XCTAssertTrue(StateIsolation.debugFlags.contains(flag), flag) }
    }

    func testTheReportHoldsEveryRefusal() {
        let (text, failures) = MainActor.assumeIsolated { ControlReport.report() }
        XCTAssertEqual(failures, 0, text)
        XCTAssertTrue(text.contains("All refusals hold."))
        XCTAssertFalse(text.contains("UNEXPECTED"))
    }

    func testTheScriptTestRunnerRefusesShellAndScriptLoading() {
        for bad in ["do shell script \"ls\"", "run script file \"x\"", "load script alias \"x\"", "tell application \"System Events\" to quit", "DO SHELL SCRIPT \"x\""] {
            XCTAssertTrue(MainActor.assumeIsolated { ScriptTest.forbidden(bad) }, bad)
        }
        XCTAssertFalse(MainActor.assumeIsolated { ScriptTest.forbidden("play") })
    }
}

// MARK: - Values from a script

final class ScriptValueTests: XCTestCase {
    func testNumbers() {
        XCTAssertEqual(ScriptValues.number(NSNumber(value: 12.5)), 12.5)
        XCTAssertEqual(ScriptValues.number("90"), 90)
        XCTAssertEqual(ScriptValues.number("1:30"), 90)
        XCTAssertNil(ScriptValues.number(NSNumber(value: true)), "a boolean is not a time")
        XCTAssertNil(ScriptValues.number(nil))
        XCTAssertNil(ScriptValues.number(NSNull()))
        XCTAssertNil(ScriptValues.number("soon"))
        XCTAssertNil(ScriptValues.number([1, 2]))
        XCTAssertNil(ScriptValues.number(Data([1])))
        XCTAssertNil(ScriptValues.number(String(repeating: "9", count: 100_000)).map { _ in 1 }.flatMap { $0 == 1 ? nil : 0 } , "a huge string is refused or parsed, never crashes")
    }

    func testBooleans() {
        XCTAssertEqual(ScriptValues.bool(NSNumber(value: true)), true)
        XCTAssertEqual(ScriptValues.bool("no"), false)
        XCTAssertNil(ScriptValues.bool("maybe"))
        XCTAssertNil(ScriptValues.bool(NSNull()))
        XCTAssertNil(ScriptValues.bool(["x"]))
    }

    func testSeekArguments() {
        typealias A = ScriptCommandArguments
        XCTAssertEqual(try? A.seekRequest(to: NSNumber(value: 30), by: nil).get(), .to(30))
        XCTAssertEqual(try? A.seekRequest(to: nil, by: NSNumber(value: -5)).get(), .by(-5))
        XCTAssertEqual(try? A.seekRequest(to: NSNull(), by: NSNumber(value: 5)).get(), .by(5))
        for (to, by) in [(nil, nil), (NSNumber(value: 1), NSNumber(value: 2))] as [(Any?, Any?)] {
            guard case .failure(let problem) = A.seekRequest(to: to, by: by) else { return XCTFail() }
            XCTAssertEqual(problem.number, ScriptError.missingParameter)
        }
        for bad: Any in ["abc", NSNumber(value: true), [1], Data([1]), NSNumber(value: Double.nan), NSNumber(value: Double.infinity)] {
            guard case .failure(let problem) = A.seekRequest(to: bad, by: nil) else { return XCTFail("\(bad)") }
            XCTAssertEqual(problem.number, ScriptError.wrongArguments)
        }
        XCTAssertTrue(A.isBackward("backward"))
        XCTAssertFalse(A.isBackward(nil))
        XCTAssertFalse(A.isBackward("forward"))
        XCTAssertEqual(A.fileURL("/tmp/a.png")?.path, "/tmp/a.png")
        XCTAssertNil(A.fileURL("relative.png"))
        XCTAssertNil(A.fileURL(NSNumber(value: 1)))
        XCTAssertNil(A.fileURL(String(repeating: "/a", count: 1000)))
        XCTAssertNil(A.fileURL(URL(string: "https://example.com/a.png")!))
    }
}

// MARK: - Commands and properties through the real classes

@MainActor
final class ScriptCommandTests: ExternalControlTestCase {
    private func command(_ name: String, direct: Any? = nil, args: [String: Any] = [:]) throws -> ReelScriptCommand {
        let description = try XCTUnwrap(NSScriptCommandDescription(suiteName: "Reel Suite", commandName: name, dictionary: [
            "CommandClass": "ReelScriptCommand", "AppleEventCode": String(name.prefix(4)).padding(toLength: 4, withPad: "x", startingAt: 0), "AppleEventClassCode": "Reel",
        ]))
        let command = ReelScriptCommand(commandDescription: description)
        command.directParameter = direct
        command.arguments = args
        return command
    }

    func testEveryCommandSaysNothingIsOpen() throws {
        aim(nil)
        for name in ["play", "pause", "playpause", "stop", "next", "previous", "step"] {
            let c = try command(name)
            _ = c.performDefaultImplementation()
            XCTAssertEqual(c.scriptErrorNumber, ScriptError.noSuchObject, name)
            XCTAssertEqual(c.scriptErrorString, ControlOutcome.nothingOpenMessage, name)
        }
        let seek = try command("seek", args: ["to": NSNumber(value: 5)])
        _ = seek.performDefaultImplementation()
        XCTAssertEqual(seek.scriptErrorNumber, ScriptError.noSuchObject)
    }

    func testWrongKindsOfArgumentsAreRefusedWithoutHarm() async throws {
        let model = try await readyModel("script-args.mkv", seconds: 10)
        defer { model.shutdown() }
        aim(model)
        model.seek(to: 4)
        let cases: [(String, Any?, Any?, Int)] = [
            ("seek", nil, nil, ScriptError.missingParameter),
            ("seek", "abc", nil, ScriptError.wrongArguments),
            ("seek", NSNumber(value: true), nil, ScriptError.wrongArguments),
            ("seek", [1, 2], nil, ScriptError.wrongArguments),
            ("seek", NSNumber(value: 1e300), nil, ScriptError.eventFailed),
            ("seek", NSNumber(value: -5), nil, ScriptError.eventFailed),
            ("seek", NSNumber(value: Double.nan), nil, ScriptError.wrongArguments),
            ("seek", nil, NSNumber(value: Double.infinity), ScriptError.wrongArguments),
            ("seek", nil, String(repeating: "9", count: 200_000), ScriptError.wrongArguments),
            ("seek", NSNumber(value: 1), NSNumber(value: 1), ScriptError.missingParameter),
        ]
        for (name, to, by, number) in cases {
            var args: [String: Any] = [:]
            if let to { args["to"] = to }
            if let by { args["by"] = by }
            let c = try command(name, args: args)
            _ = c.performDefaultImplementation()
            XCTAssertEqual(c.scriptErrorNumber, number, "seek to \(String(describing: to).prefix(20)) by \(String(describing: by).prefix(20))")
            XCTAssertFalse((c.scriptErrorString ?? "").contains("999999"), "error text must not echo a huge argument")
        }
        XCTAssertEqual(model.currentTime, 4, accuracy: 0.01, "no refused command moved the video")
        let good = try command("seek", args: ["to": NSNumber(value: 7)])
        _ = good.performDefaultImplementation()
        XCTAssertEqual(good.scriptErrorNumber, 0)
        XCTAssertEqual(model.currentTime, 7, accuracy: 0.01)
        let by = try command("seek", args: ["by": NSNumber(value: -2)])
        _ = by.performDefaultImplementation()
        XCTAssertEqual(model.currentTime, 5, accuracy: 0.01)
    }

    func testOpenLocationRefusesWhatOpenRefuses() throws {
        var opened: [URL] = []
        control.openTargets = { opened = $0 }
        ExternalControl.shared.openTargets = { opened = $0 }
        for text in ["javascript:alert(1)", "/etc/../nonexistent/\(UUID().uuidString).mkv", "", "ftp2://x/y"] {
            let c = try command("open address", direct: text)
            _ = c.performDefaultImplementation()
            XCTAssertEqual(c.scriptErrorNumber, ScriptError.eventFailed, text)
            XCTAssertFalse((c.scriptErrorString ?? "").contains(text) && !text.isEmpty, "the refusal repeats the input")
        }
        for wrong: Any in [NSNumber(value: 5), ["a"], Data([1])] {
            let c = try command("open address", direct: wrong)
            _ = c.performDefaultImplementation()
            XCTAssertEqual(c.scriptErrorNumber, ScriptError.wrongArguments)
        }
        XCTAssertTrue(opened.isEmpty)
        let c = try command("open address", direct: "https://example.com/a.mp4")
        _ = c.performDefaultImplementation()
        XCTAssertEqual(c.scriptErrorNumber, 0)
        XCTAssertEqual(opened.first?.host, "example.com")
    }

    func testSnapshotWithABadDestinationFailsAtOnce() throws {
        aim(nil)
        let c = try command("snapshot", args: ["to": NSNumber(value: 3)])
        _ = c.performDefaultImplementation()
        XCTAssertEqual(c.scriptErrorNumber, ScriptError.wrongArguments)
    }

    func testPlayerProperties() async throws {
        let model = try await readyModel("script-props.mkv", seconds: 10)
        defer { model.shutdown() }
        aim(model)
        let player = ReelScriptPlayer(model: model)
        XCTAssertEqual(player.scriptingName, model.title)
        XCTAssertEqual(player.scriptingFile?.lastPathComponent, "script-props.mkv")
        XCTAssertEqual(player.scriptingDuration.doubleValue, 10, accuracy: 0.6)
        XCTAssertFalse(player.scriptingID.isEmpty)
        player.setScriptingPosition(NSNumber(value: 6))
        XCTAssertEqual(player.scriptingPosition.doubleValue, 6, accuracy: 0.01)
        player.setScriptingRate(NSNumber(value: 1.5))
        XCTAssertEqual(player.scriptingRate.floatValue, 1.5)
        // Wrong kinds of value: no crash, nothing changes.
        player.setScriptingPosition("soon"); player.setScriptingPosition(NSNull()); player.setScriptingPosition(nil)
        player.setScriptingRate(NSNumber(value: 99)); player.setScriptingRate([1]); player.setScriptingPlaying("maybe"); player.setScriptingFullScreen(Data())
        player.setScriptingAudioTrack(NSNumber(value: 3)); player.setScriptingSubtitleTrack(nil)
        XCTAssertEqual(player.scriptingPosition.doubleValue, 6, accuracy: 0.01)
        XCTAssertEqual(player.scriptingRate.floatValue, 1.5)
        XCTAssertEqual(player.scriptingSubtitleTrack, "Off")
        player.setScriptingSubtitleTrack("Off")
        XCTAssertEqual(player.scriptingSubtitleTrack, "Off")
        // The application's own keys.
        NSApplication.shared.setScriptingVolume(NSNumber(value: 30))
        XCTAssertEqual(model.volume, 0.3, accuracy: 0.001)
        XCTAssertEqual(NSApplication.shared.scriptingVolume.intValue, 30)
        NSApplication.shared.setScriptingVolume("loud"); NSApplication.shared.setScriptingVolume(NSNumber(value: 900)); NSApplication.shared.setScriptingMuted("x")
        XCTAssertEqual(model.volume, 0.3, accuracy: 0.001)
        XCTAssertNotNil(NSApplication.shared.scriptingFrontPlayer)
        XCTAssertEqual(NSApplication.shared.valueInScriptingPlayers(uniqueID: "not-a-player"), nil)
        // A window that closed: the script's reference answers "nothing open" instead of crashing.
        let stale = ReelScriptPlayer(model: { () -> PlayerModel in PlayerModel(preferences: Preferences(defaults: MemoryDefaults())) }())
        XCTAssertEqual(stale.scriptingName, "", "a window that is gone has no name")
        stale.setScriptingPosition(NSNumber(value: 5))
    }
}

// MARK: - reel:// links

@MainActor
final class ReelLinkTests: ExternalControlTestCase {
    private func home() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-link-\(UUID().uuidString.prefix(8))", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url.appendingPathComponent("Movies"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func parse(_ text: String, home: URL? = nil) -> Result<LinkRequest, OpenRequest.Refusal> {
        ReelLink.parse(URL(string: text)!, home: home?.path ?? "/nonexistent-home")
    }

    func testGoodLinks() throws {
        let home = try home()
        let file = home.appendingPathComponent("Movies/a movie.mkv"); try Data([0]).write(to: file)
        let encoded = file.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        guard case .success(let a) = parse("reel://open?file=\(encoded)&t=1:30", home: home) else { return XCTFail() }
        XCTAssertEqual(a.start, 90)
        XCTAssertEqual(a.target.url.lastPathComponent, "a movie.mkv")
        guard case .success(let b) = parse("reel://play?url=https%3A%2F%2Fexample.com%2Fa.m3u8") else { return XCTFail() }
        XCTAssertEqual(b.start, 0, "play starts at the beginning unless told")
        guard case .success(let c) = parse("REEL://OPEN?url=rtsp://cam.local/stream") else { return XCTFail("scheme and host are case-insensitive") }
        XCTAssertNil(c.start, "open resumes")
    }

    func testEveryRefusal() throws {
        let home = try home()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("reel-link-out-\(UUID().uuidString.prefix(6)).mkv"); try Data([0]).write(to: outside)
        addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
        let outsideQuery = outside.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        let bad: [(String, String)] = [
            ("reel://delete?file=/tmp/a.mkv", "asks for something else"),
            ("reel://open", "no file or address"),
            ("reel://open?file=/tmp/a.mkv&url=https://example.com/a", "not both"),
            ("reel://open?url=https://example.com/a&cmd=rm", "options Reel does not know"),
            ("reel://open?url=https://example.com/a&url=https://example.com/b", "repeats"),
            ("reel://open?url=", "empty option"),
            ("reel://open?url=https://example.com/a&t=soon", "time"),
            ("reel://open?url=https://example.com/a&t=%2B30", "time"),
            ("reel://open?url=https://example.com/a&t=-5", "time"),
            ("reel://open?url=https://u:p@example.com/a", "login"),
            ("reel://u:p@open?url=https://example.com/a", "parts Reel does not accept"),
            ("reel://open:99?url=https://example.com/a", "parts Reel does not accept"),
            ("reel://open/extra?url=https://example.com/a", "parts Reel does not accept"),
            ("reel://open?url=https://example.com/a#frag", "parts Reel does not accept"),
            ("reel://open?url=example.com/a", "must start with"),
            ("reel://open?url=ftp://example.com/a", "web (http, https) and rtsp"),
            ("reel://open?url=file:///etc/passwd", "web (http, https) and rtsp"),
            ("reel://open?url=data:text/html;base64,AAAA://x", "web (http, https) and rtsp"),
            ("reel://open?url=javascript://x", "web (http, https) and rtsp"),
            ("reel://open?file=relative.mkv", "full path"),
            ("reel://open?file=\(outsideQuery)", "Movies, Music"),
            ("reel://open?file=%2Fetc%2Fpasswd", "not a kind of media"),
            ("reel://open?file=%2Fnonexistent%2Fa.mkv", "does not exist"),
            ("reel://open?file=%2FSystem%2FLibrary%2FCoreServices%2FSystemVersion.plist", "not a kind of media"),
            ("reel://open?file=\(String(repeating: "a", count: 20_000))", "too long"),
            ("reel://open?file=%00%2Ftmp%2Fa.mkv", "full path"),
            ("reel://open?file=%2Ftmp%2Fa%00.mkv", "characters"),
        ]
        for (text, fragment) in bad {
            guard let url = URL(string: text) else { continue }
            guard case .failure(let why) = ReelLink.parse(url, home: home.path) else { XCTFail("\(text.prefix(60)) should be refused"); continue }
            XCTAssertTrue(why.reason.localizedCaseInsensitiveContains(fragment), "\(text.prefix(60)): \(why.reason)")
        }
        XCTAssertFalse(ReelLink.isReelLink(URL(string: "https://reel/open")!))
    }

    func testAnAcceptedLinkOpensAndARefusedOneNeverDoes() throws {
        var opened: [URL] = [], at: [(URL, Double)] = []
        control.openTargets = { opened = $0 }
        control.openAtTime = { at.append(($0, $1)) }
        XCTAssertEqual(control.openLink(URL(string: "reel://open?url=https://example.com/a.mp4")!), .done("Opening in Reel."))
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(control.openLink(URL(string: "reel://play?url=https://example.com/b.mp4&t=45")!), .done("Opening in Reel."))
        XCTAssertEqual(at.first?.1, 45)
        opened = []; at = []
        for bad in ["reel://open?url=ftp://example.com/a", "reel://nope", "reel://open?file=/etc/passwd"] {
            XCTAssertFalse(control.openLink(URL(string: bad)!).succeeded)
        }
        XCTAssertTrue(opened.isEmpty && at.isEmpty)
        XCTAssertEqual(control.counts[.link], 5)
        XCTAssertEqual(control.refusals, 3)
        XCTAssertFalse((control.lastRefusal ?? "").contains("passwd"))
    }

    func testAStartTimeReachesTheVideo() async throws {
        let url = try Fixtures.make("link-start.mkv", ["-c:v", "mpeg4", "-c:a", "aac"], seconds: 20)
        let prefs = Preferences(defaults: MemoryDefaults()); prefs.resumePlayback = false
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.open(url, autoplay: false)
        model.fallbackSeek = 12
        let end = Date().addingTimeInterval(30)
        while Date() < end, model.status != .ready { try await Task.sleep(for: .milliseconds(50)) }
        try reelSkipUnless(model.status == .ready, "fixture did not load")
        XCTAssertEqual(model.currentTime, 12, accuracy: 0.5)
        model.shutdown()
    }
}

// MARK: - Handoff, Services, Recent Documents

@MainActor
final class SystemIntegrationTests: ExternalControlTestCase {
    func testOnlyAFileOnThisMacIsDonated() {
        let file = URL(fileURLWithPath: "/Users/x/Movies/a.mkv")
        XCTAssertEqual(ActivityDonation.payload(url: file, title: "A", position: 100, duration: 1000, isLive: false), .init(title: "A", path: file.path, position: 100))
        XCTAssertEqual(ActivityDonation.payload(url: file, title: "A", position: 995, duration: 1000, isLive: false)?.position, 0, "near the end there is nothing to continue")
        XCTAssertNil(ActivityDonation.payload(url: URL(string: "https://example.com/a?token=SECRET")!, title: "A", position: 5, duration: 100, isLive: false))
        XCTAssertNil(ActivityDonation.payload(url: URL(string: "rtsp://u:p@cam/x")!, title: "A", position: 5, duration: 100, isLive: false))
        XCTAssertNil(ActivityDonation.payload(url: file, title: "A", position: 5, duration: 0, isLive: true))
        XCTAssertNil(ActivityDonation.payload(url: nil, title: "A", position: 5, duration: 100, isLive: false))
    }

    /// The system calls the activity delegate on a queue of its own. Calling it from one must not trap (it did, when it asked the main actor for the
    /// player) and must hand over the latest place from the cache.
    func testTheSaveCallbackRunsOffTheMainThread() async {
        let activity = NSUserActivity(activityType: ActivityDonation.activityType)
        ActivityDonation.cache.set(["path": "/tmp/a.mkv", "position": NSNumber(value: 5)], for: activity)
        let delegate = ActivityDonation.shared
        nonisolated(unsafe) let handed = activity
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                XCTAssertFalse(Thread.isMainThread)
                delegate.userActivityWillSave(handed)
                done.resume()
            }
        }
        XCTAssertEqual(activity.userInfo?["position"] as? NSNumber, 5)
        ActivityDonation.cache.set(nil, for: activity)
        XCTAssertNil(ActivityDonation.cache.value(for: activity))
    }

    func testContinuingFollowsTheLinkRules() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-act-\(UUID().uuidString.prefix(8))", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Movies"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("Movies/a.mkv"); try Data([0]).write(to: file)
        guard case .success(let ok) = ActivityDonation.request(from: ["path": file.path, "position": NSNumber(value: 42.5)], home: home.path) else { return XCTFail() }
        XCTAssertEqual(ok.start, 42.5)
        guard case .success(let zero) = ActivityDonation.request(from: ["path": file.path, "position": NSNumber(value: 0)], home: home.path) else { return XCTFail() }
        XCTAssertNil(zero.start)
        let bad: [[AnyHashable: Any]?] = [
            nil, [:], ["path": 5], ["path": "/etc/passwd"], ["path": "relative.mkv"], ["path": "https://example.com/a"],
            ["path": file.path, "position": NSNumber(value: Double.nan)], ["path": file.path, "position": NSNumber(value: -1)], ["path": file.path, "position": NSNumber(value: 1e300)],
            ["path": "/private/tmp/\(UUID().uuidString).mkv"],
        ]
        for info in bad {
            guard case .failure = ActivityDonation.request(from: info, home: home.path) else { return XCTFail("\(String(describing: info)) must be refused") }
        }
        var opened: [URL] = []
        control.openTargets = { opened = $0 }
        control.openAtTime = { url, _ in opened = [url] }
        control.home = home.path
        XCTAssertTrue(control.continueActivity(["path": file.path, "position": NSNumber(value: 3)]).succeeded)
        XCTAssertEqual(opened.map(\.lastPathComponent), ["a.mkv"])
        opened = []
        XCTAssertFalse(control.continueActivity(["path": "/etc/hosts"]).succeeded)
        XCTAssertTrue(opened.isEmpty)
    }

    func testDonationIsSkippedWhereTheTypeIsNotDeclared() async throws {
        // The test host's Info.plist does not declare the type; creating the activity there would trap. The app's own plist does (checked above).
        XCTAssertFalse(ActivityDonation.isDeclared)
        let model = try await readyModel("donate.mkv", seconds: 5)
        defer { model.shutdown() }
        let before = ActivityDonation.shared.donations
        ActivityDonation.shared.refresh(for: model)
        XCTAssertEqual(ActivityDonation.shared.donations, before)
        XCTAssertEqual(ActivityDonation.shared.activeCount, 0)
        ActivityDonation.shared.retire(model)
    }

    func testServicesOpenFilesAndText() throws {
        var opened: [URL] = []
        control.openTargets = { opened = $0 }
        ExternalControl.shared.openTargets = { opened = $0 }
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("reel-svc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let files = (0..<60).map { folder.appendingPathComponent("f\($0).mkv") }
        for f in files { try Data([0]).write(to: f) }
        let board = NSPasteboard(name: NSPasteboard.Name("reel-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.writeObjects(Array(files.prefix(2)) as [NSURL])
        XCTAssertTrue(ReelServices.shared.handle(board, control: control).succeeded)
        XCTAssertEqual(opened.count, 2)
        board.clearContents(); opened = []
        board.writeObjects(files as [NSURL])
        XCTAssertTrue(ReelServices.shared.handle(board, control: control).succeeded)
        XCTAssertEqual(opened.count, ReelServices.maximumItems, "one use of the service opens at most 50 files")
        board.clearContents(); opened = []
        board.setString("https://example.com/live.m3u8", forType: .string)
        XCTAssertTrue(ReelServices.shared.handle(board, control: control).succeeded)
        XCTAssertEqual(opened.first?.host, "example.com")
        for text in ["javascript:alert(1)", "hello world", "", String(repeating: "x", count: 10_000)] {
            board.clearContents(); opened = []
            if !text.isEmpty { board.setString(text, forType: .string) }
            XCTAssertFalse(ReelServices.shared.handle(board, control: control).succeeded, text.prefix(20).description)
            XCTAssertTrue(opened.isEmpty)
        }
        // The service entry point reports the refusal through the error pointer.
        board.clearContents(); board.setString("javascript:alert(1)", forType: .string)
        var message: NSString?
        ReelServices.shared.openInReel(board, userData: nil, error: &message)
        XCTAssertNotNil(message)
        XCTAssertFalse((message as String?)?.contains("alert") ?? true)
    }

    func testOpenRecentNeverHoldsAnAddress() {
        let recents = RecentFiles(stored: [])
        recents.note(URL(string: "https://user:pw@example.com/live.m3u8?token=SECRET")!)
        recents.note(URL(string: "rtsp://cam/x")!)
        XCTAssertTrue(recents.urls.isEmpty)
        let file = URL(fileURLWithPath: "/tmp/reel-recents-\(UUID().uuidString).mkv")
        recents.note(file)
        XCTAssertEqual(recents.urls, [file])
        recents.note(file)
        XCTAssertEqual(recents.urls.count, 1, "a file noted twice is listed once")
    }
}
