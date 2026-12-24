import Foundation

/// Suggestion timing measured on the device while typing (numbers only, no text): how long each
/// suggestion computation took and how long a space had to wait for the current one (that wait
/// blocks the keyboard). The extension keeps it in the App Group; the app shows it
/// (Advanced → Performance). Thread-safe.
public final class PerfStats {
    public struct Snapshot {
        public var typing: [Float] = []       // ms per computation while typing a word
        public var predictions: [Float] = []  // ms per next-word computation
        public var spaceWaits: [Float] = []   // ms the keyboard waited on a space/separator
        public var superseded = 0             // computations skipped because typing was faster
        /// Typing / prediction timings per `tag` (an experiment variant, e.g. the LM thread count).
        public var typingByTag: [String: [Float]] = [:]
        public var predictionsByTag: [String: [Float]] = [:]
        /// Per computation while typing: ms spent in each part ("lm.correct", "lm.complete",
        /// "lm.score", "lm.predict", "rest" = dictionary and everything else).
        public var parts: [String: [Float]] = [:]
    }

    public static let capacity = 2000
    private let lock = NSLock()
    private var s = Snapshot()
    private var tagValue = ""
    /// Time in the language model during the computation that is running (engine queue).
    private var pending: [String: Float] = [:]
    /// Variant the next timings belong to ("" = none).
    public var tag: String {
        get { lock.lock(); defer { lock.unlock() }; return tagValue }
        set { lock.lock(); tagValue = newValue; lock.unlock() }
    }

    public init() {}

    public init(dictionary d: [String: Any]) {
        s.typing = Self.floats(d["typing"])
        s.predictions = Self.floats(d["pred"])
        s.spaceWaits = Self.floats(d["space"])
        s.superseded = d["superseded"] as? Int ?? 0
        s.typingByTag = ((d["typingByTag"] as? [String: Any]) ?? [:]).mapValues { Self.floats($0) }
        s.predictionsByTag = ((d["predByTag"] as? [String: Any]) ?? [:]).mapValues { Self.floats($0) }
        s.parts = ((d["parts"] as? [String: Any]) ?? [:]).mapValues { Self.floats($0) }
    }

    public var snapshot: Snapshot { lock.lock(); defer { lock.unlock() }; return s }

    /// For the App Group (property-list types only).
    public var dictionary: [String: Any] {
        let x = snapshot
        let r = { (v: [Float]) in v.map { ($0 * 10).rounded() / 10 } }
        return ["typing": r(x.typing), "pred": r(x.predictions), "space": r(x.spaceWaits), "superseded": x.superseded,
                "typingByTag": x.typingByTag.mapValues(r), "predByTag": x.predictionsByTag.mapValues(r),
                "parts": x.parts.mapValues(r)]
    }

    /// Starts a suggestion computation (drops LM time from other work, e.g. swipes).
    func begin() {
        lock.lock(); pending.removeAll(keepingCapacity: true); lock.unlock()
    }

    /// LM time inside the running computation (from TimedLanguageModel).
    func addPart(_ part: String, ms: Float) {
        lock.lock(); pending[part, default: 0] += ms; lock.unlock()
    }

    func add(ms: Float, composing: Bool) {
        lock.lock(); defer { lock.unlock() }
        if composing {
            var lm: Float = 0
            for part in TimedLanguageModel.parts {
                let v = pending[part] ?? 0
                lm += v
                Self.append(v, to: &s.parts[part, default: []])
            }
            Self.append(max(0, ms - lm), to: &s.parts["rest", default: []])
        }
        pending.removeAll(keepingCapacity: true)
        if composing { Self.append(ms, to: &s.typing) } else { Self.append(ms, to: &s.predictions) }
        if !tagValue.isEmpty {
            if composing { Self.append(ms, to: &s.typingByTag[tagValue, default: []]) }
            else { Self.append(ms, to: &s.predictionsByTag[tagValue, default: []]) }
        }
    }

    func addSpaceWait(ms: Float) {
        lock.lock(); defer { lock.unlock() }
        Self.append(ms, to: &s.spaceWaits)
    }

    func addSuperseded() {
        lock.lock(); defer { lock.unlock() }
        s.superseded += 1
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        s = Snapshot()
    }

    static func ms(since t0: UInt64) -> Float {
        Float(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
    }

    private static func append(_ v: Float, to a: inout [Float]) {
        a.append(v)
        if a.count > capacity { a.removeFirst(a.count - capacity) }
    }

    private static func floats(_ any: Any?) -> [Float] {
        ((any as? [Any]) ?? []).compactMap { ($0 as? NSNumber)?.floatValue }
    }
}

/// Times every call into the wrapped language model for PerfStats (which part of a suggestion
/// computation costs what on the device).
public final class TimedLanguageModel: ContextLanguageModel {
    public let base: ContextLanguageModel
    public let perf: PerfStats
    static let parts = ["lm.correct", "lm.complete", "lm.score", "lm.predict"]

    public init(_ base: ContextLanguageModel, perf: PerfStats) {
        self.base = base
        self.perf = perf
    }

    private func timed<T>(_ part: String, _ work: () -> T) -> T {
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer { perf.addPart(part, ms: PerfStats.ms(since: t0)) }
        return work()
    }

    public func logProbabilities(context: String, words: [String]) -> [Float] {
        timed("lm.score") { base.logProbabilities(context: context, words: words) }
    }

    public func predictNext(context: String, count: Int) -> [String] {
        timed("lm.predict") { base.predictNext(context: context, count: count) }
    }

    public func corrections(context: String, typed: String, count: Int) -> [(word: String, probability: Float)] {
        timed("lm.correct") { base.corrections(context: context, typed: typed, count: count) }
    }

    public var keyMixSigma: Float { base.keyMixSigma }

    public func corrections(context: String, keyWeights: [[Float]], count: Int) -> [(word: String, probability: Float)] {
        timed("lm.correct") { base.corrections(context: context, keyWeights: keyWeights, count: count) }
    }

    public func completions(context: String, typed: String, keyWeights: [[Float]]?,
                            count: Int) -> [(word: String, probability: Float)] {
        timed("lm.complete") { base.completions(context: context, typed: typed, keyWeights: keyWeights, count: count) }
    }
}
