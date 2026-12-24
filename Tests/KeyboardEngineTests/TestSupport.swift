import Foundation
@testable import KeyboardEngine

enum TestDicts {
    static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let rawDir: URL = repoRoot.appendingPathComponent("vendor/aosp-latinime/java/res/raw")

    static let en: LatinDictionary = LatinDictionary(path: rawDir.appendingPathComponent("main_en.dict").path, locale: "en")!
    static let de: LatinDictionary = LatinDictionary(path: rawDir.appendingPathComponent("main_de.dict").path, locale: "de")!
    static let deExtended: LatinDictionary? = LatinDictionary(
        path: repoRoot.appendingPathComponent("models/de_extended.dict").path, locale: "de"
    )
}
