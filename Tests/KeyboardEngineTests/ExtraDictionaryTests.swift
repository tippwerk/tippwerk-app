import XCTest
@testable import KeyboardEngine

/// Additional dictionaries of the primary language (imported .dict files): English as an extra
/// dictionary of German stands in for e.g. a technical or regional word list.
final class ExtraDictionaryTests: XCTestCase {
    let scale = 3.0

    private func suggest(_ typed: String, extras: [LatinDictionary], secondary: [LatinDictionary] = []) -> SuggestedWords {
        let p = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        var c = WordComposer()
        for ch in typed {
            let key = p.keys.first { $0.spec.action == .character(String(ch).lowercased()) }!
            c.add(codePoint: Int32(ch.unicodeScalars.first!.value),
                  x: Int32(key.frame.midX * scale), y: Int32(key.frame.midY * scale))
            if c.codePoints.count == 1 && ch.isUppercase { c.capitalizedMode = .firstChar }
        }
        let s = Suggester(primary: TestDicts.de)
        s.extras = extras
        s.secondary = secondary
        return s.suggest(composer: c, prevWords: [], keyboard: p.makeGeometry(scale: scale), autoCorrectEnabled: true)
    }

    func testExtraWordsAreValidAndNotCorrected() {
        let r = suggest("meeting", extras: [TestDicts.en])
        XCTAssertTrue(r.isTypedWordValid, "\(r)")
        XCTAssertFalse(r.willAutoCorrect, "\(r)")
        let s = Suggester(primary: TestDicts.de)
        XCTAssertFalse(s.isValidInMainDictionaries("furniture"))
        s.extras = [TestDicts.en]
        XCTAssertTrue(s.isValidInMainDictionaries("furniture"))
        XCTAssertTrue(s.isValidInAnyDictionary("Furniture"))
    }

    func testExtraWordsCompeteForThePrimarySlots() {
        // As a secondary language, German keeps the first two slots; as an extra dictionary of the
        // primary language, the English word competes on score and wins.
        XCTAssertNotEqual(suggest("keyb", extras: [], secondary: [TestDicts.en]).candidates.first, "keyboard")
        XCTAssertEqual(suggest("keyb", extras: [TestDicts.en]).candidates.first, "keyboard")
    }

    func testAutoCorrectsToExtraWords() {
        let r = suggest("keyboatd", extras: [TestDicts.en])
        XCTAssertEqual(r.autoCorrection, "keyboard", "\(r)")
    }

    func testExtraWordBlocksPrimarySpellingFixes() {
        // "fur" and "gross" are words of the extra dictionary: no "für" / "groß" auto-correction.
        XCTAssertFalse(suggest("fur", extras: [TestDicts.en]).willAutoCorrect)
        XCTAssertFalse(suggest("gross", extras: [TestDicts.en]).willAutoCorrect)
        // Without it, both are fixed as before.
        XCTAssertEqual(suggest("fur", extras: []).autoCorrection, "für")
    }

    func testNoExtrasChangesNothing() {
        XCTAssertEqual(suggest("Hsllo", extras: []).autoCorrection, "Hallo")
    }
}
