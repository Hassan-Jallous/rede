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
    private var pending: Delivery?
    private var reading = false
    private var anotherRead = false
    private var deliveryStart = ContinuousClock.now
    /// Since when the followed field has not been readable or in focus.
    private var lostSince: ContinuousClock.Instant?
    private var lostReason = "unavailable"
    /// The field was swapped for the one now in focus. Accept it only if it
    /// shows the same text.
    private var rebinding = false
    /// What the looks at the field found while waiting for a dictation to
    /// appear. Counts only, for the log.
    private var seen = (other: 0, empty: 0, unavailable: 0, moved: 0)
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
        if let pid, pid != processID { finish("app") }
        begin(Delivery(
            text: text, processID: processID, language: language,
            historyID: historyID, app: app, isKnownWord: isKnownWord
        ))
    }

    private struct Delivery {
        let text: String
        let processID: pid_t
        let language: String?
        let historyID: UUID?
        let app: RunningAppSnapshot?
        let isKnownWord: @MainActor @Sendable (String) -> Bool
    }

    private func begin(_ delivery: Delivery) {
        if field == nil {
            let source = makeField(delivery.processID)
            field = source
            pid = delivery.processID
            app = delivery.app
            let token = generation
            source.signal = { [weak self] ended in
                guard let self, token == self.generation else { return }
                if ended { self.finish("switched") } else { self.checkpoint() }
            }
        }
        isKnown = delivery.isKnownWord
        pending = delivery
        deliveryStart = .now
        seen = (0, 0, 0, 0)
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
        if pending != nil {
            switch sample {
            case .value(let text, _):
                if text.allSatisfy(\.isWhitespace) { seen.empty += 1 } else { seen.other += 1 }
            case .unavailable: seen.unavailable += 1
            case .moved: seen.moved += 1
            case .left: break
            }
        }
        switch sample {
        case .left:
            finish("left")
        case .unavailable:
            lost("unavailable")
        case .moved(let reason):
            lost(reason)
            // Before the text has appeared there is nothing to mix up: attaching
            // needs the whole dictation in the field. After that, the field
            // must show the text last read.
            field?.rebind()
            rebinding = !draft.isEmpty
        case .value(let text, let caret):
            if rebinding {
                guard draft.shows(text) else {
                    // A different field. Look once more for the old text
                    // until the time allowed is up.
                    lost("other_field")
                    field?.rebind()
                    return
                }
                rebinding = false
            }
            lostSince = nil
            guard draft.update(text) else {
                finish("cleared")
                return
            }
            if let pending, draft.attach(
                pending.text, caret: caret, historyID: pending.historyID, language: pending.language
            ) {
                self.pending = nil
                let waited = Int(deliveryStart.duration(to: .now) / .milliseconds(1))
                VocaLogger.info(.dictionary, "Following dictated text after \(waited) ms")
            }
        }
    }

    /// Note a failed look at the field, and give up on an attached draft once
    /// it has been gone too long. What was last read still counts.
    private func lost(_ reason: String) {
        lostReason = reason
        let since = lostSince ?? .now
        lostSince = since
        guard !draft.isEmpty else { return }
        let patience: Duration = reason == "unavailable" ? .seconds(10) : .milliseconds(1_200)
        if since.duration(to: .now) >= patience { finish(reason) }
    }

    /// Only the initial delivery is asynchronous (especially key-by-key
    /// delivery). Retry briefly until the whole dictated text is visible.
    /// Once attached, AX events drive updates. A slow watchdog detects
    /// closed tabs and silent controls that post no notifications.
    private func scheduleNextCheck() {
        var milliseconds = lostSince == nil ? 5_000 : 300
        if pending != nil {
            let elapsed = deliveryStart.duration(to: .now)
            if elapsed < .seconds(8) {
                milliseconds = elapsed < .milliseconds(400) ? 50 : 220
            } else {
                pending = nil
                let reason = lostSince == nil ? "text_not_found" : lostReason
                VocaLogger.info(.dictionary, "Could not follow dictated text. reason=\(tag: reason) other=\(seen.other) empty=\(seen.empty) unavailable=\(seen.unavailable) moved=\(seen.moved)")
                if draft.isEmpty {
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

    func flush() { finish("flush") }

    private func finish(_ reason: String) {
        guard field != nil, enabled(), let isKnown else { cancel(); return }
        let completed = draft
        let target = app
        // The old message was sent and the next dictation is already on its
        // way into the same field. It needs a session of its own.
        let next = reason == "cleared" || (!completed.isEmpty && !["left", "switched", "app", "flush"].contains(reason))
            ? pending : nil
        if pending != nil, next == nil {
            VocaLogger.info(.dictionary, "Could not follow dictated text. reason=\(tag: reason) other=\(seen.other) empty=\(seen.empty) unavailable=\(seen.unavailable) moved=\(seen.moved)")
        }
        cancel()
        var fixes: [CorrectionLearner.Correction] = []
        for result in completed.results(app: target, isKnownWord: isKnown) {
            onEdit?(result.edit)
            for fix in result.corrections where !fixes.contains(fix) { fixes.append(fix) }
        }
        if !completed.isEmpty {
            VocaLogger.info(.dictionary, "Finished with dictated text. reason=\(tag: reason) corrections=\(fixes.count)")
        }
        if !fixes.isEmpty { onCorrections?(fixes) }
        if let next { begin(next) }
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
        lostSince = nil
        rebinding = false
    }
}
