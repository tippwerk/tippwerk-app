import XCTest
@testable import KeyboardEngine

/// Bundled additional languages (es, fr, it, pt_BR, ru): layout + dictionary work together.
final class LanguageTests: XCTestCase {
    let scale = 3.0

    func run(_ typed: String, dict: LatinDictionary, layout: KeyboardLayout) -> SuggestedWords {
        let p = PlacedLayout.place(layout, width: 402, rowHeight: 54)
        var c = WordComposer()
        for ch in typed {
            let key = p.keys.first { $0.spec.action == .character(String(ch)) }!
            c.add(codePoint: Int32(ch.unicodeScalars.first!.value),
                  x: Int32(key.frame.midX * scale), y: Int32(key.frame.midY * scale))
        }
        return Suggester(primary: dict).suggest(composer: c, prevWords: [.beginningOfSentence],
                                                keyboard: p.makeGeometry(scale: scale), autoCorrectEnabled: true)
    }

    func dict(_ id: String, _ locale: String) -> LatinDictionary {
        LatinDictionary(path: TestDicts.rawDir.appendingPathComponent("main_\(id).dict").path, locale: locale)!
    }

    func testLayoutsHaveLanguageKeys() {
        func chars(_ lang: String) -> Set<String> {
            Set(Layouts.letters(language: lang, showGlobe: false).rows.flatMap(\.keys).compactMap {
                if case .character(let c) = $0.action { return c } else { return nil }
            })
        }
        XCTAssertTrue(chars("es").contains("ñ"))
        XCTAssertTrue(chars("pt_br").contains("ç"))
        XCTAssertEqual(Layouts.letters(language: "fr", showGlobe: false).rows[0].keys.first?.action, .character("a"))
        XCTAssertTrue(chars("ru").isSuperset(of: ["й", "ж", "э", "ю"]))
        XCTAssertEqual(Layouts.letters(language: "xx", showGlobe: false).name, "English")
    }

    func testTypoCorrection() {
        let cases: [(String, String, String, String)] = [
            ("es", "es", "graciaa", "gracias"),
            ("fr", "fr", "bonjoue", "bonjour"),
            ("it", "it", "grazir", "grazie"),
            ("pt_br", "pt_BR", "obrigaso", "obrigado"),
            ("ru", "ru", "спасибл", "спасибо"),
        ]
        for (id, locale, typed, want) in cases {
            let r = run(typed, dict: dict(id, locale), layout: Layouts.letters(language: id, showGlobe: false))
            XCTAssertEqual(r.autoCorrection, want, "\(id): \(r)")
        }
    }

    func testSeamlessBilingualGermanAndEnglish() {
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let geo = layout.makeGeometry(scale: scale)!
        let sug = Suggester(primary: TestDicts.de)
        sug.secondary = [TestDicts.en]
        sug.gestureMultilingual = true

        func compose(_ word: String) -> WordComposer {
            var c = WordComposer()
            for ch in word {
                let k = layout.keys.first { $0.spec.action == .character(String(ch)) }!
                c.add(codePoint: Int32(ch.unicodeScalars.first!.value),
                      x: Int32(k.frame.midX * scale), y: Int32(k.frame.midY * scale))
            }
            return c
        }

        // 1) Writing an English sentence on the German layout auto-corrects English typos!
        let enTypo = sug.suggest(composer: compose("tomorow"), prevWords: [PrevWord("you"), PrevWord("see")],
                                 keyboard: geo, autoCorrectEnabled: true, context: "See you ")
        XCTAssertEqual(enTypo.autoCorrection, "tomorrow", "English typo in English context on DE layout: \(enTypo)")

        // 2) Writing German still fixes "fur" -> "für" even with English enabled!
        let deAccent = sug.suggest(composer: compose("fur"), prevWords: [PrevWord("ist"), PrevWord("das")],
                                   keyboard: geo, autoCorrectEnabled: true, context: "Das ist ")
        XCTAssertEqual(deAccent.autoCorrection, "für", "German accent fix in German context: \(deAccent)")

        // 3) Swiping an unmistakable English word on the German layout works directly (Slot 0)!
        let p = GestureTests.path(for: "tomorrow", on: layout, scale: scale)
        let swiped = sug.gestureSuggest(xs: p.xs, ys: p.ys, times: p.ts, prevWords: [PrevWord("you")],
                                        keyboard: geo, context: "See you ")
        XCTAssertEqual(swiped.first?.lowercased(), "tomorrow", "Bilingual swipe EN on DE layout: \(swiped)")

        // 4) Bilingual English next-word predictions (never empty, never German noise).
        let enNext = sug.suggest(composer: WordComposer(), prevWords: [PrevWord("tomorrow"), PrevWord("you")],
                                 keyboard: geo, autoCorrectEnabled: true, context: "See you tomorrow ")
        XCTAssertFalse(enNext.candidates.isEmpty, "Expected English next-word predictions after 'See you tomorrow '")
        XCTAssertTrue(enNext.candidates.contains("morning") || enNext.candidates.contains("at"), "Got: \(enNext.candidates)")

        // 5) Contractions: "gehts" -> "geht's", "klappts" -> "klappt's", dynamic "<verb>ts",
        // "dont" -> "don't", "im" stays "im" in DE and becomes "I'm" in EN!
        let deContr = sug.suggest(composer: compose("gehts"), prevWords: [PrevWord("wie")],
                                  keyboard: geo, autoCorrectEnabled: true, context: "Wie ")
        XCTAssertEqual(deContr.autoCorrection, "geht's", "German contraction: \(deContr)")

        let klappts = sug.suggest(composer: compose("klappts"), prevWords: [PrevWord("heute")],
                                  keyboard: geo, autoCorrectEnabled: true, context: "Heute ")
        XCTAssertEqual(klappts.autoCorrection, "klappt's", "German contraction klappts: \(klappts)")

        let dynContr = sug.suggest(composer: compose("reagierts"), prevWords: [PrevWord("wie")],
                                   keyboard: geo, autoCorrectEnabled: true, context: "Wie ")
        XCTAssertEqual(dynContr.autoCorrection, "reagiert's", "Dynamic German verb+s contraction: \(dynContr)")

        let nichts = sug.suggest(composer: compose("nichts"), prevWords: [PrevWord("macht")],
                                 keyboard: geo, autoCorrectEnabled: true, context: "Das macht ")
        XCTAssertNil(nichts.autoCorrection, "'nichts' must never become contraction: \(nichts)")

        let enContr = sug.suggest(composer: compose("dont"), prevWords: [PrevWord("i")],
                                  keyboard: geo, autoCorrectEnabled: true, context: "I ")
        XCTAssertEqual(enContr.autoCorrection, "don't", "English contraction: \(enContr)")

        let deIm = sug.suggest(composer: compose("im"), prevWords: [PrevWord("bin")],
                               keyboard: geo, autoCorrectEnabled: true, context: "Ich bin ")
        XCTAssertNil(deIm.autoCorrection, "'im' must remain German in German context: \(deIm)")

        let enIm = sug.suggest(composer: compose("im"), prevWords: [PrevWord("think"), PrevWord("you")],
                               keyboard: geo, autoCorrectEnabled: true, context: "Do you think ")
        XCTAssertEqual(enIm.autoCorrection, "I'm", "'im' should auto-correct to I'm in English context: \(enIm)")
    }

    func testSmartTypographicQuotes() {
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let sug = Suggester(primary: TestDicts.de)
        let logic = InputLogic(suggester: sug)
        logic.keyboard = layout.makeGeometry(scale: 3)
        logic.smartQuotes = ("„", "“")
        let doc = FakeDoc()

        logic.onCharacter("\"", in: doc)
        logic.onCharacter("H", in: doc)
        logic.onCharacter("i", in: doc)
        logic.onCharacter("\"", in: doc)
        XCTAssertEqual(doc.text, "„Hi“")

        // Literal field (URL/password/code) keeps straight ASCII quotes.
        let literalDoc = FakeDoc()
        logic.traits = FieldTraits(isLiteralField: true)
        logic.onCharacter("\"", in: literalDoc)
        XCTAssertEqual(literalDoc.text, "\"")
    }

    func testGermanConfusablePairsWithLM() throws {
        let lmPath = TestDicts.repoRoot.appendingPathComponent("models/open/de_tippwerk_q4_0_emb8.gguf").path
        guard FileManager.default.fileExists(atPath: lmPath), let lm = TransformerLM(path: lmPath) else {
            throw XCTSkip("de_tippwerk_q4_0_emb8.gguf not present")
        }
        let scale = 3.0
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let geo = layout.makeGeometry(scale: scale)!
        let sug = Suggester(primary: TestDicts.de)
        sug.languageModel = lm

        func compose(_ word: String) -> WordComposer {
            var c = WordComposer()
            for ch in word {
                let k = layout.keys.first { $0.spec.action == .character(String(ch)) }!
                c.add(codePoint: Int32(ch.unicodeScalars.first!.value),
                      x: Int32(k.frame.midX * scale), y: Int32(k.frame.midY * scale))
            }
            return c
        }

        // "Ich hoffe, das" -> "dass" (clear subordinating clause after comma)
        let dassRes = sug.suggest(composer: compose("das"), prevWords: [PrevWord("hoffe"), PrevWord("Ich")],
                                  keyboard: geo, autoCorrectEnabled: true, context: "Ich hoffe, ")
        XCTAssertEqual(dassRes.autoCorrection, "dass", "Expected 'dass' after 'Ich hoffe, ': \(dassRes)")

        // "Das" before a noun context stays "das" (no false correction!)
        let dasRes = sug.suggest(composer: compose("das"), prevWords: [PrevWord("ist")],
                                 keyboard: geo, autoCorrectEnabled: true, context: "Wo ist ")
        XCTAssertNil(dasRes.autoCorrection, "Should not wrongly flip 'das' after 'Wo ist ': \(dasRes)")

        // "Ihr seit" -> offers "seid" among top candidates (or auto-corrects to it)
        let seidRes = sug.suggest(composer: compose("seit"), prevWords: [PrevWord("ihr")],
                                  keyboard: geo, autoCorrectEnabled: true, context: "Wann kommt ihr, ihr ")
        XCTAssertTrue(seidRes.autoCorrection == "seid" || seidRes.candidates.prefix(2).contains("seid"),
                      "Expected 'seid' offered after 'ihr ': \(seidRes)")
    }

    func testBlockAndUnblockSuggestion() {
        let sug = Suggester(primary: TestDicts.de)
        sug.personalWords = ["Tippwerkisch"]
        let logic = InputLogic(suggester: sug)
        let doc = FakeDoc()
        for ch in "tippw" { logic.onCharacter(String(ch), in: doc) }
        XCTAssertTrue(logic.suggestions.candidates.contains("Tippwerkisch"))

        // Blocking removes it immediately without losing the active composing word.
        sug.blacklist.insert("tippwerkisch")
        logic.removeBlockedSuggestion("Tippwerkisch", in: doc)
        XCTAssertEqual(logic.composer.typedWord, "tippw")
        XCTAssertFalse(logic.suggestions.candidates.contains("Tippwerkisch"))

        // Unblocking restores it cleanly.
        sug.blacklist.remove("tippwerkisch")
        logic.refreshSuggestions(in: doc)
        XCTAssertTrue(logic.suggestions.candidates.contains("Tippwerkisch"))

        // Blocking a real dictionary word ("brot" / "Brot") must mark it invalid when typed again
        // (so the strip shows it in quotes as unknown verbatim text and allows auto-correction),
        // even if it exists in primary/supplement/secondary/OS dictionaries.
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let geo = layout.makeGeometry(scale: scale)!
        let sugDict = Suggester(primary: TestDicts.de)
        sugDict.secondary = [TestDicts.en]
        sugDict.systemValidWord = { $0.lowercased() == "brot" }
        var comp = WordComposer()
        for ch in "brot" {
            let k = layout.keys.first { $0.spec.action == .character(String(ch)) }!
            comp.add(codePoint: Int32(ch.unicodeScalars.first!.value),
                     x: Int32(k.frame.midX * scale), y: Int32(k.frame.midY * scale))
        }
        let beforeBlock = sugDict.suggest(composer: comp, prevWords: [.beginningOfSentence], keyboard: geo, autoCorrectEnabled: true)
        XCTAssertTrue(beforeBlock.isTypedWordValid || beforeBlock.candidates.contains { $0.lowercased() == "brot" },
                      "Expected 'brot'/'Brot' to be recognized before blocking: \(beforeBlock)")

        sugDict.blacklist.insert("brot")
        let afterBlock = sugDict.suggest(composer: comp, prevWords: [.beginningOfSentence], keyboard: geo, autoCorrectEnabled: true)
        XCTAssertFalse(afterBlock.isTypedWordValid, "Blocked word 'brot' must be marked invalid (shown in quotes): \(afterBlock)")
        XCTAssertFalse(afterBlock.candidates.contains { $0.lowercased() == "brot" },
                       "Blocked word 'brot' must never appear in candidates: \(afterBlock)")
    }
}
