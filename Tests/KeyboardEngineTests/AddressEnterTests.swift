import XCTest
@testable import KeyboardEngine

/// Return in Safari's address bar after a complete address: a space first, so Safari's inline
/// completion ("192.168.178.1" -> "192.168.178.1:8080") is dropped and the typed address opens.
final class AddressEnterTests: TypingTestCase {
    override func setUp() {
        super.setUp()
        logic.traits = FieldTraits(autocapitalization: .none, isSearchField: true)
        logic.refreshShift(in: doc)
    }

    func testIPAddressGetsSpaceBeforeReturn() {
        tap("192.168.178.1\n")
        XCTAssertEqual(doc.text, "192.168.178.1 \n")
    }

    func testLocalhostWithPortAndPath() {
        tap("localhost:3000/admin\n")
        XCTAssertEqual(doc.text, "localhost:3000/admin \n")
    }

    func testPartialAddressAndSearchKeepPlainReturn() {
        tap("192.168\n")
        XCTAssertEqual(doc.text, "192.168\n")
        doc = FakeDoc()
        tap("wetter\n")
        XCTAssertEqual(doc.text, "wetter\n")
    }

    func testOnlyInSearchFields() {
        logic.traits = FieldTraits()
        tap("192.168.178.1\n")
        XCTAssertEqual(doc.text, "192.168.178.1\n")
    }

    func testAddressPattern() {
        for s in ["10.0.0.1", "192.168.178.1:8080", "fritz.box:443", "127.0.0.1/login", "Localhost:8080"] {
            XCTAssertTrue(InputLogic.isLiteralAddress(s), s)
        }
        for s in ["192.168.178", "fritz.box", "wetter morgen", "1.5", "192.168.178.1 x"] {
            XCTAssertFalse(InputLogic.isLiteralAddress(s), s)
        }
    }
}
