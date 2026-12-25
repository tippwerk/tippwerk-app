import XCTest
@testable import KeyboardEngine

final class FakeDoc: TextDocument {
    var text = ""
    var cursor: String.Index
    init(_ initial: String = "") { text = initial; cursor = text.endIndex }
    var contextBefore: String? { String(text[..<cursor]) }
    var contextAfter: String? { String(text[cursor...]) }
    /// Characters selected after the cursor (0: no selection).
    var selectionLength = 0
    var selectedText: String? {
        selectionLength > 0 ? String(text[cursor..<text.index(cursor, offsetBy: selectionLength)]) : nil
    }
    private func removeSelection() -> Bool {
        guard selectionLength > 0 else { return false }
        text.removeSubrange(cursor..<text.index(cursor, offsetBy: selectionLength))
        selectionLength = 0
        return true
    }
    func insertText(_ s: String) {
        let offset0 = text.distance(from: text.startIndex, to: cursor)
        if removeSelection() { cursor = text.index(text.startIndex, offsetBy: offset0) }
        let offset = text.distance(from: text.startIndex, to: cursor)
        text.insert(contentsOf: s, at: cursor)
        cursor = text.index(text.startIndex, offsetBy: offset + s.count)
    }
    func deleteBackward() {
        let offset0 = text.distance(from: text.startIndex, to: cursor)
        if removeSelection() { cursor = text.index(text.startIndex, offsetBy: offset0); return }
        guard cursor > text.startIndex else { return }
        let prev = text.index(before: cursor)
        let offset = text.distance(from: text.startIndex, to: prev)
        text.remove(at: prev)
        cursor = text.index(text.startIndex, offsetBy: offset)
    }
}

/// Shared setup: German layout, InputLogic with a fake document and a controllable clock.
class TypingTestCase: XCTestCase {
    var logic: InputLogic!
    var doc: FakeDoc!
    var layout: PlacedLayout!
    var clock = Date(timeIntervalSince1970: 0)
    let scale = 3.0

    override func setUp() {
        layout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        logic = InputLogic(suggester: Suggester(primary: TestDicts.de))
        logic.keyboard = layout.makeGeometry(scale: scale)
        logic.now = { [unowned self] in self.clock }
        doc = FakeDoc()
        logic.refreshShift(in: doc)
    }

    func tap(_ s: String) {
        for ch in s {
            clock += 0.2
            switch ch {
            case " ": logic.onSpace(in: doc)
            case "<": logic.onDelete(in: doc)
            case "\n": logic.onEnter(in: doc)
            default:
                let lower = String(ch).lowercased()
                if let key = layout.keys.first(where: { $0.spec.action == .character(lower) }) {
                    logic.onCharacter(lower, x: Int32(key.frame.midX * scale), y: Int32(key.frame.midY * scale), in: doc)
                } else {
                    logic.onCharacter(String(ch), in: doc)
                }
            }
        }
    }

}

final class InputLogicTests: TypingTestCase {
    func testAutoCapsAndAutocorrect() {
        tap("hsllo ")
        XCTAssertEqual(doc.text, "Hallo ")
    }

    /// A selected word gets corrections in the strip; picking one replaces the selection.
    func testSelectedWordGetsCorrections() {
        doc = FakeDoc("Ich hsbe Hunger")
        doc.cursor = doc.text.index(doc.text.startIndex, offsetBy: 4)
        doc.selectionLength = 4
        logic.onExternalChange(in: doc)
        XCTAssertTrue(logic.suggestions.candidates.contains("habe"), "\(logic.suggestions.candidates)")
        XCTAssertFalse(logic.suggestions.willAutoCorrect)
        logic.pickSuggestion("habe", in: doc)
        XCTAssertEqual(doc.text, "Ich habe Hunger")
        // Typing over a selection replaces it as usual.
        doc = FakeDoc("Ich hsbe Hunger")
        doc.cursor = doc.text.index(doc.text.startIndex, offsetBy: 4)
        doc.selectionLength = 4
        logic.onExternalChange(in: doc)
        tap("x")
        XCTAssertEqual(doc.text, "Ich x Hunger")
    }

    /// A number with a dot is a list item or an ordinal, not the end of a sentence.
    func testNoCapitalAfterListNumber() {
        tap("punkt 2. hallo ende. hallo ")
        XCTAssertEqual(doc.text, "Punkt 2. hallo Ende. Hallo ")
        XCTAssertFalse(InputLogic.isSentenceStart("1. "))
        XCTAssertFalse(InputLogic.isSentenceStart("am 3. "))
        XCTAssertTrue(InputLogic.isSentenceStart("Im Jahr 2024. "))
        XCTAssertTrue(InputLogic.isSentenceStart("Version 1.2. "))
    }

    /// Like iOS: backspace after a correction removes the space and offers what was typed first.
    func testUndoAutocorrectionFromTheStrip() {
        tap("hsllo ")
        tap("<")
        XCTAssertEqual(doc.text, "Hallo")
        XCTAssertEqual(logic.suggestions.candidates.first, "Hsllo", "\(logic.suggestions.candidates)")
        XCTAssertFalse(logic.suggestions.willAutoCorrect)
        logic.pickSuggestion("Hsllo", in: doc)
        XCTAssertEqual(doc.text, "Hsllo ")
        tap("<<<<<<")
        XCTAssertEqual(doc.text, "")
    }

    /// Backspace meant for the space (to add a full stop) keeps the correction.
    func testBackspaceAfterCorrectionKeepsIt() {
        tap("ich habe hsllo ")
        let corrected = doc.text
        XCTAssertNotEqual(corrected, "Ich habe hsllo ")
        tap("<.")
        XCTAssertEqual(doc.text, corrected.dropLast() + ".")
    }

    func testPerfStatsCountComputationsAndSpaceWaits() {
        let perf = PerfStats()
        logic.perf = perf
        tap("hallo ")
        let x = perf.snapshot
        XCTAssertGreaterThanOrEqual(x.typing.count, 4)
        XCTAssertEqual(x.spaceWaits.count, 1)
        let back = PerfStats(dictionary: perf.dictionary).snapshot
        XCTAssertEqual(back.typing.count, x.typing.count)
        XCTAssertEqual(back.spaceWaits.count, 1)
        // Every computation while typing has its parts (no LM here: all "rest").
        XCTAssertEqual(back.parts["rest"]?.count, x.typing.count)
        XCTAssertEqual(back.parts["lm.correct"]?.allSatisfy { $0 == 0 }, true)
    }

    func testDoubleSpacePeriodAndCaps() {
        tap("ja  gut")
        XCTAssertEqual(doc.text, "Ja. Gut")
    }

    func testPunctuationAfterPickedSuggestion() {
        tap("hal")
        logic.pickSuggestion("Hallo", in: doc)
        XCTAssertEqual(doc.text, "Hallo ")
        tap(",")
        XCTAssertEqual(doc.text, "Hallo, ")
        tap("wie")
        XCTAssertEqual(doc.text, "Hallo, wie")
    }

    func testUmlautAutocorrectMidSentence() {
        tap("das ist fur dich ")
        XCTAssertEqual(doc.text, "Das ist für dich ")
    }

    func testBackspaceWhileComposingUpdatesSuggestions() {
        tap("hallx<")
        XCTAssertEqual(doc.text, "Hall")
        XCTAssertEqual(logic.composer.typedWord, "Hall")
    }

    /// Backspace back to the end of the previous word shows its suggestions again and continues it.
    func testBackspaceIntoPreviousWordResumesIt() {
        tap("das ist gut <")
        XCTAssertEqual(doc.text, "Das ist gut")
        XCTAssertEqual(logic.composer.typedWord, "gut")
        XCTAssertEqual(logic.suggestions.typedWord, "gut")
        XCTAssertFalse(logic.suggestions.isPrediction)
        tap("e")
        XCTAssertEqual(doc.text, "Das ist gute")
    }

    /// Held backspace: suggestions wait for the end, the shift state doesn't.
    func testDeferredSuggestionsDuringDeleteRepeat() {
        tap("Hallo. Wie")
        let before = logic.suggestions
        logic.deferringSuggestions { for _ in 0..<3 { logic.onDelete(in: doc) } }
        XCTAssertEqual(doc.text, "Hallo. ")
        XCTAssertEqual(logic.shift, .automatic)
        XCTAssertEqual(logic.suggestions.typedWord, before.typedWord)
        logic.flushSuggestions(in: doc)
        XCTAssertEqual(logic.suggestions.typedWord, "")
    }

    func testLiteralFieldNoCorrection() {
        logic.traits = FieldTraits(autocapitalization: .none, autocorrect: false, isLiteralField: true)
        logic.refreshShift(in: doc)
        tap("hsllo ")
        XCTAssertEqual(doc.text, "hsllo ")
    }

    func testPreviousWords() {
        XCTAssertEqual(InputLogic.previousWords(contextBefore: "Hallo. Wie geht ", composing: ""),
                       [PrevWord("geht"), PrevWord("Wie"), .beginningOfSentence])
        XCTAssertEqual(InputLogic.previousWords(contextBefore: "", composing: ""), [.beginningOfSentence])
    }
}

final class SettingsAndEmojiTests: TypingTestCase {
    func testEmojiEndsWordWithoutCorrection() {
        tap("ich bin muede")
        logic.onText("😀", in: doc)
        XCTAssertEqual(doc.text, "Ich bin muede😀")
        XCTAssertFalse(logic.composer.isComposing)
    }

    func testAutoCorrectOff() {
        logic.autoCorrectEnabled = false
        tap("ich sag servus ")
        XCTAssertEqual(doc.text, "Ich sag servus ")
    }

    func testAutoCapitalizeOff() {
        logic.autoCapitalizeEnabled = false
        logic.refreshShift(in: doc)
        tap("hallo")
        XCTAssertEqual(doc.text, "hallo")
    }

    func testDoubleSpacePeriodOff() {
        logic.doubleSpacePeriodEnabled = false
        tap("hallo  ")
        XCTAssertEqual(doc.text, "Hallo  ")
    }

    func testPredictionsOff() {
        logic.predictionsEnabled = false
        tap("ich bin ")
        XCTAssertTrue(logic.suggestions.candidates.isEmpty)
    }
}

final class UmlautDigraphTests: TypingTestCase {
    func testDigraphsBecomeUmlauts() {
        tap("ich bin muede und gruesse dich ")
        XCTAssertEqual(doc.text, "Ich bin müde und grüße dich ")
    }

    func testRealWordsWithDigraphsStay() {
        tap("das neue feuer ist blau wie das meer und die mauer ")
        XCTAssertEqual(doc.text, "Das neue Feuer ist blau wie das Meer und die Mauer ")
    }

    func testSuggestedWhileTyping() {
        tap("schoen")
        XCTAssertEqual(logic.suggestions.candidates.first, "Schön")
        XCTAssertTrue(logic.suggestions.willAutoCorrect)
    }
}

/// Swipe-to-delete on the backspace key (live delete, slide back to restore).
final class DeleteSwipeTests: TypingTestCase {
    private func start(_ text: String) {
        doc = FakeDoc(text)
        logic.onExternalChange(in: doc)
        logic.onDelete(in: doc)  // backspace fires on touch-down
    }

    func testCharactersDeleteAndRestore() {
        start("Hallo Welt")
        XCTAssertEqual(doc.text, "Hallo Wel")
        logic.onDeleteSwipe(steps: -3, unit: .characters, in: doc)
        XCTAssertEqual(doc.text, "Hallo ")
        logic.onDeleteSwipe(steps: 2, unit: .characters, in: doc)
        XCTAssertEqual(doc.text, "Hallo We")
        logic.onDeleteSwipe(steps: 5, unit: .characters, in: doc)  // also gives back the touch-down delete
        XCTAssertEqual(doc.text, "Hallo Welt")
        logic.endDeleteSwipe(in: doc)
    }

    func testWordsDeleteAndRestore() {
        start("Ich bin heute, glaube ich, da ")
        XCTAssertEqual(doc.text, "Ich bin heute, glaube ich, da")
        logic.onDeleteSwipe(steps: -1, unit: .words, in: doc)
        XCTAssertEqual(doc.text, "Ich bin heute, glaube ich, ")
        logic.onDeleteSwipe(steps: -2, unit: .words, in: doc)
        XCTAssertEqual(doc.text, "Ich bin heute, glaube ")
        logic.onDeleteSwipe(steps: 1, unit: .words, in: doc)
        XCTAssertEqual(doc.text, "Ich bin heute, glaube ich")
        logic.onDeleteSwipe(steps: 9, unit: .words, in: doc)
        XCTAssertEqual(doc.text, "Ich bin heute, glaube ich, da ")
    }

    func testStopsAtStartOfText() {
        start("ab")
        logic.onDeleteSwipe(steps: -5, unit: .words, in: doc)
        XCTAssertEqual(doc.text, "")
        logic.endDeleteSwipe(in: doc)
        XCTAssertEqual(doc.text, "")
    }

    func testRestoreAfterLifting() {
        start("Ich bin heute da")
        logic.onDeleteSwipe(steps: -2, unit: .words, in: doc)
        XCTAssertEqual(doc.text, "Ich bin ")
        XCTAssertNil(logic.suggestions.restorable)
        logic.endDeleteSwipe(in: doc)
        XCTAssertEqual(logic.suggestions.restorable, "heute da")
        logic.saveLearnedWords()  // the idle save keeps the offer
        XCTAssertEqual(logic.suggestions.restorable, "heute da")
        logic.restoreDeleted(in: doc)
        XCTAssertEqual(doc.text, "Ich bin heute da")
        XCTAssertNil(logic.suggestions.restorable)
        logic.restoreDeleted(in: doc)  // only once
        XCTAssertEqual(doc.text, "Ich bin heute da")
    }

    func testRestoreOffersOnlyWhatIsStillDeleted() {
        start("Hallo Welt")
        logic.onDeleteSwipe(steps: -3, unit: .characters, in: doc)
        logic.onDeleteSwipe(steps: 2, unit: .characters, in: doc)
        logic.endDeleteSwipe(in: doc)
        XCTAssertEqual(logic.suggestions.restorable, "lt")
        start("Hallo Welt")
        XCTAssertNil(logic.suggestions.restorable)
        logic.onDeleteSwipe(steps: -1, unit: .characters, in: doc)
        logic.onDeleteSwipe(steps: 5, unit: .characters, in: doc)
        logic.endDeleteSwipe(in: doc)
        XCTAssertNil(logic.suggestions.restorable)
    }

    func testOtherInputEndsRestoreOffer() {
        let inputs: [() -> Void] = [
            { self.tap("a") }, { self.tap(" ") }, { self.tap("<") }, { self.logic.onText("🍕", in: self.doc) },
            { self.logic.onExternalChange(in: self.doc) }, { self.logic.cancelPendingWork() },
        ]
        for (i, input) in inputs.enumerated() {
            start("Ich bin heute da")
            logic.onDeleteSwipe(steps: -2, unit: .words, in: doc)
            logic.endDeleteSwipe(in: doc)
            XCTAssertNotNil(logic.suggestions.restorable, "\(i)")
            input()
            XCTAssertNil(logic.suggestions.restorable, "\(i)")
            let text = doc.text
            logic.restoreDeleted(in: doc)
            XCTAssertEqual(doc.text, text, "\(i)")
        }
    }

    func testRestoreIncludesTextRemovedOnTouchDown() {
        // Backspace right after inserted text removes all of it before the swipe starts.
        doc = FakeDoc("Hallo ")
        logic.onExternalChange(in: doc)
        logic.onText("schöne Welt", in: doc)
        logic.onDelete(in: doc)
        XCTAssertEqual(doc.text, "Hallo ")
        logic.onDeleteSwipe(steps: -1, unit: .words, in: doc)
        logic.endDeleteSwipe(in: doc)
        XCTAssertEqual(doc.text, "")
        logic.restoreDeleted(in: doc)
        XCTAssertEqual(doc.text, "Hallo schöne Welt")
    }

    func testRestoreWithoutPredictions() {
        logic.predictionsEnabled = false
        start("Hallo Welt ")
        logic.onDeleteSwipe(steps: -1, unit: .words, in: doc)
        logic.endDeleteSwipe(in: doc)
        XCTAssertEqual(logic.suggestions.restorable, "Welt ")
    }

    func testWordChunks() {
        XCTAssertEqual(InputLogic.wordChunk(endOf: "Hallo Welt  "), "Welt  ")
        XCTAssertEqual(InputLogic.wordChunk(endOf: "so?!"), "?!")
        XCTAssertEqual(InputLogic.wordChunk(startOf: "Welt  da"), "Welt  ")
    }
}

/// Typing options: emoji suggestions, whole-word delete, revert toggle.
final class TypingOptionsTests: TypingTestCase {
    func testEmojiSuggestionForTypedAndPreviousWord() {
        logic.emojiShortcut = { ["pizza": "🍕"][$0] }
        tap("pizza")
        XCTAssertEqual(logic.suggestions.emoji, "🍕")
        tap(" ")
        XCTAssertEqual(logic.suggestions.emoji, "🍕")
        logic.pickEmoji("🍕", in: doc)
        XCTAssertEqual(doc.text, "Pizza 🍕 ")
        XCTAssertNil(logic.suggestions.emoji)
    }

    func testPickEmojiReplacesTypedWord() {
        logic.emojiShortcut = { ["pizza": "🍕"][$0] }
        tap("ich will pizza")
        logic.pickEmoji("🍕", in: doc)
        XCTAssertEqual(doc.text, "Ich will 🍕 ")
    }

    func testEmojiPhraseSuggestionsGermanAndEnglish() {
        let wordMap = ["pizza": "🍕"]
        logic.emojiMatch = { words, allowSingle in
            EmojiShortcuts.match(trailingWords: words, language: "de", wordMap: wordMap, allowSingleWord: allowSingle)
        }
        // 2-word phrase while composing appends emoji instead of erasing the second word
        tap("gute nacht")
        XCTAssertEqual(logic.suggestions.emoji, "🌙")
        XCTAssertFalse(logic.suggestions.emojiReplacesWord)
        logic.pickEmoji("🌙", in: doc)
        XCTAssertEqual(doc.text, "Gute nacht 🌙 ")
        XCTAssertNil(logic.suggestions.emoji)

        // 3-word phrase + punctuation
        doc = FakeDoc("")
        logic.onExternalChange(in: doc)
        tap("bin gleich da!")
        XCTAssertEqual(logic.suggestions.emoji, "🏃")
        logic.pickEmoji("🏃", in: doc)
        XCTAssertEqual(doc.text, "Bin gleich da! 🏃 ")

        // Mood word ("haha") appends instead of replacing
        doc = FakeDoc("")
        logic.onExternalChange(in: doc)
        tap("haha")
        XCTAssertEqual(logic.suggestions.emoji, "😂")
        XCTAssertFalse(logic.suggestions.emojiReplacesWord)
        logic.pickEmoji("😂", in: doc)
        XCTAssertEqual(doc.text, "Haha 😂 ")

        // Literal noun ("pizza") still replaces while composing
        doc = FakeDoc("")
        logic.onExternalChange(in: doc)
        tap("pizza")
        XCTAssertEqual(logic.suggestions.emoji, "🍕")
        XCTAssertTrue(logic.suggestions.emojiReplacesWord)
        logic.pickEmoji("🍕", in: doc)
        XCTAssertEqual(doc.text, "🍕 ")

        // English phrases
        logic.emojiMatch = { words, allowSingle in
            EmojiShortcuts.match(trailingWords: words, language: "en", wordMap: wordMap, allowSingleWord: allowSingle)
        }
        doc = FakeDoc("")
        logic.onExternalChange(in: doc)
        tap("happy birthday ")
        XCTAssertEqual(logic.suggestions.emoji, "🎂")
        logic.pickEmoji("🎂", in: doc)
        XCTAssertEqual(doc.text, "Happy birthday 🎂 ")
    }

    func testDeleteWord() {
        doc = FakeDoc("Hallo liebe Welt ")
        logic.onExternalChange(in: doc)
        logic.onDeleteWord(in: doc)
        XCTAssertEqual(doc.text, "Hallo liebe ")
        logic.onDeleteWord(in: doc)
        XCTAssertEqual(doc.text, "Hallo ")
    }

    func testRevertCorrectionCanBeTurnedOff() {
        logic.revertCorrectionOnBackspace = false
        tap("ich sag servus ")
        XCTAssertEqual(doc.text, "Ich sag Servius ")
        tap("<")
        XCTAssertEqual(doc.text, "Ich sag Servius")
    }

    func testEnglishShortcutsFromGemoji() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/emoji/gemoji.json")
        let map = EmojiShortcuts.english(gemoji: try Data(contentsOf: url))
        XCTAssertEqual(map["pizza"], "🍕")
        XCTAssertEqual(map["heart"], "❤️")
    }

    func testTranslatedShortcuts() {
        let map = EmojiShortcuts.translated(names: ["🍕": ["Pizza", "Pizza"], "❤️": ["Herz", "Liebe", "rotes Herz"],
                                                    "💔": ["gebrochenes Herz", "Herz"]])
        XCTAssertEqual(map["pizza"], "🍕")
        XCTAssertEqual(map["liebe"], "❤️")
        // "herz" belongs to two emoji, but a one-word TTS name always counts .
        XCTAssertEqual(map["herz"], "💔")
    }
}

/// Personal dictionary, shortcuts and word blacklist.
final class PersonalDictionaryTests: TypingTestCase {
    func testShortcutOffersPhraseWithoutAutoCorrecting() {
        logic.suggester.shortcuts = ["mfg": "Mit freundlichen Grüßen"]
        tap("mfg")
        XCTAssertEqual(logic.suggestions.candidates.first, "Mit freundlichen Grüßen")
        XCTAssertFalse(logic.suggestions.willAutoCorrect)
        logic.pickSuggestion("Mit freundlichen Grüßen", in: doc)
        XCTAssertEqual(doc.text, "Mit freundlichen Grüßen ")
    }

    func testPersonalWordIsValidAndCompleted() {
        logic.suggester.personalWords = ["servus", "Tippwerkboard"]
        tap("ich sag servus ")
        XCTAssertEqual(doc.text, "Ich sag servus ")
        doc = FakeDoc(); logic.onExternalChange(in: doc)
        tap("ich nutze tippwerkb")
        XCTAssertTrue(logic.suggestions.candidates.contains("Tippwerkboard"), "\(logic.suggestions.candidates)")
    }

    func testBlacklistedWordIsNeverSuggested() {
        tap("ich sag servus ")
        XCTAssertEqual(doc.text, "Ich sag Servius ")
        logic.suggester.blacklist = ["servius"]
        doc = FakeDoc(); logic.onExternalChange(in: doc)
        tap("ich sag servus")
        XCTAssertFalse(logic.suggestions.candidates.contains("Servius"))
        tap(" ")
        XCTAssertFalse(doc.text.contains("Servius"), doc.text)
    }
}
