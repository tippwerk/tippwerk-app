import XCTest
@testable import KeyboardEngine

final class DictionaryTests: XCTestCase {
    func testValidWords() {
        XCTAssertTrue(TestDicts.en.isValidWord("the"))
        XCTAssertTrue(TestDicts.en.isValidWord("keyboard"))
        XCTAssertFalse(TestDicts.en.isValidWord("xqzvj"))
        XCTAssertTrue(TestDicts.de.isValidWord("und"))
        XCTAssertTrue(TestDicts.de.isValidWord("Straße"))
        XCTAssertTrue(TestDicts.de.isValidWord("schön"))
    }

    func testShippedDictionariesHaveNoBigrams() {
        // AOSP main_*.dict files are unigram-only; next-word prediction comes from the
        // transformer LM on Android. Documented in docs/DECISIONS.md (D-006).
        let preds = TestDicts.en.suggestions(codePoints: [], xs: nil, ys: nil,
                                             prevWords: [PrevWord("thank")], keyboard: nil)
        XCTAssertTrue(preds.isEmpty)
    }
}
