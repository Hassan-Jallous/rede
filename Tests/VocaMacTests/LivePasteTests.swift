import AppKit
import XCTest
@testable import VocaMac

@MainActor
final class LivePasteTests: XCTestCase {
    private let claude = RunningAppSnapshot(displayName: "Claude", bundleIdentifier: "com.anthropic.claudefordesktop")

    private final class Field: DictationFieldAccess {
        var text = ""
        var caret = 0
        var focused = true
        var stale = false
        var delayFirstRead = false
        var edits = 0

        func matches(_ value: String, selection: NSRange) -> Bool {
            if stale {
                stale = false
                return false
            }
            return focused && value == text && selection == NSRange(location: caret, length: 0)
        }

        func replace(_ range: NSRange, with string: String, expected: String) -> Bool {
            edits += 1
            text = (text as NSString).replacingCharacters(in: range, with: string)
            caret = range.location + string.utf16.count
            stale = delayFirstRead && edits == 1
            return true
        }
    }

    func testRoutingAcrossApps() {
        XCTAssertTrue(TextDeliveryPlan.prefersClipboard(bundleID: claude.bundleIdentifier))
        XCTAssertTrue(TextDeliveryPlan.prefersClipboard(bundleID: "com.google.Chrome"))
        XCTAssertTrue(TextDeliveryPlan.prefersClipboard(bundleID: "com.apple.Safari"))
        XCTAssertTrue(TextDeliveryPlan.prefersClipboard(bundleID: "org.new.chat", electron: true))
        XCTAssertFalse(TextDeliveryPlan.prefersClipboard(bundleID: "com.apple.TextEdit"))
        XCTAssertFalse(TextDeliveryPlan.prefersClipboard(bundleID: "com.apple.Notes"))
    }

    func testClaudeShowsBubbleAndDeliversOnceWithNoPartialWrites() async throws {
        let (state, mocks) = AppState.makeTestState()
        let previous = (state.writesLive, state.autoSendMode, state.overlayStyle)
        defer { (state.writesLive, state.autoSendMode, state.overlayStyle) = previous }
        state.writesLive = true
        state.autoSendMode = .off
        state.overlayStyle = .minimal
        mocks.frontmostAppResolver.frontmostApp = claude
        mocks.transcriber.loadedModelName = ModelSize.parakeetV3.rawValue
        mocks.audioEngine.stopRecordingResult = Array(repeating: 0.2, count: 16_000)
        mocks.transcriber.mockTranscriptionResult = VocaTranscription(
            text: "Grüße aus München.", duration: 0.1, detectedLanguage: "de", audioLengthSeconds: 1, modelUsed: .parakeetV3
        )
        await state.startRecording()
        let field = Field()
        state.liveField = LiveDictationField(access: field, before: "", after: "", pasteAtEnd: true)
        let partial = try XCTUnwrap(mocks.transcriber.streamingPartialHandler)
        for step in ["Grüße", "Grüße aus München"] {
            partial(step)
            for _ in 0..<100 where mocks.cursorOverlay.lastTranscript != step { await Task.yield() }
            XCTAssertEqual(mocks.cursorOverlay.lastTranscript, step)
            XCTAssertEqual(mocks.textInjector.injectCallCount, 0)
        }
        await state.stopRecordingAndTranscribe()
        XCTAssertEqual(field.edits, 0)
        XCTAssertEqual(mocks.textInjector.injectCallCount, 1)
        XCTAssertTrue(mocks.textInjector.lastInjectedText?.contains("München") == true)
        XCTAssertEqual(mocks.textInjector.lastDeliveryOptions?.prefersClipboard, true)
        XCTAssertEqual(mocks.textInjector.lastDeliveryOptions?.pressesReturn, false)
        XCTAssertNil(state.heldOutput)
    }

    func testChangedAppDuringSpeechNeverReceivesLiveDictation() async {
        let (state, mocks) = AppState.makeTestState()
        let original = state.writesLive
        defer { state.writesLive = original }
        state.writesLive = true
        mocks.frontmostAppResolver.frontmostApp = claude
        mocks.audioEngine.stopRecordingResult = Array(repeating: 0.2, count: 16_000)
        mocks.transcriber.mockTranscriptionResult = VocaTranscription(
            text: "Privat.", duration: 0.1, detectedLanguage: "de", audioLengthSeconds: 1, modelUsed: .parakeetV3
        )
        await state.startRecording()
        mocks.frontmostAppResolver.frontmostApp = RunningAppSnapshot(displayName: "Mail", bundleIdentifier: "com.apple.mail")
        await state.stopRecordingAndTranscribe()
        XCTAssertEqual(mocks.textInjector.injectCallCount, 0)
        XCTAssertNotNil(state.heldOutput)
    }

    func testPreviewOnlyProtectsFocusAndManualEdits() {
        for change in 0...2 {
            let field = Field()
            let session = LiveDictationField(access: field, before: "", after: "", pasteAtEnd: true)
            session.preview("Entwurf")
            if change == 0 { field.focused = false }
            if change == 1 { field.text = "neuer Text" }
            if change == 2 { field.caret = 1 }
            XCTAssertEqual(session.finish("Fertig"), .held)
            XCTAssertEqual(field.edits, 0)
        }
    }

    func testDelayedReadbackConfirmsDraftBeforeFinalSuffix() {
        let field = Field()
        field.delayFirstRead = true
        let session = LiveDictationField(access: field, before: "", after: "")
        session.preview("Hallo")
        XCTAssertTrue(session.showsBubble)
        XCTAssertEqual(session.finish("Hallo Welt"), .delivered)
        XCTAssertEqual(field.text, "Hallo Welt")
        XCTAssertEqual(field.edits, 2)
    }

    func testDelayedReadbackNeverOverwritesUserChanges() {
        let field = Field()
        field.delayFirstRead = true
        let session = LiveDictationField(access: field, before: "", after: "")
        session.preview("Hallo")
        field.text = "Hilfe"
        XCTAssertEqual(session.finish("Hallo Welt"), .held)
        XCTAssertEqual(field.text, "Hilfe")
        XCTAssertEqual(field.edits, 1)
    }

    func testMultilinePasteSkipsMisleadingAXSuccessAndRestoresClipboard() async {
        let board = NSPasteboard(name: .init("com.vocamac.tests.\(UUID())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("vorher", forType: .string)
        var pasted: [String] = []
        let injector = TextInjector(
            pasteboard: board, accessibilityTrustedOverride: true,
            accessibilityInjectionOverride: { _ in
                XCTFail("AX must never receive a web-editor write")
                return true
            },
            pasteActionOverride: { pasted.append(board.string(forType: .string) ?? "") },
            frontmostPIDProvider: { 123 },
            typeTextOverride: { _ in XCTFail("No duplicate typing") },
            returnKeyOverride: { XCTFail("Never send") }, secureInputProvider: { false }
        )
        let text = "Erste Zeile\nZweite Zeile 👋"
        injector.inject(text: text, preserveClipboard: true, options: TextDeliveryOptions(prefersClipboard: true))
        await TextInjector.waitForInjectionQueueIdleForTesting()
        XCTAssertEqual(pasted, [text])
        XCTAssertEqual(board.string(forType: .string), "vorher")
    }
}
