import XCTest
@testable import KeyboardEngine

/// Automatic spaces modes and "delete inserted text on backspace".
final class AutoSpaceTests: TypingTestCase {
    func testSuggestionModeSpacesAfterPickAndSwallowsTypedSpace() {
        logic.autoSpaceMode = .suggestions
        tap("Hal")
        logic.pickSuggestion("Hallo", in: doc)
        XCTAssertEqual(doc.text, "Hallo ")
        tap(" ")
        XCTAssertEqual(doc.text, "Hallo ", "a space right after the automatic one is swallowed")
        tap(",")
        XCTAssertEqual(doc.text, "Hallo ,", "the swallowed space is now a real one: no swap")
    }

    func testSuggestionModeNoSpaceAfterTypedComma() {
        logic.autoSpaceMode = .suggestions
        tap("Hallo,")
        XCTAssertEqual(doc.text, "Hallo,")
    }

    func testAllModeSpacesAfterPunctuation() {
        logic.autoSpaceMode = .all
        tap("Hallo,")
        XCTAssertEqual(doc.text, "Hallo, ")
        tap("?")
        XCTAssertEqual(doc.text, "Hallo,? ", "further punctuation swaps with the automatic space")
        doc = FakeDoc()
        logic.onExternalChange(in: doc)
        tap("1,5")
        XCTAssertEqual(doc.text, "1,5", "no space after a digit")
    }

    func testLegacyModeDelaysTheSpace() {
        logic.autoSpaceMode = .legacy
        tap("Hal")
        logic.pickSuggestion("Hallo", in: doc)
        XCTAssertEqual(doc.text, "Hallo")
        tap(".")
        XCTAssertEqual(doc.text, "Hallo.")
        doc = FakeDoc()
        logic.onExternalChange(in: doc)
        tap("Hal")
        logic.pickSuggestion("Hallo", in: doc)
        tap("d")
        XCTAssertEqual(doc.text, "Hallo d")
    }

    func testNoneModeNeverAddsSpaces() {
        logic.autoSpaceMode = .none
        tap("Hal")
        logic.pickSuggestion("Hallo", in: doc)
        XCTAssertEqual(doc.text, "Hallo")
        tap("d")
        XCTAssertEqual(doc.text, "Hallod")
    }

    func testBackspaceDeletesInsertedText() {
        tap("Hallo ")
        logic.onText("Mit freundlichen Grüßen", in: doc)
        tap("<")
        XCTAssertEqual(doc.text, "Hallo ")
        logic.deleteInsertedTextOnBackspace = false
        logic.onText("Mit", in: doc)
        tap("<")
        XCTAssertEqual(doc.text, "Hallo Mi")
    }
}
