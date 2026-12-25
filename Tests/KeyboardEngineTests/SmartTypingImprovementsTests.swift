import XCTest
@testable import KeyboardEngine

/// Covers the Phase-A recognition & prediction upgrades:
/// - 3 distinct LM-aware autocorrect strength profiles (modest / normal / aggressive)
/// - Extended-dictionary protection against space-split & >1-edit replacements
/// - Negative-feedback undo learning on repeated backspace reverts
/// - On-device adaptive per-key thumb-offset calibration
/// - Context-driven KeyBoost (LM completion boost + 1-edit prefix fallback)
/// - Session recency protection & early prefix completion
final class SmartTypingImprovementsTests: XCTestCase {

    private final class StubLM: ContextLanguageModel {
        var fixResult: [(word: String, probability: Float)] = []
        var completionResult: [(word: String, probability: Float)] = []
        var logProbs: [String: Float] = [:]

        func logProbabilities(context: String, words: [String]) -> [Float] {
            words.map { logProbs[$0] ?? -5.0 }
        }
        func predictNext(context: String, count: Int) -> [String] { [] }
        func corrections(context: String, typed: String, count: Int) -> [(word: String, probability: Float)] { fixResult }
        func corrections(context: String, keyWeights: [[Float]], count: Int) -> [(word: String, probability: Float)] { fixResult }
        func completions(context: String, typed: String, keyWeights: [[Float]]?, count: Int) -> [(word: String, probability: Float)] { completionResult }
    }

    private func placedGerman() -> PlacedLayout {
        PlacedLayout.place(Layouts.german(showGlobe: false), width: 390, rowHeight: 54)
    }

    private func composeWord(_ word: String, on p: PlacedLayout, scale: Double = 3,
                             dxFrac: Double = 0, dyFrac: Double = 0) -> WordComposer {
        var c = WordComposer()
        if word.first?.isUppercase == true { c.capitalizedMode = .firstChar }
        for ch in word {
            let k = p.keys.first { $0.spec.action == .character(String(ch).lowercased()) }
            let x = k.map { Int32(($0.frame.midX + dxFrac * $0.frame.width) * scale) } ?? -1
            let y = k.map { Int32(($0.frame.midY + dyFrac * $0.frame.height) * scale) } ?? -1
            c.add(codePoint: Int32(ch.unicodeScalars.first!.value), x: x, y: y)
        }
        return c
    }

    func testAutoCorrectModesDifferOnLMAndRealWordFixes() {
        let p = placedGerman()
        let geom = p.makeGeometry(scale: 3)
        let lm = StubLM()

        // 1. Mid-confidence LM typo fix (P = 0.25) on a 2-edit typo where AOSP alone doesn't fix:
        //    aggressive corrects via modelFix (>= 0.18), normal (>= 0.30) & modest (>= 0.45) do not.
        lm.fixResult = [("Hallo", 0.25)]
        for (mode, expectFix) in [(AutoCorrectMode.modest, false), (.normal, false), (.aggressive, true)] {
            let s = Suggester(primary: TestDicts.de)
            s.languageModel = lm
            s.mode = mode
            let res = s.suggest(composer: composeWord("Hqxxo", on: p), prevWords: [.beginningOfSentence],
                                keyboard: geom, autoCorrectEnabled: true, context: "")
            XCTAssertEqual(res.autoCorrection == "Hallo", expectFix, "mode=\(mode) cands=\(res.candidates)")
        }

        // 2. Real-word fix ("win" -> "ein" with P = 0.85): modest keeps "win" (offers "ein" as suggestion),
        //    normal & aggressive auto-correct to "ein".
        lm.fixResult = [("ein", 0.85), ("win", 0.02)]
        for (mode, expectAuto) in [(AutoCorrectMode.modest, false), (.normal, true), (.aggressive, true)] {
            let s = Suggester(primary: TestDicts.de)
            s.languageModel = lm
            s.mode = mode
            let res = s.suggest(composer: composeWord("win", on: p),
                                prevWords: [PrevWord("ist")],
                                keyboard: geom, autoCorrectEnabled: true, context: "Das ist ")
            if expectAuto {
                XCTAssertEqual(res.autoCorrection, "ein", "mode=\(mode)")
            } else {
                XCTAssertNil(res.autoCorrection, "modest should not auto-replace a real word")
                XCTAssertTrue(res.candidates.contains("ein"), "modest should still suggest 'ein'")
            }
        }

        // 3. Confusable pair ("seit" -> "seid" with +1.5 log-prob margin): only aggressive auto-fixes,
        //    normal & modest keep "seit" (normal threshold is +1.8).
        lm.fixResult = []
        lm.logProbs = ["seit": -3.0, "seid": -1.5]
        for (mode, expectAuto) in [(AutoCorrectMode.modest, false), (.normal, false), (.aggressive, true)] {
            let s = Suggester(primary: TestDicts.de)
            s.languageModel = lm
            s.mode = mode
            let res = s.suggest(composer: composeWord("seit", on: p),
                                prevWords: [PrevWord("ihr")],
                                keyboard: geom, autoCorrectEnabled: true, context: "Ihr ")
            XCTAssertEqual(res.autoCorrection == "seid", expectAuto, "mode=\(mode)")
        }
    }

    func testExtendedDictionaryWordsNotSpaceSplitOrDistantlyReplaced() throws {
        guard let ext = TestDicts.deExtended else { throw XCTSkip("de_extended.dict not present") }
        let p = placedGerman()
        let geom = p.makeGeometry(scale: 3)
        let lm = StubLM()
        // Adversarial LM trying to split "unbetreut" or replace "eingipsen" with >1-edit "eingießen".
        lm.logProbs = ["unbetreut": -9.0, "in betreut": -1.0]
        lm.fixResult = [("eingießen", 0.95)]

        let s = Suggester(primary: TestDicts.de)
        s.supplement = ext
        s.languageModel = lm
        s.mode = .normal

        let unbetreut = s.suggest(composer: composeWord("unbetreut", on: p), prevWords: [],
                                  keyboard: geom, autoCorrectEnabled: true, context: "Sie war ")
        XCTAssertNotEqual(unbetreut.autoCorrection, "in betreut")
        XCTAssertTrue(unbetreut.isTypedWordValid)

        let eingipsen = s.suggest(composer: composeWord("eingipsen", on: p), prevWords: [],
                                  keyboard: geom, autoCorrectEnabled: true, context: "Den Arm ")
        XCTAssertNotEqual(eingipsen.autoCorrection, "eingießen",
                          "Must not auto-replace a known dictionary word with a >1-edit fix")
    }

    func testUndoLearningProtectsImmediatelyAndPersistsAfterTwoRejections() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tippwerk-undo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let p = placedGerman()
        let suggester = Suggester(primary: TestDicts.de)
        let history = try XCTUnwrap(LatinDictionary.openUserHistory(directory: dir, locale: "de"))
        suggester.userHistory = history
        let logic = InputLogic(suggester: suggester)
        logic.keyboard = p.makeGeometry(scale: 3)

        let doc = FakeDoc()
        func typeWord(_ w: String) {
            for ch in w {
                let k = p.keys.first { $0.spec.action == .character(String(ch).lowercased()) }
                logic.onCharacter(String(ch),
                                  x: k.map { Int32($0.frame.midX * 3) } ?? -1,
                                  y: k.map { Int32($0.frame.midY * 3) } ?? -1,
                                  in: doc)
            }
        }

        // Start mid-sentence so auto-shift doesn't capitalize "hallp".
        doc.insertText("Ich ")
        logic.onExternalChange(in: doc)

        // 1st manual rejection: "hallp" -> auto-corrected to "hallo ", user backspaces through it.
        typeWord("hallp")
        logic.onSpace(in: doc)
        XCTAssertEqual(doc.text, "Ich hallo ")
        for _ in 0..<6 { logic.onDelete(in: doc) }
        XCTAssertEqual(doc.text, "Ich ")

        // 2nd manual rejection of the exact same word: triggers negative-feedback learning!
        typeWord("hallp")
        logic.onSpace(in: doc)
        XCTAssertEqual(doc.text, "Ich hallo ")
        for _ in 0..<6 { logic.onDelete(in: doc) }
        XCTAssertEqual(doc.text, "Ich ")

        // 3rd attempt: "hallp" is now protected AND learned in userHistory.
        typeWord("hallp")
        logic.onSpace(in: doc)
        XCTAssertEqual(doc.text, "Ich hallp ", "Repeatedly reverted word must be protected and learned")
        XCTAssertTrue(history.isValidWord("hallp"))
    }

    func testTouchOffsetCalibrationLearnsAndCompensatesBias() throws {
        let p = placedGerman()
        let geom = try XCTUnwrap(p.makeGeometry(scale: 3))
        let cal = TouchOffsetCalibrator()

        // Consistently tap 0.22 key-widths to the right on "Hallo" 6 times.
        for _ in 0..<6 {
            let c = composeWord("Hallo", on: p, scale: 3, dxFrac: 0.22, dyFrac: -0.10)
            cal.record(composer: c, geometry: geom, orientation: "portrait")
        }

        let entryH = cal.entry(for: "h", orientation: "portrait")
        XCTAssertNotNil(entryH)
        XCTAssertEqual(entryH?.count, 6)
        XCTAssertGreaterThan(entryH?.dx ?? 0, 0.15)
        XCTAssertLessThan(entryH?.dy ?? 0, -0.05)

        // A future touch near the right edge of 'h' is shifted left back toward 'h''s center.
        let keyH = p.keys.first { $0.spec.action == .character("h") }!
        let rawX = keyH.frame.midX + 0.22 * keyH.frame.width
        let rawY = keyH.frame.midY - 0.10 * keyH.frame.height
        let adj = cal.adjust(x: rawX, y: rawY, on: p, orientation: "portrait")
        XCTAssertLessThan(adj.x, rawX)
        XCTAssertGreaterThan(adj.y, rawY)

        // Round-trip persistence works and reset clears entries.
        let data = cal.encode()
        XCTAssertNotNil(data)
        let cal2 = TouchOffsetCalibrator()
        cal2.load(from: data!)
        XCTAssertEqual(cal2.entry(for: "h", orientation: "portrait"), entryH)
        cal2.reset()
        XCTAssertNil(cal2.entry(for: "h", orientation: "portrait"))
    }

    func testContextDrivenKeyBoostWeightsLMCompletionsAndOneEditPrefix() {
        // LM completion "Kaffee" should outweight generic dictionary candidate "Kamel" for 'f' vs 'm'.
        let s = SuggestedWords(typedWord: "Ka", candidates: ["Kamel", "Kaffee"], isTypedWordValid: false,
                               willAutoCorrect: false, isPrediction: false, lmCompletionWords: ["Kaffee"])
        let w = s.nextLetterWeights()
        XCTAssertEqual(w["f"] ?? 0, 1.0, accuracy: 0.001)
        XCTAssertLessThan(w["m"] ?? 1.0, w["f"] ?? 0)

        // Even after a 1-letter typo ("Hll" for "Hallo"), 1-edit prefix match still boosts 'o'.
        let typo = SuggestedWords(typedWord: "Hll", candidates: ["Hallo"], isTypedWordValid: false,
                                  willAutoCorrect: true, isPrediction: false)
        let tw = typo.nextLetterWeights()
        XCTAssertGreaterThan(tw["l"] ?? 0, 0)
    }

    func testSessionRecencyBoostsPrefixAndProtectsWord() {
        let p = placedGerman()
        let geom = p.makeGeometry(scale: 3)
        let s = Suggester(primary: TestDicts.de)
        s.recordRecentWord("Tippwerk")

        // Prefix "Tipp" surfaces recently used "Tippwerk" early.
        let pref = s.suggest(composer: composeWord("Tipp", on: p), prevWords: [],
                             keyboard: geom, autoCorrectEnabled: true)
        XCTAssertTrue(pref.candidates.prefix(3).contains("Tippwerk"), "candidates=\(pref.candidates)")

        // Typing "Tippwerk" again is recognized & not auto-corrected away.
        let full = s.suggest(composer: composeWord("Tippwerk", on: p), prevWords: [],
                             keyboard: geom, autoCorrectEnabled: true)
        XCTAssertTrue(full.isTypedWordValid)
        XCTAssertTrue(full.isTypedWordRecognized)
        XCTAssertNil(full.autoCorrection)
    }
}
