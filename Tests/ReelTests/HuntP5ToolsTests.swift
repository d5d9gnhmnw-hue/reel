import XCTest

/// Lane P5: tools/check-symbols.py on a tiny library, a stand-in app and a stand-in SDK.
final class HuntP5ToolsTests: HuntPUBCase {
    private var app: URL { temp.appendingPathComponent("Reel.app") }

    private func library(builtFor version: String) throws {
        let source = try write("#include <stdlib.h>\nvoid *p5_a(void) { return malloc(3); }\nvoid p5_b(void *p) { free(p); }\n", "x.c")
        let folder = app.appendingPathComponent("Contents/Frameworks")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let result = try run(["xcrun", "clang", "-dynamiclib", "-arch", "arm64", "-mmacosx-version-min=" + version, "-o", folder.appendingPathComponent("libx.1.dylib").path, source.path])
        XCTAssertEqual(result.status, 0, result.output)
        try write(#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>LSMinimumSystemVersion</key><string>27.0</string></dict></plist>"#, "Contents/Info.plist", in: app)
    }

    private func sdk(with names: String) throws {
        try write("--- !tapi-tbd\ntbd-version: 4\nexports:\n  - targets: [ arm64-macos ]\n    symbols: [ \(names) ]\n", "SDKs/MacOSX27.0.sdk/usr/lib/libSystem.B.tbd")
    }

    private func check() throws -> (status: Int32, output: String) {
        try run(["python3", "-B", Self.root.appendingPathComponent("tools/check-symbols.py").path, app.path, "--sdks", temp.appendingPathComponent("SDKs").path])
    }

    func testALibraryThatNeedsMoreThanTheOldestMacOSIsRefused() throws {
        try library(builtFor: "27.2")
        try sdk(with: "_malloc, _free")
        var result = try check()
        XCTAssertEqual(result.status, 0, "newer, but it needs nothing new: " + result.output)
        XCTAssertEqual(result.output, "")
        try sdk(with: "_malloc")
        result = try check()
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertTrue(result.output.contains("missing: libx.1.dylib") && result.output.contains("_free") && !result.output.contains("_malloc"), result.output)
    }

    func testWithoutThatSDKItOnlySaysSo() throws {
        try library(builtFor: "27.2")
        let result = try check()
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.hasPrefix("unchecked: libx.1.dylib"), result.output)
    }

    func testALibraryForTheSameMacOSNeedsNoLook() throws {
        try library(builtFor: "27.0")
        let result = try check()
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output, "")
    }

    func testTheBundleCheckAndTheReleaseStepsUseIt() throws {
        let check = try String(contentsOf: Self.root.appendingPathComponent("tools/check-bundle.sh"), encoding: .utf8)
        XCTAssertTrue(check.contains("check-symbols.py\" \"$APP\""))
        let publish = try String(contentsOf: Self.root.appendingPathComponent("tools/publish.py"), encoding: .utf8)
        XCTAssertTrue(publish.contains("--latest=false") && publish.contains("so then run tools/publish.sh --check again"))
    }
}
