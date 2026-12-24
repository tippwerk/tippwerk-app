import XCTest
@testable import KeyboardEngine

/// In-model correction with Tippwerk's own German model (models/open/de_tippwerk_q4_0_emb8.gguf,
/// fine-tuned on scripts/typo_noise.py examples). Skipped when the model isn't downloaded.
final class InModelCorrectionTests: XCTestCase {
    static let model: TransformerLM? = TransformerLM(
        path: TestDicts.repoRoot.appendingPathComponent("models/open/de_tippwerk_q4_0_emb8.gguf").path)

    override func setUpWithError() throws {
        guard let m = Self.model, m.supportsCorrection else { throw XCTSkip("Tippwerk correction model missing") }
    }

    /// Taps at the key centres; `slip` moves the tap at position i 45% of the way toward another key
    /// (a near miss).
    private func run(_ context: String, _ typed: String, slip: [Int: Character] = [:]) -> SuggestedWords {
        let p = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let key = { (ch: Character) in p.keys.first { $0.spec.action == .character(String(ch).lowercased()) }! }
        var c = WordComposer()
        for (i, ch) in typed.enumerated() {
            let k = key(ch)
            var x = k.frame.midX, y = k.frame.midY
            if let to = slip[i] { x += (key(to).frame.midX - x) * 0.45; y += (key(to).frame.midY - y) * 0.45 }
            c.add(codePoint: Int32(ch.unicodeScalars.first!.value), x: Int32(x * 3), y: Int32(y * 3))
        }
        let s = Suggester(primary: TestDicts.de)
        s.languageModel = Self.model
        return s.suggest(composer: c, prevWords: InputLogic.previousWords(contextBefore: context, composing: ""),
                         keyboard: p.makeGeometry(scale: 3), autoCorrectEnabled: true, context: context)
    }

    func testModelNamesTheMeantWord() {
        let c = Self.model!.corrections(context: "Ich habe heute keine", typed: "zeut", count: 3)
        XCTAssertEqual(c.first?.word, "Zeit", "\(c)")
        XCTAssertGreaterThan(c.first?.probability ?? 0, 0.3)
    }

    func testTyposAreCorrectedInContext() {
        for (ctx, typed, want) in [("Ich habe heute keine ", "zeut", "Zeit"), ("Kannst du mich ", "anrifen", "anrufen"),
                                   ("Wir sehen uns ", "morgrn", "morgen"), ("Das ist ", "wirklixh", "wirklich"),
                                   ("Ich ", "habedich", "habe dich")] {
            XCTAssertEqual(run(ctx, typed).autoCorrection, want, typed)
        }
    }

    func testCorrectWordsStay() {
        for (ctx, typed) in [("Ich bin ", "müde"), ("Das ist eine ", "Haustür"), ("Wir gehen ", "heute")] {
            XCTAssertNil(run(ctx, typed).autoCorrection, typed)
        }
    }

    func testRealWordErrorsAreCorrected() {
        for (ctx, typed, slip, want) in [("Deine Mutter ist ", "win", [0: Character("e")], "ein"),
                                         ("Ich gehe jetzt nach ", "Hase", [2: "d"], "Hause"),
                                         ("Wir sehen ", "ins", [0: "u"], "uns")] {
            XCTAssertEqual(run(ctx, typed, slip: slip).autoCorrection, want, typed)
        }
        // Real words that fit stay, even if a one-letter neighbour exists.
        for (ctx, typed) in [("Ich gehe ", "mit"), ("Wir gehen ", "ins"), ("Der ", "Hase")] {
            XCTAssertNil(run(ctx, typed).autoCorrection, typed)
        }
        // Taps dead in the key centres are strong evidence for the typed letters: offered, not forced.
        XCTAssertTrue(run("Ich gehe jetzt nach ", "Hase").candidates.prefix(2).contains("Hause"))
        // Ambiguous: not replaced, but the model's word is among the first suggestions.
        let s = run("Kannst du ", "mit", slip: [2: "r"])
        XCTAssertNil(s.autoCorrection)
        XCTAssertTrue(s.candidates.prefix(2).contains("mir"), "\(s.candidates.prefix(4))")
    }

    func testCaseAndSplitFixes() {
        XCTAssertEqual(run("Aber das ist der einzige ", "abend").autoCorrection, "Abend")
        XCTAssertEqual(run("Das Hören und ", "dasSprechen").autoCorrection, "das Sprechen")
        XCTAssertEqual(run("Alle zusammen haben ", "dieErfahrungen").autoCorrection, "die Erfahrungen")
        XCTAssertNil(run("Können ", "sie").autoCorrection)  // polite form: left to the user
        XCTAssertEqual(Suggester.keepTypedCapitals(of: "wasDu", in: "was du"), "was Du")
        XCTAssertEqual(Suggester.keepTypedCapitals(of: "wasdu", in: "was du"), "was du")
    }

    func testCompletionWhileTyping() throws {
        guard Self.model!.supportsCompletion else { throw XCTSkip("model without completion") }
        let c = Self.model!.completions(context: "Lassen Sie uns gemeinsam neue", typed: "Erfah", keyWeights: nil, count: 3)
        XCTAssertTrue(c.contains { $0.word == "Erfahrungen" }, "\(c)")
        // A sloppy prefix still completes to the meant word, and it reaches the suggestion bar.
        let s = run("Ich habe heute keine ", "zei", slip: [1: "r"])
        XCTAssertTrue(s.candidates.prefix(3).contains("Zeit"), "\(s.candidates.prefix(4))")
    }

    func testSingleEdit() {
        XCTAssertTrue(Suggester.isSingleEdit("win", "ein"))
        XCTAssertTrue(Suggester.isSingleEdit("hase", "hause"))
        XCTAssertTrue(Suggester.isSingleEdit("dei", "die"))
        XCTAssertFalse(Suggester.isSingleEdit("win", "win"))
        XCTAssertFalse(Suggester.isSingleEdit("win", "eis"))
        XCTAssertFalse(Suggester.isSingleEdit("ab", "abcd"))
    }

    func testBaseModelWithoutFlagDoesNotCorrect() throws {
        let base = TestDicts.repoRoot.appendingPathComponent("runs/de-base/de_tippwerk_base_q4_0_emb8.gguf").path
        guard let m = TransformerLM(path: base) else { throw XCTSkip("base model missing") }
        XCTAssertFalse(m.supportsCorrection)
        XCTAssertTrue(m.corrections(context: "Ich", typed: "hsbe", count: 3).isEmpty)
    }
}

final class KeyMixTests: XCTestCase {
    func testMixFollowsTouchPoint() throws {
        let p = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let geo = try XCTUnwrap(p.makeGeometry(scale: 3))
        let w = try XCTUnwrap(p.keys.first { $0.spec.action == .character("w") })
        var c = WordComposer()
        c.add(codePoint: 0x77, x: Int32(w.hitBox.midX * 3), y: Int32(w.hitBox.midY * 3))         // centre
        c.add(codePoint: 0x77, x: Int32(w.hitBox.x * 3 + 2), y: Int32(w.hitBox.midY * 3))      // left edge
        c.add(codePoint: 0xDF, x: -1, y: -1)                                                      // ß, no point
        let m = try XCTUnwrap(KeyMix.weights(composer: c, count: 3, keyboard: geo, sigma: 0.4))
        let i = { (ch: Character) in KeyMix.alphabet.firstIndex(of: ch)! }
        XCTAssertGreaterThan(m[0][i("w")], 0.8)
        XCTAssertGreaterThan(m[1][i("q")], 0.3)
        XCTAssertGreaterThan(m[1][i("w")], m[1][i("q")] - 0.2)
        XCTAssertEqual(m[2][i("ß")], 1)
        for row in m { XCTAssertEqual(row.reduce(0, +), 1, accuracy: 1e-4) }
    }
}
