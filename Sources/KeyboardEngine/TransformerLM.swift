import Foundation
import LatinLM

/// A language model that knows the text before the cursor (local transformer LM).
public protocol ContextLanguageModel: AnyObject {
    /// log P(word | context) for each word (whole word incl. the following space).
    func logProbabilities(context: String, words: [String]) -> [Float]
    /// Most likely next words after `context`.
    func predictNext(context: String, count: Int) -> [String]
    /// In-model autocorrect: what the user most likely meant by `typed` after
    /// `context`, with P(candidate | context, typed letters). Empty if the model can't do it.
    func corrections(context: String, typed: String, count: Int) -> [(word: String, probability: Float)]
    /// Touch spread (key units) the model's correction was trained with for key mixes; 0 = letters only.
    var keyMixSigma: Float { get }
    /// Like `corrections`, but each typed letter is a mix of nearby keys: `keyWeights[i]` holds the
    /// weights of `KeyMix.alphabet` for typed position i.
    func corrections(context: String, keyWeights: [[Float]], count: Int) -> [(word: String, probability: Float)]
    /// While typing: the whole words the user most likely means by the letters so far (completion
    /// and correction in one; `keyWeights` as for `corrections`, or nil for plain letters).
    func completions(context: String, typed: String, keyWeights: [[Float]]?, count: Int) -> [(word: String, probability: Float)]
}

public extension ContextLanguageModel {
    func corrections(context: String, typed: String, count: Int) -> [(word: String, probability: Float)] { [] }
    var keyMixSigma: Float { 0 }
    func corrections(context: String, keyWeights: [[Float]], count: Int) -> [(word: String, probability: Float)] { [] }
    func completions(context: String, typed: String, keyWeights: [[Float]]?, count: Int) -> [(word: String, probability: Float)] { [] }
}

/// Local transformer LM (GGUF) via the LatinLM bridge, opened in next-word-only mode
/// (no f32 embedding copy, 256-token context: ~25 MB). Not thread-safe; use from one thread.
public final class TransformerLM: ContextLanguageModel {
    private let handle: OpaquePointer
    private var cacheContext = ""
    private var cache: [String: Float] = [:]
    private var predictCacheContext: String?
    private var predictCache: [String] = []

    public init?(path: String) {
        guard let h = lm_open_ex(path, 1, 1) else { return nil }
        handle = h
    }

    deinit { lm_close(handle) }

    /// Decoding threads (default 4). Call on the thread that uses the model.
    public func setThreads(_ n: Int) { lm_set_threads(handle, Int32(n)) }

    /// Start of the last trimmed context, found again in the next one (see `trimmed`).
    private var anchor = ""

    /// Trims the LM context to the last 144 characters. Cutting at a fixed
    /// distance from the cursor moves the start with every word, so the model's prefix cache never
    /// hits on long texts. Instead the context is cut at a word boundary ~100 characters back and
    /// that start is kept while the text grows, until it is more than 144 characters again.
    private func trimmed(_ context: String) -> String { Self.trimmed(context, anchor: &anchor) }

    static func trimmed(_ context: String, anchor: inout String) -> String {
        guard context.count > 144 else { anchor = ""; return context }
        if !anchor.isEmpty, let r = context.range(of: anchor, options: .backwards),
           context.distance(from: r.lowerBound, to: context.endIndex) <= 144 {
            return String(context[r.lowerBound...])
        }
        var window = context.suffix(100)
        if let space = window.firstIndex(where: \.isWhitespace) {
            let start = window[space...].firstIndex { !$0.isWhitespace } ?? window.endIndex
            if start < window.endIndex { window = window[start...] }
        }
        anchor = String(window.prefix(24))
        return String(window)
    }

    public func logProbabilities(context: String, words: [String]) -> [Float] {
        let ctx = trimmed(context)
        if ctx != cacheContext { cacheContext = ctx; cache = [:] }
        let missing = Array(Set(words.filter { cache[$0] == nil }))
        if !missing.isEmpty {
            var out = [Float](repeating: -.infinity, count: missing.count)
            let cstrs = missing.map { strdup($0) }
            defer { cstrs.forEach { free($0) } }
            let ok = cstrs.map { UnsafePointer($0) }.withUnsafeBufferPointer {
                lm_score_words(handle, ctx, $0.baseAddress, Int32(missing.count), &out)
            }
            for (w, v) in zip(missing, out) { cache[w] = ok == 1 ? v : -.infinity }
        }
        return words.map { cache[$0] ?? -.infinity }
    }

    /// Fast zero-allocation cache key hash for `(ctx, quantized keyWeights)` (replaces building a
    /// 300-String joined key on every keystroke).
    private static func mixCacheKey(ctx: String, flat: [Float]) -> String {
        var h: UInt64 = 14695981039346656037
        for b in ctx.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        h = (h ^ 0xFF) &* 1099511628211
        h = (h ^ UInt64(flat.count)) &* 1099511628211
        for v in flat {
            let q = UInt64(bitPattern: Int64((v * 1000).rounded()))
            h = (h ^ q) &* 1099511628211
        }
        return String(h, radix: 16)
    }

    /// Trained with correction examples (scripts/typo_noise.py)?
    public lazy var supportsCorrection: Bool = lm_supports_correction(handle) == 1
    private var correctionKey = ""
    private var correctionRequested = 0
    private var correctionCache: [(word: String, probability: Float)] = []

    public func corrections(context: String, typed: String, count: Int) -> [(word: String, probability: Float)] {
        guard supportsCorrection, !typed.isEmpty, count > 0 else { return [] }
        let ctx = trimmed(context)
        let lim = min(count, Int(LM_MAX_RESULTS))
        return cachedCorrections(key: ctx + "\u{1}" + typed, count: lim) { results in
            lm_correct(handle, ctx, typed, &results, Int32(lim))
        }
    }

    /// Trained on key mixes (`tippwerk.key_mix_sigma`)? Override for experiments with other models.
    public lazy var keyMixSigma: Float = lm_key_mix_sigma(handle)

    public func corrections(context: String, keyWeights: [[Float]], count: Int) -> [(word: String, probability: Float)] {
        guard supportsCorrection, !keyWeights.isEmpty, count > 0,
              keyWeights.allSatisfy({ $0.count == Int(LM_MIX_LETTERS) }) else { return [] }
        let ctx = trimmed(context)
        let flat = keyWeights.flatMap { $0 }
        let key = Self.mixCacheKey(ctx: ctx, flat: flat)
        let lim = min(count, Int(LM_MAX_RESULTS))
        return cachedCorrections(key: key, count: lim) { results in
            lm_correct_mix(handle, ctx, flat, Int32(keyWeights.count), &results, Int32(lim))
        }
    }

    /// Trained on words cut while typing (`tippwerk.completion`)?
    public lazy var supportsCompletion: Bool = lm_supports_completion(handle) == 1
    private var completionKey = ""
    private var completionRequested = 0
    private var completionCache: [(word: String, probability: Float)] = []

    public func completions(context: String, typed: String, keyWeights: [[Float]]?,
                            count: Int) -> [(word: String, probability: Float)] {
        guard supportsCompletion, !typed.isEmpty, count > 0 else { return [] }
        let ctx = trimmed(context)
        let lim = min(count, Int(LM_MAX_RESULTS))
        if let keyWeights, !keyWeights.isEmpty, keyWeights.allSatisfy({ $0.count == Int(LM_MIX_LETTERS) }) {
            let flat = keyWeights.flatMap { $0 }
            let key = Self.mixCacheKey(ctx: ctx, flat: flat)
            return Self.cached(key: key, count: lim, cacheKey: &completionKey,
                               cacheRequested: &completionRequested, cache: &completionCache) { results in
                lm_complete_mix(handle, ctx, flat, Int32(keyWeights.count), &results, Int32(lim))
            }
        }
        return Self.cached(key: ctx + "\u{1}" + typed, count: lim, cacheKey: &completionKey,
                           cacheRequested: &completionRequested, cache: &completionCache) { results in
            lm_complete(handle, ctx, typed, &results, Int32(lim))
        }
    }

    private func cachedCorrections(key: String, count: Int,
                                   _ run: (inout [LMResult]) -> Int32) -> [(word: String, probability: Float)] {
        Self.cached(key: key, count: count, cacheKey: &correctionKey,
                    cacheRequested: &correctionRequested, cache: &correctionCache, run)
    }

    private static func cached(key: String, count: Int, cacheKey: inout String,
                               cacheRequested: inout Int,
                               cache: inout [(word: String, probability: Float)],
                               _ run: (inout [LMResult]) -> Int32) -> [(word: String, probability: Float)] {
        if key != cacheKey || count > cacheRequested {
            var results = [LMResult](repeating: LMResult(), count: Int(LM_MAX_RESULTS))
            let n = run(&results)
            cache = results.prefix(Int(max(0, n))).map { r in
                var r = r
                let w = withUnsafePointer(to: &r.word) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(LM_MAX_WORD_BYTES)) { String(cString: $0) }
                }
                return (w, r.probability)
            }
            cacheKey = key
            cacheRequested = count
        }
        return Array(cache.prefix(count))
    }

    public func predictNext(context: String, count: Int) -> [String] {
        guard count > 0 else { return [] }
        let ctx = trimmed(context)
        if predictCacheContext == ctx, predictCache.count >= count {
            return Array(predictCache.prefix(count))
        }
        // Request a small cushion (+3) for punctuation/dedupe filtering without probing 16 stems.
        let lim = min(count + 3, Int(LM_MAX_RESULTS))
        var results = [LMResult](repeating: LMResult(), count: lim)
        let n = lm_predict_next(handle, ctx, &results, Int32(lim))
        var seen = Set<String>()
        let all = results.prefix(Int(max(0, n))).compactMap { r -> String? in
            var r = r
            let w = withUnsafePointer(to: &r.word) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(LM_MAX_WORD_BYTES)) { String(cString: $0) }
            }.trimmingCharacters(in: .whitespaces)
            guard !w.isEmpty, w.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) || $0 == "'" || $0 == "-" }),
                  seen.insert(w).inserted else { return nil }
            return w
        }
        predictCacheContext = ctx
        predictCache = all
        return Array(all.prefix(count))
    }
}
