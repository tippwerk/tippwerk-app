import XCTest
@testable import KeyboardEngine

final class SuggestTests: XCTestCase {
    let scale = 3.0

    func placed(_ layout: KeyboardLayout) -> PlacedLayout {
        PlacedLayout.place(layout, width: 402, rowHeight: 54)
    }

    /// Simulates tapping the centre of each key for `typed`.
    func compose(_ typed: String, on layout: PlacedLayout) -> WordComposer {
        var c = WordComposer()
        for ch in typed {
            let lower = String(ch).lowercased()
            let key = layout.keys.first { $0.spec.action == .character(lower) }
            c.add(codePoint: Int32(ch.unicodeScalars.first!.value),
                  x: key.map { Int32($0.frame.midX * scale) } ?? -1,
                  y: key.map { Int32($0.frame.midY * scale) } ?? -1)
            if c.codePoints.count == 1 && ch.isUppercase { c.capitalizedMode = .firstChar }
        }
        return c
    }

    func run(_ typed: String, dict: LatinDictionary, layout: KeyboardLayout, prev: [PrevWord] = [.beginningOfSentence]) -> SuggestedWords {
        let p = placed(layout)
        let s = Suggester(primary: dict)
        return s.suggest(composer: compose(typed, on: p), prevWords: prev, keyboard: p.makeGeometry(scale: scale),
                         autoCorrectEnabled: true)
    }

    func testEnglishTypo() {
        let r = run("teh", dict: TestDicts.en, layout: Layouts.qwerty(showGlobe: false))
        XCTAssertEqual(r.autoCorrection, "the", "\(r)")
    }

    func testEnglishSpatial() {
        // 'r' is next to 't': "rhe" -> "the"
        let r = run("rhe", dict: TestDicts.en, layout: Layouts.qwerty(showGlobe: false))
        XCTAssertEqual(r.autoCorrection, "the", "\(r)")
        let r2 = run("helo", dict: TestDicts.en, layout: Layouts.qwerty(showGlobe: false))
        // Without the transformer LM, "help" (higher unigram freq) wins; "hello" must still be offered.
        XCTAssertTrue(r2.candidates.prefix(5).contains("hello"), "\(r2)")
    }

    func testEnglishPronounCapitalized() {
        for (typed, want) in [("i", "I"), ("i'm", "I'm"), ("i'll", "I'll")] {
            let r = run(typed, dict: TestDicts.en, layout: Layouts.qwerty(showGlobe: false))
            XCTAssertEqual(r.autoCorrection, want, "\(r)")
        }
        XCTAssertNil(Suggester.englishPronounFix(for: "in"))
        XCTAssertNil(Suggester.englishPronounFix(for: "i'x"))
        // German keyboard without English: "i" stays as typed.
        let de = run("i", dict: TestDicts.de, layout: Layouts.german(showGlobe: false))
        XCTAssertNotEqual(de.autoCorrection, "I", "\(de)")
    }

    func testValidWordNotCorrected() {
        let r = run("hello", dict: TestDicts.en, layout: Layouts.qwerty(showGlobe: false))
        XCTAssertFalse(r.willAutoCorrect, "\(r)")
        XCTAssertTrue(r.isTypedWordValid)
    }

    func testCompletion() {
        let r = run("keyb", dict: TestDicts.en, layout: Layouts.qwerty(showGlobe: false))
        XCTAssertTrue(r.candidates.prefix(3).contains("keyboard"), "\(r)")
    }

    func testGermanUmlautCorrection() {
        // "schon" vs "schön" both valid -> no autocorrect. "fur" -> "für".
        let r = run("fur", dict: TestDicts.de, layout: Layouts.german(showGlobe: false))
        XCTAssertEqual(r.autoCorrection, "für", "\(r)")
        let r2 = run("schon", dict: TestDicts.de, layout: Layouts.german(showGlobe: false))
        XCTAssertFalse(r2.willAutoCorrect, "\(r2)")
    }

    func testGermanTypoAndCapitalization() {
        let r = run("Hsllo", dict: TestDicts.de, layout: Layouts.german(showGlobe: false))
        XCTAssertEqual(r.autoCorrection, "Hallo", "\(r)")
        let r2 = run("strasse", dict: TestDicts.de, layout: Layouts.german(showGlobe: false))
        XCTAssertTrue(r2.candidates.prefix(3).contains("Straße"), "\(r2)")
    }

    func testSecondaryDictionaryPreventsCorrection() {
        let p = placed(Layouts.german(showGlobe: false))
        let s = Suggester(primary: TestDicts.de)
        s.secondary = [TestDicts.en]
        let r = s.suggest(composer: compose("meeting", on: p), prevWords: [], keyboard: p.makeGeometry(scale: scale),
                          autoCorrectEnabled: true)
        XCTAssertFalse(r.willAutoCorrect, "\(r)")
    }

    func bilingual(_ typed: String) -> SuggestedWords {
        let p = placed(Layouts.german(showGlobe: false))
        let s = Suggester(primary: TestDicts.de)
        s.secondary = [TestDicts.en]
        return s.suggest(composer: compose(typed, on: p), prevWords: [], keyboard: p.makeGeometry(scale: scale),
                         autoCorrectEnabled: true)
    }

    func testBilingualPrimaryWinsRanking() {
        let r = bilingual("Hsllo")
        XCTAssertEqual(r.autoCorrection, "Hallo", "\(r)")
    }

    func testBilingualAccentFixBeatsSecondaryValidWord() {
        let r = bilingual("fur")
        XCTAssertEqual(r.autoCorrection, "für", "\(r)")
    }

    func testGermanEszettOverRareSpelling() {
        let layout = Layouts.german(showGlobe: false)
        for (typed, expected) in [("heisse", "heiße"), ("heise", "heiße"), ("weiss", "weiß"), ("gross", "groß"),
                                  ("Strasse", "Straße"), ("draussen", "draußen"), ("Heisse", "Heiße")] {
            let r = run(typed, dict: TestDicts.de, layout: layout)
            XCTAssertEqual(r.autoCorrection, expected, "\(typed): \(r)")
        }
        // Real words with a similar ß spelling stay.
        for (typed, expected) in [("Hauptstrasse", "Hauptstraße"), ("weis", "weiß"), ("verlies", "verließ")] {
            XCTAssertEqual(run(typed, dict: TestDicts.de, layout: layout).autoCorrection, expected, typed)
        }
        // Swiss forms are not offered next to the ß spelling.
        let w = run("weiss", dict: TestDicts.de, layout: layout)
        XCTAssertFalse(w.candidates.contains("weisse") || w.candidates.contains("weissen"), "\(w)")
        for typed in ["weise", "weises", "Meisen", "heiser", "Masse", "Busse", "muss", "dass", "reisen", "leise",
                      "Fluss", "wissen", "Kasse", "Strauss", "Grossmann", "Schultheiss", "Füssen", "Weissagung", "Verlies"] {
            let r = run(typed, dict: TestDicts.de, layout: layout)
            XCTAssertFalse(r.willAutoCorrect, "\(typed): \(r)")
        }
    }

    func testBilingualEnglishWordNotForcedToEszett() {
        // "gross" is English: with English as second language it stays.
        XCTAssertFalse(bilingual("gross").willAutoCorrect, "\(bilingual("gross"))")
    }

    // MARK: Spelling rules (each on and off)

    func german(_ typed: String, _ rules: SpellingRules, secondary: [LatinDictionary] = []) -> SuggestedWords {
        let p = placed(Layouts.german(showGlobe: false))
        let s = Suggester(primary: TestDicts.de)
        s.secondary = secondary
        s.spellingRules = rules
        return s.suggest(composer: compose(typed, on: p), prevWords: [], keyboard: p.makeGeometry(scale: scale),
                         autoCorrectEnabled: true)
    }

    func rules(_ change: (inout SpellingRules) -> Void) -> SpellingRules {
        var r = SpellingRules.all
        change(&r)
        return r
    }

    func testDefaultRulesAreGerman() {
        XCTAssertEqual(Suggester().spellingRules, .all)
    }

    func testUmlautDigraphRule() {
        XCTAssertEqual(german("gruesse", .all).autoCorrection, "grüße")
        // AOSP LatinIME still maps single digraphs itself ("schoen"); the rule adds the rest.
        let off = german("gruesse", rules { $0.umlautDigraphs = false })
        XCTAssertNotEqual(off.autoCorrection, "grüße", "\(off)")
        XCTAssertFalse(off.candidates.prefix(1).contains("grüße"), "\(off)")
    }

    func testUmlautDigraphsWithoutEszettKeepSs() {
        XCTAssertNil(Suggester.umlautSpelling(of: "gruesse", eszett: false) { $0 == "grüße" })
        XCTAssertEqual(Suggester.umlautSpelling(of: "gruesse", eszett: true) { $0 == "grüße" }, "grüße")
    }

    func testEszettRule() {
        for (typed, expected) in [("heisse", "heiße"), ("weiss", "weiß"), ("Strasse", "Straße")] {
            XCTAssertEqual(german(typed, .all).autoCorrection, expected, typed)
            let off = german(typed, rules { $0.eszett = false })
            XCTAssertFalse(off.willAutoCorrect, "\(typed): \(off)")
        }
        // Off: the Swiss forms are offered again.
        XCTAssertFalse(german("weiss", .all).candidates.contains("weissen"))
        XCTAssertTrue(german("weiss", rules { $0.eszett = false }).candidates.contains("weissen"))
    }

    func testKeepTypedAccentsRule() {
        XCTAssertFalse(german("nö", .all).willAutoCorrect, "\(german("nö", .all))")
        XCTAssertEqual(german("nö", rules { $0.keepTypedAccents = false }).autoCorrection, "no")
    }

    func testAccentFixBeatsSecondaryRule() {
        XCTAssertEqual(german("fur", .all, secondary: [TestDicts.en]).autoCorrection, "für")
        let off = german("fur", rules { $0.accentFixBeatsSecondary = false }, secondary: [TestDicts.en])
        XCTAssertFalse(off.willAutoCorrect, "\(off)")
        // Only about secondary-language words: alone, "fur" still becomes "für".
        XCTAssertEqual(german("fur", .none).autoCorrection, "für")
    }

    func testGermanCompoundRecognition() {
        let p = placed(Layouts.german(showGlobe: false))
        let s = Suggester(primary: TestDicts.de)
        func check(_ word: String) -> SuggestedWords {
            s.suggest(composer: compose(word, on: p), prevWords: [], keyboard: p.makeGeometry(scale: scale),
                      autoCorrectEnabled: true)
        }
        // Valid German compounds missing from 2014 main_de.dict stay untouched.
        for compound in ["Kaffeebecherhalter", "Tastaturlayout", "Wörterbuchdatei", "Heizkostenabrechnung"] {
            let r = check(compound)
            XCTAssertTrue(r.isTypedWordValid, "\(compound): \(r)")
            XCTAssertFalse(r.willAutoCorrect, "\(compound): \(r)")
        }
        // Lower-cased compound auto-capitalises to its noun form.
        let lower = check("kaffeebecherhalter")
        XCTAssertEqual(lower.autoCorrection, "Kaffeebecherhalter", "\(lower)")
        // Typos and missing spaces must NOT be treated as valid compounds.
        for bad in ["dasist", "ichbinnicht", "tatsatur"] {
            XCTAssertFalse(Suggester.isGermanCompound(
                bad,
                isPart: { TestDicts.de.isValidWord($0) },
                isNoun: { TestDicts.de.isValidWord($0) && !TestDicts.de.isValidWord($0.lowercased()) }
            ), bad)
        }
    }

    func testGermanExtendedSupplementKeepsPrimaryRankingAndFixes() throws {
        let ext = try XCTUnwrap(TestDicts.deExtended)
        let p = placed(Layouts.german(showGlobe: false))
        let s = Suggester(primary: TestDicts.de)
        s.supplement = ext
        func check(_ word: String) -> SuggestedWords {
            s.suggest(composer: compose(word, on: p), prevWords: [], keyboard: p.makeGeometry(scale: scale),
                      autoCorrectEnabled: true)
        }
        // Primary conversational ranking & German spelling rules stay intact.
        XCTAssertEqual(check("Hsllo").autoCorrection, "Hallo")
        XCTAssertEqual(check("fur").autoCorrection, "für")
        XCTAssertEqual(check("heisse").autoCorrection, "heiße")
        XCTAssertEqual(check("Strasse").autoCorrection, "Straße")
        // Modern words & compounds recognized via the 2023 supplement + compound check.
        for modern in ["Impfstoff", "Podcast", "Streaming", "Datenschutz", "Klimawandel", "Smartphone", "Passwortmanager"] {
            let r = check(modern)
            XCTAssertTrue(r.isTypedWordValid, "\(modern): \(r)")
            XCTAssertFalse(r.willAutoCorrect, "\(modern): \(r)")
        }
    }

    func testSystemSpellCheckerFallback() {
        let p = placed(Layouts.german(showGlobe: false))
        let s = Suggester(primary: TestDicts.de)
        s.systemValidWord = { $0 == "Zugangsdatenbank" }
        s.systemGuesses = { $0 == "Zugangsdtenbank" ? ["Zugangsdatenbank"] : [] }
        let ok = s.suggest(composer: compose("Zugangsdatenbank", on: p), prevWords: [],
                           keyboard: p.makeGeometry(scale: scale), autoCorrectEnabled: true)
        XCTAssertTrue(ok.isTypedWordValid)
        XCTAssertFalse(ok.willAutoCorrect)
        let typo = s.suggest(composer: compose("Zugangsdtenbank", on: p), prevWords: [],
                             keyboard: p.makeGeometry(scale: scale), autoCorrectEnabled: true)
        XCTAssertEqual(typo.autoCorrection, "Zugangsdatenbank", "\(typo)")
    }

    func testGermanLowercaseNounCapitalization() throws {
        let ext = try XCTUnwrap(TestDicts.deExtended)
        let p = placed(Layouts.german(showGlobe: false))
        let s = Suggester(primary: TestDicts.de)
        s.supplement = ext
        s.secondary = [TestDicts.en]
        func check(_ w: String, context: String = "Das ist ") -> SuggestedWords {
            s.suggest(composer: compose(w, on: p), prevWords: [], keyboard: p.makeGeometry(scale: scale), autoCorrectEnabled: true,
                      context: context)
        }
        // Nouns with umlauts/ß, plain nouns, supplement nouns and compounds auto-capitalise.
        for (typed, expected) in [
            ("wörterbuch", "Wörterbuch"), ("wörter", "Wörter"), ("straße", "Straße"),
            ("größe", "Größe"), ("lösung", "Lösung"), ("tür", "Tür"), ("küche", "Küche"),
            ("passwörter", "Passwörter"), ("schlüssel", "Schlüssel"), ("vorschläge", "Vorschläge"),
            ("eindruck", "Eindruck"), ("zeit", "Zeit"), ("auto", "Auto"), ("backup", "Backup"),
            ("passwortmanager", "Passwortmanager"), ("hand", "Hand"), ("problem", "Problem"),
        ] {
            XCTAssertEqual(check(typed).autoCorrection, expected, "\(typed)")
        }
        // Verbs, adjectives and adverbs stay lower-cased.
        for lower in ["tippe", "klein", "immer", "aktuell", "verbessert", "häufiger", "gut", "schön", "machen"] {
            XCTAssertNil(check(lower).autoCorrection, "\(lower)")
        }
        // System dictionary fallback also capitalises lower-cased German nouns.
        s.systemValidWord = { $0 == "Homeoffice" }
        XCTAssertEqual(check("homeoffice").autoCorrection, "Homeoffice")
        // Lower case at the start of a text was typed against the auto-shift: it stays.
        XCTAssertNil(check("auto", context: "").autoCorrection)
        XCTAssertNil(check("stuck", context: "").autoCorrection)
        // Search fields: no capitals, typos are still fixed (in lower case).
        s.capitalizesNouns = false
        XCTAssertNil(check("auto").autoCorrection)
        XCTAssertEqual(check("hsuptbahnhof").autoCorrection, "hauptbahnhof")
    }

    func testGermanMistypedCompoundAutoCorrects() throws {
        let p = placed(Layouts.german(showGlobe: false))
        let s = Suggester(primary: TestDicts.de)
        s.supplement = TestDicts.deExtended
        func check(_ w: String) -> SuggestedWords {
            s.suggest(composer: compose(w, on: p), prevWords: [], keyboard: p.makeGeometry(scale: scale), autoCorrectEnabled: true)
        }
        // Mistyped German compound missing from both dicts: AOSP splits "Quadrat Schädel", we join & fix.
        XCTAssertEqual(check("Quadratschödel").autoCorrection, "Quadratschädel")
        XCTAssertEqual(check("quadratschödel").autoCorrection, "Quadratschädel")
    }

    func testRareShortNoiseWordsFiltered() throws {
        let ext = try XCTUnwrap(TestDicts.deExtended)
        let p = placed(Layouts.german(showGlobe: false))
        let s = Suggester(primary: TestDicts.de)
        s.supplement = ext
        s.secondary = [TestDicts.en]
        // Simulate iOS UITextChecker recognizing obscure Scrabble/railway terms.
        let appleObscure: Set<String> = ["Kea", "Kar", "Pul", "pul", "Zub", "Homeoffice"]
        s.systemValidWord = { appleObscure.contains($0) }
        func check(_ w: String) -> SuggestedWords {
            s.suggest(composer: compose(w, on: p), prevWords: [.beginningOfSentence],
                      keyboard: p.makeGeometry(scale: scale), autoCorrectEnabled: true)
        }
        for noise in ["kea", "kar", "pul", "zub", "BdA", "EGH"] {
            let r = check(noise)
            XCTAssertFalse(r.isTypedWordValid, "Obscure short word '\(noise)' should not be treated as valid: \(r)")
            XCTAssertNotEqual(r.autoCorrection?.lowercased(), noise.lowercased(),
                              "Should not auto-correct '\(noise)' to capitalized noise: \(r)")
            XCTAssertFalse(r.candidates.contains("kDa"), "Obscure mixed-case unit 'kDa' should not be suggested: \(r)")
        }
        // Everyday short German & English words + long UITextChecker words remain valid.
        for valid in ["zum", "gut", "Oma", "Opa", "App", "Job", "Bug", "Abo", "Uhr", "Tag", "Weg", "Bus", "Zug", "hey", "wow", "bro", "nö"] {
            let r = check(valid)
            XCTAssertTrue(r.isTypedWordValid, "Everyday short word '\(valid)' must remain valid: \(r)")
        }
        XCTAssertEqual(check("homeoffice").autoCorrection, "Homeoffice")
    }

    func testRecognizedWholeWordFlag() {
        let p = placed(Layouts.german(showGlobe: false))
        let s = Suggester(primary: TestDicts.de)
        func check(_ w: String) -> SuggestedWords {
            s.suggest(composer: compose(w, on: p), prevWords: [.beginningOfSentence],
                      keyboard: p.makeGeometry(scale: scale), autoCorrectEnabled: true)
        }
        // Single letter in German is kept in center slot, but not highlighted as a recognized whole word.
        let single = check("H")
        XCTAssertTrue(single.isTypedWordValid)
        XCTAssertFalse(single.isTypedWordRecognized)

        // Incomplete prefix is not recognized yet.
        let prefix = check("Kaffe")
        XCTAssertFalse(prefix.isTypedWordRecognized)

        // Complete valid word is recognized and eligible for center highlight.
        let full = check("Hallo")
        XCTAssertTrue(full.isTypedWordValid)
        XCTAssertTrue(full.isTypedWordRecognized)
        XCTAssertFalse(full.willAutoCorrect)

        // Typo auto-corrects instead of marking the typed word recognized.
        let typo = check("Hallp")
        XCTAssertFalse(typo.isTypedWordRecognized)
        XCTAssertTrue(typo.willAutoCorrect)
    }
}
