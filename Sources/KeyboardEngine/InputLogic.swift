import Foundation

/// The host text field, as seen by a keyboard. On iOS this is UITextDocumentProxy.
public protocol TextDocument: AnyObject {
    var contextBefore: String? { get }
    var contextAfter: String? { get }
    func insertText(_ text: String)
    /// Deletes one user-perceived character before the cursor (or the selection).
    func deleteBackward()
    /// The selected text, nil without a selection (the cursor is then a plain insertion point).
    var selectedText: String? { get }
}

extension TextDocument {
    public var selectedText: String? { nil }
}

public enum AutoCapitalization: Equatable { case none, words, sentences, allCharacters }

public struct FieldTraits: Equatable {
    public var autocapitalization: AutoCapitalization = .sentences
    public var autocorrect = true
    /// Email / URL / username style fields: no auto-correct, no auto-caps, no auto-space.
    public var isLiteralField = false
    /// Web search fields: typed lower case stays lower case (no capitalised nouns).
    public var isSearchField = false
    public init(autocapitalization: AutoCapitalization = .sentences, autocorrect: Bool = true, isLiteralField: Bool = false,
                isSearchField: Bool = false) {
        self.autocapitalization = autocapitalization; self.autocorrect = autocorrect; self.isLiteralField = isLiteralField
        self.isSearchField = isSearchField
    }
    /// Whether words may be capitalised by the corrections (nouns, names, sentence starts).
    public var capitalizes: Bool { autocapitalization != .none && !isSearchField && !isLiteralField }
}

public enum ShiftState: Equatable {
    case off
    case manual     // one-shot, user tapped
    case automatic  // one-shot, auto-caps
    case locked

    public var isShifted: Bool { self != .off }
}

/// Port of the essential parts of LatinIME's InputLogic: composing, committing with
/// auto-correction, reverting auto-correction on backspace, suggestion picking,
/// double-space period, punctuation/space swapping and auto-capitalisation.
public final class InputLogic {
    public let suggester: Suggester
    public var keyboard: KeyboardGeometry? {
        didSet { if let keyboard { recorder?.layout(keyboard) } }
    }
    /// Opt-in on-device typing log (nil = off).
    /// Suggestion timing on the device (see PerfStats), nil = not measured.
    public var perf: PerfStats?

    public var recorder: TypingRecorder? {
        didSet { if let keyboard { recorder?.layout(keyboard) } }
    }
    public var traits = FieldTraits() {
        didSet {
            let v = traits.capitalizes, s = suggester
            if v != oldValue.capitalizes { engine.sync { s.capitalizesNouns = v } }
        }
    }
    public var now: () -> Date = Date.init
    /// Learn typed words into `suggester.userHistory` (off e.g. for incognito use).
    public var learningEnabled = true
    /// User settings (on top of the per-field traits).
    public var autoCorrectEnabled = true
    public var autoCapitalizeEnabled = true
    public var doubleSpacePeriodEnabled = true
    /// Next-word predictions while nothing is being typed.
    public var predictionsEnabled = true
    /// Backspace right after an auto-correction restores the typed word (on by default).
    public var revertCorrectionOnBackspace = true
    /// Word -> emoji for the current language (emoji suggestions); nil = off.
    public var emojiShortcut: ((String) -> String?)?
    /// Phrase/mood/word emoji matcher for the current language (up to 3 trailing lowercased words,
    /// oldest -> newest, plus whether single-word noun lookup is allowed). Takes precedence over
    /// `emojiShortcut` when set.
    public var emojiMatch: ((_ trailingWords: [String], _ allowSingleWord: Bool) -> EmojiShortcuts.EmojiMatch?)?

    /// Automatic spaces mode.
    public enum AutoSpaceMode: String {
        /// Space right after suggestions and after punctuation (default).
        case all
        /// Space right after suggestions; punctuation swaps with it.
        case suggestions
        /// Delayed ("phantom") space: added only when the next word starts.
        case legacy
        /// Never insert spaces automatically.
        case none
    }
    public var autoSpaceMode = AutoSpaceMode.suggestions
    /// Delete pasted/inserted text on backspace.
    public var deleteInsertedTextOnBackspace = true
    /// Word styles: while set, letters are inserted styled, without composing or suggestions.
    public var wordStyle: WordStyle? {
        didSet {
            guard wordStyle != oldValue else { return }
            composer.reset(); swiped = nil; phantomSpace = false; enteredText = nil; lastAutoCorrection = nil
            lastLearned = nil
            show(.empty)
        }
    }
    /// Runs everything that touches the dictionaries, the LM or swipe decoding (suggestions, swipe
    /// decoding, learning). Inline by default; the keyboard uses one background `EngineQueue`.
    public var engine: EngineExecutor = InlineExecutor()
    private var learnsSinceSave = 0
    static let saveEvery = 8
    /// Called after a word was learned, instead of saving every `saveEvery` words: saving writes
    /// files and reopens the dictionary, too slow for a keystroke. The keyboard saves when idle.
    public var onLearn: (() -> Void)?

    public private(set) var composer = WordComposer()
    public private(set) var suggestions: SuggestedWords = .empty
    public private(set) var shift: ShiftState = .off
    /// The `doc.contextBefore` read during the most recent `afterInput` / refresh call, so the
    /// keyboard controller can reuse it in `render()` without a second synchronous XPC roundtrip.
    public private(set) var lastContextBefore: String?

    /// Called after every state change (UI should redraw strip + shift state).
    public var onChange: (() -> Void)?

    private struct LastCommit { var typed: String; var committed: String; var separator: String }
    private var lastAutoCorrection: LastCommit?
    /// Words the user explicitly reverted; never auto-correct them again this session.
    private var rejectedWords = Set<String>()
    /// Count of how many times the user rejected/undid an auto-correction for a given typed word
    /// (lowercased). On the 1st undo it is protected for the session; on the 2nd it is persisted.
    private var revertedCorrectionCounts: [String: Int] = [:]
    /// Optional on-device per-key touch offset calibrator (learns thumb bias from clean words).
    public var touchCalibrator: TouchOffsetCalibrator?
    /// Current keyboard orientation bucket for `touchCalibrator` ("portrait" / "landscape").
    public var touchOrientation = "portrait"
    /// Like iOS: backspace right after an auto-correction only removes the space (or other
    /// separator) and picks the corrected word up again; what was typed is offered first in the
    /// strip, and tapping it undoes the correction. Undoing on backspace itself taught typos like
    /// "icj" whenever the backspace was meant for the space (to add a full stop).
    private var undoOffer: (typed: String, committed: String)?
    /// What the last delete swipe removed: offered in the strip until the next input.
    private var restoreOffer: String? {
        didSet { if restoreOffer != oldValue { suggestions.restorable = restoreOffer } }
    }

    /// Any other input ends the offers.
    /// Also ends suggestions for a selected word: any other input acts on the selection itself.
    private func endUndoOffer() {
        undoOffer = nil
        restoreOffer = nil
        if selectedWord != nil { selectedWord = nil; composer.reset() }
    }
    /// A selected word whose corrections are in the strip; picking one replaces the selection.
    private var selectedWord: String?

    /// The suggestions while the offer stands: the typed word first.
    private func withUndoOffer(_ words: SuggestedWords) -> SuggestedWords {
        var words = words
        words.restorable = restoreOffer
        guard let o = undoOffer, composer.isComposing, composer.typedWord == o.committed else { return words }
        words.candidates = [o.typed] + words.candidates.filter { $0 != o.typed }
        words.willAutoCorrect = false
        return words
    }
    private var lastSpaceTime: Date?
    /// A space we inserted ourselves after picking a suggestion; punctuation swaps with it.
    private var hasAutoSpace = false
    private var lastShiftTap: Date?
    /// What the last backspace removed (so a delete swipe can give it back).
    private var lastDeleted: String?
    /// The word the last swipe inserted, with its alternatives. Keeps a phantom space:
    /// the next word (typed or swiped) gets a space in front, punctuation doesn't.
    private var swiped: (word: String, alternatives: [String])?
    /// Text removed by the running delete swipe, in document order.
    private var swipeDeleted: String?
    /// Legacy auto-space mode: a space is owed before the next word.
    private var phantomSpace = false
    /// Multi-character text inserted in one go (paste); one backspace removes it.
    private var enteredText: String?
    /// The word learned last, as it is in the text. If it is corrected right away (backspacing
    /// into it, deleting it, picking another suggestion for it), it was a typo and is forgotten
    /// again - unless it was already established in the learned words before (see `unlearnLast`).
    private var lastLearned: (text: String, record: LearnRecord)?
    /// Filled in on the engine queue when the word is learned, read there when it is unlearned.
    private final class LearnRecord {
        var form: String?
        var wasEstablished = true
    }

    // Suggestions are computed by `engine` and arrive later. Every request gets a generation
    // number; only the newest request's result is shown, older ones are dropped.
    private var requestedGeneration = 0
    private var shownGeneration = 0
    /// The newest generation, for engine work to skip requests superseded before they started.
    private let latestGeneration = AtomicCounter()
    /// Engine queue only: the last computed result, so auto-correction can use a result that is
    /// computed but not delivered yet instead of computing it again.
    private var lastComputed: (generation: Int, words: SuggestedWords)?
    /// Inside `updateSuggestions` (an inline engine delivers before the caller's `onChange`).
    private var isRequestingSuggestions = false
    /// Swipes being decoded by `engine`. Input arriving meanwhile waits in `heldInput`, so the
    /// text keeps the order it was typed in.
    private var pendingGestures = 0
    private var heldInput: [() -> Void] = []
    /// Bumped by `cancelPendingWork`: swipe results of an earlier epoch are dropped.
    private var gestureEpoch = 0

    /// The shown `suggestions` belong to the current text (no newer request pending or deferred).
    public var suggestionsAreCurrent: Bool { shownGeneration == requestedGeneration && !suggestionsStale }

    public static let doubleSpaceInterval: TimeInterval = 1.1
    public static let autocorrectSeparators: Set<Character> = [" ", "\n", ".", ",", "!", "?", ";", ":", ")", "\""]
    public static let swapPunctuation: Set<Character> = [".", ",", "!", "?", ";", ":", ")"]
    /// Punctuation followed by an automatic space in the "all" auto-space mode.
    public static let autoSpacePunctuation: Set<Character> = [".", ",", "!", "?", ";", ":"]

    public init(suggester: Suggester) { self.suggester = suggester }

    /// Smart typographic quotes for `"` in non-literal fields (e.g. `("„", "“")` for German,
    /// `("“", "”")` for English). Set to nil to always insert straight ASCII `"`.
    public var smartQuotes: (open: String, close: String)?

    // MARK: - Public events

    /// Text input from a key. x/y are keyboard pixel coordinates of the touch (-1 if unknown).
    public func onCharacter(_ text: String, x: Int32 = -1, y: Int32 = -1, in doc: TextDocument) {
        if held({ [unowned self] in self.onCharacter(text, x: x, y: y, in: doc) }) { return }
        endUndoOffer()
        guard let ch = text.first else { return }
        recorder?.key(shift.isShifted && text.count == 1 && ch.isLetter ? text.uppercased() : text, x: x, y: y)
        // Smart typographic quotes (" -> „/“ in German, “/” in English) outside code/URL/password fields.
        if text == "\"", !traits.isLiteralField, let quotes = smartQuotes {
            let prev = doc.contextBefore?.last
            let isOpening = prev == nil || prev!.isWhitespace || "([{-–—\n".contains(prev!)
            onSeparator(isOpening ? quotes.open : quotes.close, in: doc)
            return
        }
        let shifted = shift.isShifted && text.count == 1 && ch.isLetter
        let output = shifted ? text.uppercased() : text

        if let style = wordStyle {
            doc.insertText(style.apply(output))
            hasAutoSpace = false
            afterInput(doc)
            return
        }
        enteredText = nil
        if swiped != nil || phantomSpace {
            swiped = nil
            phantomSpace = false
            if Self.isWordCharacter(ch) { doc.insertText(" ") }
        }
        if Self.isWordCharacter(ch) && !(ch == "'" && !composer.isComposing) {
            lastAutoCorrection = nil
            if !composer.isComposing {
                if let after = doc.contextAfter?.first, Self.isWordCharacter(after) {
                    // Typing in the middle of a word: plain insert, no composing.
                    doc.insertText(output)
                    hasAutoSpace = false
                    afterInput(doc)
                    return
                }
                // Resume the word directly before the cursor (cursor moved to end of a word).
                let before = Self.trailingWord(doc.contextBefore ?? "")
                if !before.isEmpty { composer.setResumed(word: before) }
                else {
                    composer.capitalizedMode = shift == .locked ? .allCaps : (shifted ? .firstChar : .none)
                    composer.wasAutoCapitalized = shifted && shift == .automatic
                }
            }
            for cp in output.codePoints { composer.add(codePoint: cp, x: x, y: y) }
            doc.insertText(output)
            hasAutoSpace = false
        } else {
            onSeparator(output, in: doc)
            return
        }
        if shift != .locked { shift = .off }
        afterInput(doc)
    }

    public func onSpace(x: Int32 = -1, y: Int32 = -1, in doc: TextDocument) {
        if held({ [unowned self] in self.onSpace(x: x, y: y, in: doc) }) { return }
        endUndoOffer()
        recorder?.space(x: x, y: y)
        let t = now()
        enteredText = nil
        phantomSpace = false
        // A space typed right after one we inserted ourselves is swallowed (phantom-space absorption).
        if hasAutoSpace, !composer.isComposing, doc.contextBefore?.hasSuffix(" ") == true {
            hasAutoSpace = false
            lastSpaceTime = t
            afterInput(doc)
            return
        }
        // Double-space -> ". "
        if doubleSpacePeriodEnabled, !composer.isComposing, !traits.isLiteralField, let last = lastSpaceTime,
           t.timeIntervalSince(last) < Self.doubleSpaceInterval,
           let ctx = doc.contextBefore, ctx.hasSuffix(" "),
           let prev = ctx.dropLast().last, prev.isLetter || prev.isNumber || prev == ")" || prev == "\"" || prev == "“" || prev == "”" || prev == "»" {
            doc.deleteBackward()
            doc.insertText(". ")
            lastSpaceTime = nil
            lastAutoCorrection = nil
            hasAutoSpace = false
            afterInput(doc)
            return
        }
        onSeparator(" ", in: doc)
        lastSpaceTime = t
    }

    /// Text that is not typed letter by letter (emoji): ends the current word without
    /// auto-correcting it and inserts the text as is.
    public func onText(_ text: String, in doc: TextDocument) {
        if held({ [unowned self] in self.onText(text, in: doc) }) { return }
        endUndoOffer()
        guard !text.isEmpty else { return }
        recorder?.text(length: text.count)
        swiped = nil
        phantomSpace = false
        lastSpaceTime = nil
        if composer.isComposing {
            commitComposing(separator: text, autocorrect: false, in: doc)
        } else {
            doc.insertText(text)
            lastAutoCorrection = nil
        }
        hasAutoSpace = false
        enteredText = text.count > 1 ? text : nil
        if shift != .locked { shift = .off }
        afterInput(doc)
    }

    public func onEnter(in doc: TextDocument) {
        if held({ [unowned self] in self.onEnter(in: doc) }) { return }
        endUndoOffer()
        if traits.isSearchField, (doc.contextAfter ?? "").isEmpty, let typed = doc.contextBefore,
           Self.isLiteralAddress(typed) {
            // Safari's address bar completes "192.168.178.1" to "192.168.178.1:8080" with an inline completion
            // keyboard extensions can't see or remove (backspace deletes a character instead).
            // A space ends the completion and Safari trims it, so return opens what was typed.
            // Safari ignores a return sent in the same pass as the space, hence `deferReturn`.
            if composer.isComposing {
                commitComposing(separator: " ", autocorrect: false, in: doc)
            } else {
                doc.insertText(" ")
            }
            deferReturn { [weak self] in self?.onSeparator("\n", in: doc) }
            return
        }
        onSeparator("\n", in: doc)
    }

    /// Runs the return that follows the space after an address (see onEnter); the keyboard
    /// delays it a little so the host app has handled the space first.
    public var deferReturn: (@escaping () -> Void) -> Void = { $0() }

    /// A complete address typed into a web search field: an IPv4 address, localhost or any host
    /// with a port, optionally with a path ("192.168.178.1", "localhost:3000/admin").
    static func isLiteralAddress(_ text: String) -> Bool {
        text.wholeMatch(of: #/(?i)(?:\d{1,3}(?:\.\d{1,3}){3}|localhost)(?::\d{1,5})?(?:/\S*)?|[A-Za-z0-9.-]+:\d{1,5}(?:/\S*)?/#) != nil
    }

    public func onDelete(in doc: TextDocument) {
        if held({ [unowned self] in self.onDelete(in: doc) }) { return }
        // Negative-feedback learning: if the user already pressed Backspace once to undo the space
        // after an auto-correction (`undoOffer` is active) and now presses Backspace again to
        // manually erase the unwanted correction, unlearn the rejected correction right away.
        // After 2 manual rejections of the same word (tapping the strip learns on the 1st),
        // protect and persist the user's original typed word automatically.
        if let o = undoOffer, composer.isComposing, composer.typedWord == o.committed {
            unlearnLast(ifTextIs: o.committed)
            let lower = o.typed.lowercased()
            let count = (revertedCorrectionCounts[lower] ?? 0) + 1
            revertedCorrectionCounts[lower] = count
            if count >= 2 {
                rejectedWords.insert(o.typed)
                let before = doc.contextBefore ?? ""
                let prev = Self.previousWords(contextBefore: before, composing: o.committed)
                learn(o.typed, prev: prev, wasAutoCapitalized: false, forceValid: true)
            }
        }
        endUndoOffer()
        recorder?.delete()
        lastSpaceTime = nil
        lastDeleted = nil
        phantomSpace = false
        let before = doc.contextBefore
        if let entered = enteredText {
            enteredText = nil
            if deleteInsertedTextOnBackspace, before?.hasSuffix(entered) == true {
                for _ in entered { doc.deleteBackward() }
                lastDeleted = entered
                composer.reset()
                hasAutoSpace = false
                afterInput(doc)
                return
            }
        }
        if let s = swiped, before?.hasSuffix(s.word) == true {
            // Backspace right after a swipe removes the whole swiped word.
            unlearnLast(ifTextIs: s.word)
            for _ in s.word { doc.deleteBackward() }
            lastDeleted = s.word
            swiped = nil
            afterInput(doc)
            return
        }
        swiped = nil
        if revertCorrectionOnBackspace, let lc = lastAutoCorrection, before?.hasSuffix(lc.committed + lc.separator) == true {
            // "teh" -> "the " -> backspace -> "the|" with "teh" offered (see undoOffer).
            for _ in 0..<lc.separator.count { doc.deleteBackward() }
            lastDeleted = lc.separator
            lastAutoCorrection = nil
            hasAutoSpace = false
            composer.reset()
            resumeWordBeforeCursor(doc)
            if composer.isComposing, composer.typedWord == lc.committed { undoOffer = (lc.typed, lc.committed) }
            afterInput(doc)
            return
        }
        lastAutoCorrection = nil
        hasAutoSpace = false
        lastDeleted = before?.last.map(String.init)
        if composer.isComposing {
            if composer.isResumed { unlearnLast(ifTextIs: composer.typedWord) }
            composer.deleteLast()
            doc.deleteBackward()
        } else {
            doc.deleteBackward()
            resumeWordBeforeCursor(doc)
        }
        afterInput(doc)
    }

    /// Backspacing back to the end of a word ("gut |" -> "gut|") picks that word up
    /// again, so its suggestions show and typing continues it (resumed, never auto-corrected).
    private func resumeWordBeforeCursor(_ doc: TextDocument) {
        let before = Self.trailingWord(doc.contextBefore ?? "")
        guard !before.isEmpty, !(doc.contextAfter?.first.map(Self.isWordCharacter) ?? false) else { return }
        composer.setResumed(word: before)
    }

    /// Held backspace in delete-whole-words mode: removes the word before the cursor
    /// (with the spaces after it) per repeat.
    public func onDeleteWord(in doc: TextDocument) {
        if held({ [unowned self] in self.onDeleteWord(in: doc) }) { return }
        endUndoOffer()
        swiped = nil
        lastSpaceTime = nil
        lastDeleted = nil
        lastAutoCorrection = nil
        hasAutoSpace = false
        composer.reset()
        let chunk = Self.wordChunk(endOf: doc.contextBefore ?? "")
        unlearnLast(ifTextIs: chunk.trimmingCharacters(in: .whitespaces))
        for _ in chunk { doc.deleteBackward() }
        afterInput(doc)
    }

    /// Tapped the emoji suggestion: replaces the word being typed (for literal noun shortcuts),
    /// or appends after the word/phrase.
    public func pickEmoji(_ emoji: String, in doc: TextDocument) {
        if held({ [unowned self] in self.pickEmoji(emoji, in: doc) }) { return }
        let replacesWord = suggestions.emojiReplacesWord
        endUndoOffer()
        swiped = nil
        lastAutoCorrection = nil
        lastSpaceTime = nil
        if composer.isComposing {
            if replacesWord {
                for _ in 0..<composer.typedWord.count { doc.deleteBackward() }
            } else {
                doc.insertText(" ")
            }
        } else if let last = doc.contextBefore?.last, !last.isWhitespace {
            doc.insertText(" ")
        }
        doc.insertText(emoji)
        insertAutoSpaceAfterWord(doc)
        composer.reset()
        afterInput(doc)
    }

    // MARK: - Swipe typing

    /// Whether a swipe may start (letters only make sense outside literal fields).
    public var gestureTypingEnabled = true

    /// A finished swipe over the letters: path in keyboard pixels, ms since the swipe started.
    /// Decoded by `engine`; the word is inserted when the result is back (input arriving
    /// meanwhile waits, see `held`). `completion` gets the engine's description (debug log).
    public func onGesture(xs: [Int32], ys: [Int32], times: [Int32], in doc: TextDocument,
                          completion: ((_ engine: String) -> Void)? = nil) {
        if held({ [unowned self] in self.onGesture(xs: xs, ys: ys, times: times, in: doc, completion: completion) }) { return }
        endUndoOffer()
        guard let keyboard else { return }
        lastSpaceTime = nil
        lastAutoCorrection = nil
        phantomSpace = false
        enteredText = nil
        // Finish whatever was being typed; a new word after a word gets a space in front.
        if composer.isComposing { commitComposing(separator: "", autocorrect: false, in: doc) }
        let context = doc.contextBefore ?? ""
        let prev = Self.previousWords(contextBefore: context, composing: "")
        let epoch = gestureEpoch
        pendingGestures += 1
        engine.async({ [suggester] in
            let words = suggester.gestureSuggest(xs: xs, ys: ys, times: times, prevWords: prev, keyboard: keyboard,
                                                 context: context)
            return (words, suggester.lastGestureEngine)
        }, then: { [weak self] result in
            guard let self, epoch == self.gestureEpoch else { return }
            self.recorder?.swipe(xs: xs, ys: ys, times: times, words: result.0, context: context)
            self.insertGestureWord(result.0, prev: prev, in: doc)
            completion?(result.1)
            self.pendingGestures -= 1
            self.releaseHeldInput()
        })
    }

    private func insertGestureWord(_ decoded: [String], prev: [PrevWord], in doc: TextDocument) {
        var candidates = decoded
        guard !candidates.isEmpty else { afterInput(doc); return }
        switch shift {
        case .locked: candidates = candidates.map { $0.uppercased() }
        case .manual, .automatic: candidates = candidates.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        case .off: break
        }
        var seen = Set<String>()
        candidates = candidates.filter { seen.insert($0).inserted }
        if let last = doc.contextBefore?.last, !last.isWhitespace, !"([{\"„“'¿¡".contains(last) {
            doc.insertText(" ")
        }
        let word = candidates[0]
        doc.insertText(word)
        hasAutoSpace = false
        learn(word, prev: prev, wasAutoCapitalized: shift == .automatic, forceValid: false)
        recordSessionWord(word)
        swiped = (word, Array(candidates.dropFirst()))
        if shift != .locked { shift = .off }
        afterInput(doc)
    }

    /// While a swipe is being decoded, input waits (in order) until its word is in the text.
    /// Returns true if `body` was queued.
    private func held(_ body: @escaping () -> Void) -> Bool {
        guard pendingGestures > 0 else { return false }
        heldInput.append(body)
        return true
    }

    /// Runs `body` now, or after the swipes being decoded (keeps the keyboard's own steps, like
    /// undo checkpoints, in order with the input).
    public func whenIdle(_ body: @escaping () -> Void) {
        if !held(body) { body() }
    }

    private func releaseHeldInput() {
        while pendingGestures == 0, !heldInput.isEmpty {
            heldInput.removeFirst()()
        }
    }

    /// The keyboard goes away: drops pending swipes, the input waiting for them and suggestions
    /// still being computed (they would land in the next text field).
    public func cancelPendingWork() {
        restoreOffer = nil
        gestureEpoch += 1
        pendingGestures = 0
        heldInput.removeAll()
        requestedGeneration += 1
        latestGeneration.set(requestedGeneration)
    }

    // MARK: - Swipe on backspace

    public enum DeleteSwipeUnit { case characters, words }

    /// Finger slid on the backspace key. Deletes live while sliding and restores on slide-back;
    /// iOS keyboards can't select, so we delete live and give text back when sliding right again.
    /// The backspace that fired on touch-down counts as already deleted.
    /// `steps` < 0: delete further, > 0: restore.
    public func onDeleteSwipe(steps: Int, unit: DeleteSwipeUnit, in doc: TextDocument) {
        if held({ [unowned self] in self.onDeleteSwipe(steps: steps, unit: unit, in: doc) }) { return }
        endUndoOffer()
        if swipeDeleted == nil {
            swiped = nil
            swipeDeleted = lastDeleted ?? ""
            composer.reset()
            lastAutoCorrection = nil
            hasAutoSpace = false
            lastSpaceTime = nil
        }
        var deleted = swipeDeleted ?? ""
        if steps < 0 {
            for _ in 0..<(-steps) {
                let ctx = doc.contextBefore ?? ""
                let chunk = unit == .words ? Self.wordChunk(endOf: ctx) : ctx.last.map(String.init) ?? ""
                guard !chunk.isEmpty else { break }
                for _ in chunk { doc.deleteBackward() }
                deleted = chunk + deleted
            }
        } else {
            for _ in 0..<steps {
                let chunk = unit == .words ? Self.wordChunk(startOf: deleted) : deleted.first.map(String.init) ?? ""
                guard !chunk.isEmpty else { break }
                doc.insertText(chunk)
                deleted.removeFirst(chunk.count)
            }
        }
        swipeDeleted = deleted
        afterInput(doc)
    }

    public func endDeleteSwipe(in doc: TextDocument) {
        if held({ [unowned self] in self.endDeleteSwipe(in: doc) }) { return }
        let deleted = swipeDeleted ?? ""
        swipeDeleted = nil
        lastDeleted = nil
        onExternalChange(in: doc)
        guard deleted.contains(where: { !$0.isWhitespace }) else { return }
        restoreOffer = deleted
        onChange?()
    }

    /// Tapped the offer after a delete swipe: puts the removed text back as it was.
    public func restoreDeleted(in doc: TextDocument) {
        if held({ [unowned self] in self.restoreDeleted(in: doc) }) { return }
        guard let text = restoreOffer else { return }
        doc.insertText(text)
        onExternalChange(in: doc)
    }

    /// Word to delete at the end of `s`, with the spaces after it ("Hallo Welt " -> "Welt ").
    public static func wordChunk(endOf s: String) -> String {
        var chars = Array(s), i = chars.count
        while i > 0, chars[i - 1].isWhitespace { i -= 1 }
        let isWord = i > 0 && isWordCharacter(chars[i - 1])
        while i > 0, !chars[i - 1].isWhitespace, isWordCharacter(chars[i - 1]) == isWord { i -= 1 }
        chars.removeFirst(i)
        return String(chars)
    }

    /// Inverse of `wordChunk(endOf:)` for restoring: leading word plus the spaces after it.
    public static func wordChunk(startOf s: String) -> String {
        let chars = Array(s)
        var i = 0
        if let first = chars.first, !first.isWhitespace {
            let isWord = isWordCharacter(first)
            while i < chars.count, !chars[i].isWhitespace, isWordCharacter(chars[i]) == isWord { i += 1 }
        }
        while i < chars.count, chars[i].isWhitespace { i += 1 }
        return String(chars[..<i])
    }

    public func onShift() {
        if held({ [unowned self] in self.onShift() }) { return }
        let t = now()
        let isDoubleTap = lastShiftTap.map { t.timeIntervalSince($0) < 0.35 } ?? false
        switch shift {
        case .off: shift = .manual
        case .automatic: shift = isDoubleTap ? .locked : .off
        case .manual: shift = isDoubleTap ? .locked : .off
        case .locked: shift = .off
        }
        lastShiftTap = t
        onChange?()
    }

    /// User tapped a suggestion in the strip.
    public func pickSuggestion(_ word: String, in doc: TextDocument) {
        if held({ [unowned self] in self.pickSuggestion(word, in: doc) }) { return }
        if let o = undoOffer, word == o.typed, composer.isComposing, composer.typedWord == o.committed {
            // Undo the auto-correction: the user chose what they typed, so it is a word to them.
            undoOffer = nil
            recorder?.revert(typed: o.typed, committed: o.committed)
            unlearnLast(ifTextIs: o.committed)
            for _ in 0..<o.committed.count { doc.deleteBackward() }
            learn(o.typed, prev: Self.previousWords(contextBefore: doc.contextBefore ?? "", composing: ""),
                  wasAutoCapitalized: false, forceValid: true)
            doc.insertText(o.typed)
            rejectedWords.insert(o.typed)
            insertAutoSpaceAfterWord(doc)
            composer.reset()
            afterInput(doc)
            return
        }
        if let sel = selectedWord, composer.isComposing, composer.typedWord == sel {
            // A correction for the selected word: typing over the selection replaces it.
            selectedWord = nil
            composer.reset()
            doc.insertText(word)
            afterInput(doc)
            return
        }
        endUndoOffer()
        if let recorder {
            let typed = swiped.map { $0.word } ?? composer.typedWord
            let ctx = doc.contextBefore ?? ""
            recorder.pick(typed: typed, word: word,
                          context: ctx.hasSuffix(typed) ? String(ctx.dropLast(typed.count)) : ctx)
        }
        if let s = swiped, doc.contextBefore?.hasSuffix(s.word) == true {
            // Replace the swiped word with an alternative; the phantom space stays pending.
            unlearnLast(ifTextIs: s.word)
            for _ in s.word { doc.deleteBackward() }
            doc.insertText(word)
            learn(word, prev: Self.previousWords(contextBefore: doc.contextBefore.map { String($0.dropLast(word.count)) } ?? "", composing: ""),
                  wasAutoCapitalized: false, forceValid: true)
            swiped = (word, [s.word] + s.alternatives.filter { $0 != word })
            afterInput(doc)
            return
        }
        swiped = nil
        lastAutoCorrection = nil
        lastSpaceTime = nil
        if composer.isResumed, word != composer.typedWord { unlearnLast(ifTextIs: composer.typedWord) }
        if !composer.isResumed {
            let prev = Self.previousWords(contextBefore: doc.contextBefore ?? "", composing: composer.typedWord)
            // Picking exactly what was typed (shown in quotes when unknown) = "this is a word".
            let pickedTyped = composer.isComposing && word == composer.typedWord
            if pickedTyped { rejectedWords.insert(word) }
            learn(word, prev: prev, wasAutoCapitalized: composer.wasAutoCapitalized,
                  forceValid: pickedTyped)
            recordSessionWord(word)
        }
        if composer.isComposing {
            for _ in 0..<composer.typedWord.count { doc.deleteBackward() }
        } else if let ctx = doc.contextBefore, let last = ctx.last, !last.isWhitespace, !Self.swapPunctuation.contains(last) {
            doc.insertText(" ")
        }
        doc.insertText(word)
        insertAutoSpaceAfterWord(doc)
        composer.reset()
        afterInput(doc)
    }

    /// After a picked suggestion or emoji: the space the auto-space mode asks for.
    private func insertAutoSpaceAfterWord(_ doc: TextDocument) {
        guard !traits.isLiteralField else { return }
        switch autoSpaceMode {
        case .all, .suggestions:
            if doc.contextAfter?.first == " " { /* keep single space */ } else { doc.insertText(" ") }
            hasAutoSpace = true
        case .legacy:
            phantomSpace = doc.contextAfter?.first != " "
        case .none:
            break
        }
    }

    /// Cursor moved / text changed by something other than us.
    public func onExternalChange(in doc: TextDocument) {
        if held({ [unowned self] in self.onExternalChange(in: doc) }) { return }
        endUndoOffer()
        recorder?.external()
        lastLearned = nil
        swiped = nil
        phantomSpace = false
        enteredText = nil
        composer.reset()
        lastAutoCorrection = nil
        hasAutoSpace = false
        lastSpaceTime = nil
        // Show suggestions for the word the cursor is now at the end of (resumed, never auto-corrected),
        // or for a selected word.
        if let sel = doc.selectedText {
            if Self.isSingleWord(sel) { composer.setResumed(word: sel); selectedWord = sel }
        } else {
            resumeWordBeforeCursor(doc)
        }
        afterInput(doc)
    }

    /// Recomputes the suggestions (e.g. after the language model finished loading).
    public func refreshSuggestions(in doc: TextDocument) {
        if held({ [unowned self] in self.refreshSuggestions(in: doc) }) { return }
        let before = doc.contextBefore
        lastContextBefore = before
        updateSuggestions(contextBefore: before)
        onChange?()
    }

    /// Immediately removes a newly blocked word from the visible suggestions (without waiting for
    /// the async engine queue or resetting active composing/swipe state), then refreshes from the
    /// engine so a fresh replacement fills the freed slot.
    public func removeBlockedSuggestion(_ word: String, in doc: TextDocument) {
        if held({ [unowned self] in self.removeBlockedSuggestion(word, in: doc) }) { return }
        let lower = word.lowercased()
        if let s = swiped {
            let remaining = s.alternatives.filter { $0.lowercased() != lower }
            if s.word.lowercased() == lower {
                // User blocked the swiped word itself: keep any alternatives available or clear.
                swiped = nil
                var updated = SuggestedWords(typedWord: "", candidates: remaining, isTypedWordValid: false,
                                             willAutoCorrect: false, isPrediction: true)
                updated.isGestureResult = false
                show(updated)
                onChange?()
                return
            } else {
                swiped = (s.word, remaining)
                var updated = SuggestedWords(typedWord: s.word, candidates: remaining, isTypedWordValid: true,
                                             isTypedWordRecognized: true, willAutoCorrect: false, isPrediction: false)
                let match = emojiSuggestion(contextBefore: doc.contextBefore, swipedWord: s.word)
                updated.emoji = match?.emoji
                updated.emojiReplacesWord = false
                updated.isGestureResult = true
                show(updated)
                onChange?()
                return
            }
        }
        // Optimistically strip the blocked word right now so it never flashes back on screen
        // while the background engine recomputes replacements.
        var immediate = suggestions
        let oldHead = immediate.candidates.first
        immediate.candidates.removeAll { $0.lowercased() == lower }
        if oldHead?.lowercased() == lower { immediate.willAutoCorrect = false }
        if immediate.typedWord.lowercased() == lower {
            immediate.isTypedWordValid = false
            immediate.isTypedWordRecognized = false
            if !composer.isComposing {
                immediate.typedWord = ""
            }
        }
        suggestions = immediate
        let before = doc.contextBefore
        lastContextBefore = before
        updateSuggestions(contextBefore: before)
        onChange?()
    }

    public func refreshShift(in doc: TextDocument) {
        if held({ [unowned self] in self.refreshShift(in: doc) }) { return }
        let before = doc.contextBefore
        lastContextBefore = before
        updateAutoShift(contextBefore: before)
        onChange?()
    }

    // MARK: - Internals

    private func onSeparator(_ sep: String, in doc: TextDocument) {
        swiped = nil
        phantomSpace = false
        enteredText = nil
        let sepChar = sep.first!
        var didSwap = false
        if hasAutoSpace, Self.swapPunctuation.contains(sepChar), doc.contextBefore?.hasSuffix(" ") == true {
            doc.deleteBackward()
            didSwap = true
        }
        if composer.isComposing {
            commitComposing(separator: sep, autocorrect: Self.autocorrectSeparators.contains(sepChar), in: doc)
        } else {
            doc.insertText(sep)
            lastAutoCorrection = nil
        }
        hasAutoSpace = false
        let spacesOn = autoSpaceMode == .all || autoSpaceMode == .suggestions
        if didSwap && sepChar != ")" && !traits.isLiteralField && spacesOn {
            doc.insertText(" ")
            hasAutoSpace = true
        } else if autoSpaceMode == .all, !didSwap, Self.autoSpacePunctuation.contains(sepChar), !traits.isLiteralField,
                  let ctx = doc.contextBefore, ctx.count >= 2, ctx.dropLast().last?.isLetter == true,
                  doc.contextAfter?.first.map({ $0.isWhitespace || Self.swapPunctuation.contains($0) }) != true {
            // "Hallo," -> "Hallo, " (not after digits: "1,5"; not in URLs/e-mail fields).
            doc.insertText(" ")
            hasAutoSpace = true
        }
        if shift != .locked { shift = .off }
        afterInput(doc)
    }

    private func commitComposing(separator: String, autocorrect: Bool, in doc: TextDocument) {
        let typed = composer.typedWord
        let contextBefore = doc.contextBefore ?? ""
        let prev = Self.previousWords(contextBefore: contextBefore, composing: typed)
        let canCorrect = autocorrect && autoCorrectEnabled && traits.autocorrect && !traits.isLiteralField && !rejectedWords.contains(typed)
        var committed = typed
        var shown: SuggestedWords?
        if canCorrect {
            shown = currentSuggestions(for: typed, contextBefore: contextBefore)
        }
        if let correction = shown?.autoCorrection, correction != typed {
            for _ in 0..<typed.count { doc.deleteBackward() }
            doc.insertText(correction + separator)
            lastAutoCorrection = LastCommit(typed: typed, committed: correction, separator: separator)
            committed = correction
        } else {
            doc.insertText(separator)
            lastAutoCorrection = nil
        }
        recorder?.commit(typed: typed, committed: committed, separator: separator, autocorrected: committed != typed,
                         context: contextBefore.hasSuffix(typed) ? String(contextBefore.dropLast(typed.count)) : contextBefore,
                         candidates: (shown ?? suggestions).candidates)
        if !composer.isResumed {
            if committed == typed, let keyboard,
               (shown?.isTypedWordRecognized ?? suggestions.isTypedWordRecognized) {
                touchCalibrator?.record(composer: composer, geometry: keyboard, orientation: touchOrientation)
            }
            learn(committed, prev: prev, wasAutoCapitalized: composer.wasAutoCapitalized, forceValid: false)
            recordSessionWord(committed)
        }
        composer.reset()
    }

    private func recordSessionWord(_ word: String) {
        guard learningEnabled, traits.autocorrect, !traits.isLiteralField else { return }
        engine.async { [suggester] in
            suggester.recordRecentWord(word)
        }
    }

    /// Port of DictionaryFacilitatorImpl.addWordToUserHistory: auto-capitalised words are learned
    /// lower-cased unless only the capitalised form exists (German nouns, names); words unknown
    /// to the main dictionaries are learned as "not yet valid" until typed again.
    private func learn(_ word: String, prev: [PrevWord], wasAutoCapitalized: Bool, forceValid: Bool) {
        guard learningEnabled, traits.autocorrect, !traits.isLiteralField,
              let history = suggester.userHistory,
              word.contains(where: { $0.isLetter }), !word.contains(where: { $0.isNumber }) else { return }
        let stripped = word.trimmingCharacters(in: CharacterSet(charactersIn: "'’"))
        guard !stripped.isEmpty else { return }
        let record = LearnRecord()
        // A deliberate choice ("this is a word") is never taken back by editing it afterwards.
        lastLearned = forceValid ? nil : (word, record)
        // Dictionary lookups and the native update run on the engine queue, in order with the
        // suggestions (a word learned now counts for the next suggestions).
        engine.async { [suggester] in
            guard !suggester.blacklist.contains(stripped.lowercased()) else { return }
            let form = wasAutoCapitalized ? suggester.learnedForm(ofAutoCapitalized: stripped) : stripped
            let context = suggester.historyContext(prev)
            let isValid = forceValid || suggester.isValidInMainDictionaries(form)
                || suggester.isValidInMainDictionaries(form.lowercased())
            record.form = form
            record.wasEstablished = history.isValidWord(form)
            // Real time, not `now` (a test clock): the forgetting curve compares against the system clock.
            history.learn(form, after: context, isValid: isValid)
        }
        learnsSinceSave += 1
        if let onLearn { onLearn() } else if learnsSinceSave >= Self.saveEvery { saveLearnedWords() }
    }


    /// The word learned last is being corrected (its letters deleted, or replaced): forget it if
    /// learning it was what made it known, so typos fixed by hand aren't suggested later. Words
    /// that were already learned before keep their history. (unlearnWord in LatinIME, which on Android
    /// only reaches the transformer history for backspace edits.)
    private func unlearnLast(ifTextIs word: String) {
        guard let last = lastLearned, last.text == word, let history = suggester.userHistory else { return }
        lastLearned = nil
        let record = last.record
        engine.async {
            guard let form = record.form, !record.wasEstablished else { return }
            history.forget(form)
        }
        learnsSinceSave += 1
        if let onLearn { onLearn() } else if learnsSinceSave >= Self.saveEvery { saveLearnedWords() }
    }

    /// Persists learned words (call when the keyboard goes away; also done periodically), on the
    /// engine queue after the words learned so far. `wait`: return only when saved.
    public func saveLearnedWords(wait: Bool = false) {
        // Also runs on a timer while the keyboard is idle: that must not take the restore offer away.
        let restorable = restoreOffer
        endUndoOffer()
        restoreOffer = restorable
        learnsSinceSave = 0
        guard let history = suggester.userHistory else { return }
        if wait { _ = engine.sync { history.save() } } else { engine.async { history.save() } }
    }

    private func afterInput(_ doc: TextDocument) {
        // Read documentContextBeforeInput once (crosses XPC to the host app on iOS).
        let before = doc.contextBefore
        lastContextBefore = before
        updateAutoShift(contextBefore: before)
        if isDeferringSuggestions {
            suggestionsStale = true
        } else {
            suggestionsStale = false
            updateSuggestions(contextBefore: before)
        }
        onChange?()
    }

    private var isDeferringSuggestions = false
    private var suggestionsStale = false

    /// Runs one step of a fast repeated edit (held backspace, delete swipe, space-bar cursor drag)
    /// without computing suggestions (dictionary + LM, up to ~16 times a second otherwise); the
    /// shift state still follows. Call `flushSuggestions` when the gesture ends.
    public func deferringSuggestions(_ body: () -> Void) {
        let outer = isDeferringSuggestions
        isDeferringSuggestions = true
        defer { isDeferringSuggestions = outer }
        body()
    }

    /// Computes the suggestions skipped by `deferringSuggestions` (nothing if none were skipped).
    public func flushSuggestions(in doc: TextDocument) {
        if held({ [unowned self] in self.flushSuggestions(in: doc) }) { return }
        guard suggestionsStale else { return }
        suggestionsStale = false
        let before = doc.contextBefore
        lastContextBefore = before
        updateSuggestions(contextBefore: before)
        onChange?()
    }

    /// Shows `s` right away (no engine work); results still being computed are dropped.
    private func show(_ s: SuggestedWords) {
        requestedGeneration += 1
        latestGeneration.set(requestedGeneration)
        shownGeneration = requestedGeneration
        suggestions = s
        suggestions.restorable = restoreOffer
    }

    /// Everything a suggestion computation needs, taken on the main thread.
    private struct SuggestionRequest {
        var composer: WordComposer
        var prevWords: [PrevWord]
        var keyboard: KeyboardGeometry?
        var autoCorrect: Bool
        var context: String
        var shift: ShiftState
    }

    private func suggestionRequest(contextBefore: String?) -> SuggestionRequest {
        let before = contextBefore ?? ""
        let typed = composer.typedWord
        let prev = Self.previousWords(contextBefore: before, composing: typed)
        let autocorrect = autoCorrectEnabled && traits.autocorrect && !traits.isLiteralField && !rejectedWords.contains(typed)
        var lmContext = Substring(before)
        if composer.isComposing, lmContext.hasSuffix(typed) { lmContext = lmContext.dropLast(typed.count) }
        // (afterInput has already updated the auto-shift state.)
        return SuggestionRequest(composer: composer, prevWords: prev, keyboard: keyboard,
                                 autoCorrect: composer.isComposing && autocorrect, context: String(lmContext), shift: shift)
    }

    /// Runs on the engine queue.
    private static func compute(_ r: SuggestionRequest, with suggester: Suggester) -> SuggestedWords {
        var s = suggester.suggest(composer: r.composer, prevWords: r.prevWords, keyboard: r.keyboard,
                                  autoCorrectEnabled: r.autoCorrect, context: r.context)
        // Next-word predictions follow the shift state (capitalised at a sentence start).
        if !r.composer.isComposing, s.isPrediction {
            if r.shift == .locked {
                s.candidates = s.candidates.map { $0.uppercased() }
            } else if r.shift.isShifted {
                var seen = Set<String>()
                s.candidates = s.candidates
                    .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                    .filter { seen.insert($0).inserted }
            }
        }
        return s
    }

    /// Asks `engine` for the suggestions of the current state; the newest result replaces
    /// `suggestions` (then `onChange`), older ones are dropped.
    private func updateSuggestions(contextBefore: String?) {
        if wordStyle != nil { show(.empty); return }
        if let s = swiped {
            var words = SuggestedWords(typedWord: s.word, candidates: s.alternatives, isTypedWordValid: true,
                                       isTypedWordRecognized: true, willAutoCorrect: false, isPrediction: false)
            let match = emojiSuggestion(contextBefore: contextBefore, swipedWord: s.word)
            words.emoji = match?.emoji
            words.emojiReplacesWord = false
            words.isGestureResult = true
            show(words)
            return
        }
        guard composer.isComposing || predictionsEnabled else { show(.empty); return }
        requestedGeneration += 1
        let generation = requestedGeneration
        latestGeneration.set(generation)
        let request = suggestionRequest(contextBefore: contextBefore)
        let emojiMatchResult = emojiSuggestion(contextBefore: contextBefore)
        let latest = latestGeneration
        isRequestingSuggestions = true
        defer { isRequestingSuggestions = false }
        engine.async({ [weak self, suggester, perf] () -> SuggestedWords? in
            // Superseded before it started (typing faster than the engine): skip the work.
            guard latest.get() == generation else { perf?.addSuperseded(); return nil }
            perf?.begin()
            let t0 = DispatchTime.now().uptimeNanoseconds
            var words = Self.compute(request, with: suggester)
            perf?.add(ms: PerfStats.ms(since: t0), composing: request.composer.isComposing)
            words.emoji = emojiMatchResult?.emoji
            words.emojiReplacesWord = emojiMatchResult?.replacesWord ?? true
            self?.lastComputed = (generation, words)
            return words
        }, then: { [weak self] words in
            guard let self, let words, generation == self.requestedGeneration else { return }
            self.suggestions = self.withUndoOffer(words)
            self.shownGeneration = generation
            // Called right after by the code that asked, when the result came back inline.
            if !self.isRequestingSuggestions { self.onChange?() }
        })
    }

    /// The suggestions for `typed` as it is now (auto-correction on a separator): the shown ones
    /// if they are current, else the newest result once computed (waits for the engine), else
    /// computed now. Correctness over speed: never auto-correct with an old word's result.
    private func currentSuggestions(for typed: String, contextBefore: String?) -> SuggestedWords {
        if suggestionsAreCurrent, suggestions.typedWord == typed { perf?.addSpaceWait(ms: 0); return suggestions }
        let generation = requestedGeneration, stale = suggestionsStale
        let request = suggestionRequest(contextBefore: contextBefore)
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer { perf?.addSpaceWait(ms: PerfStats.ms(since: t0)) }
        return engine.sync { [suggester] in
            if !stale, let last = lastComputed, last.generation == generation, last.words.typedWord == typed {
                return last.words
            }
            return Self.compute(request, with: suggester)
        }
    }

    /// Emoji lookup for the current word/phrase or the just-finished word/phrase.
    private func emojiSuggestion(contextBefore: String?, swipedWord: String? = nil) -> EmojiShortcuts.EmojiMatch? {
        guard (emojiMatch != nil || emojiShortcut != nil), !traits.isLiteralField else { return nil }
        let valid: (String) -> Bool = { $0.count > 2 || $0.allSatisfy(\.isUppercase) }

        func lookup(_ words: [String], lastRaw: String) -> EmojiShortcuts.EmojiMatch? {
            guard !words.isEmpty else { return nil }
            let allowSingle = valid(lastRaw)
            if let emojiMatch {
                return emojiMatch(words, allowSingle)
            }
            if allowSingle, let e = emojiShortcut?(lastRaw.lowercased()) {
                return EmojiShortcuts.EmojiMatch(emoji: e, replacesWord: true)
            }
            return nil
        }

        if let swipedWord, !swipedWord.isEmpty {
            let ctx = contextBefore ?? ""
            let prev = Self.trailingWords(in: ctx, maxCount: 3)
            if prev.last?.lowercased() == swipedWord.lowercased() {
                return lookup(prev.map { $0.lowercased() }, lastRaw: swipedWord)
            }
            let combined = (prev.suffix(2).map { $0.lowercased() }) + [swipedWord.lowercased()]
            return lookup(combined, lastRaw: swipedWord)
        }

        if composer.isComposing {
            let w = composer.typedWord
            guard !w.isEmpty else { return nil }
            var prefix = Substring(contextBefore ?? "")
            if prefix.hasSuffix(w) { prefix = prefix.dropLast(w.count) }
            let prev = Self.trailingWords(in: String(prefix), maxCount: 2, allowTrailingSpace: true)
            let words = prev.map { $0.lowercased() } + [w.lowercased()]
            return lookup(words, lastRaw: w)
        }

        guard let ctx = contextBefore, let last = ctx.last else { return nil }
        let isPunct = last == "!" || last == "?" || last == "." || last == ","
        guard last == " " || isPunct else { return nil }
        var trimmed = Substring(ctx)
        if trimmed.last == " " { trimmed = trimmed.dropLast() }
        if let tail = trimmed.last, tail == "!" || tail == "?" || tail == "." || tail == "," {
            trimmed = trimmed.dropLast()
        }
        guard let endChar = trimmed.last, Self.isWordCharacter(endChar) else { return nil }
        let words = Self.trailingWords(in: String(trimmed), maxCount: 3)
        guard let lastWord = words.last else { return nil }
        return lookup(words.map { $0.lowercased() }, lastRaw: lastWord)
    }

    /// Up to `maxCount` consecutive words (oldest -> newest) at the end of `s`, separated only by
    /// single spaces. Stops at sentence boundaries or non-space punctuation so unrelated words
    /// across sentences don't accidentally form a phrase.
    static func trailingWords(in s: String, maxCount: Int, allowTrailingSpace: Bool = false) -> [String] {
        var sub = Substring(s)
        if allowTrailingSpace, sub.last == " " { sub = sub.dropLast() }
        var out: [String] = []
        out.reserveCapacity(maxCount)
        while out.count < maxCount {
            var wordChars: [Character] = []
            while let c = sub.last, isWordCharacter(c) {
                wordChars.append(c)
                sub = sub.dropLast()
            }
            guard !wordChars.isEmpty else { break }
            out.append(String(wordChars.reversed()))
            if sub.last == " " {
                sub = sub.dropLast()
            } else {
                break
            }
        }
        return out.reversed()
    }

    private func updateAutoShift(contextBefore: String?) {
        if shift == .locked || shift == .manual { return }
        if composer.isComposing { shift = .off; return }
        if traits.isLiteralField || !autoCapitalizeEnabled { shift = .off; return }
        let ctx = contextBefore ?? ""
        let should: Bool
        switch traits.autocapitalization {
        case .none: should = false
        case .allCharacters: should = true
        case .words: should = ctx.isEmpty || ctx.last!.isWhitespace
        case .sentences: should = Self.isSentenceStart(ctx)
        }
        shift = should ? .automatic : .off
    }

    // MARK: - Text helpers

    public static func isWordCharacter(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "'" || c == "’" }

    static func trailingWord(_ s: String) -> String {
        var out: [Character] = []
        for c in s.reversed() { if isWordCharacter(c) { out.append(c) } else { break } }
        return String(out.reversed())
    }

    /// One word of letters (a selection to correct), not a phrase, number or link.
    static func isSingleWord(_ s: String) -> Bool {
        (2...40).contains(s.count) && s.allSatisfy { $0.isLetter || $0 == "'" || $0 == "’" || $0 == "-" }
            && s.first!.isLetter && s.last!.isLetter
    }

    public static func isSentenceStart(_ ctx: String) -> Bool {
        if ctx.isEmpty { return true }
        if ctx.last == "\n" { return true }
        guard ctx.last!.isWhitespace else { return false }
        let trimmed = ctx.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.last else { return true }
        if last == "\n" { return true }
        if last == "." && endsWithNumberDot(Substring(trimmed)) { return false }
        return last == "." || last == "!" || last == "?" || last == "…"
    }

    /// "2." / "15." – a list number or an ordinal ("am 3. Mai"), not the end of a sentence.
    static func endsWithNumberDot(_ s: Substring) -> Bool {
        guard s.last == "." else { return false }
        let digits = s.dropLast().reversed().prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3 else { return false }
        // the number stands alone ("2.", not "v1.2." or "Abc2.")
        let rest = s.dropLast(digits.count + 1)
        return rest.last.map { !isWordCharacter($0) && $0 != "." } ?? true
    }

    /// Up to 3 previous words (most recent first) for the n-gram context.
    public static func previousWords(contextBefore: String, composing: String) -> [PrevWord] {
        var ctx = Substring(contextBefore)
        if !composing.isEmpty, ctx.hasSuffix(composing) { ctx = ctx.dropLast(composing.count) }
        var result: [PrevWord] = []
        var i = ctx.endIndex
        while result.count < 3 {
            // Skip whitespace
            while i > ctx.startIndex, ctx[ctx.index(before: i)].isWhitespace && ctx[ctx.index(before: i)] != "\n" { i = ctx.index(before: i) }
            if i == ctx.startIndex { result.append(.beginningOfSentence); break }
            let c = ctx[ctx.index(before: i)]
            // "2. " is a list number or an ordinal: the number counts as a word, no sentence start.
            if c == ".", endsWithNumberDot(ctx[..<i]) { i = ctx.index(before: i); continue }
            if c == "." || c == "!" || c == "?" || c == "\n" { result.append(.beginningOfSentence); break }
            if !isWordCharacter(c) { break }
            let end = i
            while i > ctx.startIndex, isWordCharacter(ctx[ctx.index(before: i)]) { i = ctx.index(before: i) }
            result.append(PrevWord(String(ctx[i..<end])))
        }
        return result
    }
}
