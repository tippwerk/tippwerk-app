import XCTest
@testable import KeyboardEngine

/// Suggestion strip before and while typing: openers in an empty field, learned word sequences
/// ahead of the model's next words, acronyms only for capitals.
final class PredictionTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pred-\(UUID().uuidString)").appendingPathComponent("de")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
    }

    private func predict(_ s: Suggester, context: String) -> [String] {
        let prev = InputLogic.previousWords(contextBefore: context, composing: "")
        return s.suggest(composer: WordComposer(), prevWords: prev, keyboard: nil, autoCorrectEnabled: true,
                         context: context).candidates
    }

    /// Taps the centre of each key of the German layout.
    private func typed(_ s: Suggester, _ word: String, context: String = "Das ist ", allCaps: Bool = false) -> [String] {
        let placed = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        var c = WordComposer()
        for ch in word {
            let key = placed.keys.first { $0.spec.action == .character(String(ch).lowercased()) }
            c.add(codePoint: Int32(ch.unicodeScalars.first!.value),
                  x: key.map { Int32($0.frame.midX * 3) } ?? -1, y: key.map { Int32($0.frame.midY * 3) } ?? -1)
        }
        if allCaps { c.capitalizedMode = .allCaps }
        let prev = InputLogic.previousWords(contextBefore: context, composing: "")
        return s.suggest(composer: c, prevWords: prev, keyboard: placed.makeGeometry(scale: 3), autoCorrectEnabled: true,
                         context: context).candidates
    }

    func testOpenersInAnEmptyField() {
        let s = Suggester(primary: TestDicts.de)
        s.languageModel = CountingLM()
        XCTAssertEqual(Array(predict(s, context: "").prefix(3)), ["Ich", "Hallo", "Ja"])
        XCTAssertEqual(predict(s, context: "Bis ").first, "morgen")
    }

    func testLearnedWordsComeBeforeTheModel() throws {
        let s = Suggester(primary: TestDicts.de)
        s.languageModel = CountingLM()
        let uh = try XCTUnwrap(LatinDictionary.openUserHistory(directory: dir, locale: "de"))
        s.userHistory = uh
        // as the keyboard learns "Hallo Leo" and "Servus" at the start of a sentence
        for _ in 0..<2 {
            uh.learn("hallo", after: [.beginningOfSentence], isValid: true)
            uh.learn("Leo", after: [PrevWord("hallo"), .beginningOfSentence], isValid: true)
            uh.learn("servus", after: [.beginningOfSentence], isValid: true)
        }

        XCTAssertEqual(Array(predict(s, context: "Hallo ").prefix(2)), ["Leo", "morgen"])
        // learned opener, capitalised, then the default ones
        XCTAssertEqual(Array(predict(s, context: "").prefix(2)), ["Servus", "Ich"])
    }

    func testAcronymsOnlyUpFrontForCapitals() {
        let s = Suggester(primary: TestDicts.de)
        let isAcronym = { (w: String) in w.count > 1 && w == w.uppercased() }
        let lower = typed(s, "ic")
        XCTAssertFalse(lower.prefix(3).contains(where: isAcronym), "\(lower.prefix(5))")
        XCTAssertTrue(lower.contains("IC"), "still offered further back: \(lower.prefix(8))")
        // typed in capitals: acronyms stay up front ("IC" itself is the typed word, shown apart)
        let caps = typed(s, "IC", allCaps: true)
        XCTAssertTrue(caps.prefix(3).contains(where: isAcronym), "\(caps.prefix(5))")
    }
}
