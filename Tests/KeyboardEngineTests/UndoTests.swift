import XCTest
@testable import KeyboardEngine

final class UndoTests: TypingTestCase {
    func testUndoRedoWordsAndCorrections() {
        let undoable = UndoableDocument(doc)
        func type(_ s: String) {
            for ch in s {
                if ch == " " { undoable.checkpoint() }
                clock += 0.2
                if ch == " " { logic.onSpace(in: undoable) } else {
                    let key = layout.keys.first { $0.spec.action == .character(String(ch)) }!
                    logic.onCharacter(String(ch), x: Int32(key.frame.midX * scale), y: Int32(key.frame.midY * scale), in: undoable)
                }
                if ch == " " { undoable.checkpoint() }
            }
        }
        logic.refreshShift(in: undoable)
        type("hallo ")
        type("wie gehts")
        XCTAssertEqual(doc.text, "Hallo wie gehts")
        XCTAssertTrue(undoable.undo())
        XCTAssertEqual(doc.text, "Hallo wie ")
        XCTAssertTrue(undoable.undo())
        XCTAssertEqual(doc.text, "Hallo wie")
        XCTAssertTrue(undoable.redo())
        XCTAssertTrue(undoable.redo())
        XCTAssertEqual(doc.text, "Hallo wie gehts")
        XCTAssertFalse(undoable.redo())
    }

    func testDeleteIsUndoable() {
        doc = FakeDoc("Ich bin müde")
        let undoable = UndoableDocument(doc)
        undoable.deleteBackward(); undoable.deleteBackward()
        undoable.checkpoint()
        XCTAssertEqual(doc.text, "Ich bin mü")
        undoable.undo()
        XCTAssertEqual(doc.text, "Ich bin müde")
    }
}
