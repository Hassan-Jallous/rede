import XCTest
@testable import VocaMac

@MainActor
final class AbbreviationCorrectionTests: XCTestCase {
    private func fixes(_ original: String, _ revised: String, known: Bool = true) -> [CorrectionLearner.Correction] {
        CorrectionLearner.corrections(inserted: original, before: original, after: revised, isKnownWord: { _ in known })
    }

    private func apply(_ text: String, to state: AppState, useDraft: Bool = false) -> String {
        DictionaryCorrector.correct(
            text, context: state.dictionaryContext(contextTerms: [], language: "de", useDraft: useDraft),
            allowIdentifierJoins: false
        ).text
    }

    func testAcronymInGermanSentenceAndEquivalentInitials() {
        XCTAssertEqual(fixes("Meta KP prüfen.", "Meta CAPI prüfen."), [.init(heard: "KP", corrected: "CAPI")])
        XCTAssertEqual(fixes("KP", "CAPI").count, 1)
        XCTAssertEqual(fixes("K P", "CAPI").count, 1)
        XCTAssertEqual(fixes("Das war KP.", "Das war capi.", known: false).count, 1)
        XCTAssertEqual(fixes("SDK", "SODEK").count, 1)
        XCTAssertFalse(AbbreviationCorrection.matches("IN", "EINE"))
        XCTAssertFalse(AbbreviationCorrection.matches("KP", "KPI2"))
        XCTAssertTrue(fixes("120", "12,30").isEmpty)
        XCTAssertTrue(fixes("550", "750").isEmpty)
        XCTAssertTrue(fixes("KP", "META").isEmpty)
        XCTAssertTrue(fixes("kp", "Kappe").isEmpty)
        XCTAssertTrue(fixes("Wir machen KP.", "Wir machen diese Kampagne besser.").isEmpty)
    }

    func testOneEditThenNextDictationAndReload() async throws {
        let (state, _) = AppState.makeTestState()
        state.learnCorrectionsMode = .automatic
        state.isKnownWord = { _, _ in true }
        let observed = fixes("Wir verwenden KP.", "Wir verwenden CAPI.")
        state.receiveCorrections(observed)
        state.receiveCorrections(observed)
        XCTAssertEqual(state.vocabularyTerms, ["CAPI"])
        XCTAssertEqual(state.wordReplacements.count, 1)
        XCTAssertEqual(state.wordReplacements.first?.heardForms, ["KP"])
        XCTAssertEqual(state.wordReplacements.first?.replacement, "CAPI")
        XCTAssertTrue(state.dictionarySuggestions.isEmpty)
        let stored = try XCTUnwrap(state.userDefaultsStore.data(forKey: PreferenceKey.wordReplacements))
        XCTAssertEqual(try JSONDecoder().decode([WordReplacement].self, from: stored), state.wordReplacements)
        let (reopened, mocks) = AppState.makeTestState()
        XCTAssertEqual(apply("KP, kp und Kp. KPI, KPIs, SKP, KP123.", to: reopened),
                       "CAPI, CAPI und CAPI. KPI, KPIs, SKP, KP123.")
        XCTAssertEqual(apply("capi und CAPI", to: reopened), "CAPI und CAPI")
        mocks.frontmostAppResolver.frontmostApp = RunningAppSnapshot(displayName: "Claude", bundleIdentifier: "com.anthropic.claudefordesktop")
        mocks.audioEngine.stopRecordingResult = Array(repeating: 0.2, count: 16_000)
        mocks.transcriber.mockTranscriptionResult = VocaTranscription(
            text: "Die KP ist aktiv.", duration: 0.1, detectedLanguage: "de", audioLengthSeconds: 1, modelUsed: .parakeetV3
        )
        await reopened.startRecording()
        await reopened.stopRecordingAndTranscribe()
        let output = try XCTUnwrap(mocks.textInjector.lastInjectedText)
        XCTAssertTrue(output.contains("CAPI"))
        XCTAssertFalse(output.contains(" KP "))
        XCTAssertEqual(mocks.textInjector.injectCallCount, 1)
    }

    func testExistingTermCanGainAliasAndUndoOnlyRemovesAlias() throws {
        let (state, mocks) = AppState.makeTestState()
        state.addVocabularyTerm("CAPI")
        state.addWordReplacement(heard: "Ka Pi", replacement: "CAPI")
        let edit = fixes("KP", "CAPI")
        state.receiveCorrections(edit)
        XCTAssertEqual(state.wordReplacements.first?.heardForms, ["Ka Pi", "KP"])
        try XCTUnwrap(mocks.cursorOverlay.learnedUndo)()
        XCTAssertEqual(state.wordReplacements.first?.heardForms, ["Ka Pi"])
        XCTAssertEqual(state.vocabularyTerms, ["CAPI"])
        state.receiveCorrections(edit)
        XCTAssertEqual(state.wordReplacements.first?.heardForms, ["Ka Pi"])
    }

    func testConflictsAndLearningModes() {
        let (state, _) = AppState.makeTestState()
        let edit = fixes("KP", "CAPI")
        state.learnCorrectionsMode = .off
        state.receiveCorrections(edit)
        XCTAssertTrue(state.dictionarySuggestions.isEmpty)
        state.learnCorrectionsMode = .suggest
        state.receiveCorrections(edit)
        XCTAssertEqual(state.dictionarySuggestions.map(\.heard), ["KP"])
        XCTAssertTrue(state.wordReplacements.isEmpty)
        state.learnCorrectionsMode = .automatic
        state.addWordReplacement(heard: "kp", replacement: "Kundenportal")
        state.receiveCorrections(edit)
        XCTAssertEqual(apply("KP", to: state), "Kundenportal")
        XCTAssertEqual(state.wordReplacements.count, 1)
    }

    func testOneWordReplacedCharacterByCharacter() {
        var draft = CorrectionDraft()
        XCTAssertTrue(draft.update("KP."))
        XCTAssertTrue(draft.attach("KP.", caret: 3, historyID: nil, language: "de"))
        for edit in ["C.", "CA.", "CAP.", "CAPI."] {
            XCTAssertTrue(draft.update(edit))
        }
        XCTAssertEqual(draft.results(app: nil, isKnownWord: { _ in true }).flatMap(\.corrections),
                       [.init(heard: "KP", corrected: "CAPI", language: "de")])
    }
}
