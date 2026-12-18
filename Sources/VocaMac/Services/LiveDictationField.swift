// LiveDictationField.swift
// The temporary text belongs to one recording and to exactly one field.
// Never synthesize backspaces or overwrite the value of the entire field.
import AppKit
import ApplicationServices

@MainActor
protocol DictationFieldAccess: AnyObject {
    func matches(_ value: String, selection: NSRange) -> Bool
    func replace(_ range: NSRange, with text: String, expected: String) -> Bool
    var lastMismatch: String? { get }
}

extension DictationFieldAccess {
    var lastMismatch: String? { nil }
}

@MainActor
final class LiveDictationField {
    enum Result { case normal, delivered, held }

    private let access: DictationFieldAccess
    private let before: String
    private let after: String
    private var draft = ""
    private var stopped = false
    private var awaitingReadback = false
    var holdReason: String { access.lastMismatch ?? "write_unconfirmed" }
    let pasteAtEnd: Bool
    var showsBubble: Bool { pasteAtEnd || stopped || awaitingReadback }

    init(access: DictationFieldAccess, before: String, after: String, pasteAtEnd: Bool = false) {
        self.pasteAtEnd = pasteAtEnd
        self.access = access
        self.before = before
        self.after = after
    }

    static func capture() -> LiveDictationField? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let snapshot = RunningAppSnapshot(displayName: app.localizedName ?? "", bundleIdentifier: app.bundleIdentifier)
        guard WritingStyleCatalog.suggestion(matching: snapshot)?.style != .terminal,
              let field = AXDictationField(pid: app.processIdentifier),
              let text = AccessibilityTextReader.value(of: field.element),
              let range = AccessibilityTextReader.selectedTextRange(of: field.element),
              range.length == 0, range.location >= 0, range.location <= text.utf16.count,
              let index = String.Index(utf16Offset: range.location, in: text).samePosition(in: text)
        else { return nil }
        let paste = TextDeliveryPlan.prefersClipboard(
            bundleID: app.bundleIdentifier, electron: AccessibilityTextReader.isElectron(app)
        ) || AccessibilityTextReader.isWebEditor(field.element) || !field.canReplace
        return LiveDictationField(
            access: field, before: String(text[..<index]), after: String(text[index...]), pasteAtEnd: paste
        )
    }

    private var expected: String { before + draft + after }
    private var caret: NSRange { NSRange(location: before.utf16.count + draft.utf16.count, length: 0) }

    func preview(_ partial: String) {
        guard !partial.isEmpty, !stopped, !pasteAtEnd else { return }
        // A successful write can take a run-loop turn to appear in AX.
        // Never write another partial until the entire draft is confirmed.
        if awaitingReadback {
            guard access.matches(expected, selection: caret) else { return }
            awaitingReadback = false
        }
        // Long utterances are previewed in a moving window. Merge only
        // across a reliable overlap, leaving the full final pass authoritative.
        guard let next = Self.extending(draft, with: partial) else { return }
        update(next)
    }

    static func extending(_ previous: String, with partial: String) -> String? {
        guard partial.hasPrefix("… ") else { return partial }
        let words = previous.split(whereSeparator: \.isWhitespace)
        let incoming = partial.dropFirst(2).split(whereSeparator: \.isWhitespace)
        guard incoming.count >= 6, words.count >= 6 else { return nil }
        let anchor = incoming[2..<6].map { $0.lowercased() }
        for start in stride(from: words.count - 4, through: 0, by: -1)
        where words[start..<(start + 4)].map({ $0.lowercased() }) == anchor {
            return previous[..<words[start].startIndex] + incoming.dropFirst(2).joined(separator: " ")
        }
        return nil
    }

    func finish(_ final: String) -> Result {
        guard !stopped else { return .held }
        if draft.isEmpty {
            return access.matches(expected, selection: caret) ? .normal : .held
        }
        update(final)
        return stopped || awaitingReadback ? .held : .delivered
    }

    func cancel() {
        if !draft.isEmpty && !stopped { update("") }
        stopped = true
    }

    private func update(_ text: String) {
        guard access.matches(expected, selection: caret) else {
            stopped = true
            return
        }
        awaitingReadback = false
        if draft.utf16.elementsEqual(text.utf16) { return }
        let prefix = zip(draft, text).prefix { $0 == $1 }.count
        let kept = draft.prefix(prefix)
        let suffix = String(text.dropFirst(prefix))
        let range = NSRange(location: before.utf16.count + kept.utf16.count, length: draft.utf16.count - kept.utf16.count)
        guard access.replace(range, with: suffix, expected: expected) else {
            stopped = true
            return
        }
        draft = String(kept) + suffix
        awaitingReadback = !access.matches(expected, selection: caret)
    }
}

@MainActor
private final class AXDictationField: DictationFieldAccess {
    let element: AXUIElement
    let pid: pid_t

    init?(pid: pid_t) {
        guard let field = AccessibilityTextReader.focusedTextElement(processID: pid) else { return nil }
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, kAXRoleAttribute as CFString, &role) == .success,
              let name = role as? String, ["AXTextField", "AXTextArea", "AXComboBox"].contains(name) else { return nil }
        self.pid = pid
        self.element = field
    }

    var canReplace: Bool {
        for key in [kAXSelectedTextAttribute, kAXSelectedTextRangeAttribute] {
            var writable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(element, key as CFString, &writable) == .success,
                  writable.boolValue else { return false }
        }
        return true
    }

    private(set) var lastMismatch: String?

    func matches(_ value: String, selection: NSRange) -> Bool {
        lastMismatch = mismatch(value, selection: selection)
        return lastMismatch == nil
    }

    private func mismatch(_ value: String, selection: NSRange) -> String? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return "app_changed" }
        guard let focused = AccessibilityTextReader.focusedTextElement(processID: pid) else { return "focus_unavailable" }
        guard CFEqual(focused, element) else { return "field_changed" }
        guard let actual = AccessibilityTextReader.value(of: element) else { return "value_unavailable" }
        guard actual.utf16.elementsEqual(value.utf16) else { return "value_changed" }
        guard let range = AccessibilityTextReader.selectedTextRange(of: element) else { return "selection_unavailable" }
        guard range.location == selection.location && range.length == selection.length else { return "cursor_changed" }
        return nil
    }

    private func select(_ range: NSRange) -> Bool {
        var selection = CFRange(location: range.location, length: range.length)
        guard let ref = AXValueCreate(.cfRange, &selection) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, ref) == .success
    }

    func replace(_ range: NSRange, with text: String, expected: String) -> Bool {
        if range.length > 0 && !select(range) {
            lastMismatch = "select_failed"
            return false
        }
        guard matches(expected, selection: range) else { return false }
        let status = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
        guard status == .success else {
            lastMismatch = "ax_write_\(status.rawValue)"
            return false
        }
        // Some editors keep newly inserted text selected.
        if !text.isEmpty, matches((expected as NSString).replacingCharacters(in: range, with: text),
                                  selection: NSRange(location: range.location, length: text.utf16.count)) {
            return select(NSRange(location: range.location + text.utf16.count, length: 0))
        }
        return true
    }
}
