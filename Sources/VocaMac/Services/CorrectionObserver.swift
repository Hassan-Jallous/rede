// CorrectionObserver.swift
// VocaMac
//
// A session follows the dictation through edits, ending on Send, a change
// of editor or document, an app switch or an explicit cancellation.

import AppKit
import Foundation

@MainActor
protocol CorrectionObserving: AnyObject {
    /// Called on the main actor with any corrections found.
    var onCorrections: (([CorrectionLearner.Correction]) -> Void)? { get set }
    /// Called on the main actor with each dictation read back, edited or not,
    /// before `onCorrections`.
    var onEdit: ((DictationEditObservation) -> Void)? { get set }
    /// Start watching the field `text` was just typed into.
    /// - Parameters:
    ///   - language: The dictation's language, stamped on each correction
    ///     found in it.
    ///   - historyID: The dictation's History entry, passed back in `onEdit`.
    ///   - app: The app it was typed into, passed back in `onEdit`.
    func observe(
        insertedText text: String, processID: pid_t, language: String?,
        historyID: UUID?, app: RunningAppSnapshot?,
        isKnownWord: @escaping @MainActor @Sendable (String) -> Bool
    )
    /// Recheck without closing a message the next dictation may extend.
    func checkpoint()
    func draftAbbreviations() -> [CorrectionLearner.Correction]
    func flush()
    func cancel()
}

extension CorrectionObserving {
    func draftAbbreviations() -> [CorrectionLearner.Correction] { [] }
}

@MainActor
final class CorrectionObserver: CorrectionObserving {
    var onCorrections: (([CorrectionLearner.Correction]) -> Void)?
    var onEdit: ((DictationEditObservation) -> Void)?
    private let makeField: (pid_t) -> CorrectionFieldReading
    private let enabled: () -> Bool
    private var field: CorrectionFieldReading?
    private var pid: pid_t?
    private var app: RunningAppSnapshot?
    private var isKnown: (@MainActor @Sendable (String) -> Bool)?
    private var draft = CorrectionDraft()
    private var pending: (text: String, language: String?, historyID: UUID?)?
    private var reading = false
    private var anotherRead = false
    private var deliveryStart = ContinuousClock.now
    private var failures = 0
    private var wake: Task<Void, Never>?
    private var generation = UUID()

    init(
        makeField: @escaping @MainActor (pid_t) -> CorrectionFieldReading = { CorrectionField(pid: $0) },
        enabled: @escaping () -> Bool = {
            UserDefaults.standard.string(forKey: PreferenceKey.learnCorrectionsMode) != LearnCorrectionsMode.off.rawValue
        }
    ) {
        self.makeField = makeField
        self.enabled = enabled
    }

    func observe(
        insertedText text: String, processID: pid_t, language: String?,
        historyID: UUID?, app: RunningAppSnapshot?,
        isKnownWord: @escaping @MainActor @Sendable (String) -> Bool
    ) {
        guard enabled() else { cancel(); return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let pid, pid != processID { flush() }
        if field == nil {
            let source = makeField(processID)
            field = source
            pid = processID
            self.app = app
            let token = generation
            source.signal = { [weak self] ended in
                guard let self, token == self.generation else { return }
                if ended { self.flush() } else { self.checkpoint() }
            }
        }
        isKnown = isKnownWord
        pending = (text, language, historyID)
        deliveryStart = .now
        failures = 0
        checkpoint()
    }

    /// AX may emit both a value and a selection change for the same edit.
    /// Start immediately, but never build up a backlog behind a slow app.
    func checkpoint() {
        guard let field else { return }
        guard enabled() else { cancel(); return }
        guard !reading else { anotherRead = true; return }
        wake?.cancel()
        wake = nil
        let token = generation
        reading = true
        Task { @MainActor [weak self] in
            guard self?.generation == token else { return }
            let sample = await field.sample()
            guard let self, self.generation == token else { return }
            self.reading = false
            guard self.enabled() else { self.cancel(); return }
            self.apply(sample)
            guard self.generation == token else { return }
            if self.anotherRead {
                self.anotherRead = false
                self.checkpoint()
            } else {
                self.scheduleNextCheck()
            }
        }
    }

    private func apply(_ sample: CorrectionSample) {
        switch sample {
        case .left:
            flush()
        case .unavailable:
            failures += 1
            if !draft.isEmpty && failures >= 2 { flush() }
        case .value(let text, let caret):
            failures = 0
            guard draft.update(text) else {
                flush()
                return
            }
            if let pending, draft.attach(
                pending.text, caret: caret, historyID: pending.historyID, language: pending.language
            ) {
                self.pending = nil
                VocaLogger.debug(.dictionary, "Tracking dictated span until the editor changes")
            }
        }
    }

    /// Only the initial delivery is asynchronous (especially key-by-key
    /// delivery). Retry briefly until the whole dictated text is visible.
    /// Once attached, AX events drive updates. A slow watchdog detects
    /// closed tabs and silent controls that post no notifications.
    private func scheduleNextCheck() {
        var milliseconds = 5_000
        if pending != nil {
            let elapsed = deliveryStart.duration(to: .now)
            if elapsed < .seconds(4) {
                milliseconds = elapsed < .milliseconds(400) ? 50 : 220
            } else {
                pending = nil
                if draft.isEmpty {
                    VocaLogger.info(.dictionary, "No readable dictated span. Stopped checking this field.")
                    cancel()
                    return
                }
            }
        }
        let token = generation
        wake = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(milliseconds)) } catch { return }
            guard self?.generation == token else { return }
            self?.checkpoint()
        }
    }

    // A subsequent dictation can use the last visible correction immediately.
    // Persist only on flush, so Undo before sending still retracts the fix.
    func draftAbbreviations() -> [CorrectionLearner.Correction] {
        guard field != nil, enabled(), !draft.isEmpty, let isKnown else { return [] }
        return draft.results(app: app, isKnownWord: isKnown)
            .flatMap(\.corrections)
            .filter { AbbreviationCorrection.matches($0.heard, $0.corrected) }
    }

    func flush() {
        guard field != nil, enabled(), let isKnown else { cancel(); return }
        let completed = draft
        let target = app
        cancel()
        var fixes: [CorrectionLearner.Correction] = []
        for result in completed.results(app: target, isKnownWord: isKnown) {
            onEdit?(result.edit)
            for fix in result.corrections where !fixes.contains(fix) { fixes.append(fix) }
        }
        guard !fixes.isEmpty else { return }
        VocaLogger.info(.dictionary, "Noticed \(fixes.count) correction(s) to dictated text")
        onCorrections?(fixes)
    }

    func cancel() {
        generation = UUID()
        wake?.cancel()
        wake = nil
        field?.stop()
        field = nil
        pid = nil
        app = nil
        isKnown = nil
        draft = CorrectionDraft()
        pending = nil
        reading = false
        anotherRead = false
        failures = 0
    }
}
