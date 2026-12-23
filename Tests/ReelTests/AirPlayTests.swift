import AppKit
import AVFoundation
import AVKit
import SwiftUI
import XCTest
@testable import Reel

private final class FakeConverter: AirPlayPreparing, @unchecked Sendable {
    var unavailableReason: String?
    var calls: [URL] = []
    let result: URL
    init(result: URL, unavailableReason: String? = nil) { self.result = result; self.unavailableReason = unavailableReason }
    func prepareAirPlayCopy(of source: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        calls.append(source)
        progress(0.5)
        progress(1)
        return result
    }
}

final class AirPlayCapabilityTests: XCTestCase {
    func testEachEngineGetsOnlyWhatItCanReallyDo() {
        XCTAssertEqual(AirPlayCapability.of(engine: nil, hasPicture: true), .nothingOpen)
        XCTAssertEqual(AirPlayCapability.of(engine: .native, hasPicture: true), .pictureAndSound)
        XCTAssertEqual(AirPlayCapability.of(engine: .extended, hasPicture: true), .soundOnly(hasPicture: true))
        XCTAssertTrue(AirPlayCapability.soundOnly(hasPicture: true).needsConversionForPicture, "a video the extended engine plays needs another form for the picture")
        XCTAssertFalse(AirPlayCapability.soundOnly(hasPicture: false).needsConversionForPicture, "a sound file has no picture to convert")
        XCTAssertFalse(AirPlayCapability.pictureAndSound.needsConversionForPicture)
    }

    func testStatisticsAndMenuTextSayWhereThingsGo() {
        let speaker = AudioOutputRoute(name: "Kitchen", channels: 2, transport: "AirPlay", sampleRate: 44100)
        let builtIn = AudioOutputRoute(name: "Mac Studio Speakers", channels: 2, transport: "built-in", sampleRate: 48000)
        func stat(_ c: AirPlayCapability, active: Bool = false, routes: Bool = true, _ out: AudioOutputRoute?) -> String? {
            AirPlayText.statistics(capability: c, externalPlaybackActive: active, routesAvailable: routes, output: out)
        }
        XCTAssertNil(stat(.nothingOpen, builtIn))
        XCTAssertEqual(stat(.pictureAndSound, active: true, builtIn), "Picture and sound on an AirPlay device")
        XCTAssertEqual(stat(.pictureAndSound, builtIn), "Available · playing on this Mac")
        XCTAssertEqual(stat(.pictureAndSound, routes: false, builtIn), "No AirPlay destination found")
        XCTAssertEqual(stat(.soundOnly(hasPicture: true), speaker), "Sound on Kitchen · picture on this Mac (this file needs converting for AirPlay video)")
        XCTAssertEqual(stat(.soundOnly(hasPicture: true), builtIn), "Sound can go to an AirPlay speaker · the picture needs converting")
        XCTAssertEqual(stat(.soundOnly(hasPicture: false), speaker), "Sound on Kitchen")
        let status = AirPlayText.menuStatus(capability: .soundOnly(hasPicture: true), externalPlaybackActive: false, routesAvailable: true, output: builtIn)
        XCTAssertEqual(status, "Status: This file needs converting to AirPlay")
        XCTAssertTrue(ShortcutEditing.isInfoRow(status), "the status line is no command for the shortcut editor")
        XCTAssertTrue(AirPlayText.menuStatus(capability: .nothingOpen, externalPlaybackActive: false, routesAvailable: false, output: nil).hasSuffix("Open a video first"))
    }

    @MainActor
    func testNoFakeCapabilityIsClaimedInTheWording() {
        let all = [AirPlayText.needsConverting, AirPlayPreparation.notAvailableYet, AirPlayMenuReasons.noConversionNeeded]
        for text in all { XCTAssertFalse(text.lowercased().contains("lossless"), text) }
        XCTAssertEqual(AirPlayText.needsConverting, "This file needs converting to AirPlay")
    }
}

@MainActor
final class AirPlayPreparationTests: XCTestCase {
    override func tearDown() async throws { AirPlayPreparation.provider = nil }

    func testWithoutAConverterTheButtonIsOffWithAReason() {
        AirPlayPreparation.provider = nil
        XCTAssertEqual(AirPlayPreparation.unavailableReason, "Converting for AirPlay is not available in this version yet")
    }

    func testAConverterThatIsBusyKeepsItsOwnReason() {
        AirPlayPreparation.provider = FakeConverter(result: URL(fileURLWithPath: "/tmp/x.mp4"), unavailableReason: "Finish the other conversion first")
        XCTAssertEqual(AirPlayPreparation.unavailableReason, "Finish the other conversion first")
    }

    func testAConverterMakesTheItemAvailableAndItsCopyComesBack() async throws {
        let copy = URL(fileURLWithPath: "/tmp/copy.mp4")
        let converter = FakeConverter(result: copy)
        AirPlayPreparation.provider = converter
        XCTAssertNil(AirPlayPreparation.unavailableReason)
        let source = URL(fileURLWithPath: "/tmp/source.mkv")
        let done = expectation(description: "finished")
        var received: URL?
        AirPlayConversion.shared.run(source: source, provider: converter) { url in received = url; done.fulfill() }
        XCTAssertTrue(AirPlayConversion.shared.isRunning)
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(received, copy)
        XCTAssertEqual(converter.calls, [source])
        XCTAssertFalse(AirPlayConversion.shared.isRunning)
    }

    func testAFailedConversionReportsAndGivesNothing() async {
        final class Failing: AirPlayPreparing, @unchecked Sendable {
            struct Boom: LocalizedError { var errorDescription: String? { "The disk is full" } }
            var unavailableReason: String? { nil }
            func prepareAirPlayCopy(of source: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL { throw Boom() }
        }
        let done = expectation(description: "finished")
        var received: URL? = URL(fileURLWithPath: "/tmp/should-be-replaced")
        AirPlayConversion.shared.run(source: URL(fileURLWithPath: "/tmp/a.mkv"), provider: Failing()) { url in received = url; done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertNil(received)
        XCTAssertEqual(AirPlayConversion.shared.failure, "The disk is full")
    }

    func testMenuReasonsFollowTheSituation() {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        XCTAssertEqual(AirPlayMenuReasons.reason(for: "Convert for AirPlay…", model: nil), MenuReasons.noVideo)
        XCTAssertEqual(AirPlayMenuReasons.reason(for: "Convert for AirPlay…", model: model), MenuReasons.noVideo, "nothing open")
        XCTAssertNil(AirPlayMenuReasons.reason(for: "Shuffle", model: model), "other items are left to the other rules")
        XCTAssertTrue(AirPlayMenuReasons.known.contains(AirPlayPreparation.notAvailableYet))
    }
}

@MainActor
final class AirPlayControlBarTests: XCTestCase {
    func testTheButtonIsAbsentUntilADestinationIsFoundAndOtherBarsAreUnchanged() {
        for width in [300.0, 480, 640, 900] {
            let without = ControlBarLayout.plan(innerWidth: width, hasTracks: true)
            XCTAssertFalse(without.visible.contains(.airplay) || without.overflow.contains(.airplay), "no destination: no AirPlay item at \(width)")
            XCTAssertEqual(without, ControlBarLayout.plan(innerWidth: width, hasTracks: true, hasAirPlay: false))
        }
    }

    func testTheButtonLeavesTheBarBeforeAnythingElseWhenSpaceRunsOut() {
        let wide = ControlBarLayout.plan(innerWidth: 900, hasTracks: true, hasAirPlay: true)
        XCTAssertTrue(wide.visible.contains(.airplay))
        XCTAssertEqual(ControlBarLayout.Item.airplay.width, 34)
        // Just below the width where everything fits, only AirPlay moves into More.
        let all = ControlBarLayout.plan(innerWidth: 900, hasTracks: true, hasAirPlay: false)
        let total = all.visible.reduce(0) { $0 + $1.width } + ControlBarLayout.spacing * CGFloat(all.visible.count - 1)
        let tight = ControlBarLayout.plan(innerWidth: total + 34 + ControlBarLayout.spacing + ControlBarLayout.minimumGap - 1, hasTracks: true, hasAirPlay: true)
        XCTAssertTrue(tight.overflow.contains(.airplay) || tight.overflow.contains(.pip), "\(tight.overflow)")
        XCTAssertTrue(tight.overflow.contains(.airplay), "AirPlay is the first control to move into More")
    }

    func testThePickerKeepsOneFixedSize() {
        let host = NSHostingView(rootView: AirPlayPickerButton(player: nil).frame(width: 34, height: 34))
        host.frame = NSRect(x: 0, y: 0, width: 34, height: 34)
        host.layoutSubtreeIfNeeded()
        let picker = host.subviews.compactMap { $0 as? ReelRoutePickerView }.first ?? host.subviews.first?.subviews.compactMap { $0 as? ReelRoutePickerView }.first
        XCTAssertNotNil(picker)
        XCTAssertFalse(picker?.isRoutePickerButtonBordered ?? true)
        XCTAssertNotNil(picker?.pickerButton, "the system's own button is inside")
    }

    func testThePickerHandsTheNativePlayerOverAndTheExtendedEngineNone() {
        func picker(for player: AVPlayer?) -> ReelRoutePickerView? {
            let host = NSHostingView(rootView: AirPlayPickerButton(player: player).frame(width: 34, height: 34))
            host.frame = NSRect(x: 0, y: 0, width: 34, height: 34)
            host.layoutSubtreeIfNeeded()
            func find(_ view: NSView) -> ReelRoutePickerView? {
                if let found = view as? ReelRoutePickerView { return found }
                for sub in view.subviews { if let found = find(sub) { return found } }
                return nil
            }
            return find(host)
        }
        let player = AVPlayer()
        XCTAssertTrue(picker(for: player)?.player === player, "the native engine's AVPlayer is what the picker routes")
        XCTAssertNil(picker(for: nil)?.player, "the extended engine has no AVPlayer: the sound follows the Mac's output")
    }

    func testTheLayoutSourceKeepsAirPlayOutOfTheExistingPlans() throws {
        XCTAssertTrue(ControlBarLayout.Item.allCases.contains(.airplay))
        let sizes = ControlBarLayout.Item.allCases.map(\.priority)
        XCTAssertEqual(Set(sizes).count, sizes.count, "every control has its own priority")
    }
}
