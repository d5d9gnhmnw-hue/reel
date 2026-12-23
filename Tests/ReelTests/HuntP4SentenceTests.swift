import UniformTypeIdentifiers
import XCTest
@testable import Reel

/// What the failure card says, and what the Open panel lets a person choose.
@MainActor
final class HuntP4SentenceTests: XCTestCase {
    func testAnAddressThatFailedIsNotBlamedOnADisk() {
        for message in ["Could not open radio: Input/output error",
                        "The connection was lost and 5 tries to reconnect did not work. Could not open x: Input/output error",
                        "The connection was lost and 5 tries to reconnect did not work. The stream ended", ResilienceWording.driveGone] {
            let text = FailureWording.plain(for: message, fileExists: true, isRemote: true)
            XCTAssertTrue(text.contains("could not reach the server"), "\(message) -> \(text)")
        }
        XCTAssertEqual(FailureWording.plain(for: ResilienceWording.driveGone, fileExists: true), ResilienceWording.driveGone)
        XCTAssertEqual(FailureWording.plain(for: "Input/output error", fileExists: true), ResilienceWording.driveGone)
    }

    func testARefusedFolderIsSentToSystemSettings() {
        let text = FailureWording.plain(for: "The file couldn't be opened because you don't have permission to view it.", fileExists: true)
        XCTAssertTrue(text.contains("System Settings > Privacy & Security > Files & Folders"), text)
        XCTAssertTrue(text.contains("permissions"), text)
    }

    private func choosable(_ ext: String) -> Bool {
        guard let type = UTType(filenameExtension: ext) else { return false }
        return MediaTypes.openPanelTypes.contains { type.conforms(to: $0) }
    }

    func testTheOpenPanelTakesPlaylistsAndDiscImages() {
        for ext in PlaylistFormat.extensions.sorted() + ["cue", "iso", "udf", "toast", "cdr"] {
            XCTAssertTrue(choosable(ext), ext)
        }
        XCTAssertFalse(choosable("dmg"), "an installer image is not a disc")
    }

    func testMIDIIsNotOfferedAsMusic() {
        XCTAssertFalse(MediaTypes.audio.contains("mid"))
    }

    /// The Open panel takes every kind of sound the system knows, MIDI too. It is not damaged: Reel cannot play it.
    func testAMIDIFileIsNotCalledDamaged() async throws {
        let folder = try X5.scratch("p4-midi")
        defer { try? FileManager.default.removeItem(at: folder) }
        // One track that holds one note.
        let song = folder.appendingPathComponent("song.mid")
        let notes: [UInt8] = [0x00, 0x90, 0x3C, 0x40, 0x60, 0x80, 0x3C, 0x40, 0x00, 0xFF, 0x2F, 0x00]
        try Data([0x4D, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 0, 0x60, 0x4D, 0x54, 0x72, 0x6B, 0, 0, 0, UInt8(notes.count)] + notes).write(to: song)
        let prefs = Preferences(defaults: MemoryDefaults())
        let model = PlayerModel(preferences: prefs)
        defer { model.shutdown() }
        model.isMuted = true
        model.open(song)
        let end = Date().addingTimeInterval(15)
        while Date() < end, !isFailed(model) { try? await Task.sleep(for: .milliseconds(20)) }
        guard case .failed(let message) = model.status else { return XCTFail("\(model.status)") }
        XCTAssertEqual(FailureWording.plain(for: message, fileExists: true, fileName: "song.mid"), "Reel cannot play MIDI files.", message)
        XCTAssertTrue(FailureWording.plain(for: message, fileExists: false, fileName: "song.mid").contains("not there any more"))
        XCTAssertFalse(FailureWording.plain(for: message, fileExists: true, fileName: "song.mp3").contains("MIDI"))
    }
}
