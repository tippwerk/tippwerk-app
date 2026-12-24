import Foundation
import LatinCore

/// Suggestion kinds/flags, mirroring SuggestedWords.SuggestedWordInfo on the Java side.
public enum SuggestionKind {
    public static let typed: Int32 = 0
    public static let correction: Int32 = 1
    public static let completion: Int32 = 2
    public static let whitelist: Int32 = 3
    public static let blacklist: Int32 = 4
    public static let shortcut: Int32 = 7
    public static let prediction: Int32 = 8

    public static let kindMask: Int32 = 0xFF
    public static let flagPossiblyOffensive: Int32 = Int32(bitPattern: 0x8000_0000)
    public static let flagExactMatch: Int32 = 0x4000_0000
    public static let flagExactMatchWithIntentionalOmission: Int32 = 0x2000_0000
    public static let flagAppropriateForAutoCorrection: Int32 = 0x1000_0000
}

public struct RawSuggestion: Equatable {
    public let word: String
    public let score: Int32
    public let kindAndFlags: Int32

    public var kind: Int32 { kindAndFlags & SuggestionKind.kindMask }
    public func isKind(_ k: Int32) -> Bool { kind == k }
    public var isAppropriateForAutoCorrection: Bool {
        kindAndFlags & SuggestionKind.flagAppropriateForAutoCorrection != 0
    }
}

/// Keyboard key geometry (in integer keyboard pixel space) for the spatial model.
public struct GeometryKey {
    public var code: Int32
    public var x: Int32, y: Int32, width: Int32, height: Int32
    public init(code: Int32, x: Int32, y: Int32, width: Int32, height: Int32) {
        self.code = code; self.x = x; self.y = y; self.width = width; self.height = height
    }
}

/// Native ProximityInfo wrapper.
public final class KeyboardGeometry {
    let handle: OpaquePointer
    public let width: Int32
    public let height: Int32
    public let keys: [GeometryKey]
    /// Cached KeyMix letter centres & median key dimensions (computed once per layout, zero per-keystroke work).
    internal lazy var keyMixGeometry: KeyMix.LayoutCache = KeyMix.buildLayoutCache(for: self)

    public init?(width: Int32, height: Int32, mostCommonKeyWidth: Int32, mostCommonKeyHeight: Int32,
                 keys: [GeometryKey]) {
        let lcKeys = keys.map { LCKey(code: $0.code, x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
        guard let h = lcKeys.withUnsafeBufferPointer({
            lc_keyboard_create(width, height, mostCommonKeyWidth, mostCommonKeyHeight,
                               $0.baseAddress, Int32($0.count))
        }) else { return nil }
        handle = h
        self.width = width
        self.height = height
        self.keys = keys
    }

    deinit { lc_keyboard_destroy(handle) }

    /// Native ProximityInfo, for the transformer LM bridge.
    public var proximityInfo: UnsafeMutableRawPointer? { lc_keyboard_proximity_info(handle) }
}

/// A previous word for the n-gram context.
public struct PrevWord: Equatable {
    public var word: String
    public var isBeginningOfSentence: Bool
    public init(_ word: String, isBeginningOfSentence: Bool = false) {
        self.word = word; self.isBeginningOfSentence = isBeginningOfSentence
    }
    public static let beginningOfSentence = PrevWord("", isBeginningOfSentence: true)
}

/// Binary dictionary (AOSP format) backed by the native engine: read-only main dictionaries,
/// or an updatable user-history dictionary (see `openUserHistory`).
/// Not thread safe: the native traverse session is shared. Use from one queue.
public final class LatinDictionary {
    private(set) var handle: OpaquePointer
    public let locale: String
    /// File path for read-only static `.dict` files (enables lock-free background trie prewarming
    /// via a separate mmap handle that shares clean pages with zero extra RAM). Nil for userHistory.
    public let filePath: String?
    /// Directory of an updatable (v4) dictionary; nil for read-only ones.
    public let updatablePath: String?
    /// Bumped whenever the native dictionary is replaced (pointers into it become invalid).
    public private(set) var generation = 0
    public private(set) var hasUnsavedChanges = false

    public init?(path: String, locale: String) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int64,
              let h = lc_dictionary_open(path, 0, size) else { return nil }
        handle = h
        self.locale = locale
        self.filePath = path
        updatablePath = nil
    }

    private init(handle: OpaquePointer, locale: String, updatablePath: String) {
        self.handle = handle
        self.locale = locale
        self.filePath = nil
        self.updatablePath = updatablePath
    }

    /// Opens (creating it if needed) the user-history dictionary in `directory`: learns typed
    /// words and word sequences, with AOSP's forgetting curve. A corrupt one is recreated.
    public static func openUserHistory(directory: URL, locale: String) -> LatinDictionary? {
        let path = directory.path
        let fm = FileManager.default
        if fm.fileExists(atPath: path), let h = lc_dictionary_open_updatable(path) {
            return LatinDictionary(handle: h, locale: locale, updatablePath: path)
        }
        try? fm.removeItem(at: directory)
        try? fm.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard lc_dictionary_create_user_history(path, locale),
              let h = lc_dictionary_open_updatable(path) else { return nil }
        return LatinDictionary(handle: h, locale: locale, updatablePath: path)
    }

    /// Whether `directory` holds a user-history dictionary the native engine can open (checks a
    /// copy before it replaces the one in use; `openUserHistory` would recreate a broken one).
    public static func canOpenUserHistory(directory: URL) -> Bool {
        guard let h = lc_dictionary_open_updatable(directory.path) else { return false }
        lc_dictionary_close(h)
        return true
    }

    /// Records that `word` was typed after `prevWords` (most recent first).
    /// isValid=false for words unknown to the main dictionaries: they only become valid
    /// (suggested, no longer auto-corrected) after being typed a few times.
    @discardableResult
    public func learn(_ word: String, after prevWords: [PrevWord], isValid: Bool, at date: Date = Date()) -> Bool {
        guard updatablePath != nil, !word.isEmpty else { return false }
        let cps = word.codePoints
        let ok = withNgramContext(prevWords) { ngram in
            cps.withUnsafeBufferPointer {
                lc_dictionary_update_entries(handle, ngram, $0.baseAddress, Int32($0.count), isValid,
                                             Int32(date.timeIntervalSince1970))
            }
        }
        if ok { hasUnsavedChanges = true }
        return ok
    }

    @discardableResult
    public func forget(_ word: String) -> Bool {
        guard updatablePath != nil else { return false }
        let cps = word.codePoints
        let ok = cps.withUnsafeBufferPointer { lc_dictionary_remove_unigram(handle, $0.baseAddress, Int32($0.count)) }
        if ok { hasUnsavedChanges = true }
        return ok
    }

    /// Writes learned entries to disk.
    @discardableResult
    public func save() -> Bool {
        guard let updatablePath, hasUnsavedChanges else { return true }
        let ok = lc_dictionary_flush(handle, updatablePath)
        // Like BinaryDictionary.flush()/flushWithGC() on Android: the native object must not be
        // used after writing, reopen it from the files just written.
        if let reopened = lc_dictionary_open_updatable(updatablePath) {
            lc_dictionary_close(handle)
            handle = reopened
            generation += 1
        }
        if ok { hasUnsavedChanges = false }
        return ok
    }

    deinit { lc_dictionary_close(handle) }

    public func probability(of word: String) -> Int {
        let scalars = word.unicodeScalars
        let count = scalars.count
        guard count > 0 else { return -1 }
        return withUnsafeTemporaryAllocation(of: Int32.self, capacity: count) { buf in
            var i = 0
            for s in scalars {
                buf[i] = Int32(bitPattern: s.value)
                i += 1
            }
            return Int(lc_dictionary_get_probability(handle, buf.baseAddress, Int32(count)))
        }
    }

    public func isValidWord(_ word: String) -> Bool { probability(of: word) >= 0 }

    /// Streams every `(codePoints, probability)` pair in the dictionary in a single native pass
    /// without allocating an intermediate `[String]` array or doing a second Swift->C lookup.
    func forEachWordWithProbability(_ body: (UnsafeBufferPointer<Int32>, Int) -> Void) {
        var buf = [Int32](repeating: 0, count: 48)
        var token: Int32 = 0
        buf.withUnsafeMutableBufferPointer { ptr in
            repeat {
                var count: Int32 = 0
                var prob: Int32 = -1
                token = lc_dictionary_next_word_with_prob(handle, token, ptr.baseAddress, &count, &prob)
                if count > 0, prob >= 1 {
                    body(UnsafeBufferPointer(start: ptr.baseAddress, count: Int(count)), Int(prob))
                }
            } while token != 0
        }
    }

    /// Pre-warms the fallback geometric gesture index for this dictionary and layout.
    func prewarmGestureIndex(keyboard: KeyboardGeometry) {
        gestureDecoder.prewarm(dict: self, keyboard: keyboard)
    }

    /// Every word in the dictionary (slow; for tooling and tests).
    public func allWords() -> [String] {
        var out: [String] = []
        var buf = [Int32](repeating: 0, count: 48)
        var token: Int32 = 0
        repeat {
            var count: Int32 = 0
            token = Int32(buf.withUnsafeMutableBufferPointer { lc_dictionary_next_word(handle, token, $0.baseAddress, &count) })
            if count > 0 {
                buf.withUnsafeBufferPointer { p in
                    out.append(String(codePoints: p.prefix(Int(count))))
                }
            }
        } while token != 0
        return out
    }

    public func suggestions(codePoints: [Int32], xs: [Int32]?, ys: [Int32]?,
                            prevWords: [PrevWord], keyboard: KeyboardGeometry?,
                            blockOffensive: Bool = true, weightForLocale: Float = 1.0) -> [RawSuggestion] {
        var out = [LCSuggestion](repeating: LCSuggestion(), count: Int(LC_MAX_RESULTS))
        let count: Int32 = withNgramContext(prevWords) { ngram in
            codePoints.withUnsafeBufferPointer { cp in
                optionalBuffer(xs) { xp in
                    optionalBuffer(ys) { yp in
                        out.withUnsafeMutableBufferPointer { o in
                            lc_get_suggestions(handle, keyboard?.handle, cp.baseAddress, xp, yp,
                                               Int32(cp.count), ngram, blockOffensive, weightForLocale,
                                               o.baseAddress, Int32(o.count))
                        }
                    }
                }
            }
        }

        return Self.convert(out, count: count)
    }

    /// Per-dictionary SHARK2 geometric swipe decoder (used on the engine queue).
    private lazy var gestureDecoder = GestureDecoder()

    /// Swipe typing: the finger path (keyboard pixels, ms since the gesture started).
    public func gestureSuggestions(xs: [Int32], ys: [Int32], times: [Int32], prevWords: [PrevWord],
                                   keyboard: KeyboardGeometry, blockOffensive: Bool = true,
                                   weightForLocale: Float = 1.0) -> [RawSuggestion] {
        gestureDecoder.suggest(xs: xs, ys: ys, dict: self, keyboard: keyboard,
                               weightForLocale: weightForLocale)
    }

    private static func convert(_ out: [LCSuggestion], count: Int32) -> [RawSuggestion] {
        var result: [RawSuggestion] = []
        result.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            var s = out[i]
            let word = withUnsafeBytes(of: &s.codePoints) { raw -> String in
                let p = raw.bindMemory(to: Int32.self)
                return String(codePoints: p.prefix(Int(s.length)))
            }
            result.append(RawSuggestion(word: word, score: s.score, kindAndFlags: s.kindAndFlags))
        }
        return result
    }
}

public func normalizedScore(typed: String, suggestion: String, score: Int32) -> Float {
    let a = typed.codePoints, b = suggestion.codePoints
    return a.withUnsafeBufferPointer { ap in
        b.withUnsafeBufferPointer { bp in
            lc_calc_normalized_score(ap.baseAddress, Int32(ap.count), bp.baseAddress, Int32(bp.count), score)
        }
    }
}

// MARK: - helpers

private func optionalBuffer<R>(_ array: [Int32]?, _ body: (UnsafePointer<Int32>?) -> R) -> R {
    guard let array else { return body(nil) }
    return array.withUnsafeBufferPointer { body($0.baseAddress) }
}

/// Builds the C n-gram context for `prevWords` (most recent first) using a single stack buffer
/// (zero heap allocations per keystroke), valid while `body` runs.
private func withNgramContext<R>(_ prevWords: [PrevWord], _ body: (UnsafePointer<LCNgramContext>) -> R) -> R {
    let maxPrev = min(prevWords.count, Int(LC_MAX_PREV_WORDS))
    var totalScalars = 0
    for i in 0..<maxPrev { totalScalars += prevWords[i].word.unicodeScalars.count }
    var ngram = LCNgramContext()
    ngram.prevWordCount = Int32(maxPrev)
    return withUnsafeTemporaryAllocation(of: Int32.self, capacity: max(totalScalars, 1)) { flat in
        var offset = 0
        for i in 0..<maxPrev {
            let start = offset
            for s in prevWords[i].word.unicodeScalars {
                flat[offset] = Int32(bitPattern: s.value)
                offset += 1
            }
            let len = offset - start
            withUnsafeMutableBytes(of: &ngram.prevWords) { raw in
                let p = raw.bindMemory(to: UnsafePointer<Int32>?.self)
                p[i] = flat.baseAddress.map { UnsafePointer($0 + start) }
            }
            withUnsafeMutableBytes(of: &ngram.prevWordLengths) { raw in
                let p = raw.bindMemory(to: Int32.self)
                p[i] = Int32(len)
            }
            withUnsafeMutableBytes(of: &ngram.prevIsBeginningOfSentence) { raw in
                let p = raw.bindMemory(to: Bool.self)
                p[i] = prevWords[i].isBeginningOfSentence
            }
        }
        return withUnsafePointer(to: &ngram) { body($0) }
    }
}

extension String {
    public var codePoints: [Int32] { unicodeScalars.map { Int32($0.value) } }
    public init<S: Sequence>(codePoints: S) where S.Element == Int32 {
        var s = String.UnicodeScalarView()
        for cp in codePoints { if let u = Unicode.Scalar(UInt32(bitPattern: cp)) { s.append(u) } }
        self = String(s)
    }
}
