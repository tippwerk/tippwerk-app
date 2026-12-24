import XCTest
@testable import KeyboardEngine

/// An engine queue driven by the test: engine work and main-thread completions run only when
/// asked, so results can arrive late and out of step with typing.
final class ManualExecutor: EngineExecutor {
    private var engineWork: [() -> Void] = []
    private var completions: [() -> Void] = []
    var syncCalls = 0

    func async<T>(_ work: @escaping () -> T, then completion: @escaping (T) -> Void) {
        engineWork.append { [unowned self] in
            let result = work()
            self.completions.append { completion(result) }
        }
    }
    func async(_ work: @escaping () -> Void) { engineWork.append(work) }
    func sync<T>(_ work: () -> T) -> T {
        syncCalls += 1
        runEngine()
        return work()
    }

    /// Runs the engine work submitted so far (completions wait for `runMain`).
    func runEngine() {
        while !engineWork.isEmpty { engineWork.removeFirst()() }
    }
    func runMain() {
        while !completions.isEmpty { completions.removeFirst()() }
    }
    /// Until idle (a delivered swipe releases held input, which submits new work).
    func runAll() {
        while !engineWork.isEmpty || !completions.isEmpty { runEngine(); runMain() }
    }
}

final class AsyncSuggestionTests: TypingTestCase {
    var engine: ManualExecutor!
    var changes = 0

    override func setUp() {
        super.setUp()
        engine = ManualExecutor()
        logic.engine = engine
        logic.onChange = { [unowned self] in self.changes += 1 }
    }

    func testResultArrivesLater() {
        tap("hal")
        XCTAssertEqual(logic.suggestions.typedWord, "")
        XCTAssertFalse(logic.suggestionsAreCurrent)
        let before = changes
        engine.runAll()
        XCTAssertEqual(logic.suggestions.typedWord, "Hal")
        XCTAssertTrue(logic.suggestionsAreCurrent)
        XCTAssertEqual(changes, before + 1, "a late result redraws")
    }

    func testStaleResultIsDropped() {
        tap("ha")
        engine.runEngine()   // "Ha" computed, not delivered yet
        tap("l")
        engine.runMain()     // "Ha" arrives after "l" was typed: dropped
        XCTAssertNotEqual(logic.suggestions.typedWord, "Ha")
        engine.runAll()
        XCTAssertEqual(logic.suggestions.typedWord, "Hal")
    }

    func testSupersededRequestsAreSkipped() {
        let lm = CountingLM()
        logic.suggester.languageModel = lm
        tap("ich du wir ")
        engine.runAll()
        // Three predictions were asked for; only the newest ran the (expensive) LM.
        XCTAssertEqual(lm.predictions, ["Ich du wir "])
        XCTAssertEqual(Array(logic.suggestions.candidates.prefix(1)), ["morgen"])
    }

    func testAutocorrectWaitsForPendingResult() {
        tap("hsllo")
        XCTAssertFalse(logic.suggestionsAreCurrent)
        tap(" ")
        XCTAssertEqual(doc.text, "Hallo ")
        XCTAssertEqual(engine.syncCalls, 1)
        engine.runAll()
        // The late results for "Hsllo" don't come back into the strip.
        XCTAssertNotEqual(logic.suggestions.typedWord, "Hsllo")
        // Backspace still offers what was typed.
        tap("<")
        engine.runAll()
        logic.pickSuggestion("Hsllo", in: doc)
        XCTAssertEqual(doc.text, "Hsllo ")
    }

    func testAutocorrectUsesCurrentResultWithoutWaiting() {
        tap("hsllo")
        engine.runAll()
        tap(" ")
        XCTAssertEqual(doc.text, "Hallo ")
        XCTAssertEqual(engine.syncCalls, 0)
    }

    func testAutocorrectAfterDeferredEdits() {
        tap("hsllox")
        engine.runAll()
        // Held backspace: no suggestions requested, the shown ones are for "Hsllox".
        logic.deferringSuggestions { logic.onDelete(in: doc) }
        tap(" ")
        XCTAssertEqual(doc.text, "Hallo ")
    }

    func testPredictionsArriveAsync() {
        tap("ich ")
        engine.runAll()
        XCTAssertTrue(logic.suggestions.isPrediction)
        XCTAssertEqual(logic.suggestions.typedWord, "")
    }

    func testCancelDropsPendingResults() {
        tap("hal")
        logic.cancelPendingWork()
        engine.runAll()
        XCTAssertEqual(logic.suggestions.typedWord, "")
    }
}

/// Swipes decoded by the engine queue: the word goes in when the result is back, input typed
/// meanwhile follows it in order.
final class AsyncGestureTests: TypingTestCase {
    var engine: ManualExecutor!

    override func setUp() {
        super.setUp()
        engine = ManualExecutor()
        logic.engine = engine
    }

    private func swipe(_ word: String) {
        let p = GestureTests.path(for: word, on: layout, scale: scale)
        logic.onGesture(xs: p.xs, ys: p.ys, times: p.ts, in: doc)
    }

    func testInputDuringDecodeFollowsTheWord() {
        swipe("hallo")
        XCTAssertEqual(doc.text, "")
        tap("du")
        XCTAssertEqual(doc.text, "", "typing waits for the swipe")
        engine.runAll()
        XCTAssertEqual(doc.text, "Hallo du")
    }

    func testTwoSwipesInOrder() {
        swipe("hallo")
        swipe("danke")
        engine.runAll()
        XCTAssertEqual(doc.text, "Hallo danke")
        XCTAssertTrue(logic.suggestions.isGestureResult)
        XCTAssertEqual(logic.suggestions.typedWord, "danke")
    }

    func testShiftDuringDecodeAppliesAfterTheWord() {
        tap("ich ")
        engine.runAll()
        swipe("heute")
        logic.onShift()
        tap("a")
        engine.runAll()
        XCTAssertEqual(doc.text, "Ich heute A")
    }

    func testCancelDropsPendingSwipe() {
        swipe("hallo")
        tap("x")
        logic.cancelPendingWork()
        engine.runAll()
        XCTAssertEqual(doc.text, "")
        tap("ja")
        engine.runAll()
        XCTAssertEqual(doc.text, "Ja")
    }

    func testCompletionGetsEngineName() {
        let p = GestureTests.path(for: "hallo", on: layout, scale: scale)
        var name: String?
        logic.onGesture(xs: p.xs, ys: p.ys, times: p.ts, in: doc) { name = $0 }
        XCTAssertNil(name)
        engine.runAll()
        XCTAssertNotNil(name)
    }
}

/// Counts next-word predictions (always "morgen").
final class CountingLM: ContextLanguageModel {
    var predictions: [String] = []
    func logProbabilities(context: String, words: [String]) -> [Float] { words.map { _ in -5 } }
    func predictNext(context: String, count: Int) -> [String] {
        predictions.append(context)
        return ["morgen"]
    }
}
