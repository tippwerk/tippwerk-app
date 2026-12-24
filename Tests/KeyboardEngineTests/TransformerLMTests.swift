import XCTest
@testable import KeyboardEngine

/// Context re-ranking + next-word predictions with the real transformer models.
final class TransformerLMTests: XCTestCase {
    static let root = TestDicts.repoRoot
    static let de: TransformerLM? = TransformerLM(path: root.appendingPathComponent("models/open/de_tippwerk_q4_0_emb8.gguf").path)
    static let en: TransformerLM? = TransformerLM(path: root.appendingPathComponent("models/open/en_distilgpt2_q4_0.gguf").path)

    /// Skips cleanly without the downloaded German model (a skip thrown inside XCTAssert counts as
    /// a failure).
    override func setUpWithError() throws {
        if Self.de == nil { throw XCTSkip("model missing (scripts/fetch-models.sh)") }
    }

    func lm(_ german: Bool) throws -> TransformerLM {
        guard let m = german ? Self.de : Self.en else { throw XCTSkip("model missing (scripts/fetch-models.sh)") }
        return m
    }

    /// Types `typed` (key centres) after `context` and returns the suggestions.
    func run(_ context: String, _ typed: String, german: Bool = true, withLM: Bool = true) throws -> SuggestedWords {
        let p = PlacedLayout.place(german ? Layouts.german(showGlobe: false) : Layouts.qwerty(showGlobe: false),
                                   width: 402, rowHeight: 54)
        var c = WordComposer()
        for ch in typed {
            let k = p.keys.first { $0.spec.action == .character(String(ch).lowercased()) }!
            c.add(codePoint: Int32(ch.unicodeScalars.first!.value), x: Int32(k.frame.midX * 3), y: Int32(k.frame.midY * 3))
        }
        let s = Suggester(primary: german ? TestDicts.de : TestDicts.en)
        if withLM { s.languageModel = try lm(german) }
        let prev = InputLogic.previousWords(contextBefore: context, composing: "")
        return s.suggest(composer: c, prevWords: prev, keyboard: p.makeGeometry(scale: 3),
                         autoCorrectEnabled: true, context: context)
    }

    func testContextPicksTheRightCorrection() throws {
        XCTAssertEqual(try run("Ich ", "bim", withLM: false).autoCorrection, "beim")
        XCTAssertEqual(try run("Ich ", "bim").autoCorrection, "bin")
        XCTAssertEqual(try run("Ich habe ", "hunfer").autoCorrection, "Hunger")
    }

    func testMissingSpaceIsSplitInContext() throws {
        for (ctx, typed, want) in [("Ich weiß nicht ", "waskönnen", "was können"), ("Morgen ", "ichbin", "ich bin"),
                                   ("Sag mal ", "hastdu", "hast du"), ("Ich habe ", "keineahnung", "keine Ahnung"),
                                   ("Kannst du ", "mirbitte", "mir bitte"), ("Ich ", "habedich", "habe dich"),
                                   ("Ich ", "binda", "bin da"), ("Wir ", "sehenuns", "sehen uns"),
                                   ("Wir ", "habenkeine", "haben keine"), ("Ich ", "binjetztda", "bin jetzt da"),
                                   // space bar missed into the row above it
                                   ("Was ", "wasnkönnen", "was können")] {
            XCTAssertEqual(try run(ctx, typed).autoCorrection, want, typed)
        }
    }

    func testCompoundsAreNotSplit() throws {
        XCTAssertEqual(try run("Das ist eine ", "haustür").autoCorrection, "Haustür")
        XCTAssertEqual(try run("Ich brauche eine ", "kaffeetasse").autoCorrection, "Kaffeetasse")
        let cable = try run("Das ", "handyladekabel")
        XCTAssertFalse(cable.autoCorrection?.contains(" ") ?? false, cable.autoCorrection ?? "")
    }

    func testSplitCandidateWithoutLM() throws {
        let s = try run("Ich ", "ichbin", withLM: false)
        XCTAssertTrue(s.candidates.prefix(3).contains("ich bin"), "\(s.candidates)")
        XCTAssertNotEqual(s.autoCorrection, "ich bin")
    }

    func testClearCorrectionsUnchanged() throws {
        for (ctx, typed, want) in [("Wir sehen uns ", "morgrn", "morgen"), ("Das ", "ust", "ist"),
                                   ("Wie ", "gwht", "geht"), ("Das ist ", "wirklixh", "wirklich"),
                                   ("Ich bin so ", "mude", "müde"), ("Kannst du mich ", "anrufem", "anrufen"),
                                   ("", "danle", "Danke"), ("Bis ", "spözer", "später")] {
            XCTAssertEqual(try run(ctx, typed).autoCorrection, want, "\(ctx)\(typed)")
        }
    }

    func testValidWordsNotTouched() throws {
        for (ctx, typed) in [("Ich ", "bin"), ("Das war ", "weise"), ("Das ist ", "Haus")] {
            XCTAssertNil(try run(ctx, typed).autoCorrection, "\(ctx)\(typed)")
        }
    }

    func testGermanContextCapitalization() throws {
        let p = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let s = Suggester(primary: TestDicts.de)
        s.supplement = TestDicts.deExtended
        s.languageModel = try lm(true)
        func check(_ ctx: String, _ typed: String) -> SuggestedWords {
            var c = WordComposer()
            for ch in typed {
                let k = p.keys.first { $0.spec.action == .character(String(ch).lowercased()) }
                c.add(codePoint: Int32(ch.unicodeScalars.first!.value),
                      x: k.map { Int32($0.frame.midX * 3) } ?? -1,
                      y: k.map { Int32($0.frame.midY * 3) } ?? -1)
            }
            let prev = InputLogic.previousWords(contextBefore: ctx, composing: "")
            return s.suggest(composer: c, prevWords: prev, keyboard: p.makeGeometry(scale: 3),
                             autoCorrectEnabled: true, context: ctx)
        }
        // Ambiguous noun/verb/adverb words capitalise in noun context...
        XCTAssertEqual(check("von meinem jetzigen ", "stand").autoCorrection, "Stand")
        XCTAssertEqual(check("Das ", "essen").autoCorrection, "Essen")
        XCTAssertEqual(check("Ich habe viele ", "fragen").autoCorrection, "Fragen")
        XCTAssertEqual(check("Mein ganzes ", "leben").autoCorrection, "Leben")
        // ...and stay lower-cased in verb/adverb context.
        XCTAssertNil(check("Er ", "stand").autoCorrection)
        XCTAssertNil(check("Wir ", "essen").autoCorrection)
        XCTAssertNil(check("Ich wollte dich ", "fragen").autoCorrection)
        XCTAssertNil(check("Wir sehen uns ", "morgen").autoCorrection)
    }

    func testStrengthModesGerman() throws {
        let deLM = try lm(true)
        let p = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let geom = p.makeGeometry(scale: 3)
        let cases: [(ctx: String, typed: String, want: String)] = [
            ("", "Quadratschödel", "Quadratschädel"),
            ("Du ", "quadratschödel", "Quadratschädel"),
            ("und ", "bananenbrot", "Bananenbrot"),
            ("Mein ", "passwortmanager", "Passwortmanager"),
            ("Mein ", "homeofice", "Homeoffice"),
            ("Meine ", "zugangsdtenbank", "Zugangsdatenbank"),
            ("Das ", "wörterbuch", "Wörterbuch"),
            ("Mein ", "auto", "Auto"),
            ("Ein ", "backup", "Backup"),
            ("von meinem jetzigen ", "stand", "Stand"),
        ]
        for mode in [AutoCorrectMode.modest, .aggressive, .veryAggressive] {
            let s = Suggester(primary: TestDicts.de)
            s.supplement = TestDicts.deExtended
            s.secondary = [TestDicts.en]
            s.languageModel = deLM
            s.mode = mode
            s.systemGuesses = { w in
                switch w.lowercased() {
                case "homeofice": return ["Homeoffice"]
                case "zugangsdtenbank": return ["Zugangsdatenbank"]
                default: return []
                }
            }
            for (ctx, typed, want) in cases {
                var c = WordComposer()
                if typed.first?.isUppercase == true { c.capitalizedMode = .firstChar }
                for ch in typed {
                    let k = p.keys.first { $0.spec.action == .character(String(ch).lowercased()) }
                    c.add(codePoint: Int32(ch.unicodeScalars.first!.value),
                          x: k.map { Int32($0.frame.midX * 3) } ?? -1,
                          y: k.map { Int32($0.frame.midY * 3) } ?? -1)
                }
                let prev = InputLogic.previousWords(contextBefore: ctx, composing: "")
                let res = s.suggest(composer: c, prevWords: prev, keyboard: geom, autoCorrectEnabled: true, context: ctx)
                XCTAssertEqual(res.autoCorrection, want, "[\(mode)] '\(ctx)\(typed)' -> cands=\(Array(res.candidates.prefix(4)))")
            }
        }
    }

    func testEnglish() throws {
        XCTAssertEqual(try run("I want to ", "ho", german: false).candidates.first, "go")
        XCTAssertEqual(try run("See you ", "tomorow", german: false).autoCorrection, "tomorrow")
    }

    func testNextWordPredictions() throws {
        let r = try run("Wie geht es ", "")
        XCTAssertTrue(r.isPrediction)
        XCTAssertTrue(r.candidates.prefix(3).contains("dir"), "\(r.candidates)")
        let e = try run("How are ", "", german: false)
        XCTAssertTrue(e.candidates.prefix(3).contains("you"), "\(e.candidates)")
    }

    /// Word log-probability ordering and consistency across single- and multi-token words.
    func testWordScoresMatchReference() throws {
        let deLM = try lm(true)
        let deScores = deLM.logProbabilities(context: "Ich habe ", words: ["Hunger", "hunger", "Hunde", "xqzvy", ""])
        XCTAssertGreaterThan(deScores[0], deScores[1], "Hunger > hunger")
        XCTAssertGreaterThan(deScores[0], deScores[2], "Hunger > Hunde")
        XCTAssertGreaterThan(deScores[2], deScores[3], "Hunde > xqzvy")
        XCTAssertEqual(deScores[4], -.infinity)

        let enLM = try lm(false)
        let enScores = enLM.logProbabilities(context: "See you ", words: ["tomorrow", "tomorow", "later"])
        XCTAssertGreaterThan(enScores[0], enScores[1], "tomorrow > tomorow")
        XCTAssertGreaterThan(enScores[2], enScores[1], "later > tomorow")
    }
}

/// The LM context window (no model needed).
final class LMContextTrimTests: XCTestCase {
    func testShortContextUnchanged() {
        var anchor = ""
        XCTAssertEqual(TransformerLM.trimmed("Hallo Welt", anchor: &anchor), "Hallo Welt")
    }

    /// Long texts are cut at a word boundary, and the start stays put while typing on.
    func testStartIsStableAtAWordBoundary() {
        var anchor = ""
        var text = (1...30).map { "wort\($0)" }.joined(separator: " ") + " "
        let first = TransformerLM.trimmed(text, anchor: &anchor)
        XCTAssertLessThanOrEqual(first.count, 144)
        XCTAssertTrue(first.hasPrefix("wort"), first)
        XCTAssertTrue(text.hasSuffix(first))
        text += "noch ein paar "
        let second = TransformerLM.trimmed(text, anchor: &anchor)
        XCTAssertEqual(second, first + "noch ein paar ")
        // Grown past the limit: a new start, again at a word.
        text += String(repeating: "mehr ", count: 10)
        let third = TransformerLM.trimmed(text, anchor: &anchor)
        XCTAssertLessThanOrEqual(third.count, 144)
        XCTAssertNotEqual(third.prefix(10), first.prefix(10))
        XCTAssertTrue(text.hasSuffix(third))
        XCTAssertFalse(third.first?.isWhitespace ?? true)
    }
}
