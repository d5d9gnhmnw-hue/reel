import XCTest
@testable import Reel

/// A refused Open in the Capture Device sheet makes no window.
@MainActor
final class HuntG15CaptureTests: XCTestCase {
    private var made = 0
    private var models: [PlayerModel] = []

    private func window() -> PlayerModel {
        made += 1
        let model = PlayerModel(preferences: Preferences(defaults: MemoryDefaults()))
        models.append(model)
        return model
    }

    override func tearDown() async throws { models.forEach { $0.shutdown() }; models = [] }

    private func catalog(_ access: LiveAccess, answer: LiveAccess = .allowed) -> FakeDeviceCatalog {
        var c = FakeDeviceCatalog()
        c.cameraList = [LiveDevice(id: "cam1", name: "Camera", kind: .camera, formats: [LiveFormat(width: 640, height: 480, frameRates: [30])])]
        c.accessByKind = [.camera: access]
        c.answerToAsking = answer
        c.backendFactory = { FakeCaptureBackend(width: 320, height: 180, title: $0.title, kind: $0.kind) }
        return c
    }

    private struct Gone: LiveDeviceCatalog {
        let base: FakeDeviceCatalog
        func cameras() -> [LiveDevice] { base.cameras() }
        func microphones() -> [LiveDevice] { base.microphones() }
        func access(for kind: LiveSourceKind) -> LiveAccess { .allowed }
        func requestAccess(for kind: LiveSourceKind) async -> LiveAccess { .allowed }
        func makeBackend(for request: LiveRequest) -> LiveCaptureBackend? { nil }
    }

    func testARefusedCameraMakesNoWindow() async {
        let state = CaptureSheetState(catalog: catalog(.denied))
        let opened = await state.open(in: window())
        XCTAssertFalse(opened)
        XCTAssertEqual(state.failure, .denied(.camera))
        XCTAssertEqual(made, 0)
    }

    func testAnAnswerOfNoMakesNoWindowHoweverOften() async {
        let state = CaptureSheetState(catalog: catalog(.notAsked, answer: .denied))
        _ = await state.open(in: window())
        _ = await state.open(in: window())
        XCTAssertEqual(made, 0)
    }

    func testADeviceThatIsGoneMakesNoWindow() async {
        let state = CaptureSheetState(catalog: Gone(base: catalog(.allowed)))
        _ = await state.open(in: window())
        XCTAssertEqual(state.failure, .noDevice)
        XCTAssertEqual(made, 0)
    }

    func testAnAllowedCameraOpensInOneWindow() async {
        let state = CaptureSheetState(catalog: catalog(.allowed))
        let opened = await state.open(in: window())
        XCTAssertTrue(opened)
        XCTAssertEqual(made, 1)
        XCTAssertTrue(models.first?.isLive == true)
    }
}
