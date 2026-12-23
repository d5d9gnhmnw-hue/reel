import AVFoundation
import CoreMedia
import XCTest
@testable import Reel

/// Capture devices as sources (File ▸ Open Capture Device…), lane H9. Real cameras, microphones and the screen are never touched: the backend and
/// the device catalog are fakes, and the frames and sound are synthetic. What no test can show (a real device, the permission question, the system
/// picker) is not covered.
@MainActor
final class LiveCaptureTests: XCTestCase {
    private func makeModel() -> PlayerModel { PlayerModel(preferences: Preferences(defaults: MemoryDefaults())) }

    /// Polls (never sleeps blindly) until the condition holds or `timeout` passes.
    private func waitUntil(_ timeout: Double = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func startFake(_ model: PlayerModel, kind: LiveSourceKind = .camera, audio: Bool = false, title: String = "Test Camera") async -> FakeCaptureBackend {
        let backend = FakeCaptureBackend(width: 320, height: 180, frameRate: 60, withAudio: audio, title: title, kind: kind)
        model.startLive(backend: backend, request: LiveRequest(kind: kind, title: title))
        await waitUntil { model.status == .ready && model.isPlaying }
        return backend
    }

    // MARK: Formats and levels

    func testFormatsGroupBySizeAndOfferTheUsualFrameRates() {
        let raw: [(width: Int, height: Int, minRate: Double, maxRate: Double)] = [
            (1920, 1080, 1, 30), (1920, 1080, 1, 60), (1280, 720, 1, 120), (640, 480, 1, 30), (0, 0, 1, 30),
        ]
        let formats = LiveFormatList.formats(from: raw)
        XCTAssertEqual(formats.map(\.label), ["1920 × 1080", "1280 × 720", "640 × 480"], "largest first, a size reported twice appears once, an empty size never")
        XCTAssertEqual(formats[0].frameRates, [5, 10, 15, 24, 25, 29.97, 30, 50, 59.94, 60])
        XCTAssertEqual(formats[1].frameRates.last, 120)
        XCTAssertEqual(LiveFormatList.rateLabel(29.97), "29.97 fps")
        XCTAssertEqual(LiveFormatList.rateLabel(30), "30 fps")
        let choice = LiveFormatList.defaultChoice(for: formats)
        XCTAssertEqual(choice?.format.label, "1920 × 1080")
        XCTAssertEqual(choice?.rate, 30)
        XCTAssertNil(LiveFormatList.defaultChoice(for: []))
        // A camera that only runs at 15 frames still gets its own top rate and a size that can do it.
        let slow = LiveFormatList.formats(from: [(1280, 720, 1, 15)])
        XCTAssertEqual(LiveFormatList.defaultChoice(for: slow)?.rate, 15)
    }

    func testAudioLevelMeterReadsIntegerAndFloatSoundAndSilence() throws {
        let loud = try XCTUnwrap(SyntheticMedia.audioSample(amplitude: 0.5))
        let half = AudioLevelMeter.peakDecibels(of: loud)
        XCTAssertEqual(half.decibels, -6.02, accuracy: 0.2)
        XCTAssertEqual(half.frames, 960)
        let float = try XCTUnwrap(SyntheticMedia.audioSample(amplitude: 0.1, floatSamples: true))
        XCTAssertEqual(AudioLevelMeter.peakDecibels(of: float).decibels, -20, accuracy: 0.3)
        let silent = try XCTUnwrap(SyntheticMedia.audioSample(amplitude: 0))
        XCTAssertEqual(AudioLevelMeter.peakDecibels(of: silent).decibels, -120)
        XCTAssertEqual(AudioLevelMeter.text(-120), "silent")
        XCTAssertEqual(AudioLevelMeter.text(-6.02), "peak -6 dB")
        let video = try XCTUnwrap(SyntheticMedia.videoSample(try XCTUnwrap(SyntheticMedia.pixelBuffer(width: 16, height: 16, index: 0)), time: .zero))
        XCTAssertEqual(AudioLevelMeter.peakDecibels(of: video).decibels, -120, "a picture has no level")
    }

    func testFourCCTextIsReadable() {
        XCTAssertEqual(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange.fourCCText, "420v")
        XCTAssertEqual(kCVPixelFormatType_32BGRA.fourCCText, "BGRA")
        XCTAssertEqual(FourCharCode(0).fourCCText, "0x00000000")
    }

    // MARK: Engine

    func testALiveSourceBecomesReadyPlaysAndCountsFrames() async throws {
        let model = makeModel()
        let backend = await startFake(model)
        XCTAssertEqual(model.status, .ready)
        XCTAssertTrue(model.isLive)
        XCTAssertEqual(model.title, "Test Camera")
        XCTAssertEqual(model.naturalSize, CGSize(width: 320, height: 180))
        XCTAssertEqual(model.duration, 0, "a live source has no length")
        XCTAssertFalse(model.hasTimeline)
        XCTAssertFalse(model.canStepFrames)
        XCTAssertFalse(model.isAudioOnly)
        let engine = try XCTUnwrap(model.liveEngine)
        await waitUntil { engine.counters.snapshot.videoFrames >= 10 }
        let stats = engine.statistics()
        XCTAssertGreaterThanOrEqual(stats.framesDelivered ?? 0, 5)
        XCTAssertEqual(stats.droppedFrames, 0)
        XCTAssertEqual(stats.live?.deviceText, "Camera · Test Camera")
        XCTAssertEqual(stats.live?.format, "320 × 180 · 60 fps · BGRA")
        XCTAssertEqual(stats.live?.droppedText, "none")
        XCTAssertNil(stats.hardwareDecoding, "raw frames need no decoder, so the HW/SW badge stays off")
        XCTAssertTrue(engine.decoderDescription.hasPrefix("None needed"))
        XCTAssertFalse(stats.hdr.format.isHDR)
        XCTAssertTrue(stats.hdr.requestsFullRange, "the layer keeps asking for the display's full range")
        model.shutdown()
        XCTAssertTrue(backend.stopped, "closing the window stops the device")
    }

    func testFramesAndSoundReachEverySinkAndAFreedSinkGetsNothingMore() async throws {
        let model = makeModel()
        _ = await startFake(model, audio: true)
        let engine = try XCTUnwrap(model.liveEngine)
        final class Sink: LiveFrameSink, @unchecked Sendable {
            let lock = NSLock()
            var video = 0, audio = 0
            func liveSource(didOutputVideo sample: CMSampleBuffer) { lock.withLock { video += 1 } }
            func liveSource(didOutputAudio sample: CMSampleBuffer) { lock.withLock { audio += 1 } }
        }
        let a = Sink(), b = Sink()
        engine.addSink(a)
        engine.addSink(b)
        XCTAssertEqual(engine.sinkCount, 2)
        await waitUntil { a.lock.withLock { a.video >= 5 && a.audio >= 5 } }
        XCTAssertGreaterThanOrEqual(a.video, 5)
        XCTAssertGreaterThanOrEqual(b.audio, 5)
        XCTAssertEqual(engine.statistics().live?.sinkCount, 2)
        XCTAssertNotNil(engine.statistics().live?.outputText)
        engine.removeSink(b)
        let before = b.lock.withLock { b.video }
        let aBefore = a.lock.withLock { a.video }
        await waitUntil { a.lock.withLock { a.video } > aBefore + 3 }
        XCTAssertEqual(b.lock.withLock { b.video }, before, "a removed sink is not called again")
        model.shutdown()
    }

    func testPausingFreezesThePictureButSinksKeepGettingFrames() async throws {
        let model = makeModel()
        _ = await startFake(model)
        let engine = try XCTUnwrap(model.liveEngine)
        final class Count: LiveFrameSink, @unchecked Sendable {
            let lock = NSLock(); var n = 0
            func liveSource(didOutputVideo sample: CMSampleBuffer) { lock.withLock { n += 1 } }
        }
        let sink = Count()
        engine.addSink(sink)
        model.pause()
        XCTAssertFalse(model.isPlaying)
        let before = engine.counters.snapshot
        let sinkBefore = sink.lock.withLock { sink.n }
        await waitUntil { sink.lock.withLock { sink.n } >= sinkBefore + 6 }
        let after = engine.counters.snapshot
        XCTAssertGreaterThan(sink.lock.withLock { sink.n }, sinkBefore, "a stream or recording of the source carries on while the view is paused")
        XCTAssertGreaterThan(after.pausedFrames, before.pausedFrames, "the held frames are counted")
        XCTAssertTrue(engine.statistics().live?.droppedText.contains("held while paused") == true)
        model.play()
        XCTAssertTrue(model.isPlaying)
        model.shutdown()
    }

    func testDroppedFramesFromTheDeviceAreCountedAndNamed() async throws {
        let model = makeModel()
        _ = await startFake(model)
        let engine = try XCTUnwrap(model.liveEngine)
        engine.backendDidDropVideoFrame()
        engine.backendDidDropVideoFrame()
        XCTAssertEqual(engine.statistics().droppedFrames, 2)
        XCTAssertEqual(engine.statistics().live?.droppedText, "2 frames (the display or the device was too slow)")
        model.shutdown()
    }

    func testVolumeAndMuteReachThePlayedSoundButNeverAboveFull() async throws {
        let model = makeModel()
        let backend = await startFake(model, kind: .microphone, audio: true, title: "Test Microphone")
        XCTAssertTrue(model.isAudioOnly, "a microphone shows the sound artwork, not a picture")
        XCTAssertNil(model.naturalSize == .zero ? nil : model.naturalSize)
        XCTAssertEqual(backend.monitor.volume, 1)
        model.volume = 0.4
        XCTAssertEqual(backend.monitor.volume, 0.4, accuracy: 0.001)
        model.toggleMute()
        XCTAssertTrue(backend.monitor.muted)
        model.toggleMute()
        model.volume = 1.5
        XCTAssertEqual(backend.monitor.volume, 1, "above 100 % is not possible for a live source")
        XCTAssertEqual(model.volumeCeiling, 1, "the slider stops at 100 % and says why")
        model.pause()
        XCTAssertTrue(backend.monitor.muted, "a paused source is silent")
        model.shutdown()
    }

    func testSaveFrameWorksForALiveSourceAndTheNameIsSafe() async throws {
        let model = makeModel()
        _ = await startFake(model)
        let engine = try XCTUnwrap(model.liveEngine)
        await waitUntil { engine.currentImage() != nil }
        XCTAssertTrue(model.canExportFrame)
        let image = try XCTUnwrap(engine.currentImage())
        XCTAssertEqual(image.width, 320)
        XCTAssertEqual(image.height, 180)
        XCTAssertNotNil(FrameExporter.pngData(image))
        let name = PlayerModel.liveFrameName(title: "Cam/Left: HD", date: Date(timeIntervalSince1970: 0))
        XCTAssertFalse(name.contains("/") || name.contains(":"))
        XCTAssertTrue(name.hasSuffix(".png"))
        XCTAssertLessThanOrEqual(name.utf8.count, 255)
        XCTAssertLessThanOrEqual(PlayerModel.liveFrameName(title: String(repeating: "é", count: 400), date: Date()).utf8.count, 255)
        XCTAssertTrue(PlayerModel.liveFrameName(title: "", date: Date()).hasPrefix("Frame "))
        model.shutdown()
    }

    func testAMicrophoneAloneHasNoPictureToSave() async {
        let model = makeModel()
        _ = await startFake(model, kind: .microphone, audio: true, title: "Mic")
        XCTAssertFalse(model.canExportFrame)
        model.shutdown()
    }

    func testStartFailureAndUnpluggingEndInAPlainFailedStatus() async throws {
        let model = makeModel()
        let backend = FakeCaptureBackend(title: "Capture Card")
        backend.failure = .failed("The device did not start. It may be in use by another app.")
        model.startLive(backend: backend, request: LiveRequest(kind: .camera, title: "Capture Card"))
        await waitUntil { if case .failed = model.status { return true } else { return false } }
        XCTAssertEqual(model.status, .failed("The device did not start. It may be in use by another app."))

        let model2 = makeModel()
        _ = await startFake(model2)
        model2.liveEngine?.backend(didFail: LiveError.noDevice)
        await waitUntil { if case .failed = model2.status { return true } else { return false } }
        XCTAssertEqual(model2.status, .failed("That device is not connected any more."))
        model.shutdown(); model2.shutdown()
    }

    func testClosingTheWindowOrOpeningAFileEndsTheLiveSource() async throws {
        let model = makeModel()
        let backend = await startFake(model)
        model.close()
        XCTAssertTrue(backend.stopped)
        XCTAssertFalse(model.isLive)
        XCTAssertNil(model.liveEngine)
        XCTAssertEqual(model.status, .empty)
    }

    func testALiveSourceReplacesAnotherAndStopsTheFirst() async throws {
        let model = makeModel()
        let first = await startFake(model, title: "First")
        let second = await startFake(model, title: "Second")
        XCTAssertTrue(first.stopped)
        XCTAssertFalse(second.stopped)
        XCTAssertEqual(model.title, "Second")
        model.shutdown()
    }

    func testTheNextFileAfterALiveSourceStartsClean() async throws {
        let model = makeModel()
        _ = await startFake(model)
        XCTAssertTrue(model.isLive)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("reel-live-\(UUID().uuidString).mp4")
        model.open(file, autoplay: false)
        XCTAssertFalse(model.isLive, "opening a file leaves live mode")
        XCTAssertTrue(model.hasTimeline == false || model.status != .ready)
        model.shutdown()
    }

    // MARK: Sheet

    private func catalog(access: [LiveSourceKind: LiveAccess] = [:], answer: LiveAccess = .allowed) -> FakeDeviceCatalog {
        var c = FakeDeviceCatalog()
        let formats = [LiveFormat(width: 1920, height: 1080, frameRates: [24, 30, 60]), LiveFormat(width: 1280, height: 720, frameRates: [30, 60, 120]), LiveFormat(width: 640, height: 480, frameRates: [30])]
        c.cameraList = [LiveDevice(id: "cam1", name: "FaceTime HD Camera", kind: .camera, formats: formats, isBuiltIn: true),
                        LiveDevice(id: "card1", name: "HDMI Capture", kind: .camera, isExternal: true, formats: [LiveFormat(width: 3840, height: 2160, frameRates: [30])])]
        c.microphoneList = [LiveDevice(id: "mic1", name: "MacBook Microphone", kind: .microphone, isBuiltIn: true), LiveDevice(id: "mic2", name: "USB Mic", kind: .microphone, isExternal: true)]
        c.accessByKind = access
        c.answerToAsking = answer
        return c
    }

    func testTheSheetStartsOnTheFirstCameraWithItsBestSizeAndThirtyFrames() {
        let state = CaptureSheetState(catalog: catalog())
        XCTAssertEqual(state.cameraID, "cam1")
        XCTAssertEqual(state.formatID, "1920x1080")
        XCTAssertEqual(state.frameRate, 30)
        XCTAssertEqual(state.microphoneID, "mic1")
        XCTAssertTrue(state.canOpen)
        let request = state.request()
        XCTAssertEqual(request?.deviceID, "cam1")
        XCTAssertEqual(request?.width, 1920)
        XCTAssertEqual(request?.frameRate, 30)
        XCTAssertNil(request?.audioDeviceID, "no sound unless chosen")
        state.selectCamera("card1")
        XCTAssertEqual(state.formatID, "3840x2160")
        XCTAssertEqual(state.request()?.title, "HDMI Capture")
    }

    func testAnotherSizeKeepsTheFrameRateWhenItCanRunItAndTheClosestWhenNot() {
        let state = CaptureSheetState(catalog: catalog())
        state.frameRate = 60
        state.selectFormat("1280x720")
        XCTAssertEqual(state.frameRate, 60)
        state.frameRate = 120
        state.selectFormat("640x480")
        XCTAssertEqual(state.frameRate, 30, "640 × 480 tops out at 30")
        state.selectFormat("1920x1080")
        XCTAssertEqual(state.frameRate, 30)
    }

    func testTheSheetBuildsRequestsForEachKind() {
        let state = CaptureSheetState(catalog: catalog())
        state.cameraSoundID = "mic2"
        state.playsSound = false
        XCTAssertEqual(state.request()?.audioDeviceID, "mic2")
        XCTAssertEqual(state.request()?.monitorAudio, false)
        state.kind = .microphone
        state.microphoneID = "mic2"
        XCTAssertEqual(state.request()?.kind, .microphone)
        XCTAssertEqual(state.request()?.deviceID, "mic2")
        XCTAssertEqual(state.request()?.title, "USB Mic")
        state.kind = .screen
        XCTAssertFalse(state.canOpen, "nothing chosen yet")
        XCTAssertNil(state.request())
        XCTAssertTrue(state.message.contains("macOS asks which screen or window"))
        state.screenSelection = nil
    }

    func testTheScreenButtonUsesThePickerAndCancelLeavesEverythingAsItWas() async {
        let state = CaptureSheetState(catalog: catalog())
        state.kind = .screen
        state.chooseScreen = { nil }
        await state.chooseScreenContent()
        XCTAssertNil(state.screenSelection)
        XCTAssertFalse(state.isChoosingScreen)
        XCTAssertFalse(state.canOpen)
    }

    func testMissingDevicesSayWhatIsMissing() {
        var c = catalog()
        c.cameraList = []
        c.microphoneList = []
        let state = CaptureSheetState(catalog: c)
        XCTAssertFalse(state.canOpen)
        XCTAssertEqual(state.message, "No camera found. Connect a camera or a capture card.")
        state.kind = .microphone
        XCTAssertEqual(state.message, "No microphone found.")
        XCTAssertFalse(state.hasDevice)
    }

    func testADeniedPermissionShowsOneSentenceAndTheRightSettingsPage() async {
        let state = CaptureSheetState(catalog: catalog(access: [.camera: .denied]))
        XCTAssertTrue(state.messageIsProblem)
        XCTAssertEqual(state.message, "Reel is not allowed to use the camera. Turn it on in System Settings, then open the device again.")
        XCTAssertEqual(state.settingsKind, .camera)
        XCTAssertEqual(LiveSourceKind.camera.privacyPaneURL.absoluteString, "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
        XCTAssertEqual(LiveSourceKind.microphone.privacyPaneURL.absoluteString, "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        XCTAssertEqual(LiveSourceKind.screen.privacyPaneURL.absoluteString, "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        let model = makeModel()
        let opened = await state.open(in: model)
        XCTAssertFalse(opened, "the sheet stays open")
        XCTAssertEqual(state.failure, .denied(.camera))
        XCTAssertFalse(model.hasMedia, "nothing started")
        let restricted = CaptureSheetState(catalog: catalog(access: [.camera: .restricted]))
        XCTAssertEqual(restricted.message, "This Mac does not allow Reel to use the camera.")
        XCTAssertNil(restricted.settingsKind, "a restriction cannot be fixed in the privacy pane")
    }

    func testPermissionIsAskedOnlyWhenOpenIsPressedAndAnAnswerOfNoStopsIt() async {
        let state = CaptureSheetState(catalog: catalog(access: [.camera: .notAsked], answer: .denied))
        XCTAssertFalse(state.messageIsProblem, "nothing is asked, and nothing is warned, until Open")
        let model = makeModel()
        let opened = await state.open(in: model)
        XCTAssertFalse(opened)
        XCTAssertEqual(state.failure, .denied(.camera))
        XCTAssertEqual(state.settingsKind, .camera)
        XCTAssertFalse(model.hasMedia)
    }

    func testACameraWithSoundNeedsBothPermissions() async {
        var c = catalog(access: [.camera: .allowed, .microphone: .denied])
        c.backendFactory = { FakeCaptureBackend(title: $0.title, kind: $0.kind) }
        let state = CaptureSheetState(catalog: c)
        state.cameraSoundID = "mic1"
        let model = makeModel()
        let opened = await state.open(in: model)
        XCTAssertFalse(opened)
        XCTAssertEqual(state.failure, .denied(.microphone))
        state.cameraSoundID = CaptureSheetState.noSound
        let again = await state.open(in: model)
        XCTAssertTrue(again, "without sound the camera alone is fine")
        XCTAssertTrue(model.isLive)
        model.shutdown()
    }

    func testOpeningFromTheSheetStartsTheFakeSourceAndAGoneDeviceIsReported() async {
        var c = catalog()
        c.backendFactory = { FakeCaptureBackend(width: 320, height: 180, title: $0.title, kind: $0.kind) }
        let state = CaptureSheetState(catalog: c)
        let model = makeModel()
        let opened = await state.open(in: model)
        XCTAssertTrue(opened)
        XCTAssertEqual(model.title, "FaceTime HD Camera")
        model.shutdown()
        var gone = catalog()
        gone.backendFactory = nil
        struct NoBackend: LiveDeviceCatalog {
            let base: FakeDeviceCatalog
            func cameras() -> [LiveDevice] { base.cameras() }
            func microphones() -> [LiveDevice] { base.microphones() }
            func access(for kind: LiveSourceKind) -> LiveAccess { .allowed }
            func requestAccess(for kind: LiveSourceKind) async -> LiveAccess { .allowed }
            func makeBackend(for request: LiveRequest) -> LiveCaptureBackend? { nil }
        }
        let state2 = CaptureSheetState(catalog: NoBackend(base: gone))
        let model2 = makeModel()
        let opened2 = await state2.open(in: model2)
        XCTAssertFalse(opened2)
        XCTAssertEqual(state2.failure, .noDevice)
    }

    func testTheSheetFollowsDevicesPluggedInAndOut() {
        var list = catalog()
        let state = CaptureSheetState(catalog: list)
        XCTAssertEqual(state.cameras.count, 2)
        // The catalog is a value; swap it for one without the first camera by building a new state, as refresh() reads the same catalog.
        list.cameraList.removeFirst()
        let second = CaptureSheetState(catalog: list)
        XCTAssertEqual(second.cameraID, "card1")
        second.cameraID = "gone"
        second.refresh()
        XCTAssertEqual(second.cameraID, "card1", "a choice that disappeared falls back to the first device")
    }

    func testTheBuiltInMicrophoneGetsTheHeadphonesHint() {
        let state = CaptureSheetState(catalog: catalog())
        state.kind = .microphone
        XCTAssertTrue(state.message.contains("headphones"))
        state.microphoneID = "mic2"
        XCTAssertFalse(state.message.contains("headphones"))
        state.playsSound = false
        state.microphoneID = "mic1"
        XCTAssertFalse(state.message.contains("headphones"), "nothing plays, nothing rings")
    }

    // MARK: Menus, wording and files

    func testMenuReasonsForLiveAreShortAndInPlainWords() {
        for text in [MenuReasons.liveSource, MenuReasons.noLiveSource] {
            XCTAssertLessThan(text.count, 60)
            XCTAssertFalse(text.hasSuffix("."))
        }
        for error in [LiveError.denied(.camera), .denied(.microphone), .denied(.screen), .restricted(.camera), .noDevice] {
            let text = error.errorDescription ?? ""
            XCTAssertTrue(text.hasSuffix("."), text)
            XCTAssertFalse(text.contains("AVFoundation") || text.contains("NSError"), text)
        }
    }

    func testTheAppDeclaresTheUsageStringsAndEntitlementsCaptureNeeds() throws {
        let root = ReelSources.folder.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
        let info = try XCTUnwrap(NSDictionary(contentsOf: root.appendingPathComponent("Info.plist")) as? [String: Any])
        for key in ["NSCameraUsageDescription", "NSMicrophoneUsageDescription", "NSLocalNetworkUsageDescription"] {
            let text = info[key] as? String
            XCTAssertNotNil(text, key)
            XCTAssertGreaterThan(text?.count ?? 0, 40, key)
        }
        XCTAssertEqual(info["NSCameraUseContinuityCameraDeviceType"] as? Bool, true)
        XCTAssertTrue((info["NSBonjourServices"] as? [String] ?? []).contains("_googlecast._tcp"), "Chromecast discovery needs its Bonjour name declared")
        let entitlements = try XCTUnwrap(NSDictionary(contentsOf: root.appendingPathComponent("Reel.entitlements")) as? [String: Any])
        XCTAssertEqual(entitlements["com.apple.security.device.camera"] as? Bool, true, "the hardened runtime blocks the camera without this")
        XCTAssertEqual(entitlements["com.apple.security.device.audio-input"] as? Bool, true)
    }

    func testLiveSourcesAreListedInTheMenusWithReasons() throws {
        let commands = try String(contentsOf: ReelSources.folder.appendingPathComponent("App/Commands.swift"), encoding: .utf8)
        XCTAssertTrue(commands.contains("Capture Device…"))
        XCTAssertTrue(commands.contains("StreamMenuItems(model: model"))
        XCTAssertTrue(commands.contains("hasTimeline"), "timeline-only items are gated for live sources")
    }
}
