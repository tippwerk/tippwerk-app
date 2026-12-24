import XCTest
@testable import KeyboardEngine

final class WordStyleTests: XCTestCase {
    func testMathStyles() {
        XCTAssertEqual(WordStyle.bold.apply("Ab1"), "𝐀𝐛𝟏")
        XCTAssertEqual(WordStyle.italic.apply("ha"), "ℎ𝑎")
        XCTAssertEqual(WordStyle.script.apply("Be"), "ℬℯ")
        XCTAssertEqual(WordStyle.fraktur.apply("Hi"), "ℌ𝔦")
        XCTAssertEqual(WordStyle.doubleStruck.apply("R2"), "ℝ𝟚")
        XCTAssertEqual(WordStyle.monospace.apply("x"), "𝚡")
    }

    func testOtherStyles() {
        XCTAssertEqual(WordStyle.circled.apply("a0"), "ⓐ⓪")
        XCTAssertEqual(WordStyle.squared.apply("ab"), "🄰🄱")
        XCTAssertEqual(WordStyle.fullwidth.apply("A!"), "Ａ！")
        XCTAssertEqual(WordStyle.smallCaps.apply("Hey"), "Hᴇʏ")
        XCTAssertEqual(WordStyle.strikethrough.apply("a b"), "a\u{336} b\u{336}")
    }

    func testDiacriticsKeepMarks() {
        XCTAssertEqual(WordStyle.bold.apply("ä"), "𝐚\u{308}")
        XCTAssertEqual(WordStyle.bold.apply("ß."), "ß.")
    }
}

final class WordStyleInputTests: TypingTestCase {
    func testStyledTypingSkipsComposing() {
        logic.wordStyle = .bold
        tap("hi ")
        XCTAssertEqual(doc.text, "𝐇𝐢 ")
        XCTAssertTrue(logic.suggestions.candidates.isEmpty)
        logic.wordStyle = nil
        tap("ok")
        XCTAssertEqual(doc.text, "𝐇𝐢 ok")
    }
}
