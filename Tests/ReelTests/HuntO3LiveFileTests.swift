import AVFoundation
import XCTest
@testable import Reel

/// Lane O3, audit finding 5: a camera or screen recording survives a full disk and a crash, and the red mark stops when nothing is written any more.
@MainActor
final class HuntO3LiveFileTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = try X5.scratch("o3live")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: scratch) }

    private func spin(_ seconds: Double, until: () -> Bool = { false }) async {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { try? await Task.sleep(for: .milliseconds(30)) }
    }

    private func openFake() async -> PlayerModel {
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        let backend = FakeCaptureBackend(width: 640, height: 360, frameRate: 30, withAudio: true, title: "Test Camera", kind: .camera)
        model.startLive(backend: backend, request: LiveRequest(kind: .camera, title: "Test Camera"))
        await spin(8) { model.status == .ready && model.isPlaying }
        return model
    }

    private func seconds(_ url: URL) async -> Double {
        (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
    }

    /// What is on disk while the recording runs is what is left after a crash or a power cut.
    func testWhatIsOnDiskDuringARecordingOpens() async throws {
        ExportPreferences.shared.chooseRecordingFolder(scratch)
        let model = await openFake()
        defer { model.shutdown() }
        let registry = RecordingRegistry.shared
        registry.start(model)
        XCTAssertTrue(registry.isRecording(model))
        await spin(13)
        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil).first { $0.pathExtension == "mov" })
        let copy = scratch.appendingPathComponent("after-the-crash.mov")
        try FileManager.default.copyItem(at: file, to: copy)
        let size = (try FileManager.default.attributesOfItem(atPath: copy.path)[.size] as? Int) ?? 0
        let length = await seconds(copy)
        print("O3 crash copy: \(size) bytes, \(length) s")
        XCTAssertGreaterThan(length, 4, "the file cannot be opened after a crash")
        registry.stop(model)
        await spin(10) { registry.lastRecording?.lastPathComponent == file.lastPathComponent }
        await spin(2)
        let whole = await seconds(file)
        XCTAssertGreaterThan(whole, 11)
    }

    /// The same for a sound-only recording (a microphone).
    func testASoundRecordingOnDiskOpensWhileItRuns() async throws {
        ExportPreferences.shared.chooseRecordingFolder(scratch)
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        model.volume = 0
        model.startLive(backend: FakeCaptureBackend(width: 320, height: 180, frameRate: 30, withAudio: true, title: "Test Microphone", kind: .microphone), request: LiveRequest(kind: .microphone, title: "Test Microphone"))
        await spin(8) { model.status == .ready && model.isPlaying }
        defer { model.shutdown() }
        let registry = RecordingRegistry.shared
        registry.start(model)
        await spin(13)
        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil).first { $0.pathExtension == "m4a" })
        let copy = scratch.appendingPathComponent("after-the-crash.m4a")
        try FileManager.default.copyItem(at: file, to: copy)
        let length = await seconds(copy)
        print("O3 sound crash copy: \(length) s")
        XCTAssertGreaterThan(length, 4, "the file cannot be opened after a crash")
        registry.stop(model)
        await spin(3)
    }

    func testAFullDiskKeepsWhatWasRecordedAndEndsTheRecording() async throws {
        let made = X5SmallVolume(megabytes: 64, in: scratch)
        try reelSkipUnless(made != nil, "hdiutil could not make or attach an image here")
        let volume = try XCTUnwrap(made)
        defer { volume.detach() }
        ExportPreferences.shared.chooseRecordingFolder(volume.mount)
        volume.fill(leaving: 500_000)
        let model = await openFake()
        defer { model.shutdown() }
        let registry = RecordingRegistry.shared
        registry.start(model)
        XCTAssertTrue(registry.isRecording(model))
        let began = Date()
        await spin(80) { !registry.isRecording(model) }
        print("O3 disk full: recording ended by itself \(!registry.isRecording(model)) after \(Date().timeIntervalSince(began)) s, free \(volume.freeBytes), files \(volume.visibleFiles)")
        XCTAssertFalse(registry.isRecording(model), "the red mark goes on although nothing is written")
        registry.stop(model)
        await spin(5)
        let name = try XCTUnwrap(volume.visibleFiles.first { $0.hasSuffix(".mov") }, "the recording was deleted: \(volume.visibleFiles)")
        let length = await seconds(volume.mount.appendingPathComponent(name))
        print("O3 disk full: \(name) is \(length) s")
        XCTAssertGreaterThan(length, 1)
    }
}
