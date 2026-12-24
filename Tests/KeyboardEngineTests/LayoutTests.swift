import XCTest
@testable import KeyboardEngine

final class LayoutTests: XCTestCase {
    /// Every 10-key row of the symbol page spans the whole width (the bottom row used to be wider
    /// and squeezed them, leaving odd margins at both sides).
    func testSymbolRowsFillWidth() {
        for globe in [false, true] {
          for layout in [Layouts.symbols(showGlobe: globe), Layouts.symbolsShift(showGlobe: globe)] {
            let placed = PlacedLayout.place(layout, width: 390, rowHeight: 54)
            let rows = Dictionary(grouping: placed.keys, by: { $0.frame.y })
            for (_, keys) in rows {
                let minX = keys.map(\.frame.x).min()!, maxX = keys.map(\.frame.maxX).max()!
                XCTAssertEqual(minX, 6, accuracy: 0.01)
                XCTAssertEqual(maxX, 384, accuracy: 0.01)
            }
          }
        }
    }

    func testPaddingAndHitBoxesTileVertically() {
        let placed = PlacedLayout.place(Layouts.german(showGlobe: false), width: 390, rowHeight: 54,
                                        topPadding: 2, bottomPadding: 4)
        XCTAssertEqual(placed.height, PlacedLayout.height(rows: 4, rowHeight: 54, topPadding: 2, bottomPadding: 4))
        XCTAssertEqual(placed.keys.first!.frame.y, 2)
        XCTAssertEqual(placed.keys.last!.frame.maxY, placed.height - 4, accuracy: 0.01)
        // No vertical holes between hit boxes.
        for y in stride(from: 0.0, to: placed.height, by: 1) {
            XCTAssertTrue(placed.keys.contains { $0.hitBox.contains(195, y) }, "hole at y=\(y)")
        }
    }

    func testEmojiKeyReplacesLanguageKey() {
        let actions = Layouts.german(showGlobe: false).rows.last!.keys.map(\.action)
        XCTAssertTrue(actions.contains(.emoji))
    }

    /// Symbol pages put every character where the German iOS keyboard has it.
    func testSymbolPagesMatchIOS() {
        func chars(_ l: KeyboardLayout) -> [String] {
            l.rows.prefix(3).map { row in row.keys.map { k -> String in
                switch k.action {
                case .character(let c): return c
                case .symbols: return "123"
                case .symbolsShift: return "#+="
                case .delete: return "⌫"
                default: return "?"
                }
            }.joined(separator: " ") }
        }
        XCTAssertEqual(chars(Layouts.symbols(showGlobe: false)), [
            "1 2 3 4 5 6 7 8 9 0", "- / : ; ( ) € & @ \"", "#+= . , ? ! ' ⌫"])
        XCTAssertEqual(chars(Layouts.symbolsShift(showGlobe: false)), [
            "[ ] { } # % ^ * + =", "_ \\ | ~ < > $ £ ¥ •", "123 . , ? ! ' ⌫"])
        // Like iOS: no extra ", ." next to the space bar on the symbol pages.
        let bottom = Layouts.symbols(showGlobe: false).rows.last!.keys.map(\.action)
        XCTAssertFalse(bottom.contains(.character(",")) || bottom.contains(.character(".")))
    }
}

final class LayoutOptionTests: XCTestCase {
    func testNumberRowStyles() {
        let base = Layouts.german(showGlobe: false)
        let compact = base.withNumberRow(compact: true)
        XCTAssertTrue(compact.rows[0].keys.allSatisfy(\.noBackground))
        XCTAssertEqual(compact.rows[0].heightFactor, 0.8)
        let keys = base.withNumberRow(compact: false)
        XCTAssertFalse(keys.rows[0].keys.contains(where: \.noBackground))
        XCTAssertEqual(keys.rows[0].heightFactor, 1)
    }

    func testQuickPeriodAndActionKey() {
        let l = Layouts.german(showGlobe: false).withQuickPeriod().replacing(.emoji, with: .quickAction)
        let bottom = l.rows[3].keys
        XCTAssertEqual(bottom.first { $0.action == .character(".") }?.moreKeys, Layouts.quickPeriodKeys)
        XCTAssertTrue(bottom.contains { $0.action == .quickAction })
        XCTAssertFalse(bottom.contains { $0.action == .emoji })
    }
}

final class NumberPadTests: XCTestCase {
    func testPadsAreFourByFourAndFullWidth() {
        for kind in [Layouts.NumberPad.number, .decimal, .phone] {
            let l = Layouts.numberPad(kind)
            XCTAssertEqual(l.rows.map(\.keys.count), [4, 4, 4, 4])
            let placed = PlacedLayout.place(l, width: 400, rowHeight: 50)
            let space = placed.keys.first { $0.spec.action == .space }!
            let digit = placed.keys.first { $0.spec.action == .character("5") }!
            XCTAssertEqual(space.frame.width, digit.frame.width, accuracy: 0.5)
        }
        XCTAssertTrue(Layouts.numberPad(.decimal).rows[3].keys.contains { $0.action == .character(",") })
    }
}

final class LayoutChoiceTests: XCTestCase {
    func testAlternativesKeepLanguageAccents() {
        let l = Layouts.letters(language: "de", layoutId: "colemak", showGlobe: false)
        XCTAssertEqual(l.rows[0].keys.first?.action, .character("q"))
        XCTAssertEqual(l.rows[1].keys[1].action, .character("r"))
        XCTAssertTrue(l.rows[1].keys[0].moreKeys.contains("ä"))
        XCTAssertEqual(Layouts.letters(language: "de", layoutId: nil, showGlobe: false).name, "Deutsch")
        XCTAssertEqual(Layouts.layoutChoices(language: "ru").count, 1)
    }

    func testMoreKeySourcesInOrder() {
        let base = Layouts.letters(language: "de", showGlobe: false)
        let l = base.withMoreKeys([.numbers, .language, .symbols])
        XCTAssertEqual(l.rows[0].keys[2].moreKeys.first, "3", "e: digit first")
        XCTAssertTrue(l.rows[0].keys[2].moreKeys.contains("é"))
        XCTAssertEqual(l.rows[1].keys[0].moreKeys.last, "@", "a: symbol last")
        let none = base.withMoreKeys([])
        XCTAssertTrue(none.rows[1].keys[0].moreKeys.isEmpty)
        let noDigits = base.withMoreKeys([.numbers], hasNumberRow: true)
        XCTAssertTrue(noDigits.rows[0].keys[0].moreKeys.isEmpty)
        let other = Layouts.letters(language: "en", showGlobe: false).withMoreKeys([.language, .otherLanguages], otherLanguages: ["de"])
        XCTAssertTrue(other.rows[1].keys[1].moreKeys.contains("ś"), "s gets German extras")
    }

    /// Quick actions by QWERTY position: undo/cut/copy/paste on the bottom row, redo on y/z.
    func testQuickActionsByPosition() {
        let l = Layouts.letters(language: "de", showGlobe: false).withMoreKeys([.actions])
        func actions(_ c: String) -> [String] {
            let k = l.rows.flatMap(\.keys).first { $0.action == .character(c) }!
            return k.moreKeys.compactMap(Layouts.quickActionId)
        }
        XCTAssertEqual(actions("y"), ["undo"])
        XCTAssertEqual(actions("x"), ["cut"])
        XCTAssertEqual(actions("c"), ["copy"])
        XCTAssertEqual(actions("v"), ["paste"])
        XCTAssertEqual(actions("z"), ["redo"])
        XCTAssertEqual(actions("a"), [])
    }
}

/// Split keyboard mode (`PlacedLayout.place(splitGap:)`).
final class SplitLayoutTests: XCTestCase {
    private func split(_ layout: KeyboardLayout, width: Double = 800, gap: Double = 240) -> PlacedLayout {
        PlacedLayout.place(layout, width: width, rowHeight: 54, splitGap: gap)
    }

    private func letterRows(_ placed: PlacedLayout) -> [[PlacedKey]] {
        Dictionary(grouping: placed.keys.filter { $0.spec.action != .space }, by: { $0.frame.y })
            .sorted { $0.key < $1.key }.map { $0.value.sorted { $0.frame.x < $1.frame.x } }
    }

    /// Split layout: each row cut in the middle by key count (odd rows: the extra key on the left),
    /// halves at the edges, nothing inside the gap.
    func testSplitHalvesAtEdgesWithGap() {
        let placed = split(Layouts.german(showGlobe: false))
        let half = (800 - 2 * 3 - 240) / 2.0
        let leftEnd = 3 + half, rightStart = 800 - 3 - half
        for key in placed.keys {
            XCTAssertTrue(key.frame.maxX <= leftEnd + 0.01 || key.frame.x >= rightStart - 0.01, "\(key.spec.action) in the gap")
            XCTAssertTrue(key.hitBox.maxX <= leftEnd + 0.01 || key.hitBox.x >= rightStart - 0.01, "\(key.spec.action) hit box in the gap")
        }
        func label(_ k: PlacedKey) -> String {
            switch k.spec.action {
            case .character(let c): return c
            case .shift: return "⇧"
            case .delete: return "⌫"
            default: return "?"
            }
        }
        let rows = letterRows(placed).prefix(3).map { row in
            (row.filter { $0.frame.x < 400 }.map(label).joined(), row.filter { $0.frame.x > 400 }.map(label).joined())
        }
        XCTAssertEqual(rows.map(\.0), ["qwertz", "asdfgh", "⇧yxcv"])
        XCTAssertEqual(rows.map(\.1), ["uiopü", "jklöä", "bnm⌫"])
        // Shift and delete at the outer edges, the widest half filling its side.
        let row1 = letterRows(placed)[0]
        XCTAssertEqual(row1.first!.frame.x, 6, accuracy: 0.01)
        XCTAssertEqual(row1.filter { $0.frame.x < 400 }.last!.frame.maxX, leftEnd - 3, accuracy: 0.01)
        XCTAssertEqual(letterRows(placed)[2].last!.frame.maxX, 794, accuracy: 0.01)
    }

    /// The bottom row gets a space bar in each half; ?123, emoji and comma left, period and return right.
    func testSplitSpaceBarInEachHalf() {
        let placed = split(Layouts.german(showGlobe: false))
        let spaces = placed.keys.filter { $0.spec.action == .space }
        XCTAssertEqual(spaces.count, 2)
        XCTAssertLessThan(spaces[0].frame.maxX, 400)
        XCTAssertGreaterThan(spaces[1].frame.x, 400)
        let bottom = placed.keys.filter { $0.frame.y == spaces[0].frame.y }
        XCTAssertEqual(bottom.filter { $0.frame.x < 400 }.map(\.spec.action),
                       [.symbols, .emoji, .character(","), .space])
        XCTAssertEqual(bottom.filter { $0.frame.x > 400 }.map(\.spec.action), [.space, .character("."), .enter])
        XCTAssertGreaterThanOrEqual(spaces.map(\.frame.width).min()!, 2 * placed.unitWidth - 6 - 0.01)
    }

    /// Proximity/swipe geometry is built from the split frames: every letter once, at its drawn key.
    func testSplitGeometryMatchesDrawnKeys() {
        for layout in [Layouts.german(showGlobe: false).withNumberRow(), Layouts.qwerty(showGlobe: true).withNumberRow(compact: false),
                       Layouts.symbols(showGlobe: false)] {
            let placed = split(layout)
            let chars = placed.keys.filter { if case .character = $0.spec.action { return true }; return false }
            XCTAssertEqual(Set(chars.map(\.spec.action)).count, chars.count, "duplicate key in \(layout.name)")
            for k in placed.keys {
                XCTAssertEqual(placed.key(at: k.frame.midX, k.frame.midY)?.frame, k.frame)
                XCTAssertTrue(k.hitBox.contains(k.frame.midX, k.frame.midY))
            }
            let scale = 3.0
            XCTAssertNotNil(placed.makeGeometry(scale: scale))
            let geo = placed.geometryKeys(scale: scale)
            XCTAssertEqual(geo.count, chars.count)
            for g in geo {
                let k = chars.first { $0.spec.action == .character(String(UnicodeScalar(UInt32(g.code))!)) }!
                XCTAssertEqual(Double(g.x), (k.hitBox.x * scale).rounded(.towardZero))
                XCTAssertEqual(Double(g.width), (k.hitBox.width * scale).rounded(.towardZero))
            }
        }
    }

    /// Zero split gap produces the normal layout.
    func testSplitZeroGapIsNormal() {
        let normal = PlacedLayout.place(Layouts.german(showGlobe: false), width: 390, rowHeight: 54)
        XCTAssertEqual(split(Layouts.german(showGlobe: false), width: 390, gap: 0).keys, normal.keys)
    }
}
