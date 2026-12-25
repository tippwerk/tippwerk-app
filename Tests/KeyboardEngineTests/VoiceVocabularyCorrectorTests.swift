import XCTest
@testable import KeyboardEngine

final class VoiceVocabularyCorrectorTests: XCTestCase {
    func testColognePhoneticsMatchesGermanHomophones() {
        XCTAssertEqual(VoiceVocabularyCorrector.colognePhonetics("Maier"),
                       VoiceVocabularyCorrector.colognePhonetics("Meyer"))
        XCTAssertEqual(VoiceVocabularyCorrector.colognePhonetics("Meyer"),
                       VoiceVocabularyCorrector.colognePhonetics("Mayer"))
        XCTAssertEqual(VoiceVocabularyCorrector.colognePhonetics("Lukas"),
                       VoiceVocabularyCorrector.colognePhonetics("Lucas"))
        XCTAssertEqual(VoiceVocabularyCorrector.colognePhonetics("Claudia"),
                       VoiceVocabularyCorrector.colognePhonetics("Klaudia"))
        XCTAssertEqual(VoiceVocabularyCorrector.colognePhonetics("Tippwerk"),
                       VoiceVocabularyCorrector.colognePhonetics("Tipwerk"))
        XCTAssertEqual(VoiceVocabularyCorrector.colognePhonetics("Philipp"),
                       VoiceVocabularyCorrector.colognePhonetics("Filip"))
        XCTAssertEqual(VoiceVocabularyCorrector.colognePhonetics("Schmidt"),
                       VoiceVocabularyCorrector.colognePhonetics("Schmitt"))
    }

    func testRestoresPersonalWordsAndPreservesPunctuation() {
        let personal = ["Tippwerk", "Claudia", "Meyer", "Lukas"]
        let input = "Hallo Klaudia, ich schreibe mit Tipwerk an Lucas Maier!"
        let result = VoiceVocabularyCorrector.apply(to: input, personalWords: personal, language: "de")
        XCTAssertEqual(result, "Hallo Claudia, ich schreibe mit Tippwerk an Lukas Meyer!")
    }

    func testMergesSplitPersonalWords() {
        let personal = ["Tippwerk", "OpenAI"]
        XCTAssertEqual(
            VoiceVocabularyCorrector.apply(to: "Ich teste Tipp Werk heute.", personalWords: personal, language: "de"),
            "Ich teste Tippwerk heute."
        )
        XCTAssertEqual(
            VoiceVocabularyCorrector.apply(to: "Wir nutzen Tip Werk jeden Tag.", personalWords: personal, language: "de"),
            "Wir nutzen Tippwerk jeden Tag."
        )
    }

    func testDoesNotOverwriteCommonStandardWords() {
        let common: Set<String> = ["haus", "gehen", "nicht", "sein", "mein", "mehr"]
        let personal = ["Hauß", "Mair"]
        let input = "Ich bin im Haus und brauche mehr Zeit."
        let result = VoiceVocabularyCorrector.apply(
            to: input,
            personalWords: personal,
            language: "de",
            isCommonWord: { common.contains($0) }
        )
        XCTAssertEqual(result, input)
    }

    func testEnglishPhoneticMatching() {
        let personal = ["Kubernetes", "Tippwerk", "Phillip"]
        let input = "I deploy Kuberneetes and chat with Filip on Tipwerk."
        let result = VoiceVocabularyCorrector.apply(to: input, personalWords: personal, language: "en")
        XCTAssertEqual(result, "I deploy Kubernetes and chat with Phillip on Tippwerk.")
    }
}
