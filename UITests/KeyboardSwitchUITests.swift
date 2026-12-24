import XCTest

/// Device-only diagnostics: opens the test field, cycles keyboards with the globe button and
/// attaches screenshots + element trees (export with `xcrun xcresulttool export attachments`).
final class KeyboardSwitchUITests: XCTestCase {
    func attach(_ name: String, _ app: XCUIApplication, tree: Bool = true) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        guard tree else { return }
        let t = XCTAttachment(string: app.debugDescription)
        t.name = name + "-tree"
        t.lifetime = .keepAlways
        add(t)
    }

    func globe(_ app: XCUIApplication) -> XCUIElement? {
        for label in ["Nächste Tastatur", "Next keyboard", "Next Keyboard"] {
            let b = app.buttons[label]
            if b.exists { return b }
        }
        return nil
    }

    /// Our strip's action toggle ("Weiter" chevron) only exists on the Tippwerk keyboard.
    func isTippwerk(_ app: XCUIApplication) -> Bool { app.buttons["Weiter"].exists }

    func openField(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textFields["E-Mail (kein Autocorrect)"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        return field
    }

    func testSwitchKeyboards() throws {
        var app = XCUIApplication()
        app.launch()
        _ = openField(app)
        sleep(2)
        for _ in 0..<4 where !isTippwerk(app) {
            globe(app)?.tap()
            sleep(2)
        }
        XCTAssertTrue(isTippwerk(app))
        // Fresh start with Tippwerk as the active keyboard; rapid shots catch strip flicker.
        app.terminate()
        app = XCUIApplication()
        app.launch()
        _ = openField(app)
        for i in 0..<8 { attach("q\(i)", app, tree: false) }
        sleep(2)
        attach("0-open", app)
        for i in 1...4 {
            guard let g = globe(app) else { attach("\(i)-noglobe", app); return }
            g.tap()
            sleep(2)
            attach("\(i)-after-globe", app)
        }
    }

    /// Re-open in the same process after picking a suggestion: the strip must not show stale words.
    func testReopenAfterTyping() throws {
        let app = XCUIApplication()
        app.launch()
        let field = openField(app)
        sleep(2)
        for _ in 0..<4 where !isTippwerk(app) { globe(app)?.tap(); sleep(2) }
        // Tap the middle suggestion twice (strip centre, 24 pt below the keyboard's top).
        let kb = app.buttons["Weiter"].frame
        let mid = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 220, dy: kb.midY))
        mid.tap(); usleep(500_000); mid.tap(); usleep(500_000)
        attach("r0-typed", app, tree: false)
        app.navigationBars.firstMatch.tap()   // dismiss the keyboard
        sleep(1)
        field.tap()
        for i in 0..<6 { attach("r\(i + 1)-reopen", app, tree: false) }
        sleep(1)
        attach("r9-settled", app, tree: false)
        // Fresh app start: iOS may first show a cached snapshot of the keyboard.
        app.terminate()
        let app2 = XCUIApplication()
        app2.launch()
        let f2 = app2.textFields["E-Mail (kein Autocorrect)"]
        XCTAssertTrue(f2.waitForExistence(timeout: 10))
        f2.tap()
        for i in 0..<8 { attach("s\(i)", app2, tree: false) }
        sleep(2)
        attach("s9-settled", app2, tree: false)
    }

    /// Emoji panel and emoji search field (taps by coordinate: our keys are not accessibility elements).
    func testEmojiPanel() throws {
        let app = XCUIApplication()
        app.launch()
        _ = openField(app)
        sleep(2)
        for _ in 0..<4 where !isTippwerk(app) { globe(app)?.tap(); sleep(2) }
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let strip = app.buttons["Weiter"].frame
        // Emoji key: second key of the bottom row (strip top + 47 strip + 4 + 3 rows of 54 + 22).
        origin.withOffset(CGVector(dx: 77, dy: strip.minY + 51 + 3 * 54 + 22)).tap()
        sleep(1)
        attach("e0-emoji", app, tree: false)
        // Search field (iPhone 17 Pro coordinates).
        origin.withOffset(CGVector(dx: 200, dy: 515)).tap()
        sleep(1)
        attach("e1-search", app, tree: false)
    }

    /// Types "La", then "u" and shoots rapidly to catch the suggestion morph mid-way.
    func testSuggestionMorph() throws {
        let app = XCUIApplication()
        app.launch()
        let tv = app.textViews.firstMatch
        XCTAssertTrue(tv.waitForExistence(timeout: 10))
        tv.tap()
        sleep(2)
        for _ in 0..<4 where !isTippwerk(app) { globe(app)?.tap(); sleep(2) }
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let top = app.buttons["Weiter"].frame.minY + 51
        let kw = app.frame.width / 11
        func key(_ col: CGFloat, _ row: CGFloat) { origin.withOffset(CGVector(dx: kw * (col + 0.5), dy: top + row * 54 + 22)).tap() }
        // Space first so the word starts fresh.
        origin.withOffset(CGVector(dx: app.frame.width / 2, dy: top + 3 * 54 + 22)).tap()
        sleep(1)
        key(8, 1); key(0, 1)   // "l", "a"
        sleep(1)
        attach("m0-before", app, tree: false)
        key(6, 0)              // u
        for i in 1...5 { attach("m\(i)", app, tree: false) }
        sleep(1)
        attach("m9-after", app, tree: false)
    }

    /// Memory stress: typing, swipes, language switches (second LM), emoji grid scrolling and
    /// search, all panels. The keyboard logs its footprint to the App Group ("memoryLog").
    func testMemoryStress() throws {
        let app = XCUIApplication()
        app.launch()
        let tv = app.textViews.firstMatch
        XCTAssertTrue(tv.waitForExistence(timeout: 10))
        tv.tap()
        sleep(2)
        for _ in 0..<4 where !isTippwerk(app) { globe(app)?.tap(); sleep(2) }
        XCTAssertTrue(isTippwerk(app))
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let stripTop = app.buttons["Weiter"].frame.minY
        let top = stripTop + 51
        let kw = app.frame.width / 11
        func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate { origin.withOffset(CGVector(dx: x, dy: y)) }
        func key(_ col: CGFloat, _ row: CGFloat) { at(kw * (col + 0.5), top + row * 54 + 22).tap() }
        func space() { at(app.frame.width / 2, top + 3 * 54 + 22).tap() }
        func swipe(_ a: (CGFloat, CGFloat), _ b: (CGFloat, CGFloat)) {
            at(kw * (a.0 + 0.5), top + a.1 * 54 + 22).press(forDuration: 0.05, thenDragTo: at(kw * (b.0 + 0.5), top + b.1 * 54 + 22))
        }
        func action(_ index: CGFloat) {
            // After a panel the strip may still show the actions (toggle reads "Zurück").
            if app.buttons["Weiter"].exists { app.buttons["Weiter"].tap(); usleep(300_000) }
            at(40 + (app.frame.width - 40) / 9 * (index + 0.5), stripTop + 23).tap()
            usleep(800_000)
        }
        // Panel header "ABC" sits right below the strip.
        func abc() { at(app.frame.width - 36, stripTop + 47 + 22).tap(); usleep(500_000) }

        for round in 0..<6 {
            // Typing: "hallo das ist ein test " a few times (row/col on the German layout).
            let word: [(CGFloat, CGFloat)] = [(5, 1), (0, 1), (8, 1), (8, 1), (8, 0)]
            for _ in 0..<4 { for (c, r) in word { key(c, r) }; space() }
            // Swipes.
            for _ in 0..<6 { swipe((5, 1), (8, 0)); swipe((2, 0), (3, 0)); space() }
            // Panels.
            action(2); abc()            // text edit
            action(0); abc()            // clipboard
            // Emoji grid: scroll through all categories.
            at(77, top + 3 * 54 + 22).tap()
            sleep(1)
            for _ in 0..<12 { at(360, stripTop + 150).press(forDuration: 0.02, thenDragTo: at(20, stripTop + 150)) }
            at(200, stripTop + 30).tap()   // search field
            usleep(800_000)
            key(5, 1); key(4, 0); key(7, 0)   // "h", "t"… some query
            sleep(1)
            at(77, top + 3 * 54 + 22).tap()   // emoji key leaves the search
            sleep(1)
            at(30, top + 3 * 54 + 22).tap()   // ABC in the emoji bar
            sleep(1)
            attach("mem-round\(round)", app, tree: false)
        }
    }

    /// Emoji panel only: open, scroll through every category, back to ABC; five times.
    func testEmojiMemory() throws {
        let app = XCUIApplication()
        app.launch()
        let tv = app.textViews.firstMatch
        XCTAssertTrue(tv.waitForExistence(timeout: 10))
        tv.tap()
        sleep(2)
        for _ in 0..<4 where !isTippwerk(app) { globe(app)?.tap(); sleep(2) }
        XCTAssertTrue(isTippwerk(app))
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let stripTop = app.buttons["Weiter"].frame.minY
        let top = stripTop + 51
        func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate { origin.withOffset(CGVector(dx: x, dy: y)) }
        for _ in 0..<5 {
            at(77, top + 3 * 54 + 22).tap()
            sleep(1)
            for _ in 0..<12 { at(360, stripTop + 150).press(forDuration: 0.02, thenDragTo: at(20, stripTop + 150)) }
            sleep(1)
            at(30, top + 3 * 54 + 22).tap()   // ABC in the emoji bar
            sleep(2)
        }
        attach("emoji-mem", app, tree: false)
    }
}
