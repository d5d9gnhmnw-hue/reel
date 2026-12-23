import AppKit
import SwiftUI
import XCTest
@testable import Reel

/// The design check of the interface added in 0.1.42–0.1.47 (lane D1): what the captures showed and the code can prove.
@MainActor
final class DesignD1Tests: XCTestCase {
    /// A long Time shift row ran out of the window on both sides. With a width limit the panel stays inside it, and without one it is unchanged.
    func testStatisticsPanelStaysInsideTheWindowWhenAValueIsLong() {
        let model = HDRWholeInterface.sampleModel()
        var stats = model.statistics
        stats?.sourceRows = [PlaybackStatistics.Row(label: "Time shift", value: "5.5 s held (44 KB: 44 KB in memory, 0 bytes on disk) · keeps up to 5 min / 2.15 GB · 1.6 s behind live")]
        model.showSampleReadouts(statistics: stats, system: model.system, time: 213, duration: 600)
        func width(_ maxWidth: CGFloat?) -> CGFloat {
            let host = NSHostingView(rootView: StatisticsOverlay(model: model, maxWidth: maxWidth).padding(10))
            host.frame = CGRect(x: 0, y: 0, width: 1400, height: 900)
            return host.fittingSize.width - 20
        }
        let unlimited = width(nil)
        XCTAssertGreaterThan(unlimited, 600, "the long row makes the panel wide, measured \(unlimited)")
        for window in [480.0, 640.0, 760.0] {
            let room = window - PlayerLayout.statisticsOrigin.x - 16
            XCTAssertLessThanOrEqual(width(room), room + 0.5, "a \(Int(window)) pt window has \(room) pt for the panel")
        }
        XCTAssertEqual(width(5000), unlimited, accuracy: 0.5, "a window wide enough changes nothing")
    }

    /// Tag names come in every spelling; the Media Info sheet shows them alike, and keeps short acronyms and mixed-case names as they are.
    func testTagNamesAreShownAlike() {
        XCTAssertEqual(MediaInfoTagsSection.displayName("ENCODER"), "Encoder")
        XCTAssertEqual(MediaInfoTagsSection.displayName("title"), "Title")
        XCTAssertEqual(MediaInfoTagsSection.displayName("Artist"), "Artist")
        XCTAssertEqual(MediaInfoTagsSection.displayName("BPS"), "BPS")
        XCTAssertEqual(MediaInfoTagsSection.displayName("iTunSMPB"), "ITunSMPB")
        XCTAssertEqual(MediaInfoTagsSection.displayName("creation_time"), "Creation_time")
        XCTAssertEqual(MediaInfoTagsSection.displayName(""), "")
    }

    /// The sheets that hold a form never draw taller than their window: the GIF sheet's buttons were closer to its edge than its top margin.
    func testFixedSheetsHaveRoomForTheirContent() {
        for (name, size, view) in [("GIF", GifExportSheet.size, AnyView(GifExportSheet(model: GifExportModel(source: URL(fileURLWithPath: "/tmp/x.mkv"), rangeStart: 1, rangeEnd: 4.5, aspect: 16.0 / 9.0), onClose: {}, onExport: {}, onReveal: {}).fixedSize()))] {
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(origin: .zero, size: CGSize(width: 900, height: 900))
            XCTAssertLessThanOrEqual(host.fittingSize.height, size.height + 0.5, "\(name) sheet content is \(host.fittingSize.height) pt tall in a \(size.height) pt sheet")
        }
    }
}
