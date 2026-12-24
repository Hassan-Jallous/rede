import Foundation

/// One editor, potentially containing several dictations. Only the latest
/// field value is needed in memory to adjust the offsets after each edit.
/// No intermediate versions, other parts of the document or keystrokes
/// are sent to the dictionary or the history store.
struct CorrectionDraft {
    struct Span {
        let original: String
        let preceding: Character?
        let historyID: UUID?
        let language: String?
        var range: Range<Int>
        var replacingFirstWord = false
        var replacingLastWord = false
    }

    private(set) var spans: [Span] = []
    private var value: [Character] = []

    var isEmpty: Bool { spans.isEmpty }

    /// Web editors swap spaces for no-break spaces as text is edited.
    /// One character for one, so offsets and the caret stay valid.
    private static func characters(_ text: String) -> [Character] {
        text.map { $0 == "\u{00A0}" || $0 == "\u{202F}" ? " " : $0 }
    }

    /// Whether a field still shows exactly what was last read. Only then may
    /// a session carry on in an editor the app has recreated.
    func shows(_ text: String) -> Bool { !isEmpty && Self.characters(text) == value }

    /// A cleared editor (including Send), or a wholesale document replacement,
    /// ends this session. Keep the last state we know belongs to the old field.
    @discardableResult
    mutating func update(_ text: String) -> Bool {
        let next = Self.characters(text)
        if spans.isEmpty {
            value = next
            return true
        }
        guard next.contains(where: { !$0.isWhitespace && $0 != "\u{200B}" }) else { return false }
        guard next != value else { return true }
        var start = 0
        let shorter = min(value.count, next.count)
        while start < shorter && value[start] == next[start] { start += 1 }
        var tail = 0
        while tail < shorter - start && value[value.count - tail - 1] == next[next.count - tail - 1] {
            tail += 1
        }
        let old = start..<(value.count - tail)
        let new = start..<(next.count - tail)
        let delta = new.count - old.count
        var adjusted: [Span] = []
        for var span in spans {
            let range = span.range
            if old.isEmpty, start == range.lowerBound, span.replacingFirstWord, next[new].allSatisfy(\.isLetter) {
                span.range = start..<(range.upperBound + delta)
                span.replacingFirstWord = false
            } else if old.upperBound <= range.lowerBound {
                span.range = (range.lowerBound + delta)..<(range.upperBound + delta)
            } else if old.lowerBound >= range.upperBound {
                // A final letter added to a name, not a new sentence the user typed.
                if old.isEmpty, start == range.upperBound, start > 0,
                   value[start - 1].isLetter || span.replacingLastWord, next[new].allSatisfy(\.isLetter) {
                    span.range = range.lowerBound..<(range.upperBound + delta)
                    span.replacingLastWord = false
                }
            } else if old.lowerBound >= range.lowerBound && old.upperBound <= range.upperBound {
                let end = range.upperBound + delta
                guard end > range.lowerBound else { continue }
                let changed = range.lowerBound..<end
                // A different note may reuse the very same AX text area.
                if old.count > range.count / 2,
                   !Self.related(String(next[changed]), to: span.original),
                   !AbbreviationCorrection.isPartial(span.original, String(next[changed])) { continue }
                span.replacingFirstWord = old.lowerBound == range.lowerBound && new.isEmpty
                span.replacingLastWord = old.upperBound == range.upperBound && new.isEmpty
                span.range = changed
            } else {
                // An edit spans the boundary. Never fold a neighbouring
                // paragraph into a dictation or attribute it to this user.
                continue
            }
            adjusted.append(span)
        }
        guard !adjusted.isEmpty else { return false }
        spans = adjusted
        value = next
        return true
    }

    /// Called only after the injected text actually appears in the field.
    mutating func attach(
        _ inserted: String, caret: Int?, historyID: UUID?, language: String?
    ) -> Bool {
        let original = String(Self.characters(inserted)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty,
              let range = CorrectionLearner.locate(Array(original), in: value, caretLocation: caret),
              !spans.contains(where: { $0.range.overlaps(range) }) else { return false }
        let preceding = value[..<range.lowerBound].last { $0 != " " && $0 != "\t" }
        spans.append(Span(original: original, preceding: preceding, historyID: historyID, language: language, range: range))
        return true
    }

    private static func related(_ text: String, to original: String) -> Bool {
        // Bound the edit-distance work for long unbroken strings.
        if text == original { return true }
        guard text.utf8.count <= original.utf8.count * 3 + 80 else { return false }
        if original.count > 512 && original.split(whereSeparator: \.isWhitespace).count < 4 { return false }
        return AbbreviationCorrection.matches(original, text)
            || DictationEditReader.isStillDictation(text, of: original)
    }

    struct Result {
        let edit: DictationEditObservation
        let corrections: [CorrectionLearner.Correction]
    }

    /// Extract spelling fixes once from the final version. Undoing an edit
    /// before sending removes it, and unfinished spellings never accumulate.
    func results(app: RunningAppSnapshot?, isKnownWord: (String) -> Bool) -> [Result] {
        spans.compactMap { span in
            let edited = String(value[span.range]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.related(edited, to: span.original) else { return nil }
            let edit = DictationEditObservation(
                inserted: span.original, editedText: edited, precedingCharacter: span.preceding,
                historyID: span.historyID, app: app
            )
            let prefix = span.preceding.map { String($0) + " " } ?? ""
            let fixes = CorrectionLearner.corrections(
                inserted: span.original, before: prefix + span.original, after: prefix + edited,
                isKnownWord: isKnownWord
            ).map { CorrectionLearner.Correction(heard: $0.heard, corrected: $0.corrected, language: span.language) }
            return Result(edit: edit, corrections: fixes)
        }
    }
}
