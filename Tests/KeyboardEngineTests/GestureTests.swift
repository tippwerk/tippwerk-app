import XCTest
@testable import KeyboardEngine

/// Swipe typing through AOSP native gesture decoding.
final class GestureTests: XCTestCase {
    let scale = 3.0

    /// A finger path through the key centres of `word`, sampled every ~8 pt at 60 Hz.
    static func path(for word: String, on layout: PlacedLayout, scale: Double) -> (xs: [Int32], ys: [Int32], ts: [Int32]) {
        let centers = word.compactMap { ch in
            layout.keys.first { $0.spec.action == .character(String(ch)) }.map { ($0.frame.midX, $0.frame.midY) }
        }
        var xs: [Int32] = [], ys: [Int32] = [], ts: [Int32] = []
        var t = 0.0
        func add(_ x: Double, _ y: Double) {
            xs.append(Int32(x * scale)); ys.append(Int32(y * scale)); ts.append(Int32(t)); t += 16
        }
        add(centers[0].0, centers[0].1)
        for (a, b) in zip(centers, centers.dropFirst()) {
            let d = hypot(b.0 - a.0, b.1 - a.1)
            let steps = max(1, Int(d / 8))
            for i in 1...steps {
                let f = Double(i) / Double(steps)
                add(a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f)
            }
        }
        return (xs, ys, ts)
    }

    func suggest(_ word: String, layout: PlacedLayout, dict: LatinDictionary) -> [String] {
        let geo = layout.makeGeometry(scale: scale)!
        let p = Self.path(for: word, on: layout, scale: scale)
        return dict.gestureSuggestions(xs: p.xs, ys: p.ys, times: p.ts, prevWords: [], keyboard: geo).map(\.word)
    }

    func testGermanWords() {
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        for w in ["hallo", "danke", "heute", "schön", "zeit"] {
            let r = suggest(w, layout: layout, dict: TestDicts.de)
            XCTAssertTrue(r.prefix(3).map { $0.lowercased() }.contains(w), "\(w): \(r.prefix(5))")
        }
    }

    /// Short straight swipes (w-e-r): upstream sampling kept only key-centre points, giving "WR".
    func testShortStraightSwipes() {
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        for w in ["wer", "er", "der", "wo", "es", "zu", "ist", "rein"] {
            let r = suggest(w, layout: layout, dict: TestDicts.de)
            XCTAssertEqual(r.first?.lowercased(), w, "\(w): \(r.prefix(5))")
        }
    }

    /// All-caps acronyms (WR, WG) must not beat the ordinary word on a wobbly swipe.
    func testAcronymsDoNotWin() {
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let geo = layout.makeGeometry(scale: scale)!
        let sug = Suggester(primary: TestDicts.de)
        // A path ~10 pt below the key centres: without the demotion "WG" wins.
        for (dx, dy): (Int32, Int32) in [(0, 30), (-20, 20), (20, 20), (0, 40)] {
            var p = Self.path(for: "weg", on: layout, scale: scale)
            p.xs = p.xs.map { $0 + dx }; p.ys = p.ys.map { $0 + dy }
            let r = sug.gestureSuggest(xs: p.xs, ys: p.ys, times: p.ts, prevWords: [], keyboard: geo)
            XCTAssertEqual(r.first, "weg", "offset \(dx),\(dy): \(r.prefix(5))")
        }
    }

    /// Split keyboard (landscape width, 30 % gap): swipes across the gap use the split geometry.
    func testSplitKeyboardWords() {
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 800, rowHeight: 50, splitGap: 240)
        for w in ["hallo", "danke", "heute", "zeit", "wer"] {
            let r = suggest(w, layout: layout, dict: TestDicts.de)
            XCTAssertTrue(r.prefix(3).map { $0.lowercased() }.contains(w), "\(w): \(r.prefix(5))")
        }
    }

    func testEnglishWords() {
        let layout = PlacedLayout.place(Layouts.qwerty(showGlobe: false), width: 402, rowHeight: 54)
        for w in ["hello", "thanks", "people", "world"] {
            let r = suggest(w, layout: layout, dict: TestDicts.en)
            XCTAssertTrue(r.prefix(3).map { $0.lowercased() }.contains(w), "\(w): \(r.prefix(5))")
        }
    }
}

/// InputLogic behaviour around swipes (phantom space, backspace removes the swiped word).
final class GestureInputTests: TypingTestCase {
    private func swipe(_ word: String) {
        let p = GestureTests.path(for: word, on: layout, scale: scale)
        logic.onGesture(xs: p.xs, ys: p.ys, times: p.ts, in: doc)
    }

    func testSwipedWordsGetSpacesAndCapitalisation() {
        swipe("hallo")
        XCTAssertEqual(doc.text, "Hallo")
        swipe("danke")
        XCTAssertEqual(doc.text, "Hallo danke")
        tap("!")
        XCTAssertEqual(doc.text, "Hallo danke!")
        tap(" ")
        swipe("heute")
        XCTAssertEqual(doc.text, "Hallo danke! Heute")
    }

    func testTypingAfterSwipeAddsSpace() {
        swipe("hallo")
        tap("du")
        XCTAssertEqual(doc.text, "Hallo du")
    }

    func testBackspaceRemovesSwipedWord() {
        tap("ich ")
        swipe("heute")
        XCTAssertEqual(doc.text, "Ich heute")
        tap("<")
        XCTAssertEqual(doc.text, "Ich ")
    }

    func testPickAlternativeReplacesSwipedWord() {
        swipe("schön")
        XCTAssertEqual(doc.text, "Schön")
        let alt = logic.suggestions.candidates.first!
        logic.pickSuggestion(alt, in: doc)
        XCTAssertEqual(doc.text, alt)
        swipe("heute")
        XCTAssertEqual(doc.text, alt + " heute")
    }
}

/// CoreML layout-agnostic neural swipe decoder tests (runs whenever `models/open/TippwerkSwipe.mlpackage` exists).
final class NeuralSwipeTests: XCTestCase {
    private let scale = 3.0

    private func loadDecoder() throws -> NeuralSwipeDecoder {
        let url = TestDicts.repoRoot.appendingPathComponent("models/open/TippwerkSwipe.mlpackage")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("TippwerkSwipe.mlpackage not present")
        }
        return try XCTUnwrap(NeuralSwipeDecoder(modelURL: url, computeUnits: .cpuOnly))
    }

    func testGermanAndUmlauts() throws {
        let neural = try loadDecoder()
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let geo = layout.makeGeometry(scale: scale)!
        let extraURL = TestDicts.repoRoot.appendingPathComponent("Resources/de_modern_swipe.txt")
        let extra = NeuralSwipeDecoder.loadSupplementWords(from: extraURL)
        for w in ["hallo", "danke", "heute", "schön", "können", "zeit", "überhaupt", "öffnen", "ändern"] {
            let p = GestureTests.path(for: w, on: layout, scale: scale)
            let r = neural.suggest(xs: p.xs, ys: p.ys, times: p.ts, dict: TestDicts.de, keyboard: geo, extraWords: extra).map(\.word)
            XCTAssertTrue(r.prefix(3).map { $0.lowercased() }.contains(w), "DE \(w): \(r.prefix(5))")
        }
        for (pathWord, expected) in [("gehts", "geht's"), ("klappts", "klappt's"), ("gibts", "gibt's")] {
            let p = GestureTests.path(for: pathWord, on: layout, scale: scale)
            let r = neural.suggest(xs: p.xs, ys: p.ys, times: p.ts, dict: TestDicts.de, keyboard: geo, extraWords: extra).map(\.word)
            XCTAssertEqual(r.first?.lowercased(), expected, "Swipe contraction \(pathWord): \(r.prefix(5))")
        }
    }

    func testGermanCompoundSwipes() throws {
        let neural = try loadDecoder()
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let geo = layout.makeGeometry(scale: scale)!
        let extraURL = TestDicts.repoRoot.appendingPathComponent("Resources/de_modern_swipe.txt")

        let sug = Suggester(primary: TestDicts.de)
        sug.supplement = TestDicts.deExtended
        sug.supplementSwipeURL = extraURL
        sug.neuralSwipe = neural

        for expected in ["Bananenbrot", "Apfelkuchen", "Passwortmanager", "Kaffeebecher", "Geburtstagskuchen", "Kartoffelsalat", "Fahrradhelm"] {
            let p = GestureTests.path(for: expected.lowercased(), on: layout, scale: scale)
            let r = sug.gestureSuggest(xs: p.xs, ys: p.ys, times: p.ts, prevWords: [], keyboard: geo)
            XCTAssertEqual(r.first, expected, "Compound swipe \(expected): \(r.prefix(5))")
        }

        // Single words must stay unaffected (no spurious splits).
        for single in ["Bananen", "Wochenende", "Hallo"] {
            let p = GestureTests.path(for: single.lowercased(), on: layout, scale: scale)
            let r = sug.gestureSuggest(xs: p.xs, ys: p.ys, times: p.ts, prevWords: [], keyboard: geo)
            XCTAssertEqual(r.first?.lowercased(), single.lowercased(), "Single word \(single): \(r.prefix(5))")
        }
    }

    func testEnglishAndNumberRowInvariance() throws {
        let neural = try loadDecoder()
        let layout = PlacedLayout.place(Layouts.qwerty(showGlobe: false).withNumberRow(), width: 402, rowHeight: 54)
        let geo = layout.makeGeometry(scale: scale)!
        for w in ["hello", "thanks", "people", "world", "tomorrow"] {
            let p = GestureTests.path(for: w, on: layout, scale: scale)
            let r = neural.suggest(xs: p.xs, ys: p.ys, dict: TestDicts.en, keyboard: geo).map(\.word)
            XCTAssertTrue(r.prefix(3).map { $0.lowercased() }.contains(w), "EN+NumRow \(w): \(r.prefix(5))")
        }
    }

    func testSplitKeyboardInvariance() throws {
        let neural = try loadDecoder()
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 800, rowHeight: 50, splitGap: 240)
        let geo = layout.makeGeometry(scale: scale)!
        for w in ["hallo", "danke", "heute", "zeit"] {
            let p = GestureTests.path(for: w, on: layout, scale: scale)
            let r = neural.suggest(xs: p.xs, ys: p.ys, dict: TestDicts.de, keyboard: geo).map(\.word)
            XCTAssertTrue(r.prefix(3).map { $0.lowercased() }.contains(w), "Split \(w): \(r.prefix(5))")
        }
    }

    /// Regression test: bilingual swipe + userHistory uses 3 tries (DE + userHistory + EN).
    /// Cache must keep all 3 hot so consecutive swipes never rebuild tries (was thrashing at limit=2!).
    func testMultilingualWithUserHistoryDoesNotThrashTrieCache() throws {
        let neural = try loadDecoder()
        let layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let geo = layout.makeGeometry(scale: scale)!
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("swipe-cache-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let hist = try XCTUnwrap(LatinDictionary.openUserHistory(directory: tmpDir, locale: "de_DE"))
        _ = hist.learn("Tippwerk", after: [], isValid: true)

        let sug = Suggester(primary: TestDicts.de)
        sug.userHistory = hist
        sug.secondary = [TestDicts.en]
        sug.gestureMultilingual = true
        sug.neuralSwipe = neural
        sug.prewarmGesture(keyboard: geo)

        let p = GestureTests.path(for: "hallo", on: layout, scale: scale)
        // Warm call + 5 consecutive swipes must complete in milliseconds (no 100 ms trie rebuilds!).
        _ = sug.gestureSuggest(xs: p.xs, ys: p.ys, times: p.ts, prevWords: [], keyboard: geo)
        let t0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<5 {
            let r = sug.gestureSuggest(xs: p.xs, ys: p.ys, times: p.ts, prevWords: [], keyboard: geo)
            XCTAssertEqual(r.first?.lowercased(), "hallo")
        }
        let avgMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0 / 5.0
        XCTAssertLessThan(avgMs, 50.0, "Swipe avg \(avgMs) ms — trie cache is thrashing!")
    }
}
