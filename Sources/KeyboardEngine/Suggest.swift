import Foundation

/// The word currently being typed, with the touch coordinate of every code point
/// (port of the relevant parts of WordComposer.java).
public struct WordComposer: Equatable {
    public private(set) var codePoints: [Int32] = []
    public private(set) var xs: [Int32] = []
    public private(set) var ys: [Int32] = []
    /// Shift state when the first letter was typed (for capitalising suggestions).
    public var capitalizedMode: CapsMode = .none
    /// Word was picked up from existing text (cursor moved into it) - never auto-correct those.
    public var isResumed = false
    /// First letter was capitalised by auto-caps (not by the user) - learn it lower-cased.
    public var wasAutoCapitalized = false

    public enum CapsMode: Equatable { case none, firstChar, allCaps }

    public init() {}

    public var isComposing: Bool { !codePoints.isEmpty }
    public var typedWord: String { String(codePoints: codePoints) }

    public mutating func add(codePoint: Int32, x: Int32, y: Int32) {
        codePoints.append(codePoint); xs.append(x); ys.append(y)
    }

    public mutating func deleteLast() {
        guard !codePoints.isEmpty else { return }
        codePoints.removeLast(); xs.removeLast(); ys.removeLast()
        if codePoints.isEmpty { capitalizedMode = .none; isResumed = false }
    }

    public mutating func reset() { self = WordComposer() }

    public mutating func setResumed(word: String) {
        reset()
        for cp in word.codePoints { add(codePoint: cp, x: -1, y: -1) }
        isResumed = true
        if word.count > 1 && word == word.uppercased() && word != word.lowercased() { capitalizedMode = .allCaps }
        else if let f = word.first, f.isUppercase { capitalizedMode = .firstChar }
    }

    var hasDigits: Bool { typedWord.contains { $0.isNumber } }
    var isEntirelyDigits: Bool { !typedWord.isEmpty && typedWord.allSatisfy { $0.isNumber } }
    var startsWithDigit: Bool { typedWord.first?.isNumber ?? false }
    var hasDashes: Bool { typedWord.contains("-") }
    var isMostlyCaps: Bool {
        let letters = typedWord.filter { $0.isLetter }
        guard letters.count > 1 else { return false }
        return letters.filter { $0.isUppercase }.count > 1
    }
}

public struct SuggestedWords: Equatable {
    public var typedWord: String
    /// Candidates, best first, typed word NOT included.
    public var candidates: [String]
    public var isTypedWordValid: Bool
    /// True when the typed word itself was recognized in the active dictionaries (not just kept
    /// because it's too short or ineligible for auto-correction).
    public var isTypedWordRecognized: Bool = false
    public var willAutoCorrect: Bool
    public var isPrediction: Bool
    /// Emoji suggestion for the typed (or just finished) word or phrase.
    public var emoji: String? = nil
    /// Whether picking `emoji` while composing replaces `typedWord` (true for literal nouns like
    /// "pizza" -> 🍕) or appends after it (false for phrases like "gute nacht" and moods like "haha").
    public var emojiReplacesWord = true
    /// The word was swiped: `typedWord` is the inserted word, `candidates` its alternatives.
    public var isGestureResult = false
    /// Text the last delete swipe removed, offered for putting it back.
    public var restorable: String? = nil
    /// Context-aware LM completions for the current word (used to boost likely next keys).
    public var lmCompletionWords: [String] = []

    public var autoCorrection: String? { willAutoCorrect ? candidates.first : nil }

    public static let empty = SuggestedWords(typedWord: "", candidates: [], isTypedWordValid: false,
                                             willAutoCorrect: false, isPrediction: false)
}

/// Autocorrect strength profiles, controlling both dictionary and contextual LM thresholds.
public enum AutoCorrectMode: String, CaseIterable, Codable {
    case off, modest, normal, aggressive

    var threshold: Float {
        switch self {
        case .off: return .greatestFiniteMagnitude
        case .modest: return 0.185
        case .normal: return 0.185
        case .aggressive: return 0.067
        }
    }

    func modelFixThreshold(base: Float) -> Float {
        switch self {
        case .off: return 2.0
        case .modest: return max(base, 0.45)
        case .normal: return base
        case .aggressive: return min(base, 0.18)
        }
    }

    func modelKeepThreshold(base: Float) -> Float {
        switch self {
        case .off: return 0.0
        case .modest: return min(base, 0.30)
        case .normal: return base
        case .aggressive: return max(base, 0.60)
        }
    }

    func agreementMinProbability(base: Float) -> Float {
        switch self {
        case .off: return 2.0
        case .modest: return max(base, 0.12)
        case .normal: return base
        case .aggressive: return min(base, 0.02)
        }
    }

    /// Modest never auto-replaces a valid word with another word (still offers it as a suggestion).
    var allowsRealWordAutoFix: Bool {
        switch self {
        case .off, .modest: return false
        case .normal, .aggressive: return true
        }
    }

    func realWordFixThreshold(base: Float) -> Float {
        switch self {
        case .off, .modest: return 2.0
        case .normal: return base
        case .aggressive: return min(base, 0.65)
        }
    }

    func realWordFixThresholdAtTextStart(base: Float) -> Float {
        switch self {
        case .off, .modest: return 2.0
        case .normal: return base
        case .aggressive: return min(base, 0.80)
        }
    }

    func realWordTypedMax(base: Float) -> Float {
        switch self {
        case .off, .modest: return -1.0
        case .normal: return base
        case .aggressive: return max(base, 0.18)
        }
    }

    var contextConfusableMargin: Float {
        switch self {
        case .off, .modest: return .infinity
        case .normal: return 1.8
        case .aggressive: return 1.3
        }
    }

    var contextCapMargin: Float {
        switch self {
        case .off: return .infinity
        case .modest: return 1.5
        case .normal: return 1.5
        case .aggressive: return 1.1
        }
    }
}

/// Language-specific spelling help on top of base dictionary suggestions. Which rules make sense depends
/// on the alphabet of the primary language; the keyboard sets them per language.
public struct SpellingRules: Equatable, Sendable {
    /// ae/oe/ue -> ä/ö/ü for unknown words ("muede" -> "müde"), for keyboards without umlaut keys.
    public var umlautDigraphs: Bool
    /// ss -> ß: corrects Swiss / rare spellings ("heisse" -> "heiße") and keeps them out of the
    /// candidate lists; with umlautDigraphs also "gruesse" -> "grüße".
    public var eszett: Bool
    /// Never auto-correct a word only by removing accents that were typed ("nö" stays).
    public var keepTypedAccents: Bool
    /// A fix that only adds accents in the primary language wins over a word that is valid only
    /// in a secondary language ("fur" -> "für" while typing German with English enabled).
    public var accentFixBeatsSecondary: Bool

    public init(umlautDigraphs: Bool, eszett: Bool, keepTypedAccents: Bool, accentFixBeatsSecondary: Bool) {
        self.umlautDigraphs = umlautDigraphs
        self.eszett = eszett
        self.keepTypedAccents = keepTypedAccents
        self.accentFixBeatsSecondary = accentFixBeatsSecondary
    }

    /// Everything on (German).
    public static let all = SpellingRules(umlautDigraphs: true, eszett: true, keepTypedAccents: true, accentFixBeatsSecondary: true)
    public static let none = SpellingRules(umlautDigraphs: false, eszett: false, keepTypedAccents: false, accentFixBeatsSecondary: false)
}

/// Port of Suggest.obtainNonBatchedInputSuggestedWords + the DictionaryFacilitator merge,
/// minus the transformer LM (see docs/DECISIONS.md).
public final class Suggester {
    public var primary: LatinDictionary?
    /// Extra languages (e.g. English while typing German). Their words count as valid (prevents
    /// "correcting" them) and are suggested with a score penalty, but never auto-corrected *to*.
    public var secondary: [LatinDictionary] = []
    /// Swipes also look in the secondary languages (off: only the current language).
    public var gestureMultilingual = true
    /// Additional dictionaries of the primary language (imported in the app, user "add
    /// dictionary file"). They act like the main dictionary: their words are valid, merged into
    /// the primary-language candidates by score and can be auto-corrected to.
    public var extras: [LatinDictionary] = []
    /// Bundled extended dictionary for the primary language (e.g. modern 1.34M-word German corpus
    /// alongside the smaller conversational main dictionary). Uses a gentle score penalty so
    /// `primary` keeps its conversational ranking while missing modern words are recognized,
    /// completed and corrected to. Does not override `eszett` or accent-only fixes.
    public var supplement: LatinDictionary?
    /// Optional OS spell-checker hooks (iOS `UITextChecker`), owned by the engine queue.
    public var systemValidWord: ((String) -> Bool)?
    public var systemGuesses: ((String) -> [String])?
    /// Learned words and word sequences for the primary language (AOSP UserHistoryDictionary).
    /// Its words count as valid and it provides next-word predictions.
    public var userHistory: LatinDictionary?
    public var mode: AutoCorrectMode = .normal
    /// False in fields that don't capitalise (search fields, no auto-capitalisation): words typed
    /// in lower case stay lower case, nouns and names included ("stuck", "techniker").
    public var capitalizesNouns = true
    /// Advanced parameters: an own auto-correction threshold (normalized score, overrides
    /// the mode's) and the language model's strength against the dictionary (1 = default).
    public var customThreshold: Float?
    public var lmStrength: Float = 1
    private var threshold: Float { mode == .off ? mode.threshold : (customThreshold ?? mode.threshold) }
    public var blockOffensive = true
    /// Word blacklist: never suggested, never corrected to (lower-cased).
    public var blacklist: Set<String> = []
    /// Personal dictionary (Android user dictionary): always valid, offered as completions.
    public var personalWords: [String] = [] {
        didSet {
            personalLower = Set(personalWords.map { $0.lowercased() })
            personalSwipeWords = personalWords.filter { $0.count >= 2 && !$0.contains(" ") }.map { (word: $0, freq: UInt8(195)) }
        }
    }
    private var personalLower: Set<String> = []
    private var personalSwipeWords: [(word: String, freq: UInt8)] = []
    /// Session-recent words (newest first, up to 40 unique): boosts topic/name words in
    /// suggestions, protects them from correction, and makes them immediately swipeable.
    private var recentWords: [String] = []
    private var recentWordsLower: Set<String> = []
    private static let maxRecentWords = 40

    public func recordRecentWord(_ word: String) {
        let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: "'’"))
        guard trimmed.count >= 2, !trimmed.contains(" "),
              trimmed.contains(where: { $0.isLetter }), !trimmed.contains(where: { $0.isNumber }) else { return }
        let lower = trimmed.lowercased()
        guard !blacklist.contains(lower) else { return }
        recentWords.removeAll { $0.lowercased() == lower }
        recentWords.insert(trimmed, at: 0)
        if recentWords.count > Self.maxRecentWords {
            recentWords.removeLast(recentWords.count - Self.maxRecentWords)
        }
        recentWordsLower = Set(recentWords.map { $0.lowercased() })
    }

    public func clearRecentWords() {
        recentWords.removeAll()
        recentWordsLower.removeAll()
    }
    /// Personal dictionary shortcuts: typed shortcut (lower-cased) -> phrase.
    public var shortcuts: [String: String] = [:]
    /// Transformer LM for the primary language: re-ranks correction candidates by context and
    /// supplies next-word predictions. nil = dictionary only.
    public var languageModel: ContextLanguageModel?
    /// Optional CoreML layout-agnostic neural swipe decoder (TippwerkSwipe). When nil, falls back
    /// automatically to the geometric elastic decoder.
    public var neuralSwipe: NeuralSwipeDecoder?
    /// Curated modern/umlaut swipe supplement words for `primary` (in-memory, mainly for tests).
    public var supplementSwipeWords: [(word: String, freq: UInt8)] = []
    /// Optional URL to a `word\tfreq` swipe supplement file (`de_modern_swipe.txt`) streamed
    /// straight into the packed UTF-8 trie arena with zero permanent RAM retained outside the trie.
    public var supplementSwipeURL: URL?
    /// Which engine produced the last swipe's words (debug recording).
    public private(set) var lastGestureEngine = ""
    /// Spelling help for the primary language. Default: all rules (German); the keyboard sets
    /// the rules that apply to the language and are switched on in the app.
    public var spellingRules = SpellingRules.all
    /// Weight of the dictionary score (ln of the raw score ratio) against the LM log-probability.
    static let dictionaryWeight: Float = 12

    public init(primary: LatinDictionary? = nil) { self.primary = primary }

    /// Valid in a main (shipped) dictionary of any active language, or in an additional one.
    public func isValidInMainDictionaries(_ word: String) -> Bool {
        if primary?.isValidWord(word) == true { return true }
        if supplement?.isValidWord(word) == true { return true }
        if extras.contains(where: { $0.isValidWord(word) }) { return true }
        return secondary.contains { $0.isValidWord(word) }
    }

    /// Valid (as typed or lower-cased) in one of the primary language's additional dictionaries.
    private func isValidInExtras(_ word: String) -> Bool {
        extras.contains { $0.isValidWord(word) || $0.isValidWord(word.lowercased()) }
    }

    /// Minimum frequency in `supplement` (`de_extended.dict`) to avoid 1-in-a-million news-corpus
    /// abbreviations and fragments (e.g. `BdA(1)`, `EGH(13)`, `Beo(25)`, `BeVo(1)`).
    private static func supplementMinProb(forLength len: Int) -> Int {
        switch len {
        case ...2: 50
        case 3: 65
        case 4: 45
        default: 15
        }
    }

    private func supplementProbability(of word: String) -> Int {
        guard let supplement else { return -1 }
        return max(supplement.probability(of: word), supplement.probability(of: word.lowercased()))
    }

    private func isValidInSupplement(_ word: String) -> Bool {
        let p = supplementProbability(of: word)
        return p >= Self.supplementMinProb(forLength: word.count)
    }

    /// True if `word` (length >= 5) exists at all in the extended dictionary — even at low corpus
    /// frequency — so real rare words like "unbetreut" or "eingipsen" aren't space-split or
    /// mangled into a distant word.
    private func isKnownInSupplementRaw(_ word: String) -> Bool {
        guard word.count >= 5, let supplement else { return false }
        return supplement.isValidWord(word) || supplement.isValidWord(word.lowercased())
    }

    /// True if `word` is a reliable entry in a secondary-language dictionary (filters out obscure
    /// 3–4 letter English Scrabble/acronym entries like `kea(36)` or `pul(45)` that would otherwise
    /// block German autocorrect).
    private static func isReliableSecondaryWord(_ word: String, in dict: LatinDictionary) -> Bool {
        let p = max(dict.probability(of: word), dict.probability(of: word.lowercased()))
        guard p >= 0 else { return false }
        switch word.count {
        case 3: return p >= 55
        case 4: return p >= 35
        default: return true
        }
    }

    /// True if a short (3–4 letter) entry from the 2014 AOSP `primary` dictionary is obscure
    /// low-frequency noise (e.g. `kea(28)`, `kar(60)`, `ith(14)`, `aals(23)`) that is absent from
    /// the modern extended corpus and not a user/personal/extra word.
    private func isRareShortPrimaryNoise(_ word: String, primary: LatinDictionary) -> Bool {
        let len = word.count
        guard len == 3 || len == 4 else { return false }
        let lower = word.lowercased()
        if personalLower.contains(lower)
            || userHistory?.isValidWord(word) == true
            || userHistory?.isValidWord(lower) == true
            || isValidInExtras(word) {
            return false
        }
        let p = max(primary.probability(of: word), primary.probability(of: lower))
        guard p >= 0 else { return false }
        if let supplement {
            let cap = lower.prefix(1).uppercased() + lower.dropFirst()
            let ep = max(supplement.probability(of: word), max(supplement.probability(of: lower), supplement.probability(of: cap)))
            if len == 3 { return p <= 65 && ep < 30 }
            return p <= 40 && ep < 35
        }
        return len == 3 && p < 35
    }

    /// True for obscure short mixed-case scientific/legal units (e.g. `kDa`, `keV`, `BeO`, `IgM`)
    /// when not learned by the user or common in the modern extended corpus.
    private func isObscureMixedCaseUnit(_ word: String) -> Bool {
        guard word.count >= 2, word.count <= 4 else { return false }
        let lower = word.lowercased()
        if word == lower || word == word.uppercased() { return false }
        guard word.dropFirst().contains(where: { $0.isUppercase }) else { return false }
        if personalLower.contains(lower) || userHistory?.isValidWord(word) == true || isValidInExtras(word) {
            return false
        }
        return (supplement?.probability(of: word) ?? -1) < 85
    }

    public func isValidInAnyDictionary(_ word: String) -> Bool {
        if blacklist.contains(word.lowercased()) { return false }
        if personalLower.contains(word.lowercased()) { return true }
        if userHistory?.isValidWord(word) == true { return true }
        if primary?.isValidWord(word) == true { return true }
        if primary?.isValidWord(word.lowercased()) == true { return true }
        if isValidInSupplement(word) { return true }
        if isValidInExtras(word) { return true }
        return secondary.contains { $0.isValidWord(word) || $0.isValidWord(word.lowercased()) }
    }

    /// Pre-warms the swipe decoder trie cache off the swipe hot path (primary + userHistory +
    /// extras + slim 35k secondary dict when bilingual swipe is on) so swipe #1 is instant.
    public func prewarmGesture(keyboard: KeyboardGeometry, neuralOnly: Bool = false) {
        guard let primary else { return }
        if let neuralSwipe {
            neuralSwipe.prewarm(dict: primary, keyboard: keyboard,
                                extraWords: supplementSwipeWords,
                                extraWordsURL: supplementSwipeURL)
            if let userHistory { neuralSwipe.prewarm(dict: userHistory, keyboard: keyboard) }
            for dict in extras { neuralSwipe.prewarm(dict: dict, keyboard: keyboard) }
            if gestureMultilingual {
                for dict in secondary {
                    neuralSwipe.prewarm(dict: dict, keyboard: keyboard, minProb: 45, maxWords: 35_000)
                }
            }
        } else if !neuralOnly {
            primary.prewarmGestureIndex(keyboard: keyboard)
        }
    }

    /// Cached secondary-language context detection (the context before the cursor doesn't change
    /// while typing the letters of a word, avoiding ~24 redundant trie lookups per keystroke).
    private var secCtxCache: (primaryId: ObjectIdentifier, secIds: [ObjectIdentifier], context: String?, prev: [PrevWord], result: Bool)?

    /// Detects whether the user is currently writing in a secondary language (e.g. an English
    /// sentence on the German keyboard) based on the last few words before the cursor.
    /// Allows seamless bilingual typing & swiping without manually toggling languages, while
    /// keeping Denglisch loanwords inside German sentences in primary-language mode.
    private func isSecondaryContextActive(primary: LatinDictionary, prevWords: [PrevWord], context: String?) -> Bool {
        guard !secondary.isEmpty else { return false }
        let pId = ObjectIdentifier(primary)
        let sIds = secondary.map(ObjectIdentifier.init)
        if let c = secCtxCache, c.primaryId == pId, c.secIds == sIds, c.context == context, c.prev == prevWords {
            return c.result
        }
        var recent: [String] = []
        if let context, !context.isEmpty {
            // Stop at sentence boundaries (. ! ? \n) so a previous sentence doesn't bleed over.
            let tail = context.split(whereSeparator: { ".!?\n".contains($0) }).last.map(String.init) ?? context
            let tokens = tail.split { !$0.isLetter }.map(String.init).filter { $0.count >= 2 }
            recent = Array(tokens.suffix(4))
        }
        if recent.isEmpty {
            recent = prevWords.filter { !$0.isBeginningOfSentence && $0.word.count >= 2 }.map(\.word)
        }
        guard !recent.isEmpty else {
            secCtxCache = (pId, sIds, context, prevWords, false)
            return false
        }

        var priHits = 0
        var secHits = 0
        for w in recent {
            let low = w.lowercased()
            let cap = low.prefix(1).uppercased() + low.dropFirst()
            let inPri = primary.isValidWord(w) || primary.isValidWord(low) || primary.isValidWord(cap)
            let inSec = secondary.contains { $0.isValidWord(w) || $0.isValidWord(low) || $0.isValidWord(cap) }
            if inSec && !inPri { secHits += 1 }
            else if inPri && !inSec { priHits += 1 }
        }
        let result = secHits >= 1 && secHits > priHits
        secCtxCache = (pId, sIds, context, prevWords, result)
        return result
    }

    /// Swipe typing: CoreML neural CTC decoding (when loaded) with automatic fallback to the
    /// geometric elastic decoder across primary + learned + extra (+ optional secondary)
    /// dictionaries, optionally re-ranked by the transformer LM using sentence context.
    public func gestureSuggest(xs: [Int32], ys: [Int32], times: [Int32], prevWords: [PrevWord],
                               keyboard: KeyboardGeometry, context: String = "", maxCount: Int = 8) -> [String] {
        guard let primary else { return [] }
        let secActive = gestureMultilingual && isSecondaryContextActive(primary: primary, prevWords: prevWords, context: context)
        var scored: [RawSuggestion] = []
        var usingNeural = false
        if let neuralSwipe, let enc = neuralSwipe.encode(xs: xs, ys: ys, times: times, keyboard: keyboard) {
            scored = neuralGestureScored(neural: neuralSwipe, encoded: enc, primary: primary, secondaryActive: secActive)
            if !scored.isEmpty {
                usingNeural = true
                lastGestureEngine = "neural-ctc"
            }
        }
        if scored.isEmpty {
            lastGestureEngine = "elastic-shark"
            scored = classicGestureScored(primary: primary, xs: xs, ys: ys, times: times,
                                          prevWords: prevWords, keyboard: keyboard, secondaryActive: secActive)
        }
        if !blacklist.isEmpty {
            scored.removeAll { blacklist.contains($0.word.lowercased()) }
        }
        if !secActive, let lm = languageModel, context.contains(where: { !$0.isWhitespace && !$0.isNewline }),
           scored.count >= 2 {
            // Fast margin gate: when the neural swipe decoder is already decisively confident
            // (top-1 beats top-2 by >= 3.2 log-prob), LM re-ranking cannot plausibly flip slot 0 —
            // skip the CPU GPT-2 pass completely (0 ms latency on ~70% of swipes!).
            let topScore = Float(scored[0].score) / 100_000.0
            let secondScore = Float(scored[1].score) / 100_000.0
            let needsLM = !usingNeural || (topScore - secondScore) < 3.2
            if needsLM {
                // Only score plausible contenders (top 6 within 5.0 log-prob of top-1) instead of 12.
                let maxPool = usingNeural ? min(6, scored.count) : min(10, scored.count)
                var poolSize = 2
                while poolSize < maxPool {
                    let s = Float(scored[poolSize].score) / 100_000.0
                    if usingNeural && (topScore - s) > 5.0 { break }
                    poolSize += 1
                }
                let pool = Array(scored.prefix(poolSize))
                let words = pool.map(\.word)
                let lp = lm.logProbabilities(context: context, words: words)
                let inPrimary = words.map { w in
                    primary.isValidWord(w) || primary.isValidWord(w.lowercased())
                        || userHistory?.isValidWord(w) == true || isValidInExtras(w)
                        || isValidInSupplement(w)
                }
                let known = zip(lp, inPrimary).filter(\.1).map(\.0)
                let neutral = known.isEmpty ? -12 : known.reduce(0, +) / Float(known.count)
                // Neural CTC scores are already on a natural log-probability scale; geometric scores
                // live on a narrower ~0..4 scale.
                let lmWeight: Float = (usingNeural ? 0.55 : 0.28) * lmStrength
                let ranked = pool.indices.sorted { a, b in
                    let ga = Float(pool[a].score) / 100_000.0
                    let gb = Float(pool[b].score) / 100_000.0
                    let la = inPrimary[a] ? lp[a] : neutral
                    let lb = inPrimary[b] ? lp[b] : neutral
                    return (ga + lmWeight * la) > (gb + lmWeight * lb)
                }.map { pool[$0] }
                scored.replaceSubrange(..<poolSize, with: ranked)
                lastGestureEngine = usingNeural ? "neural-ctc + lm" : "elastic-shark + lm"
            }
        }
        return finishGestureWords(scored.map(\.word), primary: primary, maxCount: maxCount, skipGermanEszett: secActive)
    }

    /// Neural CoreML CTC decoding across primary + learned + extra (+ optional secondary) dicts,
    /// reusing a single CoreML forward pass across all dictionaries.
    private func neuralGestureScored(neural: NeuralSwipeDecoder, encoded: NeuralSwipeDecoder.EncodedSwipe,
                                     primary: LatinDictionary, secondaryActive: Bool) -> [RawSuggestion] {
        // Keep `extraWords` strictly to static `supplementSwipeWords` (empty in prod) so `primary`
        // ALWAYS hits its 0.2 ms persistent mmapped `.ktrie` disk cache!
        let supCheck: ((String) -> Bool)? = supplement.map { sup in { sup.isValidWord($0) } }
        var primaryRaw = neural.decode(encoded: encoded, dict: primary, weightForLocale: 1.0,
                                       extraWords: supplementSwipeWords,
                                       extraWordsURL: supplementSwipeURL,
                                       allowGermanCompounds: true,
                                       supplementCheck: supCheck)
        // Score personal dictionary + session-recent words in < 0.1 ms with exact CTC forward
        // scoring, without touching or invalidating the 95k-word main trie cache.
        if !personalSwipeWords.isEmpty || !recentWords.isEmpty {
            var dynamicWords = personalSwipeWords
            if !recentWords.isEmpty {
                let existing = Set(dynamicWords.map { $0.word.lowercased() })
                for w in recentWords where !existing.contains(w.lowercased()) {
                    dynamicWords.append((word: w, freq: UInt8(190)))
                }
            }
            let dynBoost: Int64 = 120_000
            for r in neural.decodeWords(encoded: encoded, words: dynamicWords, weightForLocale: 1.0) {
                primaryRaw.append(RawSuggestion(word: r.word,
                                                score: Int32(clamping: Int64(r.score) + dynBoost),
                                                kindAndFlags: r.kindAndFlags))
            }
        }
        if let userHistory {
            // Boost freshly learned words (+1.2 log-prob) so user's names/slang can win swipes
            // even while their AOSP frequency counter is still low.
            let histBoost: Int64 = 120_000
            for r in neural.decode(encoded: encoded, dict: userHistory, weightForLocale: 1.0,
                                   allowGermanCompounds: false) {
                primaryRaw.append(RawSuggestion(word: r.word,
                                                score: Int32(clamping: Int64(r.score) + histBoost),
                                                kindAndFlags: r.kindAndFlags))
            }
        }
        for dict in extras {
            primaryRaw += neural.decode(encoded: encoded, dict: dict, weightForLocale: 1.0,
                                        allowGermanCompounds: false)
        }
        primaryRaw.sort { $0.score > $1.score }
        var secondaryRaw: [RawSuggestion] = []
        // Seamless bilingual scoring: in primary-language context, secondary needs a clear ~1.9
        // log-prob lead (so normal DE words win ties while unmistakable EN swipes like "tomorrow"
        // or "meeting" win Slot 0 directly); in secondary-language context, boost secondary slightly.
        // Fast path: when in primary context and primary already has a near-perfect CTC match
        // (score >= 2.2 on the freqPrior=5.2 scale, i.e. ctcLP > -2.5), skip secondary decode.
        let bestPrimaryScore = primaryRaw.first.map { Float($0.score) / 100_000.0 } ?? -100
        let skipSecondary = !secondaryActive && bestPrimaryScore >= 2.2
        let secondaryDelta: Int64 = secondaryActive ? 45_000 : -190_000
        for dict in (gestureMultilingual && !skipSecondary) ? secondary : [] {
            for r in neural.decode(encoded: encoded, dict: dict, weightForLocale: 1.0,
                                   minProb: 45, maxWords: 35_000, allowGermanCompounds: false) {
                secondaryRaw.append(RawSuggestion(word: r.word,
                                                  score: Int32(clamping: Int64(r.score) + secondaryDelta),
                                                  kindAndFlags: r.kindAndFlags))
            }
        }
        let combined = (primaryRaw + secondaryRaw).sorted { $0.score > $1.score }
        var seen = Set<String>()
        return combined.filter { seen.insert($0.word).inserted }
    }

    /// Safe locale-weight penalty that never overflows `Int32.max` / `Int32.min` (AOSP returns
    /// `Int32.max` for whitelists/exact shortcuts, where `Float(Int32.max)` rounds up to 2^31).
    private static func applyWeightPenalty(_ score: Int32, weight: Float) -> Int32 {
        let penalty = Int64((200 * (1 - weight)).rounded())
        return Int32(clamping: Int64(score) - penalty)
    }

    /// The geometric elastic gesture decoder's scored candidates across dictionaries, best first.
    /// Deliberately skips `supplement` (1.34M entries): indexing a million-word news corpus on
    /// the first swipe stalls input and bloats RAM while adding mostly rare compound noise.
    private func classicGestureScored(primary: LatinDictionary, xs: [Int32], ys: [Int32], times: [Int32],
                                      prevWords: [PrevWord], keyboard: KeyboardGeometry,
                                      secondaryActive: Bool) -> [RawSuggestion] {
        var primaryRaw = primary.gestureSuggestions(xs: xs, ys: ys, times: times, prevWords: prevWords,
                                                    keyboard: keyboard, blockOffensive: blockOffensive)
        if let userHistory {
            primaryRaw += userHistory.gestureSuggestions(xs: xs, ys: ys, times: times, prevWords: prevWords,
                                                         keyboard: keyboard, blockOffensive: blockOffensive)
        }
        for dict in extras {
            primaryRaw += dict.gestureSuggestions(xs: xs, ys: ys, times: times, prevWords: prevWords,
                                                  keyboard: keyboard, blockOffensive: blockOffensive)
        }
        primaryRaw.sort { $0.score > $1.score }
        let secondaryDelta: Int64 = secondaryActive ? 25_000 : -90_000
        var secondaryRaw: [RawSuggestion] = []
        for dict in gestureMultilingual ? secondary : [] {
            for r in dict.gestureSuggestions(xs: xs, ys: ys, times: times, prevWords: prevWords, keyboard: keyboard,
                                             blockOffensive: blockOffensive, weightForLocale: 1.0) {
                secondaryRaw.append(RawSuggestion(word: r.word,
                                                  score: Int32(clamping: Int64(r.score) + secondaryDelta),
                                                  kindAndFlags: r.kindAndFlags))
            }
        }
        // Deduplicate by exact word keeping highest score before LM re-ranking.
        let combined = (primaryRaw + secondaryRaw).sorted { $0.score > $1.score }
        var seen = Set<String>()
        return combined.filter { seen.insert($0.word).inserted }
    }

    /// Weight of the bundled extended dictionary (`supplement`) relative to `primary`.
    static let supplementWeight: Float = 0.85

    /// Filters and orders swipe candidates (both decoders).
    private func finishGestureWords(_ candidates: [String], primary: LatinDictionary, maxCount: Int,
                                    skipGermanEszett: Bool = false) -> [String] {
        var seen = Set<String>()
        var words = candidates.filter {
            !blacklist.contains($0.lowercased())
                && !isRareShortPrimaryNoise($0, primary: primary)
                && !isObscureMixedCaseUnit($0)
                && seen.insert($0).inserted
        }
        if spellingRules.eszett && !skipGermanEszett {
            words.removeAll { isRareGermanSpelling($0, in: primary) }
        }
        // All-caps acronyms (WR, WG) easily outscore short words on a swipe; move them behind the
        // ordinary words among the top three unless the user has learned them.
        let top = min(3, words.count)
        let isAcronym: (String) -> Bool = { w in
            w.count >= 2 && w == w.uppercased() && w != w.lowercased()
                && !(self.userHistory?.isValidWord(w) ?? false) && !self.personalLower.contains(w.lowercased())
        }
        let head = words[..<top]
        words.replaceSubrange(..<top, with: head.filter { !isAcronym($0) } + head.filter(isAcronym))
        return Array(words.prefix(maxCount))
    }

    /// `context`: the text before the composing word (for the transformer LM).
    public func suggest(composer: WordComposer, prevWords: [PrevWord], keyboard: KeyboardGeometry?,
                        autoCorrectEnabled: Bool, context: String? = nil, maxCount: Int = 18) -> SuggestedWords {
        guard let primary else { return .empty }
        let typed = composer.typedWord
        let isPrediction = !composer.isComposing

        // Trailing single quotes are not sent to the dictionary (Java does the same).
        var cps = composer.codePoints, xs = composer.xs, ys = composer.ys
        var trailingQuotes = 0
        while let last = cps.last, last == 0x27 { cps.removeLast(); xs.removeLast(); ys.removeLast(); trailingQuotes += 1 }
        let considered = String(codePoints: cps)
        let consideredLower = considered.lowercased()
        let hasNonEmptyContext = context?.contains(where: { !$0.isWhitespace && !$0.isNewline }) == true
        let secondaryHasEnglish = secondary.contains { $0.locale.hasPrefix("en") }
        let secondaryContextActive = isSecondaryContextActive(primary: primary, prevWords: prevWords, context: context)

        // Fast next-word prediction path: when the transformer LM (or empty-field openers) +
        // learned user history already provide all 3 strip predictions, skip querying the 10 MB
        // supplement and AOSP bigram tables completely. If fewer than 3 came back, reuse them
        // below so `lm.predictNext` / `personalPredictions` are never called twice.
        var prefetchedPredWords: [String]?
        var prefetchedPersonalPreds: [String]?
        if isPrediction && !secondaryContextActive && (languageModel != nil || !hasNonEmptyContext) {
            var words: [String] = []
            if let lm = languageModel, let context, hasNonEmptyContext {
                words = lm.predictNext(context: context, count: blacklist.isEmpty ? 3 : 8)
            } else if !hasNonEmptyContext {
                words = Self.textStartWords[String(primary.locale.prefix(2))] ?? []
            }
            let personal = personalPredictions(prevWords: prevWords, keyboard: keyboard)
            prefetchedPredWords = words
            prefetchedPersonalPreds = personal
            var top: [String] = []
            for w in personal.prefix(Self.personalPredictionSlots) + words
            where !blacklist.contains(w.lowercased()) && !top.contains(where: { $0.lowercased() == w.lowercased() }) {
                top.append(w)
            }
            if top.count >= 3 {
                return SuggestedWords(typedWord: "", candidates: Array(top.prefix(min(3, maxCount))),
                                      isTypedWordValid: false, willAutoCorrect: false, isPrediction: true)
            }
        }

        // Gather from all dictionaries (and overlap LM correction/completion concurrently when
        // composing!). Each LatinDictionary owns an independent read-only mmap + DicTraverseSession,
        // and the LM is independent of the dictionaries, so running them in parallel hides the
        // entire dictionary traversal behind the LM forward pass.
        let secondaryWeight: Float = secondaryContextActive ? 1.0 : 0.75
        let blockOff = blockOffensive
        let histPrev = userHistory != nil ? historyContext(prevWords) : []

        // Check whether we can prefetch LM corrections / completions concurrently with the
        // dictionaries (skipping rare cases where umlaut/eszett/contraction/shortcut/confusable
        // would take over before LM corrections run).
        let lmForPrefetch: ContextLanguageModel?
        let prefetchMix: [[Float]]?
        var prefetchedCorrections: [(word: String, probability: Float)]?
        var prefetchedCompletions: [(word: String, probability: Float)]?
        var computedMix: [[Float]]?
        var hasComputedMix = false
        if !isPrediction, !secondaryContextActive, let lm = languageModel, composer.isComposing,
           mode != .off, !composer.isResumed, !composer.hasDigits, !composer.isMostlyCaps,
           shortcuts[consideredLower] == nil {
            let sigma = Self.keyMixSigmaOverride ?? lm.keyMixSigma
            let mix = sigma > 0 ? KeyMix.weights(composer: composer, count: cps.count, keyboard: keyboard, sigma: sigma) : nil
            computedMix = mix
            hasComputedMix = true
            let maybeConfusable = primary.locale.hasPrefix("de") && Self.germanConfusablePartner(for: considered) != nil
            if !maybeConfusable && (considered.count >= 2 || considered.count >= Self.completionMinLetters) {
                lmForPrefetch = lm
                prefetchMix = mix
            } else {
                lmForPrefetch = nil
                prefetchMix = nil
            }
        } else {
            lmForPrefetch = nil
            prefetchMix = nil
        }

        var primaryRaw: [RawSuggestion] = []
        var supplementRaw: [RawSuggestion] = []
        var secondaryRaw: [RawSuggestion] = []

        let hasSupplementQuery = !isPrediction && supplement != nil && cps.count >= 2
        let hasSecondaryQuery = !secondary.isEmpty
        let shouldParallelize = !isPrediction && ((hasSupplementQuery ? 1 : 0) + (hasSecondaryQuery ? 1 : 0) + (lmForPrefetch != nil ? 1 : 0) >= 1)

        if shouldParallelize {
            let group = DispatchGroup()
            let q = DispatchQueue.global(qos: .userInitiated)
            let supRef = hasSupplementQuery ? supplement : nil
            let secList = secondary
            let histRef = userHistory
            let extList = extras
            let ctxStr = context ?? ""

            // Worker 1: Primary + userHistory + extras.
            group.enter()
            q.async {
                var out = primary.suggestions(codePoints: cps, xs: xs, ys: ys, prevWords: prevWords,
                                              keyboard: keyboard, blockOffensive: blockOff)
                if let histRef {
                    out += histRef.suggestions(codePoints: cps, xs: xs, ys: ys, prevWords: histPrev,
                                               keyboard: keyboard, blockOffensive: blockOff)
                }
                for dict in extList {
                    out += dict.suggestions(codePoints: cps, xs: xs, ys: ys, prevWords: prevWords,
                                            keyboard: keyboard, blockOffensive: blockOff)
                }
                primaryRaw = out
                group.leave()
            }

            // Worker 2: Supplement + Secondary (grouped onto one worker to avoid oversubscribing
            // CPU cores while GGML runs on the engine thread).
            if supRef != nil || hasSecondaryQuery {
                group.enter()
                q.async {
                    if let supRef {
                        let w: Float = Self.supplementWeight
                        var out: [RawSuggestion] = []
                        for s in supRef.suggestions(codePoints: cps, xs: xs, ys: ys, prevWords: prevWords,
                                                    keyboard: keyboard, blockOffensive: blockOff,
                                                    weightForLocale: w) {
                            guard supRef.probability(of: s.word) >= Self.supplementMinProb(forLength: s.word.count) else { continue }
                            let adjusted = Self.applyWeightPenalty(s.score, weight: w)
                            out.append(RawSuggestion(word: s.word, score: adjusted, kindAndFlags: s.kindAndFlags))
                        }
                        supplementRaw = out
                    }
                    if hasSecondaryQuery {
                        var out: [RawSuggestion] = []
                        for dict in secList {
                            for s in dict.suggestions(codePoints: cps, xs: xs, ys: ys, prevWords: prevWords,
                                                      keyboard: keyboard, blockOffensive: blockOff,
                                                      weightForLocale: secondaryWeight) {
                                guard Self.isReliableSecondaryWord(s.word, in: dict) else { continue }
                                let adjusted = Self.applyWeightPenalty(s.score, weight: secondaryWeight)
                                out.append(RawSuggestion(word: s.word, score: adjusted, kindAndFlags: s.kindAndFlags))
                            }
                        }
                        secondaryRaw = out
                    }
                    group.leave()
                }
            }

            // Run the transformer LM on the current thread while dictionaries finish in parallel!
            if let lm = lmForPrefetch {
                if considered.count >= 2 {
                    prefetchedCorrections = prefetchMix.map { lm.corrections(context: ctxStr, keyWeights: $0, count: 3) }
                        ?? lm.corrections(context: ctxStr, typed: considered, count: 3)
                } else if considered.count >= Self.completionMinLetters {
                    prefetchedCompletions = lm.completions(context: ctxStr, typed: considered, keyWeights: prefetchMix, count: 3)
                }
            }

            group.wait()
            if !supplementRaw.isEmpty { primaryRaw += supplementRaw }
        } else {
            primaryRaw = primary
                .suggestions(codePoints: cps, xs: xs, ys: ys, prevWords: prevWords, keyboard: keyboard,
                             blockOffensive: blockOff)
            if let userHistory, !isPrediction {
                primaryRaw += userHistory.suggestions(codePoints: cps, xs: xs, ys: ys, prevWords: histPrev,
                                                      keyboard: keyboard, blockOffensive: blockOff)
            }
            for dict in extras {
                primaryRaw += dict.suggestions(codePoints: cps, xs: xs, ys: ys, prevWords: prevWords,
                                               keyboard: keyboard, blockOffensive: blockOff)
            }
            if let supplement, hasSupplementQuery {
                let w: Float = Self.supplementWeight
                for s in supplement.suggestions(codePoints: cps, xs: xs, ys: ys, prevWords: prevWords,
                                                keyboard: keyboard, blockOffensive: blockOff,
                                                weightForLocale: w) {
                    guard supplement.probability(of: s.word) >= Self.supplementMinProb(forLength: s.word.count) else { continue }
                    let adjusted = Self.applyWeightPenalty(s.score, weight: w)
                    primaryRaw.append(RawSuggestion(word: s.word, score: adjusted, kindAndFlags: s.kindAndFlags))
                }
            }
            for dict in secondary {
                for s in dict.suggestions(codePoints: cps, xs: xs, ys: ys, prevWords: prevWords, keyboard: keyboard,
                                          blockOffensive: blockOff, weightForLocale: secondaryWeight) {
                    guard Self.isReliableSecondaryWord(s.word, in: dict) else { continue }
                    let adjusted = Self.applyWeightPenalty(s.score, weight: secondaryWeight)
                    secondaryRaw.append(RawSuggestion(word: s.word, score: adjusted, kindAndFlags: s.kindAndFlags))
                }
            }
        }
        primaryRaw.sort { $0.score > $1.score }
        let reservedPrimarySlots = secondaryContextActive ? 0 : 2
        var raw: [(RawSuggestion, isPrimary: Bool)] = primaryRaw.prefix(reservedPrimarySlots).map { ($0, true) }
        raw += (primaryRaw.dropFirst(reservedPrimarySlots).map { ($0, true) } + secondaryRaw.map { ($0, false) })
            .sorted { $0.0.score > $1.0.score }

        // Capitalisation transform (getTransformedSuggestedWordInfoList).
        let transform: (String) -> String = { w in
            var out = w
            switch composer.capitalizedMode {
            case .allCaps where !composer.isResumed: out = w.uppercased()
            case .firstChar, .allCaps: out = w.prefix(1).uppercased() + w.dropFirst()
            case .none:
                // "Techniker" → "techniker" where the field doesn't capitalise (not "eBay", "USB").
                if !self.capitalizesNouns, let f = w.first, f.isUppercase, !w.dropFirst().contains(where: \.isUppercase) {
                    out = f.lowercased() + w.dropFirst()
                }
            }
            return out + String(repeating: "'", count: trailingQuotes)
        }

        // Dedupe, keeping the first (best) occurrence.
        var seen = Set<String>()
        var list: [(word: String, raw: RawSuggestion, isPrimary: Bool)] = []
        var typedInPrimaryResults = false, typedInSecondaryResults = false
        for (s, isPrimary) in raw {
            let w = transform(s.word)
            if w == typed { if isPrimary { typedInPrimaryResults = true } else { typedInSecondaryResults = true } }
            if seen.contains(w) { continue }
            seen.insert(w)
            list.append((w, s, isPrimary))
        }
        list.removeAll { $0.word == typed }

        func promoteCorrection(_ displayWord: String, rawWord: String, isPrimary: Bool = true, caseInsensitiveDedupe: Bool = false) {
            if caseInsensitiveDedupe {
                let targetLower = displayWord.lowercased()
                list.removeAll { $0.word.lowercased() == targetLower }
            } else {
                list.removeAll { $0.word == displayWord }
            }
            list.insert((displayWord, RawSuggestion(word: rawWord, score: Int32.max,
                                                    kindAndFlags: SuggestionKind.correction
                                                        | SuggestionKind.flagAppropriateForAutoCorrection), isPrimary), at: 0)
        }

        // German keyboards without umlaut keys: "muede" -> "müde", "gruesse" -> "grüße".
        var umlautFix = false
        if composer.isComposing, spellingRules.umlautDigraphs,
           !primary.isValidWord(considered), !primary.isValidWord(consideredLower), !isValidInExtras(considered),
           let fixed = Self.umlautSpelling(of: considered, eszett: spellingRules.eszett,
                                           isValid: { self.isValidInAnyDictionary($0) }),
           !blacklist.contains(fixed.lowercased()) {
            promoteCorrection(transform(fixed), rawWord: fixed)
            umlautFix = true
        }
        // Swiss / rare spellings that the AOSP German dictionary also lists ("heisse", "weiss",
        // "Strasse", "heise"): correct to the much more frequent ß spelling.
        var eszettFix = false
        if composer.isComposing, !umlautFix, spellingRules.eszett,
           !personalLower.contains(consideredLower),
           userHistory?.isValidWord(considered) != true, userHistory?.isValidWord(consideredLower) != true,
           !isValidInExtras(considered),
           !secondary.contains(where: { $0.isValidWord(considered) || $0.isValidWord(consideredLower) }),
           let fixed = Self.eszettSpelling(of: considered, probability: { max(primary.probability(of: $0), self.supplement?.probability(of: $0) ?? -1) }),
           !blacklist.contains(fixed.lowercased()) {
            promoteCorrection(transform(fixed), rawWord: fixed)
            eszettFix = true
        }
        // Unambiguous German & English contractions typed without apostrophe (e.g. "dont" -> "don't",
        // "gehts" -> "geht's", "klappts" -> "klappt's", and context-gated "im" -> "I'm" in English).
        var contractionFix = false
        if composer.isComposing, !umlautFix, !eszettFix, mode != .off,
           !personalLower.contains(consideredLower),
           userHistory?.isValidWord(considered) != true,
           let contracted = Self.contractionFix(
                for: considered,
                primaryLocale: primary.locale,
                englishActive: primary.locale.hasPrefix("en") || (secondaryContextActive && secondaryHasEnglish),
                hasEnglishSecondary: secondaryHasEnglish,
                isValidPrimary: { primary.isValidWord($0) },
                isKnownWord: { self.isValidInAnyDictionary($0) }
           ),
           !blacklist.contains(contracted.lowercased()) {
            let w = (contracted.first?.isUppercase == true) ? contracted : transform(contracted)
            promoteCorrection(w, rawWord: contracted, isPrimary: !secondaryContextActive, caseInsensitiveDedupe: true)
            contractionFix = true
        }
        // English pronoun "i" / "i'm" / "i'll" / "i've" / "i'd" -> "I…": the lower-case form is in the
        // dictionary, so nothing else would correct it.
        if composer.isComposing, !contractionFix, mode != .off,
           primary.locale.hasPrefix("en") || (secondaryContextActive && secondaryHasEnglish),
           let fixed = Self.englishPronounFix(for: considered),
           !personalLower.contains(considered) {
            promoteCorrection(fixed, rawWord: fixed, isPrimary: !secondaryContextActive, caseInsensitiveDedupe: true)
            contractionFix = true
        }
        // Don't offer the Swiss/misspelt forms themselves ("weisse" next to "weiße").
        if spellingRules.eszett {
            list.removeAll { c in c.isPrimary && isRareGermanSpelling(c.raw.word, in: primary) }
        }

        list.removeAll { c in
            blacklist.contains(c.word.lowercased())
                || (c.isPrimary && (isRareShortPrimaryNoise(c.raw.word, primary: primary) || isObscureMixedCaseUnit(c.raw.word)))
        }
        if composer.isComposing, considered.count >= 2 {
            // Personal words that continue what was typed go right after the best candidate.
            let completions = personalWords.filter {
                let low = $0.lowercased()
                return low.hasPrefix(consideredLower) && $0 != typed && !blacklist.contains(low)
            }.map(transform).filter { w in !list.contains { $0.word == w } }
            let at = min(1, list.count)
            list.insert(contentsOf: completions.prefix(2).map {
                ($0, RawSuggestion(word: $0, score: 0, kindAndFlags: SuggestionKind.completion), true)
            }, at: at)
            if let phrase = shortcuts[consideredLower], !blacklist.contains(phrase.lowercased()) {
                list.removeAll { $0.word == phrase }
                list.insert((phrase, RawSuggestion(word: phrase, score: Int32.max, kindAndFlags: SuggestionKind.shortcut), true), at: 0)
            }
        }

        // German nouns typed in lower case: when the capitalised form is clearly the noun
        // (pure noun in `primary`, or pure noun in `supplement` beating a rare lower-case entry in
        // 2014 `primary` like "auto"/"backup"), keep the lower-case form from blocking
        // auto-capitalisation.
        let isLowercaseInput = composer.isComposing && considered.count >= 2
            && considered.first?.isLowercase == true && considered == consideredLower
        let capitalizedInput = isLowercaseInput ? considered.prefix(1).uppercased() + considered.dropFirst() : ""
        let isGermanLowercase = !secondaryContextActive && isLowercaseInput && primary.locale.hasPrefix("de")
        let dePrimaryCapOnly = isGermanLowercase && primary.isValidWord(capitalizedInput) && !primary.isValidWord(considered)
        let deSupplementNoun: Bool = {
            guard isGermanLowercase, let supplement,
                  !personalLower.contains(considered),
                  userHistory?.isValidWord(considered) != true,
                  !isValidInExtras(considered) else { return false }
            let sCap = supplement.probability(of: capitalizedInput)
            guard sCap >= Self.supplementMinProb(forLength: capitalizedInput.count),
                  supplement.probability(of: considered) < 0 else { return false }
            let pLow = primary.probability(of: considered)
            let pCap = primary.probability(of: capitalizedInput)
            return pLow < 0 || (pCap < 0 && sCap >= pLow + 25)
        }()
        // Not where the field doesn't capitalise, nor at the start of a text (lower case there
        // was typed against the auto-shift: "stuck" stays, no "Stuck").
        let deUnambiguousNoun = (dePrimaryCapOnly || deSupplementNoun)
            && capitalizesNouns && hasNonEmptyContext
            && !personalLower.contains(considered)
            && userHistory?.isValidWord(considered) != true
            && !isValidInExtras(considered)
            && !blacklist.contains(consideredLower)

        let isTypedBlacklisted = !consideredLower.isEmpty && blacklist.contains(consideredLower)
        let isTypedRareShortNoise = isRareShortPrimaryNoise(considered, primary: primary)
        let typedInBasePrimary = !isTypedBlacklisted && !isTypedRareShortNoise && !deUnambiguousNoun && (primary.isValidWord(considered) || primary.isValidWord(consideredLower)
            || personalLower.contains(consideredLower) || recentWordsLower.contains(consideredLower) || isValidInExtras(considered)
            || userHistory?.isValidWord(considered) == true || userHistory?.isValidWord(consideredLower) == true)
        // An accent-only fix in `primary` ("fur" -> "für") wins over rare unaccented loanwords in
        // `supplement` (e.g. Leipzig corpus containing "fur").
        let consideredFolded = considered.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        let typedHasNoAccents = consideredFolded == consideredLower
        let accentFixInPrimary = typedHasNoAccents && !typedInBasePrimary && (list.first.map {
            $0.isPrimary && $0.raw.word.lowercased() != consideredLower
                && (primary.isValidWord($0.raw.word) || primary.isValidWord($0.raw.word.lowercased()))
                && $0.raw.word.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) == consideredFolded
        } ?? false)
        var typedValidPrimary = !isTypedBlacklisted && !isTypedRareShortNoise && !eszettFix && !contractionFix && !deUnambiguousNoun && !typed.isEmpty && (typedInBasePrimary
            || (!accentFixInPrimary && (typedInPrimaryResults || isValidInSupplement(considered))))
        if deUnambiguousNoun, !eszettFix, !umlautFix {
            let capWord = transform(capitalizedInput)
            if list.first?.word != capWord {
                promoteCorrection(capWord, rawWord: capitalizedInput)
            }
        }
        // Missing / mis-hit spaces ("waskönnen", "ichbin", "keineahnung", "wasnkönnen" with the space
        // bar missed into n): split into 2–3 valid words and let the LM decide in context between the
        // split, the best single-word corrections and what was typed. Runs before the compound check
        // so "keineahnung" doesn't become the pseudo-compound "Keineahnung".
        var spaceSplitFix = false
        if composer.isComposing, !typedValidPrimary, !isKnownInSupplementRaw(considered), !umlautFix, !eszettFix, !contractionFix, !deUnambiguousNoun,
           !composer.isResumed, !composer.hasDigits, considered.count >= 4, mode != .off, !secondaryContextActive,
           !personalLower.contains(consideredLower), userHistory?.isValidWord(considered) != true {
            let splits = spaceSplits(of: considered, primary: primary)
            if !splits.isEmpty, let lm = languageModel {
                var singles = list.prefix(3).filter { $0.isPrimary && !$0.raw.word.contains(" ") }.map { $0.raw.word }
                if isGermanLowercase, isGermanCompoundWord(capitalizedInput, primary: primary) {
                    singles.append(capitalizedInput)
                }
                // Keep capitals typed at the start of a part ("dasSprechen" → "das Sprechen").
                let pool = splits.prefix(5).map { Self.keepTypedCapitals(of: considered, in: $0) }
                let lp = lm.logProbabilities(context: context ?? "", words: [considered] + pool + singles)
                if lp.count == 1 + pool.count + singles.count {
                    let typedLP = lp[0]
                    // Every part beyond two must pay for itself ("die Erfahrungen", not "die Erfahrung en").
                    let splitLP = zip(pool, lp[1...pool.count]).map { w, l in
                        l - Self.splitExtraPartPenalty * Float(max(0, w.split(separator: " ").count - 2))
                    }
                    let bestSingle = lp.dropFirst(1 + pool.count).max() ?? -.infinity
                    if let bi = splitLP.indices.max(by: { splitLP[$0] < splitLP[$1] }),
                       splitLP[bi].isFinite, splitLP[bi] > typedLP + Self.splitOverTypedMargin,
                       splitLP[bi] > bestSingle + Self.splitOverSingleMargin {
                        promoteCorrection(transform(pool[bi]), rawWord: pool[bi], caseInsensitiveDedupe: true)
                        spaceSplitFix = true
                    }
                }
            }
            let compoundLike = isGermanLowercase && isGermanCompoundWord(capitalizedInput, primary: primary)
            if !spaceSplitFix, !compoundLike, let first = splits.first.map({ Self.keepTypedCapitals(of: considered, in: $0) }),
               !list.contains(where: { $0.word.lowercased() == transform(first).lowercased() }) {
                list.insert((transform(first), RawSuggestion(word: first, score: 0, kindAndFlags: SuggestionKind.correction), true),
                            at: min(1, list.count))
            }
        }
        // German compound nouns ("Passwortmanager", "Kaffeebecherhalter") and OS spell-checker
        // fallback (iOS UITextChecker): keep valid long/compound words missing from the static
        // dictionaries, and auto-capitalise lower-cased German compound / OS-known nouns.
        // Gate UITextChecker to >= 6 characters: shorter queries match obscure Scrabble/dialect/
        // railway terms ("Zub", "Kar", "Pul", "Kea") with no frequency signal.
        if !spaceSplitFix && !isTypedBlacklisted && !typedValidPrimary && !deUnambiguousNoun && !eszettFix && !umlautFix && !accentFixInPrimary && composer.isComposing && considered.count >= 6 {
            let validCompound = primary.locale.hasPrefix("de") && isGermanCompoundWord(considered, primary: primary)
            let validSystem = !validCompound && (systemValidWord?(considered) == true)
            if validCompound || validSystem {
                if validCompound, isLowercaseInput, !blacklist.contains(consideredLower) {
                    promoteCorrection(transform(capitalizedInput), rawWord: capitalizedInput)
                } else {
                    typedValidPrimary = true
                }
            } else if isGermanLowercase, !blacklist.contains(consideredLower),
                      systemValidWord?(capitalizedInput) == true {
                promoteCorrection(transform(capitalizedInput), rawWord: capitalizedInput)
            }
        }
        // Context-aware German capitalisation with the transformer LM for words valid in both
        // cases (e.g. "meinem jetzigen stand" -> "Stand", "das essen" -> "Essen", while keeping
        // "er stand da" / "wir essen gleich" lower-cased).
        var contextCapFix = false
        if isGermanLowercase, capitalizesNouns, typedValidPrimary, !eszettFix, !umlautFix, mode != .off,
           let lm = languageModel, let context, hasNonEmptyContext,
           !personalLower.contains(considered),
           userHistory?.isValidWord(considered) != true,
           !blacklist.contains(consideredLower),
           (primary.isValidWord(capitalizedInput) || supplement?.isValidWord(capitalizedInput) == true) {
            let lp = lm.logProbabilities(context: context, words: [considered, capitalizedInput])
            if lp.count == 2, lp[1] > lp[0] + mode.contextCapMargin {
                promoteCorrection(transform(capitalizedInput), rawWord: capitalizedInput)
                typedValidPrimary = false
                contextCapFix = true
            }
        }
        // Context-aware German confusable pairs (das/dass, seit/seid, den/denn, wider/wieder):
        // both spellings are valid dictionary words, so let the LM resolve clear grammatical slips
        // when the partner is clearly more probable in context. On `.modest`, offer as suggestion only.
        var contextConfusableFix = false
        if primary.locale.hasPrefix("de"), !secondaryContextActive, typedValidPrimary,
           !eszettFix, !umlautFix, !contractionFix, !contextCapFix, mode != .off, !composer.isResumed,
           let lm = languageModel, let context, hasNonEmptyContext,
           let partner = Self.germanConfusablePartner(for: considered),
           !blacklist.contains(partner.lowercased()) {
            let lp = lm.logProbabilities(context: context, words: [considered, partner])
            if lp.count == 2, lp[1].isFinite, lp[0].isFinite {
                if mode.allowsRealWordAutoFix && lp[1] > lp[0] + mode.contextConfusableMargin {
                    promoteCorrection(transform(partner), rawWord: partner)
                    typedValidPrimary = false
                    contextConfusableFix = true
                } else if lp[1] > lp[0] + 1.5 {
                    let w = transform(partner)
                    list.removeAll { $0.word.lowercased() == w.lowercased() }
                    list.insert((w, RawSuggestion(word: partner, score: 0, kindAndFlags: SuggestionKind.correction), true),
                                at: min(1, list.count))
                }
            }
        }
        let typedValidSecondary = !isTypedBlacklisted && !eszettFix && !typed.isEmpty && (typedInSecondaryResults
            || secondary.contains { Self.isReliableSecondaryWord(considered, in: $0) })

        // In-model correction (models fine-tuned on scripts/typo_noise.py examples): the
        // LM reads the typed letters after the context and names the word that was meant. Used as
        // the auto-correction when it is confident and every part is a known word; a confident
        // "keep what was typed" vetoes the plain dictionary auto-correction.
        var modelFix = false
        var modelKeep = false
        var realWordFix = false
        var realWordSuggested = false  // model's real-word guess offered at slot 1
        var agreementFix = false
        if !secondaryContextActive, let lm = languageModel, composer.isComposing, considered.count >= 2,
           mode != .off, !composer.isResumed, !composer.hasDigits, !composer.isMostlyCaps,
           !umlautFix, !eszettFix, !contractionFix, !spaceSplitFix, !contextConfusableFix, !contextCapFix,
           !(list.first?.raw.isKind(SuggestionKind.shortcut) ?? false) {
            let rawCands: [(word: String, probability: Float)]
            if let pre = prefetchedCorrections {
                rawCands = pre
            } else {
                if !hasComputedMix {
                    let sigma = Self.keyMixSigmaOverride ?? lm.keyMixSigma
                    computedMix = sigma > 0 ? KeyMix.weights(composer: composer, count: cps.count,
                                                             keyboard: keyboard, sigma: sigma) : nil
                    hasComputedMix = true
                }
                rawCands = computedMix.map { lm.corrections(context: context ?? "", keyWeights: $0, count: 3) }
                    ?? lm.corrections(context: context ?? "", typed: considered, count: 3)
            }
            let cands = rawCands
                .map { (word: Self.keepTypedCapitals(of: considered, in: $0.word), probability: $0.probability) }
            let effModelFixThreshold = mode.modelFixThreshold(base: Self.modelFixThreshold)
            let effModelKeepThreshold = mode.modelKeepThreshold(base: Self.modelKeepThreshold)
            let effAgreementMinProb = mode.agreementMinProbability(base: Self.agreementMinProbability)
            let effRealWordFix = mode.realWordFixThreshold(base: Self.realWordFixThreshold)
            let effRealWordFixStart = mode.realWordFixThresholdAtTextStart(base: Self.realWordFixThresholdAtTextStart)
            let effRealWordTypedMax = mode.realWordTypedMax(base: Self.realWordTypedMax)
            if let top = cands.first {
                if top.word.lowercased() == consideredLower {
                    // Same letters, other case: a confident capitalised noun for an all-lowercase
                    // word ("der abend" → "Abend"); polite pronouns stay as typed ("sie"/"Sie").
                    let pExact = cands.first { $0.word == considered }?.probability ?? 0
                    // Not at the start of a text: lower case there was typed against the auto-shift.
                    if capitalizesNouns, hasNonEmptyContext, top.word != considered, considered == consideredLower, top.word.first?.isUppercase == true,
                       top.probability >= Self.modelCaseFixThreshold, pExact <= 0.2,
                       !Self.politePronouns.contains(consideredLower), !personalLower.contains(consideredLower),
                       userHistory?.isValidWord(considered) != true, !blacklist.contains(consideredLower) {
                        promoteCorrection(transform(top.word), rawWord: top.word)
                        modelFix = true
                        realWordFix = true
                    } else {
                        modelKeep = top.probability >= effModelKeepThreshold
                    }
                } else if !typedValidPrimary, !typedValidSecondary,
                          top.probability >= (top.word.contains(" ") ? max(effModelFixThreshold, Self.modelFixThreshold) : effModelFixThreshold),
                          !blacklist.contains(top.word.lowercased()), isKnownModelOutput(top.word, primary: primary) {
                    promoteCorrection(transform(top.word), rawWord: top.word, caseInsensitiveDedupe: true)
                    modelFix = true
                } else if typedValidPrimary || typedValidSecondary {
                    // Real-word error: the typed word exists but makes no sense here ("Deine Mutter
                    // ist win" → "ein"). Only when the strength profile allows real-word fixes,
                    // with a confident model, a one-edit slip, and a typed word the model itself
                    // finds unlikely; never for the user's own words.
                    let pTyped = cands.first { $0.word.lowercased() == consideredLower }?.probability ?? 0
                    let rwThreshold = hasNonEmptyContext ? effRealWordFix
                        : max(effRealWordFix, effRealWordFixStart)
                    if mode.allowsRealWordAutoFix,
                       hasNonEmptyContext || !typedValidSecondary, top.probability >= rwThreshold, pTyped <= effRealWordTypedMax,
                       !top.word.contains(" "), !personalLower.contains(consideredLower),
                       !recentWordsLower.contains(consideredLower),
                       userHistory?.isValidWord(considered) != true,
                       !blacklist.contains(top.word.lowercased()),
                       Self.isSingleEdit(consideredLower, top.word.lowercased()),
                       isKnownForModelFix(top.word, primary: primary) {
                        promoteCorrection(transform(top.word), rawWord: top.word, caseInsensitiveDedupe: true)
                        modelFix = true
                        realWordFix = true
                    } else if top.probability >= Self.realWordSuggestThreshold, !top.word.contains(" "),
                              !blacklist.contains(top.word.lowercased()),
                              Self.isSingleEdit(consideredLower, top.word.lowercased()),
                              isKnownForModelFix(top.word, primary: primary) {
                        // Not sure enough (or modest mode) to replace a real word, but offer it right after it.
                        let w = transform(top.word)
                        list.removeAll { $0.word.lowercased() == w.lowercased() }
                        list.insert((w, RawSuggestion(word: top.word, score: 0, kindAndFlags: SuggestionKind.correction), true),
                                    at: min(1, list.count))
                        realWordSuggested = true
                    }
                }
                if !typedValidPrimary {  // the model's alternatives right after the best candidate
                    var at = min(1, list.count)
                    for c in cands.dropFirst(modelFix ? 1 : 0) where at <= 2 && c.probability >= 0.05 {
                        let w = transform(c.word)
                        guard c.word.lowercased() != consideredLower, !blacklist.contains(c.word.lowercased()),
                              !list.prefix(3).contains(where: { $0.word.lowercased() == w.lowercased() }),
                              isKnownModelOutput(c.word, primary: primary)
                        else { continue }
                        list.removeAll { $0.word.lowercased() == w.lowercased() }
                        list.insert((w, RawSuggestion(word: c.word, score: 0, kindAndFlags: SuggestionKind.correction), true),
                                    at: min(at, list.count))
                        at += 1
                    }
                }
            }
            // Dictionary and model agree: the dictionary's best guess (from the touch geometry) is
            // also among the model's candidates — auto-correct even if neither is sure on its own.
            if !modelFix, !typedValidPrimary, !typedValidSecondary, let head = list.first, head.isPrimary,
               !head.raw.isKind(SuggestionKind.shortcut), !head.word.contains(" "),
               cands.contains(where: { $0.word.lowercased() == head.word.lowercased()
                                       && $0.probability >= effAgreementMinProb }) {
                agreementFix = true
            }
        }

        // Fallback spelling fixes when our dictionaries found no strong single-word correction:
        // 1) AOSP often splits a mistyped German compound into two words ("Quadrat Schädel" for
        //    "Quadratschödel"): if joining them yields a valid German compound within 1 edit,
        //    promote and auto-correct to the joined compound.
        // 2) Ask the OS dictionary (iOS UITextChecker): offer up to 2 guesses and auto-correct
        //    clear 1-edit typos on words >= 5 letters (e.g. "Zugangsdtenbank" -> "Zugangsdatenbank").
        var fallbackAutoFix = false
        if composer.isComposing, !typedValidPrimary, !typedValidSecondary, !umlautFix, !eszettFix,
           !deUnambiguousNoun, !contextCapFix, !spaceSplitFix, !modelFix, !agreementFix, considered.count >= 3 {
            // Require a genuinely strong single-word match (at least the modest threshold, never
            // aggressive/veryAggressive's low or -∞ thresholds) before skipping compound-join and
            // OS spell-checker 1-edit fixes.
            let strongThreshold = max(threshold, AutoCorrectMode.modest.threshold)
            let hasStrongCandidate = list.first.map {
                $0.isPrimary && $0.raw.score > 0 && $0.raw.isAppropriateForAutoCorrection
                    && !$0.raw.word.contains(" ")
                    && normalizedScore(typed: considered, suggestion: $0.raw.word, score: $0.raw.score) >= strongThreshold
            } ?? false
            if !hasStrongCandidate {
                if primary.locale.hasPrefix("de"), considered.count >= 7 {
                    for c in list.prefix(5) where c.isPrimary && c.raw.word.contains(" ") {
                        let parts = c.raw.word.split(separator: " ")
                        guard parts.count == 2 else { continue }
                        let joined = String(parts[0]) + parts[1].lowercased()
                        let capJoined = joined.prefix(1).uppercased() + joined.dropFirst()
                        guard !blacklist.contains(capJoined.lowercased()),
                              Self.damerauLevenshtein(consideredLower, capJoined.lowercased()) <= 1,
                              isGermanCompoundWord(capJoined, primary: primary) else { continue }
                        promoteCorrection(transform(capJoined), rawWord: capJoined)
                        fallbackAutoFix = true
                        break
                    }
                }
                if !fallbackAutoFix, considered.count >= 5, let systemGuesses {
                    var insertAt = 0
                    for g in systemGuesses(considered) where insertAt < 2 {
                        let w = transform(g)
                        guard w != typed, !blacklist.contains(w.lowercased()),
                              !(spellingRules.eszett && isRareGermanSpelling(g, in: primary)),
                              !list.contains(where: { $0.word == w }) else { continue }
                        let isClearTypo = insertAt == 0 && considered.count >= 5 && !g.contains(" ")
                            && Self.damerauLevenshtein(considered.lowercased(), g.lowercased()) <= 1
                        let flags = isClearTypo
                            ? (SuggestionKind.correction | SuggestionKind.flagAppropriateForAutoCorrection)
                            : SuggestionKind.correction
                        list.insert((w, RawSuggestion(word: g, score: isClearTypo ? Int32.max : 0, kindAndFlags: flags), true), at: insertAt)
                        if isClearTypo { fallbackAutoFix = true }
                        insertAt += 1
                    }
                }
            }
        }

        // Context re-ranking of the correction candidates by the transformer LM: among the top
        // primary candidates that would qualify as auto-correction on their own, take the one
        // with the best LM log-probability + dictionaryWeight * ln(raw dictionary score).
        // Skip when an exact spelling/case fix or 1-edit compound/OS fix already won slot 0.
        let isCaseOnlyHead = isLowercaseInput && (list.first.map {
            $0.isPrimary && $0.raw.word.first?.isUppercase == true
                && $0.raw.word.lowercased() == consideredLower
        } ?? false)
        if !secondaryContextActive, let lm = languageModel, let context, composer.isComposing, !typedValidPrimary, considered.count >= 2,
           !umlautFix, !eszettFix, !deUnambiguousNoun, !contextCapFix, !fallbackAutoFix, !spaceSplitFix, !modelFix, !agreementFix, !isCaseOnlyHead,
           mode != .off, let head = list.first, !head.raw.isKind(SuggestionKind.shortcut),
           !head.raw.isKind(SuggestionKind.whitelist) {
            let pool = list.prefix(5).enumerated().filter { _, c in
                c.isPrimary && c.raw.score > 0 && c.raw.isAppropriateForAutoCorrection
                    && normalizedScore(typed: considered, suggestion: c.raw.word, score: c.raw.score) >= threshold
            }
            if pool.count >= 2 {
                let lp = lm.logProbabilities(context: context, words: pool.map { $0.element.raw.word })
                let combined = zip(pool, lp).map { c, l in
                    (index: c.offset, score: lmStrength * l + Self.dictionaryWeight * log(Float(c.element.raw.score)))
                }
                if let best = combined.max(by: { $0.score < $1.score }), best.index != 0 {
                    list.insert(list.remove(at: best.index), at: 0)
                }
            }
        }

        // Next-word predictions:
        // - In primary context: LM first (skipped on empty BOS to avoid web-GPT2 noise like "Sporting").
        // - In secondary (bilingual English) context: keep only secondary-language dictionary bigrams
        //   and top up with curated everyday English follow-ups so the strip stays helpful.
        if isPrediction {
            if secondaryContextActive {
                list.removeAll { $0.isPrimary }
                if secondaryHasEnglish, list.count < 3 {
                    let lastWord = context?.split(whereSeparator: { !$0.isLetter && $0 != "'" }).last.map { String($0).lowercased() }
                        ?? prevWords.first?.word.lowercased() ?? ""
                    for w in Self.englishNextWordFallback(after: lastWord) where list.count < 3 {
                        guard !blacklist.contains(w.lowercased()),
                              !list.contains(where: { $0.word.lowercased() == w.lowercased() }) else { continue }
                        list.append((w, RawSuggestion(word: w, score: 0, kindAndFlags: SuggestionKind.prediction), false))
                    }
                }
            } else {
                // The model's next words; at the start of a text (empty field, e.g. a new message)
                // the model has nothing to go on, so common openers stand in.
                var words: [String] = []
                if let pre = prefetchedPredWords {
                    words = pre
                } else if let lm = languageModel, let context, hasNonEmptyContext {
                    // Request extra predictions when the blacklist is non-empty so filtering still fills 3 slots.
                    words = lm.predictNext(context: context, count: blacklist.isEmpty ? 3 : 8)
                } else if !hasNonEmptyContext {
                    words = Self.textStartWords[String(primary.locale.prefix(2))] ?? []
                }
                // What the user typed after the same words before (learned word sequences) goes first:
                // the model doesn't know their habits, names or phrases.
                let personal = prefetchedPersonalPreds ?? personalPredictions(prevWords: prevWords, keyboard: keyboard)
                var top: [String] = []
                for w in personal.prefix(Self.personalPredictionSlots) + words
                where !blacklist.contains(w.lowercased()) && !top.contains(where: { $0.lowercased() == w.lowercased() }) {
                    top.append(w)
                }
                top = Array(top.prefix(3))
                list.removeAll { w in top.contains { $0.lowercased() == w.word.lowercased() } }
                list.insert(contentsOf: top.map {
                    ($0, RawSuggestion(word: $0, score: 0, kindAndFlags: SuggestionKind.prediction), true)
                }, at: 0)
            }
        }

        if !blacklist.isEmpty {
            list.removeAll { blacklist.contains($0.word.lowercased()) }
        }

        // Completion while typing (models trained on words cut mid-typing): the whole words the model
        // expects from the letters so far, typos included ("Rrfah" → "Erfahrungen"), right after the
        // best candidate. Suggestions only; the auto-correction on space stays as decided above.
        var lmCompletionWords: [String] = []
        if !isPrediction, !secondaryContextActive, let lm = languageModel, composer.isComposing,
           considered.count >= Self.completionMinLetters, mode != .off, !composer.isResumed, !composer.hasDigits, !composer.isMostlyCaps,
           !(list.first?.raw.isKind(SuggestionKind.shortcut) ?? false) {
            let compCands: [(word: String, probability: Float)]
            if let pre = prefetchedCompletions {
                compCands = pre
            } else {
                if !hasComputedMix {
                    let sigma = Self.keyMixSigmaOverride ?? lm.keyMixSigma
                    computedMix = sigma > 0 ? KeyMix.weights(composer: composer, count: cps.count, keyboard: keyboard, sigma: sigma) : nil
                    hasComputedMix = true
                }
                compCands = lm.completions(context: context ?? "", typed: considered, keyWeights: computedMix, count: 3)
            }
            var at = min(realWordSuggested ? 2 : 1, list.count)
            for c in compCands
            where at <= 2 && c.probability >= Self.completionMinProbability {
                let w = transform(Self.keepTypedCapitals(of: considered, in: c.word))
                guard w.lowercased() != consideredLower, !blacklist.contains(c.word.lowercased()),
                      !list.prefix(at + 1).contains(where: { $0.word.lowercased() == w.lowercased() }),
                      isKnownModelOutput(c.word, primary: primary)
                else { continue }
                lmCompletionWords.append(w)
                list.removeAll { $0.word.lowercased() == w.lowercased() }
                list.insert((w, RawSuggestion(word: c.word, score: 0, kindAndFlags: SuggestionKind.prediction), true),
                            at: min(at, list.count))
                at += 1
            }
        }
        // Session-recency prefix completions: words recently used in this conversation (e.g. names
        // or project terms) surface early when typing their prefix.
        if !isPrediction, composer.isComposing, considered.count >= 2, !recentWords.isEmpty,
           !(list.first?.raw.isKind(SuggestionKind.shortcut) ?? false) {
            for rw in recentWords {
                let rwLower = rw.lowercased()
                guard rwLower.count > consideredLower.count, rwLower.hasPrefix(consideredLower),
                      !blacklist.contains(rwLower) else { continue }
                let w = transform(rw)
                guard !list.prefix(2).contains(where: { $0.word.lowercased() == w.lowercased() }) else { break }
                list.removeAll { $0.word.lowercased() == w.lowercased() }
                list.insert((w, RawSuggestion(word: rw, score: 0, kindAndFlags: SuggestionKind.completion), true),
                            at: min(1, list.count))
                break
            }
        }

        // Auto-correction decision.
        let consideredLongEnough = considered.count > 1
            || (consideredLower == "i" && (primary.locale.hasPrefix("en") || (secondaryContextActive && secondaryHasEnglish)))
        let firstPrimary = list.first
        // A word that only exists in the secondary language blocks auto-correction, except for
        // accent-only fixes in the primary language ("fur" -> "für" while typing German).
        // Only *adding* accents counts ("fur" -> "für"); never strip them ("nö" -> "no").
        let accentOnlyFix = !secondaryContextActive && typedHasNoAccents && (firstPrimary.map {
            $0.isPrimary && $0.raw.word.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                == consideredFolded
        } ?? false)
        // Lower-case noun -> Capitalised noun ("wörterbuch" -> "Wörterbuch", "auto" -> "Auto").
        let caseOnlyFix = capitalizesNouns && hasNonEmptyContext && !secondaryContextActive && isLowercaseInput && (firstPrimary.map {
            $0.isPrimary && $0.raw.word.first?.isUppercase == true
                && $0.raw.word.lowercased() == consideredLower
        } ?? false)
        // Typed accents are deliberate (own key / long-press): never auto-correct them away,
        // unless the accents stay identical and only the letter case changes.
        let wouldOnlyStripAccents = spellingRules.keepTypedAccents && !typedHasNoAccents && (firstPrimary.map {
            $0.raw.word.lowercased() != consideredLower
                && $0.raw.word.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) == consideredFolded
        } ?? false)
        let allowsToBeAutoCorrected = realWordFix || (!wouldOnlyStripAccents && consideredLongEnough && !typedValidPrimary
            && (!typedValidSecondary || ((accentOnlyFix || caseOnlyFix) && spellingRules.accentFixBeatsSecondary) || contextCapFix || contractionFix || contextConfusableFix))
        let isKnownDictionaryWord = primary.isValidWord(considered) || primary.isValidWord(consideredLower)
            || isKnownInSupplementRaw(considered)
        var willAutoCorrect = false
        if autoCorrectEnabled && mode != .off && allowsToBeAutoCorrected && !isPrediction, let first = firstPrimary,
           (first.isPrimary || secondaryContextActive || contractionFix),
           !composer.hasDashes, !composer.hasDigits, !composer.isEntirelyDigits, !composer.startsWithDigit,
           !composer.isMostlyCaps, !composer.isResumed,
           !first.raw.isKind(SuggestionKind.shortcut), !looksLikeURL(typed),
           // Don't "correct" a normally typed word into an acronym ("Sl" -> "SL").
           !(first.word.count > 1 && first.word == first.word.uppercased() && first.word.lowercased() == typed.lowercased()) {
            let explicitSpellingFix = first.raw.isKind(SuggestionKind.whitelist) || accentOnlyFix || caseOnlyFix
                || umlautFix || eszettFix || contractionFix || contextCapFix || contextConfusableFix
            // Never auto-replace a known dictionary word (including rare extended-dictionary entries
            // like "eingipsen" or "unbetreut") with a candidate more than 1 edit away.
            let blockedByKnownWordDistance = isKnownDictionaryWord && !explicitSpellingFix
                && Self.damerauLevenshtein(consideredLower, first.raw.word.lowercased()) > 1
            if !blockedByKnownWordDistance {
                if explicitSpellingFix || fallbackAutoFix || spaceSplitFix || modelFix || agreementFix {
                    willAutoCorrect = true
                } else if first.raw.isAppropriateForAutoCorrection, !modelKeep {
                    let score = normalizedScore(typed: considered, suggestion: first.raw.word, score: first.raw.score)
                    willAutoCorrect = score >= threshold
                }
            }
        }
        // Acronyms ("IC", "SV") only up front when typed in capitals: for lower-case letters they
        // crowd out the words being typed ("ic" → "ich", "ab" → "aber"). After the auto-correction
        // decision, which they still take part in (an acronym on top blocks a correction).
        if composer.isComposing, composer.capitalizedMode != .allCaps, considered.contains(where: { $0.isLowercase }) {
            let isAcronym = { (w: String) in w.count > 1 && w == w.uppercased() && w != w.lowercased() }
            // the first three other words go first (an auto-correction keeps its place)
            var head = Array(list.prefix(willAutoCorrect ? 1 : 0)), moved: [(word: String, raw: RawSuggestion, isPrimary: Bool)] = []
            var i = head.count
            while i < list.count, head.count < 3 {
                if isAcronym(list[i].word) { moved.append(list[i]) } else { head.append(list[i]) }
                i += 1
            }
            if !moved.isEmpty { list = head + moved + list[i...] }
        }

        let typedFoundInDictionaries = typedValidPrimary || typedValidSecondary || isKnownInSupplementRaw(considered)
        let isRecognizedWholeWord = !isTypedBlacklisted && typedFoundInDictionaries
            && (considered.count > 1 || (primary.locale.hasPrefix("en") && (consideredLower == "i" || consideredLower == "a")))

        return SuggestedWords(typedWord: typed, candidates: list.prefix(maxCount).map(\.word),
                              isTypedWordValid: !isTypedBlacklisted && (typedFoundInDictionaries || (!isPrediction && !allowsToBeAutoCorrected)),
                              isTypedWordRecognized: isRecognizedWholeWord,
                              willAutoCorrect: willAutoCorrect, isPrediction: isPrediction,
                              lmCompletionWords: lmCompletionWords)
    }

    /// In-model correction: minimum P(candidate | context, typed) to auto-correct to it, and the
    /// P(typed word) above which plain dictionary auto-correction is vetoed (tuned with
    /// `lmtest --typo-eval`).
    public static var modelFixThreshold: Float = 0.3
    public static var modelKeepThreshold: Float = 0.4
    /// Feed key mixes with this spread even if the model wasn't trained on them (experiments).
    public static var keyMixSigmaOverride: Float?
    /// Real-word errors (typed word exists): auto-correct only when the model is this sure of the
    /// replacement and gives the typed word at most `realWordTypedMax`; suggest it from
    /// `realWordSuggestThreshold`.
    /// Case-only model fix ("abend" → "Abend") from this probability.
    /// Completions while typing need at least this probability.
    public static var completionMinProbability: Float = 0.1
    /// Letters typed before the model's completions show.
    public static var completionMinLetters = 1
    /// How an auto-capitalised word goes into the user history: lower-cased unless only the
    /// capitalised form exists (German nouns, names).
    public func learnedForm(ofAutoCapitalized word: String) -> String {
        let lower = word.lowercased()
        let onlyCapitalizedExists = isValidInMainDictionaries(word) && !isValidInMainDictionaries(lower)
        return onlyCapitalizedExists ? word : lower
    }

    /// Previous words as the user history stores them: sentence-initial ones de-capitalised like
    /// learned words, otherwise "Hallo" -> "Leo" would never connect to the learned "hallo".
    public func historyContext(_ prevWords: [PrevWord]) -> [PrevWord] {
        var context = prevWords
        for i in context.indices where i + 1 < context.count && context[i + 1].isBeginningOfSentence
            && !context[i].isBeginningOfSentence {
            context[i].word = learnedForm(ofAutoCapitalized: context[i].word)
        }
        return context
    }

    /// Prediction slots for learned word sequences (ahead of the model's next words).
    public static var personalPredictionSlots = 1
    /// Next-word suggestions in an empty field, until learned openers take over.
    static let textStartWords: [String: [String]] = [
        "de": ["Ich", "Hallo", "Ja"],
        "en": ["I", "Hi", "Thanks"],
    ]

    /// Words the user typed after `prevWords` before (user history), capitalised at a sentence start.
    func personalPredictions(prevWords: [PrevWord], keyboard: KeyboardGeometry?) -> [String] {
        guard let userHistory else { return [] }
        let atStart = prevWords.first?.isBeginningOfSentence == true
        var out: [String] = []
        for s in userHistory.suggestions(codePoints: [], xs: nil, ys: nil, prevWords: historyContext(prevWords),
                                         keyboard: keyboard, blockOffensive: blockOffensive) {
            let w = atStart ? s.word.prefix(1).uppercased() + s.word.dropFirst() : s.word
            if !out.contains(w) { out.append(w) }
        }
        return out
    }
    public static var modelCaseFixThreshold: Float = 0.8
    /// Auto-correct to the dictionary's best guess when the model gives it at least this.
    public static var agreementMinProbability: Float = 0.05
    static let politePronouns: Set<String> = ["sie", "ihnen", "ihr", "ihre", "ihren", "ihrem", "ihrer", "ihres",
                                              "du", "dich", "dir", "dein", "deine", "deinen", "deinem", "deiner",
                                              "deines", "euch", "euer", "eure", "euren", "eurem", "eurer", "eures"]

    /// "dasSprechen" → model "das sprechen": keep the capital the user typed at the start of a part.
    static func keepTypedCapitals(of typed: String, in word: String) -> String {
        guard word.contains(" "), typed.contains(where: \.isUppercase) else { return word }
        let parts = word.split(separator: " ").map(String.init)
        guard parts.joined().lowercased() == typed.lowercased() else { return word }
        var out: [String] = []
        var i = typed.startIndex
        for p in parts {
            let first = typed[i]
            out.append(first.isUppercase ? p.prefix(1).uppercased() + p.dropFirst() : p)
            i = typed.index(i, offsetBy: p.count)
        }
        return out.joined(separator: " ")
    }

    public static var realWordFixThreshold: Float = 0.8
    public static var realWordFixThresholdAtTextStart: Float = 0.9
    public static var realWordTypedMax: Float = 0.1
    public static var realWordSuggestThreshold: Float = 0.3

    /// One substitution, insertion, deletion or swap of neighbours apart.
    static func isSingleEdit(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        if x == y { return false }
        if x.count == y.count {
            let diff = x.indices.filter { x[$0] != y[$0] }
            if diff.count == 1 { return true }
            return diff.count == 2 && diff[1] == diff[0] + 1 && x[diff[0]] == y[diff[1]] && x[diff[1]] == y[diff[0]]
        }
        let (s, l) = x.count < y.count ? (x, y) : (y, x)
        guard l.count == s.count + 1 else { return false }
        var i = 0
        while i < s.count && s[i] == l[i] { i += 1 }
        return s[i...] == l[(i + 1)...]
    }

    /// A model correction: one known word, or several German words of 2+ letters ("die Erfahrung en" no).
    private func isKnownModelOutput(_ w: String, primary: LatinDictionary) -> Bool {
        let parts = w.split(separator: " ").map(String.init)
        if parts.count == 1 { return isKnownForModelFix(w, primary: primary) }
        return parts.count <= 3 && parts.allSatisfy { p in
            p.count >= 2 && (primary.isValidWord(p) || primary.isValidWord(p.lowercased()) || personalLower.contains(p.lowercased()))
        }
    }

    /// A model correction must consist of words we know (no invented words).
    private func isKnownForModelFix(_ w: String, primary: LatinDictionary) -> Bool {
        guard !w.isEmpty, w.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "-" }) else { return false }
        return primary.isValidWord(w) || primary.isValidWord(w.lowercased()) || isValidInAnyDictionary(w)
            || personalLower.contains(w.lowercased())
    }

    /// LM log-probability margins for auto-correcting to a space split.
    static let splitOverTypedMargin: Float = 2.0
    static let splitOverSingleMargin: Float = 1.0
    static let splitExtraPartPenalty: Float = 3.0
    /// Letters right above the space bar: a space aimed too high lands on them ("wasnkönnen").
    static let spaceRowLetters: Set<Character> = ["y", "x", "c", "v", "b", "n", "m", "z"]

    /// Frequent enough to be a part of a split (short parts must be very common: "da", "du", "zu").
    private func splitPart(_ part: String, primary: LatinDictionary) -> String? {
        guard part.count >= 2 else { return nil }
        let minProb = part.count == 2 ? 120 : part.count == 3 ? 90 : 40
        let forms = primary.locale.hasPrefix("de") ? [part, part.prefix(1).uppercased() + part.dropFirst()] : [part]
        for f in forms where !blacklist.contains(f.lowercased()) && primary.probability(of: f) >= minProb {
            return f
        }
        return nil
    }

    /// Space splits of a typed word (2 or 3 valid parts), plus splits where one letter of the
    /// space-bar row stands in for the space; most probable (by dictionary) first.
    func spaceSplits(of word: String, primary: LatinDictionary) -> [String] {
        let lower = word.lowercased()
        let chars = Array(lower)
        let n = chars.count
        guard n >= 4, n <= 24, chars.allSatisfy({ $0.isLetter }) else { return [] }
        var out: [(String, Int)] = []
        func prob(_ w: String) -> Int { primary.probability(of: w) }
        func two(_ a: ArraySlice<Character>, _ b: ArraySlice<Character>) -> [(String, Int)] {
            guard let l = splitPart(String(a), primary: primary), let r = splitPart(String(b), primary: primary) else { return [] }
            return [(l + " " + r, min(prob(l), prob(r)))]
        }
        for i in 2...(n - 2) {
            out += two(chars[..<i], chars[i...])
            // Three parts: "binjetztda" -> "bin jetzt da".
            // A leading noun starts a compound instead ("handyladekabel" stays one word).
            if let l = splitPart(String(chars[..<i]), primary: primary), n - i >= 4, l.first?.isLowercase == true {
                for j in (i + 2)...(n - 2) {
                    for (rest, p) in two(chars[i..<j], chars[j...]) {
                        out.append((l + " " + rest, min(prob(l), p) - 10))
                    }
                }
            }
            if i <= n - 3, Self.spaceRowLetters.contains(chars[i]) {
                out += two(chars[..<i], chars[(i + 1)...]).map { ($0.0, $0.1 - 15) }
            }
        }
        var seen = Set<String>()
        let typedHead = word.first.map(String.init) ?? ""
        return out.sorted { $0.1 > $1.1 }.compactMap { w, _ in
            // Keep the typed first letter's case ("Ichbin" -> "Ich bin").
            let fixed = typedHead.uppercased() == typedHead && typedHead.lowercased() != typedHead
                ? w.prefix(1).uppercased() + w.dropFirst() : w
            return seen.insert(fixed).inserted ? fixed : nil
        }
    }

    /// Replaces ae/oe/ue (and with `eszett` ss -> ß) by umlauts, trying every combination (fewest
    /// replacements first); returns the first spelling that is a known word (as typed, lower-case
    /// or capitalised).
    static func umlautSpelling(of word: String, eszett: Bool = true, isValid: (String) -> Bool) -> String? {
        let chars = Array(word)
        var map: [String: String] = ["ae": "ä", "oe": "ö", "ue": "ü",
                                     "Ae": "Ä", "Oe": "Ö", "Ue": "Ü", "AE": "Ä", "OE": "Ö", "UE": "Ü"]
        if eszett { map["ss"] = "ß" }
        var spots: [Int] = []
        var i = 0
        while i + 1 < chars.count {
            if map[String(chars[i...i + 1])] != nil {
                // "eue" (neue, Feuer) / "aue" (Mauer): the e belongs to the diphthong, not an umlaut.
                let pair = String(chars[i...i + 1]).lowercased()
                let prev = i > 0 ? chars[i - 1].lowercased() : ""
                if !(pair == "ue" && (prev == "e" || prev == "a" || prev == "q")) { spots.append(i); i += 2; continue }
            }
            i += 1
        }
        guard !spots.isEmpty, spots.count <= 5 else { return nil }
        let masks = (1..<(1 << spots.count)).sorted { $0.nonzeroBitCount < $1.nonzeroBitCount }
        for mask in masks {
            var out = ""
            var j = 0
            while j < chars.count {
                if let k = spots.firstIndex(of: j), mask & (1 << k) != 0 {
                    out += map[String(chars[j...j + 1])]!
                    j += 2
                } else {
                    out.append(chars[j]); j += 1
                }
            }
            for candidate in [out, out.lowercased(), out.prefix(1).uppercased() + out.dropFirst()] where isValid(candidate) {
                return candidate
            }
        }
        return nil
    }

    /// A Swiss/misspelt German form with a better ß spelling, unless the user learned or saved it.
    private func isRareGermanSpelling(_ word: String, in dict: LatinDictionary) -> Bool {
        // Fast pre-guard: eszettSpelling only ever triggers on "ss" (case-insensitive) or the 6
        // exact lowercase misspeltEszett entries — skips ~95% of candidates with zero dict lookups.
        guard word.count >= 3,
              word.contains("ss") || word.contains("SS") || word.contains("Ss") || Self.misspeltEszett[word] != nil else {
            return false
        }
        guard !personalLower.contains(word.lowercased()),
              userHistory?.isValidWord(word) != true, !isValidInExtras(word),
              !secondary.contains(where: { $0.isValidWord(word) || $0.isValidWord(word.lowercased()) }) else { return false }
        return Self.eszettSpelling(of: word, probability: { max(dict.probability(of: $0), self.supplement?.probability(of: $0) ?? -1) }) != nil
    }

    /// Recognizes German compound nouns (e.g. "Passwortmanager", "Kaffeebecherhalter") by
    /// splitting into valid parts where the final head is a German noun (capitalised-only in the
    /// dictionary), avoiding false positives from missing spaces ("dasist", "ichbin").
    private func isGermanCompoundWord(_ word: String, primary: LatinDictionary) -> Bool {
        Self.isGermanCompound(
            word,
            isPart: { primary.isValidWord($0) || self.supplement?.isValidWord($0) == true },
            isNoun: { cap in
                let capP = max(primary.probability(of: cap), self.supplement?.probability(of: cap) ?? -1)
                guard capP >= 0 else { return false }
                let lowP = max(primary.probability(of: cap.lowercased()), self.supplement?.probability(of: cap.lowercased()) ?? -1)
                return lowP < 0 || capP >= lowP + 20
            }
        )
    }

    static func isGermanCompound(_ word: String, isPart: (String) -> Bool, isNoun: (String) -> Bool, depth: Int = 0) -> Bool {
        let chars = Array(word)
        guard chars.count >= 7, depth < 2, chars.allSatisfy(\.isLetter) else { return false }
        let fugen = ["", "s", "es", "n", "en", "e"]
        for split in 3...(chars.count - 4) {
            let left = String(chars[..<split])
            let leftCap = left.prefix(1).uppercased() + left.dropFirst()
            let leftLower = left.lowercased()
            let leftValid = isPart(left) || isPart(leftCap) || isPart(leftLower)
                || (depth == 0 && left.count >= 7 && isGermanCompound(left, isPart: isPart, isNoun: isNoun, depth: 1))
            guard leftValid else { continue }
            let rest = String(chars[split...])
            for f in fugen {
                guard rest.hasPrefix(f) else { continue }
                let right = String(rest.dropFirst(f.count))
                guard right.count >= 4 else { continue }
                let rightCap = right.prefix(1).uppercased() + right.dropFirst().lowercased()
                if isNoun(rightCap) { return true }
            }
        }
        return false
    }

    /// Optimal string alignment (Damerau-Levenshtein) distance for short single-typo checks.
    static func damerauLevenshtein(_ a: String, _ b: String) -> Int {
        let s = Array(a), t = Array(b)
        let m = s.count, n = t.count
        if m == 0 { return n }
        if n == 0 { return m }
        if abs(m - n) > 2 { return abs(m - n) }
        var d = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 0...m { d[i][0] = i }
        for j in 0...n { d[0][j] = j }
        for i in 1...m {
            for j in 1...n {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                var best = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
                if i > 1, j > 1, s[i - 1] == t[j - 2], s[i - 2] == t[j - 1] {
                    best = min(best, d[i - 2][j - 2] + 1)
                }
                d[i][j] = best
            }
        }
        return d[m][n]
    }

    /// The ß spelling of a word that the AOSP German dictionary lists in Swiss or misspelt form.
    /// ss -> ß when the ß form is clearly more frequent ("heisse" 52 vs "heiße" 105; not
    /// "Masse"/"Maße", "Busse"/"Buße", names like "Strauss"), or always for typical Swiss stems
    /// ("Hauptstrasse", "verkehrsmässig"). Single s -> ß only for a few known bad entries:
    /// a generic rule would hit real words ("weises", "Meisen", "heiser").
    static func eszettSpelling(of word: String, probability: (String) -> Int) -> String? {
        let lower = word.lowercased()
        guard lower.count >= 3, lower.contains("s") else { return nil }
        let typedP = max(probability(word), word.first?.isUppercase == true ? probability(lower) : -1)
        guard typedP >= 0 else { return nil }
        func best(_ variants: [String]) -> (String, Int)? {
            variants.compactMap { v -> (String, Int)? in
                let cands = word.first?.isUppercase == true ? [v, v.lowercased()] : [v, v.prefix(1).uppercased() + v.dropFirst()]
                return cands.map { ($0, probability($0)) }.max { $0.1 < $1.1 }
            }.max { $0.1 < $1.1 }
        }
        // Only typed in lower case: "Verlies" (dungeon), "das Gros", "Heise" are words.
        if word == lower, let fixed = misspeltEszett[lower] {
            return probability(fixed) >= 0 ? fixed : nil
        }
        guard lower.contains("ss") else { return nil }
        var variants = [word.replacingOccurrences(of: "ss", with: "ß")]
        if let r = word.range(of: "ss", options: .backwards) { variants.append(word.replacingCharacters(in: r, with: "ß")) }
        guard let b = best(variants), b.1 >= 0 else { return nil }
        let swissStem = swissStems.contains { lower.contains($0) } && !swissStemExceptions.contains(lower)
        return b.1 >= typedP + 25 || swissStem ? b.0 : nil
    }

    /// Stems that are only spelt with ss in Switzerland (the ß form must exist as well).
    static let swissStems = ["strass", "mässig", "gross", "gröss", "weiss", "heiss", "draussen", "aussen"]
    static let swissStemExceptions: Set<String> = ["grossmann", "schultheiss", "theiss"]
    /// Misspellings in the AOSP German dictionary that are not words at all.
    static let misspeltEszett = ["heise": "heiße", "weis": "weiß", "gros": "groß", "fust": "fußt",
                                 "verlies": "verließ", "verliesen": "verließen"]

    private func looksLikeURL(_ s: String) -> Bool {
        s.contains("://") || s.hasPrefix("www.") || s.contains("@") || (s.contains(".") && s.split(separator: ".").count > 1 && !s.hasSuffix("."))
    }

    /// Everyday German & English apostrophe contractions. Words that collide with real German words
    /// ("im", "id", "well") are strictly gated behind `englishActive` so German typing is never disturbed.
    private static let germanContractions: [String: String] = [
        "gehts": "geht's", "gibts": "gibt's", "klappts": "klappt's", "stimmts": "stimmt's",
        "passts": "passt's", "reichts": "reicht's", "tuts": "tut's", "mags": "mag's",
        "wenns": "wenn's", "weils": "weil's", "obs": "ob's", "wies": "wie's", "wos": "wo's",
        "wirds": "wird's", "hats": "hat's", "wars": "war's", "ists": "ist's",
        "machts": "macht's", "kommts": "kommt's", "läufts": "läuft's", "habens": "haben's",
        "sinds": "sind's", "bleibts": "bleibt's", "liegts": "liegt's", "siehts": "sieht's",
        "hörts": "hört's", "brauchts": "braucht's", "lohnts": "lohnt's", "hilfts": "hilft's",
        "dauerts": "dauert's", "schmeckts": "schmeckt's", "funktionierts": "funktioniert's",
        "bringts": "bringt's", "fällts": "fällt's", "hälts": "hält's", "stehts": "steht's",
    ]
    /// Common lowercase German non-verb words ending in "t" so dynamic `<verb>t + s -> <verb>t's`
    /// never triggers on typos like "guts" or "alts".
    private static let germanNonVerbTStems: Set<String> = [
        "gut", "alt", "rot", "kalt", "spät", "weit", "nett", "echt", "leicht", "schlecht",
        "fest", "laut", "hart", "tot", "oft", "fast", "jetzt", "dort", "nicht", "mit",
        "seit", "statt", "bunt", "satt", "glatt", "platt", "fett", "breit", "dicht", "zart",
        "recht", "kurz", "wert", "sanft", "direkt", "perfekt", "komplett", "privat", "kaputt",
    ]
    private static let unambiguousEnglishContractions: [String: String] = [
        "dont": "don't", "cant": "can't", "wont": "won't", "didnt": "didn't",
        "doesnt": "doesn't", "isnt": "isn't", "arent": "aren't", "wasnt": "wasn't",
        "werent": "weren't", "havent": "haven't", "hasnt": "hasn't", "wouldnt": "wouldn't",
        "couldnt": "couldn't", "shouldnt": "shouldn't", "youre": "you're", "theyre": "they're",
        "thats": "that's", "whats": "what's", "whos": "who's", "lets": "let's",
        "ive": "I've", "youve": "you've", "weve": "we've", "theyve": "they've",
        "youll": "you'll", "theyll": "they'll", "shes": "she's", "theres": "there's",
    ]
    private static let contextEnglishContractions: [String: String] = [
        "im": "I'm", "id": "I'd", "hes": "he's", "its": "it's",
    ]

    /// "i" -> "I", "i'm" / "i’ll" -> "I'm" / "I’ll" (apostrophe kept as typed); nil for anything else.
    static func englishPronounFix(for word: String) -> String? {
        guard word.first == "i" else { return nil }
        let rest = word.dropFirst()
        if rest.isEmpty { return "I" }
        guard let a = rest.first, a == "'" || a == "’",
              ["m", "ll", "ve", "d"].contains(rest.dropFirst().lowercased()) else { return nil }
        return "I" + rest
    }

    static func contractionFix(
        for word: String,
        primaryLocale: String,
        englishActive: Bool,
        hasEnglishSecondary: Bool,
        isValidPrimary: (String) -> Bool = { _ in false },
        isKnownWord: (String) -> Bool = { _ in false }
    ) -> String? {
        let lower = word.lowercased()
        if primaryLocale.hasPrefix("de"), !englishActive {
            if let de = germanContractions[lower] { return de }
            // Dynamic German 3rd-person verb + 's contraction ("klappts" -> "klappt's",
            // "funktionierts" -> "funktioniert's") for unknown words ending in "ts" whose
            // lowercase stem is a valid German verb in `primary`.
            if lower.count >= 4, lower.hasSuffix("ts"), !isKnownWord(word), !isKnownWord(lower) {
                let stem = String(lower.dropLast())
                if !germanNonVerbTStems.contains(stem), isValidPrimary(stem) {
                    return stem + "'s"
                }
            }
        }
        if (englishActive || hasEnglishSecondary), let en = unambiguousEnglishContractions[lower] {
            return en
        }
        if englishActive, let enCtx = contextEnglishContractions[lower] {
            return enCtx
        }
        return nil
    }

    /// High-frequency German confusable pairs resolved by GerPT2 sentence context.
    private static let germanConfusables: [String: String] = [
        "das": "dass", "dass": "das",
        "seit": "seid", "seid": "seit",
        "den": "denn", "denn": "den",
        "wider": "wieder", "wieder": "wider",
    ]

    static func germanConfusablePartner(for word: String) -> String? {
        let lower = word.lowercased()
        guard let partner = germanConfusables[lower] else { return nil }
        return word.first?.isUppercase == true
            ? (partner.prefix(1).uppercased() + partner.dropFirst())
            : partner
    }

    /// Lightweight fallback next-word predictions when writing English on a non-English primary
    /// keyboard (supplements AOSP `main_en.dict` bigrams when a word has fewer than 3 bigrams).
    private static let englishNextFallbacks: [String: [String]] = [
        "i": ["am", "think", "will"], "i'm": ["not", "going", "just"],
        "you": ["can", "want", "are"], "we": ["can", "should", "are"],
        "see": ["you", "if", "what"], "thank": ["you", "god", "goodness"],
        "thanks": ["for", "a", "so"], "tomorrow": ["morning", "at", "night"],
        "today": ["is", "at", "and"], "tonight": ["at", "if", "or"],
        "going": ["to", "back", "out"], "want": ["to", "some", "me"],
        "need": ["to", "a", "some"], "have": ["to", "a", "you"],
        "can": ["you", "we", "i"], "will": ["be", "do", "have"],
        "let": ["me", "us", "you"], "let's": ["go", "do", "see"],
        "how": ["are", "is", "about"], "what": ["is", "do", "about"],
        "are": ["you", "we", "they"], "is": ["it", "the", "that"],
        "it": ["is", "was", "will"], "that": ["is", "was", "would"],
        "on": ["the", "my", "it"], "in": ["the", "a", "front"],
        "at": ["the", "home", "work"], "for": ["the", "me", "you"],
    ]

    static func englishNextWordFallback(after word: String) -> [String] {
        englishNextFallbacks[word] ?? ["the", "and", "to"]
    }
}
