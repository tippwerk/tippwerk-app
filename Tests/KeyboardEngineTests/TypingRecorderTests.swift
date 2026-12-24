import XCTest
@testable import KeyboardEngine

final class TypingRecorderTests: TypingTestCase {
    var dir: URL!
    var recorder: TypingRecorder!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("typinglog-\(UUID().uuidString)")
        recorder = TypingRecorder(directory: dir)
        recorder.language = "de"
        recorder.beginSession(info: ["kbType": 0])
        logic.recorder = recorder
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func events() -> [[String: Any]] {
        recorder.flush(wait: true)
        return TypingRecorder.files(in: dir).flatMap { url in
            (try! String(contentsOf: url, encoding: .utf8)).split(separator: "\n").map {
                try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
            }
        }
    }

    func testRecordsTapsLayoutAndCommits() {
        tap("Wir ")
        let ev = events()
        XCTAssertEqual(ev.map { $0["e"] as! String }, ["session", "layout", "k", "k", "k", "sp", "commit"])
        let firstKey = ev[2]
        XCTAssertEqual(firstKey["c"] as? String, "W")
        XCTAssertGreaterThan(firstKey["x"] as! Int, 0)
        let commit = ev.last!
        XCTAssertEqual(commit["typed"] as? String, "Wir")
        XCTAssertEqual(commit["word"] as? String, "Wir")
        XCTAssertEqual(commit["ac"] as? Bool, false)
        XCTAssertEqual(commit["ctx"] as? String, "")
    }

    /// What the user meant, read back from what they did next (TypingLog).
    private func labels() -> [String] {
        recorder.flush(wait: true)
        let log = TypingLog.parse(files: TypingRecorder.files(in: dir))
        return log.samples.map { "\($0.kind):\($0.typed)>\($0.truth)" }
    }

    func testLogLabelsKeptCorrectedAndRetypedWords() {
        tap("Das ist gut ")
        tap("<<<<")  // "gut" deleted ...
        tap("toll ")  // ... and replaced
        tap("ich bin mit <<<<mir ")  // a typo fixed by retyping
        tap("ich hs<<habe ")  // wrong prefix fixed mid-word
        tap("hal")
        logic.pickSuggestion("Hallo", in: doc)
        let l = labels()
        XCTAssertEqual(Array(l.prefix(4)), ["clean:Das>Das", "clean:ist>ist", "rewrite:gut>toll", "clean:toll>toll"])
        XCTAssertTrue(l.contains("selffix:mit>mir"), "\(l)")
        XCTAssertTrue(l.contains("partial:hs>habe"), "\(l)")
        XCTAssertTrue(l.contains("clean:habe>habe"), "\(l)")
        XCTAssertEqual(l.last, "pick:hal>Hallo")
        let log = TypingLog.parse(files: TypingRecorder.files(in: dir))
        XCTAssertEqual(log.samples.first?.taps.count, 3)
        XCTAssertEqual(log.layouts.count, 1)
        XCTAssertEqual(TypingLog.distance("hsbe", "habe"), 1)
        XCTAssertEqual(TypingLog.distance("ien", "ein"), 1)
        XCTAssertEqual(TypingLog.distance("gut", "toll"), 4)
    }

    func testLogLabelsRevertedCorrections() {
        tap("Ich hsbe ")
        let corrected = doc.text != "Ich hsbe "
        tap("<")
        if corrected { logic.pickSuggestion("hsbe", in: doc) }
        tap("dich ")
        let l = labels()
        if corrected { XCTAssertTrue(l.contains("reverted:hsbe>hsbe"), "\(l)") }
        XCTAssertEqual(l.last, "clean:dich>dich")
    }

    func testRecordsAutoCorrectionAndRevert() {
        tap("Ich hsbe")
        tap(" ")
        let afterCorrection = doc.text
        tap("<")
        if afterCorrection != "Ich hsbe " { logic.pickSuggestion("hsbe", in: doc) }
        let ev = events()
        let commit = ev.last { $0["e"] as? String == "commit" }!
        XCTAssertEqual(commit["typed"] as? String, "hsbe")
        XCTAssertEqual(commit["ctx"] as? String, "Ich ")
        if afterCorrection != "Ich hsbe " {
            XCTAssertEqual(commit["ac"] as? Bool, true)
            let revert = ev.last { $0["e"] as? String == "revert" }
            XCTAssertEqual(revert?["typed"] as? String, "hsbe")
        }
    }

    func testPausedRecordsNothing() {
        recorder.paused = true
        tap("Hallo ")
        XCTAssertEqual(events().map { $0["e"] as! String }, ["session", "layout"])
    }

    func testPicksAreRecordedWithContext() {
        tap("Ich bi")
        logic.flushSuggestions(in: doc)
        logic.pickSuggestion("bin", in: doc)
        let pick = events().last { $0["e"] as? String == "pick" }!
        XCTAssertEqual(pick["typed"] as? String, "bi")
        XCTAssertEqual(pick["word"] as? String, "bin")
        XCTAssertEqual(pick["ctx"] as? String, "Ich ")
    }

    func testPruneKeepsNewestFile() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in ["2026-01-01", "2026-01-02", "2026-01-03"] {
            try Data(count: 1000).write(to: dir.appendingPathComponent(name + ".jsonl"))
        }
        TypingRecorder.prune(dir, maxBytes: 1500)
        XCTAssertEqual(TypingRecorder.files(in: dir).map { $0.lastPathComponent }, ["2026-01-03.jsonl"])
    }
}
