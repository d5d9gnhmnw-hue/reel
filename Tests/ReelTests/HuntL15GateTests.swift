import XCTest

/// Lane L15: a release stops at a test that skipped although it always ran before.
final class HuntL15GateTests: HuntPUBCase {
    /// A stand-in project with the real ship script. Its package.sh leaves a mark and fails, so nothing is ever installed.
    private func project(skipping lines: [String]) throws -> URL {
        try reelSkipUnless(FileManager.default.fileExists(atPath: Self.root.appendingPathComponent("tools/ship.sh").path), "no tools/ship.sh in this copy")
        let project = temp.appendingPathComponent("project")
        for path in ["tools/ship.sh", "tools/skip-report.sh", "tools/bump-version.sh"] { try copy(path, to: project) }
        for path in ["tools/check-skips.sh", "tools/expected-skips.txt"] { try? copy(path, to: project) }
        var test = "#!/bin/bash\necho 'Executed 1 tests, with 0 failures'\n"
        for line in lines { test += "printf '%s\\n' $'\(line)' >> \"$REEL_SKIP_LOG\"\n" }
        try write(test, "test.sh", in: project, executable: true)
        try write("#!/bin/bash\ntouch packaged\nexit 1\n", "package.sh", in: project, executable: true)
        try write("## Unreleased\n\n- Fixed: something\n", "CHANGELOG.md", in: project)
        try write("""
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>1.2.3</string><key>CFBundleVersion</key><string>7</string></dict></plist>
        """, "Resources/Info.plist", in: project)
        return project
    }

    private func ship(_ project: URL) throws -> (status: Int32, output: String, bumped: Bool, packaged: Bool) {
        let result = try run(["bash", project.appendingPathComponent("tools/ship.sh").path], in: project, environment: ["HOME": temp.path])
        let plist = try String(contentsOf: project.appendingPathComponent("Resources/Info.plist"), encoding: .utf8)
        return (result.status, result.output, !plist.contains("<string>1.2.3</string>"), FileManager.default.fileExists(atPath: project.appendingPathComponent("packaged").path))
    }

    func testASkipNobodyExpectsStopsTheShipBeforeTheVersionBump() throws {
        let result = try ship(try project(skipping: ["New.swift\\ttestX()\\tthe disc did not open"]))
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertFalse(result.bumped, result.output)
        XCTAssertFalse(result.packaged, result.output)
        XCTAssertTrue(result.output.contains("New.swift › testX"), result.output)
    }

    /// macOS's translation service sometimes needs longer than a minute while the other tests run. Its test gets one more try alone, and must really pass then.
    func testATestThatFoundAServiceBusyRunsOnceMoreAloneAndMustPass() throws {
        try copy("tools/again-alone.sh", to: temp)
        let log = temp.appendingPathComponent("skips"), other = "New.swift\ttestX()\tthe disc did not open\n"
        let busy = "RealServiceSupport.swift\tskipIfStalled(_:)\tthe service did not answer [once more alone: SomeTests/testY]\n"
        func again(_ runner: String) throws -> (left: String, output: String) {
            try (other + busy).write(to: log, atomically: true, encoding: .utf8)
            try write("#!/bin/bash\n" + runner, "runner.sh", in: temp, executable: true)
            let result = try run(["bash", temp.appendingPathComponent("tools/again-alone.sh").path, log.path, temp.appendingPathComponent("runner.sh").path, "--filter"], in: temp)
            XCTAssertEqual(result.status, 0, result.output)
            return (try String(contentsOf: log, encoding: .utf8), result.output)
        }
        let passed = try again("[ \"$1 $2\" = '--filter ^ReelTests\\.SomeTests/testY$' ] && echo 'Executed 1 test, with 0 failures (0 unexpected)'\n")
        XCTAssertEqual(passed.left, other, "only its own line goes: " + passed.output)
        XCTAssertTrue(passed.output.contains("passed: SomeTests/testY"), passed.output)
        for (name, runner) in [("skips again", "echo 'Executed 1 test, with 1 test skipped and 0 failures (0 unexpected)'\n"),
                               ("skips and only the log says so", "echo 'x' >> \"$REEL_SKIP_LOG\"; echo 'Executed 1 test, with 0 failures (0 unexpected)'\n"),
                               ("fails", "echo 'Executed 1 test, with 1 failure (0 unexpected)'; exit 1\n"),
                               ("nothing ran", "echo 'Executed 0 tests, with 0 failures (0 unexpected)'\n")] {
            let result = try again(runner)
            XCTAssertEqual(result.left, other + busy, name)
            XCTAssertTrue(result.output.contains("NOT passed: SomeTests/testY"), name + ": " + result.output)
        }
        let everything = try String(contentsOf: Self.root.appendingPathComponent("test.sh"), encoding: .utf8)
        XCTAssertTrue(everything.contains("tools/again-alone.sh \"$REEL_SKIP_LOG\" swift test"))
    }

    func testTheExpectedSkipsDoNotStopTheShip() throws {
        let result = try ship(try project(skipping: ["GestureTests.swift\\ttestTheWindowMonitorReceivesGestureEvents()\\twindow number 0"]))
        XCTAssertTrue(result.bumped, result.output)
        XCTAssertTrue(result.packaged, result.output)
    }

    /// Nor does an empty one.
    func testAnEmptyListStopsTheShip() throws {
        let project = try project(skipping: ["New.swift\\ttestX()\\tthe disc did not open"])
        try Data().write(to: project.appendingPathComponent("tools/expected-skips.txt"))
        let result = try ship(project)
        XCTAssertFalse(result.bumped, result.output)
    }

    /// A list that is missing lets nothing through.
    func testAMissingListStopsTheShip() throws {
        let project = try project(skipping: ["GestureTests.swift\\ttestTheWindowMonitorReceivesGestureEvents()\\twindow number 0"])
        try? FileManager.default.removeItem(at: project.appendingPathComponent("tools/expected-skips.txt"))
        let result = try ship(project)
        XCTAssertFalse(result.bumped, result.output)
    }
}
