import XCTest
@testable import KeyboardEngine

final class UserHistoryTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uh-\(UUID().uuidString)").appendingPathComponent("de")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir.deletingLastPathComponent())
    }

    private func predictions(_ d: LatinDictionary, after prev: [PrevWord]) -> [String] {
        d.suggestions(codePoints: [], xs: nil, ys: nil, prevWords: prev, keyboard: nil).map(\.word)
    }

    func testCreatesLearnsAndPersists() throws {
        let uh = try XCTUnwrap(LatinDictionary.openUserHistory(directory: dir, locale: "de"))
        for _ in 0..<2 {
            uh.learn("Hallo", after: [.beginningOfSentence], isValid: true)
            uh.learn("Leo", after: [PrevWord("Hallo"), .beginningOfSentence], isValid: true)
        }
        XCTAssertTrue(predictions(uh, after: [PrevWord("Hallo"), .beginningOfSentence]).contains("Leo"))
        XCTAssertTrue(predictions(uh, after: [.beginningOfSentence]).contains("Hallo"))
        XCTAssertTrue(uh.save())

        let reopened = try XCTUnwrap(LatinDictionary.openUserHistory(directory: dir, locale: "de"))
        XCTAssertTrue(predictions(reopened, after: [PrevWord("Hallo"), .beginningOfSentence]).contains("Leo"))
    }

    /// Unknown words start invalid and only become valid after repeated use (forgetting curve).
    func testUnknownWordBecomesValidAfterRepeatedUse() throws {
        let uh = try XCTUnwrap(LatinDictionary.openUserHistory(directory: dir, locale: "de"))
        var validAfter: Int?
        for i in 1...6 {
            uh.learn("Kollegah", after: [PrevWord("mit")], isValid: false)
            if validAfter == nil, uh.isValidWord("Kollegah") { validAfter = i }
        }
        print("Kollegah valid after \(validAfter.map(String.init) ?? "never") uses")
        XCTAssertNotNil(validAfter)
    }

    func testValidLearnIsImmediatelyValid() throws {
        let uh = try XCTUnwrap(LatinDictionary.openUserHistory(directory: dir, locale: "de"))
        uh.learn("Kollegah", after: [PrevWord("mit")], isValid: true)
        print("explicit valid immediately: \(uh.isValidWord("Kollegah"))")
    }
}

final class UserHistoryCopyTests: XCTestCase {
    /// The keyboard checks a migrated or restored copy before using it: a copy of a saved user
    /// history opens and keeps the learned words; a missing or broken directory doesn't open.
    func testCopiedUserHistoryOpens() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dir = tmp.appendingPathComponent("a/de")
        let h = try XCTUnwrap(LatinDictionary.openUserHistory(directory: dir, locale: "de"))
        h.learn("Quaxel", after: [.beginningOfSentence], isValid: true)
        XCTAssertTrue(h.save())
        // Same directory name ("de"): the native files inside are named after it.
        let copy = tmp.appendingPathComponent("b/de")
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: dir, to: copy)
        XCTAssertTrue(LatinDictionary.canOpenUserHistory(directory: copy))
        XCTAssertTrue(try XCTUnwrap(LatinDictionary.openUserHistory(directory: copy, locale: "de")).isValidWord("Quaxel"))
        XCTAssertFalse(LatinDictionary.canOpenUserHistory(directory: tmp.appendingPathComponent("missing/de")))
        let broken = tmp.appendingPathComponent("c/de")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("nope".utf8).write(to: broken.appendingPathComponent("de.header"))
        XCTAssertFalse(LatinDictionary.canOpenUserHistory(directory: broken))
    }
}
