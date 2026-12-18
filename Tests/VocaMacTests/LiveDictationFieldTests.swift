import XCTest
@testable import VocaMac

@MainActor
final class LiveDictationFieldTests: XCTestCase {
    final class Field: DictationFieldAccess {
        var value = "👋 Hallo !"
        var caret = "👋 Hallo ".utf16.count
        var focused = true
        var failWrite = false
        var edits = [NSRange]()

        func matches(_ text: String, selection: NSRange) -> Bool {
            focused && value == text && caret == selection.location && selection.length == 0
        }

        func replace(_ range: NSRange, with text: String, expected: String) -> Bool {
            guard !failWrite, expected == value else { return false }
            edits.append(range)
            value = (value as NSString).replacingCharacters(in: range, with: text)
            caret = range.location + text.utf16.count
            return true
        }

        func session() -> LiveDictationField {
            LiveDictationField(access: self, before: "👋 Hallo ", after: "!")
        }
    }

    func testOnlyChangedSuffixIsReplacedAndFinalCorrectsDraft() async {
        let field = Field()
        let session = field.session()
        session.preview("Süß")
        session.preview("Süße Grüße")
        XCTAssertEqual(field.edits.last?.length, 0)
        XCTAssertEqual(session.finish("Süße Grüße aus München"), .delivered)
        XCTAssertEqual(field.value, "👋 Hallo Süße Grüße aus München!")
    }

    func testRevisedTermNoDuplicateOrClipboardPaste() async {
        let field = Field()
        let session = field.session()
        session.preview("Suit Less")
        XCTAssertEqual(session.finish("Suitless"), .delivered)
        XCTAssertEqual(field.value, "👋 Hallo Suitless!")
        XCTAssertEqual(field.edits.last?.length, 5)
    }

    func testCancelRollsBackOnlyOwnText() async {
        let field = Field()
        let session = field.session()
        session.preview("Grüße 🏄🏽‍♂️")
        session.cancel()
        XCTAssertEqual(field.value, "👋 Hallo !")
        session.preview("late")
        XCTAssertEqual(field.edits.count, 2)
    }

    func testFocusLossPermanentlyStopsWrites() async {
        let field = Field()
        let session = field.session()
        session.preview("eins")
        field.focused = false
        session.preview("eins zwei")
        field.focused = true
        XCTAssertEqual(session.finish("Eins zwei."), .held)
        XCTAssertEqual(field.edits.count, 1)
    }

    func testManualEditSurvivesCancelOrFinal() async {
        let field = Field()
        let session = field.session()
        session.preview("eins")
        field.value = "👋 Hallo zwei!"
        XCTAssertEqual(session.finish("drei"), .held)
        session.cancel()
        XCTAssertEqual(field.value, "👋 Hallo zwei!")
    }

    func testCursorMovementDoesNotReplaceText() async {
        let field = Field()
        let session = field.session()
        session.preview("eins")
        field.caret = 0
        XCTAssertEqual(session.finish("Eins."), .held)
        XCTAssertEqual(field.value, "👋 Hallo eins!")
    }

    func testNoPartialUsesOrdinaryDelivery() async {
        let field = Field()
        XCTAssertEqual(field.session().finish("Test"), .normal)
        XCTAssertTrue(field.edits.isEmpty)
    }

    func testAmbiguousWriteFailureNeverPastesTwice() async {
        let field = Field()
        let session = field.session()
        field.failWrite = true
        session.preview("Hallo")
        XCTAssertEqual(session.finish("Hallo"), .held)
    }

    func testLongDictationKeepsOpeningAndAvoidsGuessingOnNoOverlap() async {
        let old = "Heute ist ein guter Tag für einen schönen Ausflug nach Berlin"
        let more = "… ein guter Tag für einen schönen Ausflug nach Berlin und zurück"
        XCTAssertEqual(LiveDictationField.extending(old, with: more), old + " und zurück")
        XCTAssertNil(LiveDictationField.extending(old, with: "… wir haben noch ein neues Thema"))
    }
}
