import XCTest
@testable import VocaMac

@MainActor
final class CodexDictationTests: XCTestCase {
    func testCodexShowsWordsInCompactOverlayAndTypesFinalOnce() async throws {
        let (state, mocks) = AppState.makeTestState()
        let oldApps = state.typedInsertionApps
        let oldLive = state.writesLive
        let oldOverlay = state.overlayStyle
        let oldAuto = state.autoSendMode
        defer {
            state.typedInsertionApps = oldApps
            state.writesLive = oldLive
            state.overlayStyle = oldOverlay
            state.autoSendMode = oldAuto
        }
        state.userDefaultsStore.set(
            #"[{"id":"com.openai.codex","displayName":"Codex","bundleIdentifier":"com.openai.codex"}]"#,
            forKey: PreferenceKey.typedInsertionApps
        )
        state.writesLive = true
        state.overlayStyle = .minimal
        state.autoSendMode = .off
        let codex = RunningAppSnapshot(displayName: "ChatGPT", bundleIdentifier: "com.openai.codex")
        mocks.frontmostAppResolver.frontmostApp = codex
        XCTAssertTrue(TextDeliveryPlan.typesText(method: .automatic, app: codex, typingApps: state.typedInsertionApps))
        XCTAssertFalse(TextDeliveryPlan.typesText(
            method: .automatic, app: RunningAppSnapshot(displayName: "TextEdit", bundleIdentifier: "com.apple.TextEdit"),
            typingApps: state.typedInsertionApps
        ))
        mocks.transcriber.loadedModelName = ModelSize.parakeetV3.rawValue
        mocks.audioEngine.stopRecordingResult = Array(repeating: 0.2, count: 16_000)
        mocks.transcriber.mockTranscriptionResult = VocaTranscription(
            text: "Grüße aus München.", duration: 0.1, detectedLanguage: "de", audioLengthSeconds: 1, modelUsed: .parakeetV3
        )
        await state.startRecording()
        let partial = try XCTUnwrap(mocks.transcriber.streamingPartialHandler)
        XCTAssertNil(state.liveField)
        for step in ["Grüße", "Grüße aus München"] {
            partial(step)
            for _ in 0..<100 where mocks.cursorOverlay.lastTranscript != step { await Task.yield() }
            XCTAssertEqual(mocks.cursorOverlay.lastTranscript, step)
            XCTAssertEqual(mocks.textInjector.injectCallCount, 0)
        }
        await state.stopRecordingAndTranscribe()
        XCTAssertEqual(mocks.textInjector.injectCallCount, 1)
        XCTAssertTrue(mocks.textInjector.lastInjectedText?.contains("München") == true)
        XCTAssertEqual(mocks.textInjector.lastDeliveryOptions?.typesText, true)
        XCTAssertEqual(mocks.textInjector.lastDeliveryOptions?.pressesReturn, false)
        XCTAssertEqual(mocks.textInjector.lastDeliveryOptions?.typesLineBreaks, false)
    }
}
