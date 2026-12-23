import XCTest
@testable import Reel

/// The Record mark, the Live pill, the Streaming pill, the sleep offer and the skip pill, with the statistics panel and the side panel, at every window
/// size from the smallest to a large one: no pill covers another.
final class TopPillLayoutTests: XCTestCase {
    func testTheColumnSizeAddsUpAndIsEmptyWithoutPills() {
        XCTAssertEqual(TopPillLayout.columnSize(record: false, live: false, streaming: false), .zero)
        XCTAssertEqual(TopPillLayout.columnSize(record: true, live: false, streaming: false), TopPillLayout.recordSize)
        let all = TopPillLayout.columnSize(record: true, live: true, streaming: true)
        XCTAssertEqual(all.width, StreamingPill.width)
        XCTAssertEqual(all.height, 28 + 28 + 34 + 12)
    }

    func testNoPillCoversAnotherAtAnyWindowSize() {
        let pillSkip = CGSize(width: 150, height: SkipMarkerPill.height)
        let sleepSize = CGSize(width: 360, height: SkipMarkerPill.height)
        let statisticsSize = CGSize(width: 300, height: 360)
        var checked = 0, sleepHidden = 0, statisticsHidden = 0, skipHidden = 0
        var failures: [String] = []
        for width in stride(from: 320.0, through: 1600.0, by: 40.0) {
            for height in stride(from: 200.0, through: 1000.0, by: 50.0) {
                let size = CGSize(width: width, height: height)
                for mask in 0..<8 {
                    let record = mask & 1 != 0, live = mask & 2 != 0, streaming = mask & 4 != 0
                    for sleep in [false, true] {
                        // The Live pill floats only while the control bar is hidden.

                        for stats in [false, true] {
                            for playlist in [false, true] {
                                for barShown in [false, true] where !(live && barShown) {
                                    let column = TopPillLayout.columnSize(record: record, live: live, streaming: streaming)
                                    let statsRect = stats ? CGRect(origin: PlayerLayout.statisticsOrigin, size: statisticsSize) : nil
                                    let panelRect = playlist ? PlayerLayout.panelFrame(in: size, bottomPadding: barShown ? ControlBarLayout.reservedHeight : 24) : nil
                                    let reserved = barShown ? ControlBarLayout.reservedHeight : 0
                                    let placed = TopPillLayout.place(container: size, column: column, sleep: sleep ? sleepSize : nil, statistics: statsRect, panel: panelRect, bottomReserved: reserved)
                                    var avoid: [CGRect] = []
                                    if placed.column != .zero { avoid.append(placed.column) }
                                    if let s = placed.sleep { avoid.append(s) }
                                    if let statsRect, !placed.hideStatistics { avoid.append(statsRect) }
                                    if let panelRect { avoid.append(panelRect) }
                                    let skip = PlayerLayout.skipPillFrame(container: size, pill: pillSkip, barShown: barShown, trailingInset: playlist ? PlayerLayout.panelWidth(in: size) + 12 : 0, subtitleBand: nil, avoid: avoid)
                                    if skip == nil { skipHidden += 1 }
                                    var rects: [(String, CGRect)] = []
                                    if placed.column != .zero { rects.append(("column", placed.column)) }
                                    if let s = placed.sleep { rects.append(("sleep", s)) }
                                    if sleep && placed.sleep == nil { sleepHidden += 1 }
                                    if placed.hideStatistics { statisticsHidden += 1 } else if let statsRect { rects.append(("statistics", statsRect)) }
                                    if let skip { rects.append(("skip", skip)) }
                                    let label = "\(Int(width))x\(Int(height)) rec \(record) live \(live) stream \(streaming) sleep \(sleep) stats \(stats) panel \(playlist) bar \(barShown)"
                                    checked += 1
                                    for i in 0..<rects.count {
                                        for j in (i + 1)..<max(i + 1, rects.count) where rects[i].1.intersects(rects[j].1) { failures.append("\(rects[i].0) over \(rects[j].0): \(label)") }
                                    }
                                    for (name, r) in rects where name != "statistics" && !CGRect(origin: .zero, size: size).contains(r) { failures.append("\(name) outside: \(label)") }
                                    // The pill column may never be covered by the side panel, either (it is moved beside it).
                                    if let panelRect, placed.column != .zero, size.width - PlayerLayout.panelWidth(in: size) - 12 - TopPillLayout.trailingMargin >= column.width, placed.column.intersects(panelRect) { failures.append("column over panel: \(label)") }
                                    if placed.column != .zero, placed.column.maxY > size.height - reserved { failures.append("column over the control bar: \(label)") }
                                }
                            }
                        }
                    }
                }
            }
        }
        print("TOP PILLS: \(checked) layouts, sleep offer left out in \(sleepHidden), statistics panel made way in \(statisticsHidden), skip pill left out in \(skipHidden)")
        let kinds = Dictionary(grouping: failures, by: { String($0.split(separator: ":")[0]) }).mapValues(\.count)
        let samples = Dictionary(grouping: failures, by: { String($0.split(separator: ":")[0]) }).mapValues { Array($0.prefix(2)) }
        XCTAssertTrue(failures.isEmpty, "\(failures.count) overlaps \(kinds); samples \(samples)")
    }

    func testEveryPillOnItsOwnSitsWhereItAlwaysDid() {
        let size = CGSize(width: 900, height: 600)
        let one = TopPillLayout.place(container: size, column: TopPillLayout.recordSize, sleep: nil, statistics: nil, panel: nil, bottomReserved: 0)
        XCTAssertEqual(one.column.maxX, size.width - TopPillLayout.trailingMargin)
        XCTAssertEqual(one.column.minY, TopPillLayout.topMargin)
        let sleep = TopPillLayout.place(container: size, column: .zero, sleep: CGSize(width: 360, height: 40), statistics: nil, panel: nil, bottomReserved: 0)
        XCTAssertEqual(sleep.sleep?.midX, size.width / 2)
        XCTAssertEqual(sleep.sleep?.minY, TopPillLayout.sleepTop)
    }
}
