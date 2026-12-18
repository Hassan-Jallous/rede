import XCTest
@testable import VocaMac

@MainActor
final class LiveBubbleTests: XCTestCase {
    func testColdAndWarmStartsUseSameBubbleBeforeAndAfterCaptureBegins() {
        let model = MicIndicatorViewModel()
        for loading in [false, true] {
            model.phase = .connecting
            model.isLoadingSpeechModel = loading
            XCTAssertEqual(model.compactBubblePhase, .connecting)
            model.phase = .recording
            XCTAssertEqual(model.compactBubblePhase, .listening)
            model.isLoadingSpeechModel = false
            XCTAssertEqual(model.compactBubblePhase, .listening)
            model.phase = .processing
            XCTAssertEqual(model.compactBubblePhase, .finishing)
        }
    }

    func testControlsWarningsAndOtherStylesStayAvailableWhileLoading() {
        let model = MicIndicatorViewModel()
        model.isLoadingSpeechModel = true
        model.phase = .recording
        model.isPointerInside = true
        XCTAssertNil(model.compactBubblePhase)
        model.isPointerInside = false
        model.recordingLimit = 60
        model.elapsedSeconds = 59
        XCTAssertNil(model.compactBubblePhase)
        model.elapsedSeconds = 0
        model.style = .live
        XCTAssertNil(model.compactBubblePhase)
        model.style = .minimal
        model.phase = .failure
        XCTAssertNil(model.compactBubblePhase)
        model.phase = .idle
        XCTAssertNil(model.compactBubblePhase)
    }
}
