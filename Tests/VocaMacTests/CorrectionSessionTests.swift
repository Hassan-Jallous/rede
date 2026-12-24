import XCTest
@testable import VocaMac

@MainActor
final class CorrectionSessionTests: XCTestCase {
    private final class Field: CorrectionFieldReading {
        var signal: ((Bool) -> Void)?
        var reading: CorrectionSample = .unavailable
        var stopped = false
        var samples = 0
        var waiting = false
        var suspended: CheckedContinuation<CorrectionSample, Never>?
        func sample() async -> CorrectionSample {
            samples += 1
            if waiting { return await withCheckedContinuation { suspended = $0 } }
            return reading
        }
        var rebinds = 0
        func rebind() { rebinds += 1 }
        func stop() { stopped = true; signal = nil }
    }

    @MainActor private final class Session {
        let field = Field()
        let observer: CorrectionObserver
        var fixes: [String] = []
        var edits: [String] = []

        init() {
            let source = field
            observer = CorrectionObserver(makeField: { _ in source }, enabled: { true })
            observer.onCorrections = { [weak self] in self?.fixes += $0.map(\.corrected) }
            observer.onEdit = { [weak self] in
                if let text = $0.editedText { self?.edits.append(text) }
            }
        }

        func attach(_ text: String, in value: String? = nil) async {
            let shown = value ?? text
            let count = field.samples
            field.reading = .value(shown, caret: shown.count)
            observer.observe(
                insertedText: text, processID: 123, language: "de", historyID: UUID(),
                app: RunningAppSnapshot(displayName: "Editor"), isKnownWord: { _ in false }
            )
            await waitForRead(count)
        }

        func change(_ text: String) async {
            let count = field.samples
            field.reading = .value(text, caret: text.count)
            field.signal?(false)
            await waitForRead(count)
        }

        func waitForRead(_ count: Int) async {
            for _ in 0..<200 where field.samples == count { await Task.yield() }
            XCTAssertGreaterThan(field.samples, count)
        }
    }

    func testOrdinaryWordDoesNotBecomeGlobalReplacement() async {
        let (state, _) = AppState.makeTestState()
        let known: (String) -> Bool = { $0 == "steuer" }
        state.isKnownWord = { word, _ in known(word.lowercased()) }
        state.learnCorrectionsMode = .automatic
        let corrections = CorrectionLearner.corrections(
            inserted: "Die Rechnung für Steuer.", before: "Die Rechnung für Steuer.",
            after: "Die Rechnung für Stoir.", isKnownWord: known
        )
        XCTAssertEqual(corrections.map(\.corrected), ["Stoir"])
        state._receiveCorrectionsForTesting(corrections)
        XCTAssertTrue(state.vocabularyTerms.contains("Stoir"))
        XCTAssertFalse(state.wordReplacements.contains { $0.heard == "Steuer" })
    }

    func testNoReadIfDisabled() async {
        let field = Field()
        let observer = CorrectionObserver(makeField: { _ in field }, enabled: { false })
        observer.observe(insertedText: "Name", processID: 1, language: "de", historyID: nil, app: nil, isKnownWord: { _ in true })
        await Task.yield()
        XCTAssertEqual(field.samples, 0)
        XCTAssertNil(field.signal)
    }

    func testLateCorrectionWhileStillFocused() async throws {
        let s = Session()
        await s.attach("Jetzt git hub öffnen")
        try await Task.sleep(for: .seconds(21))
        XCTAssertFalse(s.field.stopped)
        await s.change("Jetzt GitHub öffnen")
        s.observer.flush()
        XCTAssertEqual(s.fixes, ["GitHub"])
    }

    func testAcronymWorksInSameDraftAndCommitsOnlyOnSend() async {
        let session = Session()
        let (state, _) = AppState.makeTestState(correctionObserver: session.observer)
        state.learnCorrectionsMode = .automatic
        await session.attach("Aktiviere KP.")
        await session.change("Aktiviere CAPI.")
        let provisional = state.dictionaryContext(contextTerms: [], language: "de", useDraft: true)
        XCTAssertEqual(DictionaryCorrector.correct("KP läuft.", context: provisional, allowIdentifierJoins: false).text, "CAPI läuft.")
        XCTAssertTrue(state.wordReplacements.isEmpty)
        await session.change("Aktiviere KP.")
        XCTAssertTrue(state.dictionaryContext(contextTerms: [], language: "de", useDraft: true).replacements.isEmpty)
        await session.change("Aktiviere CAPI.")
        await session.change("")
        XCTAssertEqual(state.wordReplacements.first?.heard, "KP")
        XCTAssertEqual(state.wordReplacements.first?.replacement, "CAPI")
        XCTAssertEqual(state.vocabularyTerms, ["CAPI"])
    }

    func testClearOnSendUsesLastEditNotEmptyField() async {
        let s = Session()
        await s.attach("Wir benutzen Superbase.")
        for word in ["S", "Sup", "Supa", "Supabase"] { await s.change("Wir benutzen \(word).") }
        XCTAssertTrue(s.fixes.isEmpty)
        await s.change("")
        XCTAssertEqual(s.fixes, ["Supabase"])
        XCTAssertEqual(s.edits, ["Wir benutzen Supabase."])
        XCTAssertTrue(s.field.stopped)
    }

    func testSwitchNoteUsesCachedTextAndDoesNotReadOtherNote() async {
        let s = Session()
        await s.attach("Jetzt git hub öffnen")
        await s.change("Jetzt GitHub öffnen")
        s.field.reading = .value("Anderes Dokument", caret: 0)
        let count = s.field.samples
        let stale = s.field.signal
        s.field.signal?(true)
        stale?(false)
        s.observer.flush()
        XCTAssertEqual(s.fixes, ["GitHub"])
        XCTAssertEqual(s.field.samples, count)
        XCTAssertTrue(s.field.stopped)
    }

    func testSendThenNewMessageInReusedEditor() async {
        let s = Session()
        await s.attach("Hallo Namratha.")
        await s.change("Hallo Namrata.")
        await s.change("Nächste Nachricht ohne Bezug")
        XCTAssertEqual(s.fixes, ["Namrata"])
        XCTAssertTrue(s.field.stopped)
    }

    func testUndoDoesNotTeachTemporaryName() async {
        let s = Session()
        await s.attach("Mit git hub")
        await s.change("Mit GitHub")
        await s.change("Mit git hub")
        s.field.signal?(true)
        XCTAssertTrue(s.fixes.isEmpty)
    }

    func testTwoDictationsStayEditableInOneNote() async {
        let s = Session()
        await s.attach("Heute git hub prüfen.")
        s.observer.checkpoint()
        await Task.yield()
        await s.attach("Mit Superbase.", in: "Heute git hub prüfen. Mit Superbase.")
        await s.change("Heute GitHub prüfen. Mit Superbase.")
        await s.change("Heute GitHub prüfen. Mit Supabase.")
        s.observer.flush()
        XCTAssertEqual(s.fixes, ["GitHub", "Supabase"])
        XCTAssertEqual(s.edits, ["Heute GitHub prüfen.", "Mit Supabase."])
    }

    func testTwoFixesFarApartAndUnrelatedTypingOutsideSpan() async {
        let s = Session()
        let middle = " in einer längeren Nachricht mit mehreren Sätzen und weiteren Wörtern am Anfang und am Ende mit "
        let original = "Mit git hub" + middle + "Superbase."
        let corrected = "Mit GitHub" + middle + "Supabase."
        await s.attach(original, in: "Titel\n" + original)
        await s.change("Neuer Titel\n" + original)
        await s.change("Neuer Titel\nMit GitHub" + middle + "Superbase.")
        await s.change("Neuer Titel\n" + corrected)
        await s.change("Neuer Titel\n" + corrected + " Noch ein eigener Satz.")
        s.observer.flush()
        XCTAssertEqual(s.fixes, ["GitHub", "Supabase"])
        XCTAssertEqual(s.edits, [corrected])
    }

    func testReplaceFinalWordByDeletingThenTyping() async {
        let s = Session()
        await s.attach("Wir benutzen heute Superbase")
        await s.change("Wir benutzen heute ")
        await s.change("Wir benutzen heute S")
        await s.change("Wir benutzen heute Supabase")
        s.observer.flush()
        XCTAssertEqual(s.fixes, ["Supabase"])
    }

    func testSwitchOffOrDiscardDoesNotPersist() async {
        let s = Session()
        await s.attach("Mit git hub")
        await s.change("Mit GitHub")
        s.observer.cancel()
        s.observer.flush()
        XCTAssertTrue(s.fixes.isEmpty)
        XCTAssertTrue(s.edits.isEmpty)
        XCTAssertTrue(s.field.stopped)
    }

    func testEarlyEventsDuringSlowInsertion() async {
        let s = Session()
        await s.attach("Heute Superbase prüfen.", in: "Heute")
        for _ in 0..<12 { await s.change("Heute Super") }
        await s.change("Heute Superbase prüfen.")
        await s.change("Heute Supabase prüfen.")
        await s.change("")
        XCTAssertEqual(s.fixes, ["Supabase"])
    }

    func testFocusChangeDuringReadDropsLateResult() async {
        let s = Session()
        await s.attach("Mit git hub")
        s.field.waiting = true
        s.field.signal?(false)
        for _ in 0..<100 where s.field.suspended == nil { await Task.yield() }
        XCTAssertNotNil(s.field.suspended)
        s.field.signal?(true)
        s.field.suspended?.resume(returning: .value("Mit GitHub", caret: 10))
        await Task.yield()
        XCTAssertTrue(s.fixes.isEmpty)
    }

    // MARK: - Chromium apps that lose the field for a moment

    private func dictate(_ session: Session, _ text: String, first: CorrectionSample) async {
        let count = session.field.samples
        session.field.reading = first
        session.observer.observe(
            insertedText: text, processID: 123, language: "de", historyID: UUID(),
            app: RunningAppSnapshot(displayName: "Editor"), isKnownWord: { _ in false }
        )
        await session.waitForRead(count)
        await Task.yield()
    }

    func testFieldNotReadyRightAfterPasteStillLearns() async throws {
        for first in [CorrectionSample.moved("role_AXWebArea"), .moved("element"), .moved("document"), .unavailable] {
            let s = Session()
            await dictate(s, "Weiter mit Operautern, das geht schneller.", first: first)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertFalse(s.field.stopped)
            await s.change("Weiter mit Operautern, das geht schneller.")
            await s.change("Weiter mit OpenRouter, das geht schneller.")
            await s.change("")
            XCTAssertEqual(s.fixes, ["OpenRouter"])
        }
    }

    func testFocusNotificationWhileWaitingForTextIsNotTheEnd() async throws {
        let s = Session()
        await dictate(s, "Das habe ich mit Open Road gemacht.", first: .value("", caret: 0))
        s.field.signal?(false)
        await s.change("Das habe ich mit Open Road gemacht.")
        await s.change("Das habe ich mit openrouter gemacht.")
        await s.change("")
        XCTAssertEqual(s.fixes, ["openrouter"])
    }

    func testEditorRecreatedWithSameTextKeepsFollowing() async {
        let s = Session()
        await s.attach("Mit Superbase.")
        let count = s.field.samples
        s.field.reading = .moved("element")
        s.field.signal?(false)
        await s.waitForRead(count)
        XCTAssertGreaterThan(s.field.rebinds, 0)
        await s.change("Mit Superbase.")
        await s.change("Mit Supabase.")
        await s.change("")
        XCTAssertEqual(s.fixes, ["Supabase"])
    }

    func testOtherFieldIsNeverTakenForTheDictation() async throws {
        let s = Session()
        await s.attach("Mit Superbase.")
        await s.change("Mit Supabase.")
        let count = s.field.samples
        s.field.reading = .moved("element")
        s.field.signal?(false)
        await s.waitForRead(count)
        await s.change("Mit Supabase und GitHub.")
        try await Task.sleep(for: .milliseconds(1_800))
        XCTAssertTrue(s.field.stopped)
        XCTAssertEqual(s.fixes, ["Supabase"])
        XCTAssertEqual(s.edits, ["Mit Supabase."])
    }

    func testNextDictationSurvivesSendingThePreviousMessage() async {
        let s = Session()
        await s.attach("Hallo Namratha.")
        await s.change("Hallo Namrata.")
        await s.attach("Weiter mit Operautern, das geht schneller.")
        for _ in 0..<50 { await Task.yield() }
        await s.change("Weiter mit OpenRouter, das geht schneller.")
        await s.change("")
        XCTAssertEqual(s.fixes, ["Namrata", "OpenRouter"])
    }

    func testNoBreakSpacesFromWebEditor() async {
        let s = Session()
        await s.attach("Mit Open Rotor weiter.", in: "Mit\u{00A0}Open Rotor weiter.\u{00A0}")
        await s.change("Mit\u{00A0}OpenRouter weiter.\u{00A0}")
        await s.change("")
        XCTAssertEqual(s.fixes, ["OpenRouter"])
    }

    func testGivesUpWhenTextNeverAppears() async throws {
        let s = Session()
        await dictate(s, "Kommt nie an.", first: .moved("role_AXWebArea"))
        try await Task.sleep(for: .milliseconds(8_700))
        XCTAssertTrue(s.field.stopped)
        XCTAssertTrue(s.edits.isEmpty)
    }
}
