import XCTest
@testable import KeyboardEngine

/// InputLogic + user history: learning new words and next-word predictions.
final class LearningTests: TypingTestCase {
    private var historyDir: URL!

    override func setUp() {
        super.setUp()
        // The forgetting curve compares against the real clock.
        clock = Date()
        historyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("learn-\(UUID().uuidString)").appendingPathComponent("de")
        logic.suggester.userHistory = LatinDictionary.openUserHistory(directory: historyDir, locale: "de")
        XCTAssertNotNil(logic.suggester.userHistory)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: historyDir.deletingLastPathComponent())
        super.tearDown()
    }

    private func newLine() {
        doc = FakeDoc()
        logic.onExternalChange(in: doc)
    }

    /// "servus" gets corrected to "Servius" at first; backspace offers it, tapping it teaches it.
    func testRevertedCorrectionIsLearned() {
        tap("ich sag servus ")
        XCTAssertEqual(doc.text, "Ich sag Servius ")
        tap("<")
        XCTAssertEqual(doc.text, "Ich sag Servius")
        logic.pickSuggestion("servus", in: doc)
        XCTAssertEqual(doc.text, "Ich sag servus ")
        XCTAssertTrue(logic.suggester.isValidInAnyDictionary("servus"))

        newLine()
        tap("ich sag servus ")
        XCTAssertEqual(doc.text, "Ich sag servus ")
    }

    /// Backspace after a correction, meant for the space or the word, teaches nothing.
    func testBackspaceAfterCorrectionTeachesNothing() {
        tap("ich sag icj ")
        XCTAssertEqual(doc.text, "Ich sag ich ")
        tap("<.")
        XCTAssertEqual(doc.text, "Ich sag ich.")
        newLine()
        tap("ich sag servus ")
        tap("<<<<<<<<")
        tap("servus ")
        XCTAssertEqual(doc.text, "Ich sag Servius ")
        XCTAssertFalse(logic.suggester.isValidInAnyDictionary("icj"))
        XCTAssertFalse(logic.suggester.isValidInAnyDictionary("servus"))
    }

    /// An unknown word that is simply kept (not corrected) becomes known after the second use.
    func testUnknownWordLearnedByUse() {
        XCTAssertFalse(logic.suggester.isValidInAnyDictionary("kollegah"))
        for _ in 0..<2 { newLine(); tap("ich war bei kollegah ") }
        XCTAssertTrue(logic.suggester.isValidInAnyDictionary("kollegah"))
    }

    /// A typo fixed by hand right after typing it is forgotten, so making it twice doesn't teach it.
    func testTypoFixedWithBackspaceIsNotLearned() {
        for _ in 0..<2 {
            newLine()
            tap("ich war bei kollegah ")
            tap("<<<<e ")
            XCTAssertEqual(doc.text, "Ich war bei kollee ")
        }
        XCTAssertFalse(logic.suggester.isValidInAnyDictionary("kollegah"))
    }

    /// Picking a suggestion for the typo just typed (backspace to it, tap the strip) forgets it too.
    func testSuggestionPickedForTypoForgetsIt() {
        for _ in 0..<2 {
            newLine()
            tap("ich war bei kollegah <")
            logic.pickSuggestion("Kollegen", in: doc)
            XCTAssertEqual(doc.text, "Ich war bei Kollegen ")
        }
        XCTAssertFalse(logic.suggester.isValidInAnyDictionary("kollegah"))
    }

    /// A word that was already learned stays learned when it is edited after typing it.
    func testEditingAnEstablishedWordKeepsIt() {
        for _ in 0..<2 { newLine(); tap("ich war bei kollegah ") }
        newLine()
        tap("ich war bei kollegah <<<<e ")
        XCTAssertTrue(logic.suggester.isValidInAnyDictionary("kollegah"))
    }

    /// Adding to a word just typed (backspace to it, type an ending) is no correction: still learned.
    func testExtendingAWordKeepsIt() {
        for _ in 0..<2 { newLine(); tap("ich war bei kollegah <s ") }
        XCTAssertTrue(logic.suggester.isValidInAnyDictionary("kollegah"))
    }

    func testDoesNotStripUmlauts() {
        tap("ich sag nö ")
        XCTAssertEqual(doc.text, "Ich sag nö ")
    }

    func testPickingTypedWordLearnsIt() {
        tap("ich war bei kollegah")
        logic.pickSuggestion("kollegah", in: doc)
        newLine()
        tap("ich war bei kollegah ")
        XCTAssertEqual(doc.text, "Ich war bei kollegah ")
    }

    func testNextWordAndSentenceStartPredictions() {
        for _ in 0..<2 {
            newLine()
            tap("hallo leo wie geht es dir ")
        }
        newLine()
        XCTAssertTrue(logic.suggestions.isPrediction)
        XCTAssertEqual(logic.suggestions.candidates.first, "Hallo", "\(logic.suggestions.candidates)")
        tap("hallo ")
        // "leo" is auto-corrected to the name "Leo" while typing, so that is what gets learned.
        XCTAssertEqual(logic.suggestions.candidates.first, "Leo", "\(logic.suggestions.candidates)")
    }

    func testNoLearningInLiteralFields() {
        logic.traits = FieldTraits(autocapitalization: .none, autocorrect: false, isLiteralField: true)
        for _ in 0..<3 { newLine(); tap("geheimname ") }
        XCTAssertFalse(logic.suggester.userHistory!.isValidWord("geheimname"))
    }

    func testPersistsAcrossReopen() {
        tap("ich war bei kollegah")
        logic.pickSuggestion("kollegah", in: doc)
        logic.saveLearnedWords()
        let reopened = LatinDictionary.openUserHistory(directory: historyDir, locale: "de")
        XCTAssertEqual(reopened?.isValidWord("kollegah"), true)
    }
}
