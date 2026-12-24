import XCTest
@testable import KeyboardEngine

final class KeyBoostTests: XCTestCase {
    func testWeightsFromCompletions() {
        let s = SuggestedWords(typedWord: "Hal", candidates: ["Hallo", "Halt", "Hals", "Hand"], isTypedWordValid: false,
                               willAutoCorrect: false, isPrediction: false)
        let w = s.nextLetterWeights()
        XCTAssertEqual(w["l"], 1)
        XCTAssertEqual(w["t"]!, 0.5, accuracy: 0.001)
        XCTAssertNil(w["n"], "not an extension of the typed word")
    }

    func testBorderTapGoesToBoostedNeighbour() {
        let placed = PlacedLayout.place(Layouts.letters(language: "de", showGlobe: false), width: 400, rowHeight: 50)
        let e = placed.keys.first { $0.spec.action == .character("e") }!
        let r = placed.keys.first { $0.spec.action == .character("r") }!
        // Just inside e's visible key, next to r.
        let x = e.frame.maxX - 2, y = e.frame.midY
        XCTAssertEqual(placed.key(at: x, y)?.spec.action, .character("e"))
        XCTAssertEqual(placed.key(at: x, y, boost: ["r": 1], reach: 12)?.spec.action, .character("r"))
        XCTAssertEqual(placed.key(at: x, y, boost: ["r": 1, "e": 1], reach: 12)?.spec.action, .character("e"))
        // Centre and inner 55% core of e: never stolen even under max boost.
        XCTAssertEqual(placed.key(at: e.frame.midX, y, boost: ["r": 1], reach: 12)?.spec.action, .character("e"))
        XCTAssertEqual(placed.key(at: e.frame.maxX - e.frame.width * 0.25, y, boost: ["r": 1], reach: 12)?.spec.action, .character("e"))
        _ = r
    }
}
