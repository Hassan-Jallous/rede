import XCTest
@testable import VocaMac

@MainActor
final class LiveRecordingTests: XCTestCase {
    func testFinalPassReplacesDraftExactlyOnce() async {
        let (state, mocks) = AppState.makeTestState()
        mocks.audioEngine.stopRecordingResult = Array(repeating: Float(0.2), count: 16_000)
        let field = LiveDictationFieldTests.Field()
        await state.startRecording()
        state.liveField = field.session()
        state.liveField?.preview("Vorläufig")
        await state.stopRecordingAndTranscribe()
        XCTAssertNil(state.liveField)
        XCTAssertFalse(field.value.contains("Vorläufig"))
        XCTAssertTrue(field.value.lowercased().contains("mock transcription"))
        XCTAssertEqual(mocks.textInjector.injectCallCount, 0)
    }

    func testLosingFocusHoldsFinalInsteadOfPastingElsewhere() async {
        let (state, mocks) = AppState.makeTestState()
        mocks.audioEngine.stopRecordingResult = Array(repeating: Float(0.2), count: 16_000)
        let field = LiveDictationFieldTests.Field()
        await state.startRecording()
        state.liveField = field.session()
        state.liveField?.preview("Vorläufig")
        field.focused = false
        await state.stopRecordingAndTranscribe()
        XCTAssertNil(state.liveField)
        XCTAssertNotNil(state.heldOutput)
        XCTAssertEqual(field.value, "👋 Hallo Vorläufig!")
        XCTAssertEqual(mocks.textInjector.injectCallCount, 0)
    }

    func testEscapeAndEmptyAudioRestorePriorField() async {
        for escape in [true, false] {
            let (state, mocks) = AppState.makeTestState()
            mocks.audioEngine.stopRecordingResult = []
            let field = LiveDictationFieldTests.Field()
            await state.startRecording()
            state.liveField = field.session()
            state.liveField?.preview("Vorläufig")
            if escape {
                await state.cancelRecording()
            } else {
                await state.stopRecordingAndTranscribe()
            }
            XCTAssertNil(state.liveField)
            XCTAssertEqual(field.value, "👋 Hallo !")
            XCTAssertEqual(mocks.textInjector.injectCallCount, 0)
        }
    }
}
