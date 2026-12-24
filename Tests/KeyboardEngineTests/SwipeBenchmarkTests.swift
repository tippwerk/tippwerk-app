import XCTest
@testable import KeyboardEngine

/// Objective DE + EN swipe benchmark (clean human-like + sloppy curved paths, with and without LM).
/// Run with: `SWIPE_BENCH=1 swift test --filter SwipeBenchmarkTests`
final class SwipeBenchmarkTests: XCTestCase {
    private let scale = 3.0

    /// Deterministic PRNG (SplitMix64) so benchmark runs are 100% reproducible.
    private struct RNG {
        var state: UInt64
        mutating func nextDouble() -> Double {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
        }
        /// Approximate Gaussian N(0, 1) via Box-Muller.
        mutating func nextGaussian() -> Double {
            let u1 = max(nextDouble(), 1e-12)
            let u2 = nextDouble()
            return sqrt(-2.0 * log(u1)) * cos(2.0 * .pi * u2)
        }
    }

    /// Generates a realistic human-like swipe path:
    /// - per-key spatial jitter (tighter on start, looser on intermediate/end)
    /// - slight global finger drift
    /// - corner-rounding via repeated Chaikin / Gaussian smoothing (real fingers cut corners!)
    private static func humanPath(
        for word: String,
        on layout: PlacedLayout,
        scale: Double,
        jitterKW: Double,
        smoothPasses: Int,
        seed: UInt64
    ) -> (xs: [Int32], ys: [Int32], ts: [Int32])? {
        var rng = RNG(state: seed)
        let avgKW = layout.keys.map { Double($0.frame.width) }.reduce(0, +) / Double(max(layout.keys.count, 1))
        let lower = word.lowercased()

        func center(for ch: Character) -> (Double, Double)? {
            if let k = layout.keys.first(where: { $0.spec.action == .character(String(ch)) }) {
                return (Double(k.frame.midX), Double(k.frame.midY))
            }
            let folded = String(ch).folding(options: [.diacriticInsensitive], locale: nil)
            if let f = folded.first,
               let k = layout.keys.first(where: { $0.spec.action == .character(String(f)) }) {
                return (Double(k.frame.midX), Double(k.frame.midY))
            }
            return nil
        }

        var waypoints: [(Double, Double)] = []
        var prevCh: Character?
        for ch in lower {
            guard let c = center(for: ch) else { return nil }
            if ch == prevCh { continue }
            prevCh = ch
            waypoints.append(c)
        }
        guard waypoints.count >= 2 else { return nil }

        // Global hand offset (slight systematic bias per swipe)
        let driftX = rng.nextGaussian() * jitterKW * 0.25 * avgKW
        let driftY = rng.nextGaussian() * jitterKW * 0.25 * avgKW

        var noisy: [(Double, Double)] = []
        for (i, p) in waypoints.enumerated() {
            let mult: Double = (i == 0) ? 0.55 : (i == waypoints.count - 1 ? 0.75 : 1.0)
            let jx = rng.nextGaussian() * jitterKW * mult * avgKW + driftX
            let jy = rng.nextGaussian() * jitterKW * mult * avgKW + driftY
            noisy.append((p.0 + jx, p.1 + jy))
        }

        // Dense polyline before smoothing
        var pts: [(Double, Double)] = [noisy[0]]
        for (a, b) in zip(noisy, noisy.dropFirst()) {
            let d = hypot(b.0 - a.0, b.1 - a.1)
            let steps = max(2, Int(d / 6.0))
            for s in 1...steps {
                let f = Double(s) / Double(steps)
                pts.append((a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f))
            }
        }

        // Corner-rounding smoothing (preserves start/end points, rounds interior corners like a thumb)
        for _ in 0..<smoothPasses {
            guard pts.count >= 3 else { break }
            var next = pts
            for i in 1..<(pts.count - 1) {
                next[i] = (
                    0.25 * pts[i - 1].0 + 0.5 * pts[i].0 + 0.25 * pts[i + 1].0,
                    0.25 * pts[i - 1].1 + 0.5 * pts[i].1 + 0.25 * pts[i + 1].1
                )
            }
            pts = next
        }

        var xs: [Int32] = [], ys: [Int32] = [], ts: [Int32] = []
        xs.reserveCapacity(pts.count); ys.reserveCapacity(pts.count); ts.reserveCapacity(pts.count)
        var t: Int32 = 0
        for p in pts {
            xs.append(Int32(p.0 * scale))
            ys.append(Int32(p.1 * scale))
            ts.append(t)
            t += 12
        }
        return (xs, ys, ts)
    }

    private static let germanSentences: [String] = [
        "ich bin heute leider etwas spät dran",
        "wir können uns morgen früh am Bahnhof treffen",
        "kannst du mir bitte kurz deine Nummer schicken",
        "das Wetter ist heute richtig schön draußen",
        "ich habe gerade keine Zeit für ein langes Gespräch",
        "vielleicht sollten wir das nochmal zusammen anschauen",
        "danke für deine schnelle Antwort gestern Abend",
        "hast du schon gesehen was passiert ist",
        "ich wollte eigentlich schon früher nach Hause gehen",
        "dieses Buch hat mir wirklich sehr gut gefallen",
        "wir müssen noch einkaufen bevor die Läden schließen",
        "es wäre super wenn du mir dabei helfen könntest",
        "mein Akku ist fast leer ich melde mich später",
        "das Essen war gestern Abend unglaublich lecker",
        "ich glaube wir haben das Problem endlich gelöst",
        "wo wollen wir heute Mittag etwas essen gehen",
        "er hat mir versprochen dass er pünktlich kommt",
        "ich freue mich schon riesig auf den Urlaub",
        "kannst du das Fenster bitte ein Stück aufmachen",
        "wahrscheinlich dauert die Fahrt etwa eine Stunde",
        "wir sehen uns dann am Wochenende bei euch",
        "ich habe vergessen meinen Schlüssel mitzunehmen",
        "das neue Update funktioniert deutlich besser als vorher",
        "sie hat eine lange Nachricht auf mein Handy geschickt",
        "über diese Sache müssen wir noch in Ruhe sprechen",
    ]

    private static let englishSentences: [String] = [
        "i will be there in about ten minutes",
        "can you please send me the address tonight",
        "the weather is really nice outside today",
        "we should probably talk about this tomorrow morning",
        "thank you so much for your help yesterday",
        "i think we finally found a good solution",
        "have you seen what happened to their website",
        "my battery is almost dead so text me later",
        "would you like to grab some coffee after work",
        "this keyboard feels much faster than before",
        "she sent a long message from the airport",
        "i forgot to bring my jacket with me",
        "they were waiting near the main entrance",
        "something feels different about this version",
        "we could try another restaurant this weekend",
        "please let me know when you get home",
        "everything worked smoothly on the first attempt",
        "people usually swipe much faster than they type",
        "where did you put the keys last night",
        "that movie was much better than i expected",
    ]

    private struct Metrics {
        var total = 0
        var top1 = 0
        var top3 = 0
        var totalMs = 0.0
        var misses: [(target: String, got: [String], ctx: String)] = []

        var top1Pct: Double { total == 0 ? 0 : 100.0 * Double(top1) / Double(total) }
        var top3Pct: Double { total == 0 ? 0 : 100.0 * Double(top3) / Double(total) }
        var avgMs: Double { total == 0 ? 0 : totalMs / Double(total) }
    }

    private func evaluate(
        sentences: [String],
        layout: PlacedLayout,
        dict: LatinDictionary,
        lm: TransformerLM?,
        neural: NeuralSwipeDecoder? = nil,
        jitterKW: Double,
        smoothPasses: Int,
        label: String
    ) -> Metrics {
        let geo = layout.makeGeometry(scale: scale)!
        let suggester = Suggester(primary: dict)
        suggester.languageModel = lm
        suggester.neuralSwipe = neural
        suggester.gestureMultilingual = false

        // Warm up decoder index once before timing.
        if let warm = Self.humanPath(for: "hallo", on: layout, scale: scale, jitterKW: 0.1, smoothPasses: 2, seed: 1) {
            _ = suggester.gestureSuggest(xs: warm.xs, ys: warm.ys, times: warm.ts, prevWords: [], keyboard: geo, context: "")
        }

        var m = Metrics()
        var seed: UInt64 = 0x1234_5678_9abc_def0

        for sentence in sentences {
            let words = sentence.split(separator: " ").map(String.init)
            var ctx = ""
            for w in words {
                seed &+= 1
                guard w.count >= 2 else {
                    ctx += w + " "
                    continue
                }
                // Only evaluate words present in the primary dict (case-insensitive)
                guard dict.isValidWord(w) || dict.isValidWord(w.lowercased())
                        || dict.isValidWord(w.prefix(1).uppercased() + w.dropFirst()) else {
                    ctx += w + " "
                    continue
                }
                guard let path = Self.humanPath(
                    for: w, on: layout, scale: scale,
                    jitterKW: jitterKW, smoothPasses: smoothPasses, seed: seed
                ) else {
                    ctx += w + " "
                    continue
                }

                let t0 = CFAbsoluteTimeGetCurrent()
                let results = suggester.gestureSuggest(
                    xs: path.xs, ys: path.ys, times: path.ts,
                    prevWords: [], keyboard: geo, context: ctx, maxCount: 8
                )
                let dtMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                m.total += 1
                m.totalMs += dtMs

                let targetLower = w.lowercased()
                let lowerRes = results.map { $0.lowercased() }
                if lowerRes.first == targetLower {
                    m.top1 += 1
                    m.top3 += 1
                } else if lowerRes.prefix(3).contains(targetLower) {
                    m.top3 += 1
                    if m.misses.count < 12 {
                        m.misses.append((w, Array(results.prefix(3)), ctx))
                    }
                } else {
                    if m.misses.count < 12 {
                        m.misses.append((w, Array(results.prefix(3)), ctx))
                    }
                }
                ctx += w + " "
            }
        }

        print(String(
            format: "[SwipeBench] %-28@ n=%3d  Top-1: %5.1f%%  Top-3: %5.1f%%  avg: %5.2f ms",
            label as NSString, m.total, m.top1Pct, m.top3Pct, m.avgMs
        ))
        if !m.misses.isEmpty {
            let sample = m.misses.prefix(6).map { "\($0.target)->\($0.got.prefix(3).joined(separator: "/"))" }.joined(separator: ", ")
            print("   sample misses: \(sample)")
        }
        return m
    }

    func testSwipeBenchmarkDEAndEN() throws {
        guard ProcessInfo.processInfo.environment["SWIPE_BENCH"] == "1" else {
            throw XCTSkip("Set SWIPE_BENCH=1 to run full DE/EN swipe benchmark")
        }

        let deLayout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let enLayout = PlacedLayout.place(Layouts.qwerty(showGlobe: false), width: 402, rowHeight: 54)

        let deLMPath = TestDicts.repoRoot.appendingPathComponent("models/open/de_tippwerk_q4_0_emb8.gguf").path
        let enLMPath = TestDicts.repoRoot.appendingPathComponent("models/open/en_distilgpt2_q4_0.gguf").path
        let deLM = FileManager.default.fileExists(atPath: deLMPath) ? TransformerLM(path: deLMPath) : nil
        let enLM = FileManager.default.fileExists(atPath: enLMPath) ? TransformerLM(path: enLMPath) : nil

        let neuralURL = TestDicts.repoRoot.appendingPathComponent("models/open/TippwerkSwipe.mlpackage")
        let neural: NeuralSwipeDecoder? = FileManager.default.fileExists(atPath: neuralURL.path)
            ? NeuralSwipeDecoder(modelURL: neuralURL, computeUnits: .cpuOnly) : nil

        print("\n=== SWIPE BENCHMARK (DE QWERTZ + EN QWERTY) — STUFE 1 (ELASTIC) ===")
        _ = evaluate(sentences: Self.germanSentences, layout: deLayout, dict: TestDicts.de, lm: nil,
                     jitterKW: 0.18, smoothPasses: 4, label: "DE clean (elastic)")
        _ = evaluate(sentences: Self.germanSentences, layout: deLayout, dict: TestDicts.de, lm: deLM,
                     jitterKW: 0.18, smoothPasses: 4, label: "DE clean (elastic+LM)")
        _ = evaluate(sentences: Self.germanSentences, layout: deLayout, dict: TestDicts.de, lm: nil,
                     jitterKW: 0.42, smoothPasses: 10, label: "DE sloppy (elastic)")
        _ = evaluate(sentences: Self.germanSentences, layout: deLayout, dict: TestDicts.de, lm: deLM,
                     jitterKW: 0.42, smoothPasses: 10, label: "DE sloppy (elastic+LM)")

        _ = evaluate(sentences: Self.englishSentences, layout: enLayout, dict: TestDicts.en, lm: nil,
                     jitterKW: 0.18, smoothPasses: 4, label: "EN clean (elastic)")
        _ = evaluate(sentences: Self.englishSentences, layout: enLayout, dict: TestDicts.en, lm: enLM,
                     jitterKW: 0.18, smoothPasses: 4, label: "EN clean (elastic+LM)")
        _ = evaluate(sentences: Self.englishSentences, layout: enLayout, dict: TestDicts.en, lm: nil,
                     jitterKW: 0.42, smoothPasses: 10, label: "EN sloppy (elastic)")
        _ = evaluate(sentences: Self.englishSentences, layout: enLayout, dict: TestDicts.en, lm: enLM,
                     jitterKW: 0.42, smoothPasses: 10, label: "EN sloppy (elastic+LM)")

        if let neural {
            print("\n=== SWIPE BENCHMARK (DE QWERTZ + EN QWERTY) — STUFE 2 (COREML NEURAL) ===")
            _ = evaluate(sentences: Self.germanSentences, layout: deLayout, dict: TestDicts.de, lm: nil,
                         neural: neural, jitterKW: 0.18, smoothPasses: 4, label: "DE clean (neural)")
            _ = evaluate(sentences: Self.germanSentences, layout: deLayout, dict: TestDicts.de, lm: deLM,
                         neural: neural, jitterKW: 0.18, smoothPasses: 4, label: "DE clean (neural+LM)")
            _ = evaluate(sentences: Self.germanSentences, layout: deLayout, dict: TestDicts.de, lm: nil,
                         neural: neural, jitterKW: 0.42, smoothPasses: 10, label: "DE sloppy (neural)")
            _ = evaluate(sentences: Self.germanSentences, layout: deLayout, dict: TestDicts.de, lm: deLM,
                         neural: neural, jitterKW: 0.42, smoothPasses: 10, label: "DE sloppy (neural+LM)")

            _ = evaluate(sentences: Self.englishSentences, layout: enLayout, dict: TestDicts.en, lm: nil,
                         neural: neural, jitterKW: 0.18, smoothPasses: 4, label: "EN clean (neural)")
            _ = evaluate(sentences: Self.englishSentences, layout: enLayout, dict: TestDicts.en, lm: enLM,
                         neural: neural, jitterKW: 0.18, smoothPasses: 4, label: "EN clean (neural+LM)")
            _ = evaluate(sentences: Self.englishSentences, layout: enLayout, dict: TestDicts.en, lm: nil,
                         neural: neural, jitterKW: 0.42, smoothPasses: 10, label: "EN sloppy (neural)")
            _ = evaluate(sentences: Self.englishSentences, layout: enLayout, dict: TestDicts.en, lm: enLM,
                         neural: neural, jitterKW: 0.42, smoothPasses: 10, label: "EN sloppy (neural+LM)")
        }
    }

    private struct HumanSwipeSample: Decodable {
        let word: String
        let sentence: String?
        let word_idx: Int?
        let xs: [Double]
        let ys: [Double]
        let ts: [Int32]?
    }

    private func evaluateHumanSamples(
        jsonPath: String,
        layout: PlacedLayout,
        dict: LatinDictionary,
        lm: TransformerLM?,
        neural: NeuralSwipeDecoder?,
        label: String
    ) throws {
        guard FileManager.default.fileExists(atPath: jsonPath) else { return }
        let data = try Data(contentsOf: URL(fileURLWithPath: jsonPath))
        let samples = try JSONDecoder().decode([HumanSwipeSample].self, from: data)
        let geo = layout.makeGeometry(scale: scale)!
        let suggester = Suggester(primary: dict)
        suggester.languageModel = lm
        suggester.neuralSwipe = neural
        suggester.gestureMultilingual = false

        // Compute letter-grid bounding box in keyboard pixels (matches swipe.futo.org [0,1]^2).
        let letterKeys = geo.keys.filter {
            guard let u = Unicode.Scalar(UInt32(bitPattern: $0.code)) else { return false }
            return CharacterSet.letters.contains(u)
        }
        let minX = Double(letterKeys.map(\.x).min()!)
        let maxX = Double(letterKeys.map { $0.x + $0.width }.max()!)
        let minY = Double(letterKeys.map(\.y).min()!)
        let maxY = Double(letterKeys.map { $0.y + $0.height }.max()!)

        // Warm up once before timing.
        if let first = samples.first {
            let wxs = first.xs.map { Int32(minX + $0 * (maxX - minX)) }
            let wys = first.ys.map { Int32(minY + $0 * (maxY - minY)) }
            let wts = (0..<wxs.count).map { Int32($0 * 12) }
            _ = suggester.gestureSuggest(xs: wxs, ys: wys, times: wts, prevWords: [], keyboard: geo, context: "")
        }

        var m = Metrics()
        for s in samples {
            let w = s.word
            guard w.count >= 2,
                  dict.isValidWord(w) || dict.isValidWord(w.lowercased())
                    || dict.isValidWord(w.prefix(1).uppercased() + w.dropFirst()) else { continue }
            let xs = s.xs.map { Int32(minX + $0 * (maxX - minX)) }
            let ys = s.ys.map { Int32(minY + $0 * (maxY - minY)) }
            let ts = (s.ts?.count == xs.count) ? s.ts! : (0..<xs.count).map { Int32($0 * 12) }
            var ctx = ""
            if let sent = s.sentence, let idx = s.word_idx, idx > 0 {
                let parts = sent.split(separator: " ")
                if idx <= parts.count {
                    ctx = parts.prefix(idx).joined(separator: " ") + " "
                }
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            let results = suggester.gestureSuggest(xs: xs, ys: ys, times: ts, prevWords: [],
                                                   keyboard: geo, context: ctx, maxCount: 8)
            m.totalMs += (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            m.total += 1
            let targetLower = w.lowercased()
            let lowerRes = results.map { $0.lowercased() }
            if lowerRes.first == targetLower {
                m.top1 += 1; m.top3 += 1
            } else if lowerRes.prefix(3).contains(targetLower) {
                m.top3 += 1
                if m.misses.count < 8 { m.misses.append((w, Array(results.prefix(3)), ctx)) }
            } else if m.misses.count < 8 {
                m.misses.append((w, Array(results.prefix(3)), ctx))
            }
        }
        print(String(
            format: "[HumanBench] %-28@ n=%3d  Top-1: %5.1f%%  Top-3: %5.1f%%  avg: %5.2f ms",
            label as NSString, m.total, m.top1Pct, m.top3Pct, m.avgMs
        ))
        if !m.misses.isEmpty {
            let sample = m.misses.prefix(6).map { "\($0.target)->\($0.got.prefix(3).joined(separator: "/"))" }.joined(separator: ", ")
            print("   sample misses: \(sample)")
        }
    }

    func testRealHumanSwipesDEAndEN() throws {
        guard ProcessInfo.processInfo.environment["SWIPE_BENCH"] == "1" else {
            throw XCTSkip("Set SWIPE_BENCH=1 to run real human swipe benchmark")
        }
        let deJSON = FileManager.default.fileExists(atPath: "/tmp/swipe-v2/human_eval_de_v2.json")
            ? "/tmp/swipe-v2/human_eval_de_v2.json" : "/tmp/swipe-data/human_eval_de.json"
        let enJSON = FileManager.default.fileExists(atPath: "/tmp/swipe-v2/human_eval_en_v2.json")
            ? "/tmp/swipe-v2/human_eval_en_v2.json" : "/tmp/swipe-data/human_eval_en.json"
        guard FileManager.default.fileExists(atPath: deJSON) else {
            throw XCTSkip("Real human eval JSON not present at \(deJSON)")
        }

        let deLayout = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
        let enLayout = PlacedLayout.place(Layouts.qwerty(showGlobe: false), width: 402, rowHeight: 54)
        let deLMPath = TestDicts.repoRoot.appendingPathComponent("models/open/de_tippwerk_q4_0_emb8.gguf").path
        let deLM = FileManager.default.fileExists(atPath: deLMPath) ? TransformerLM(path: deLMPath) : nil
        let neuralURL = TestDicts.repoRoot.appendingPathComponent("models/open/TippwerkSwipe.mlpackage")
        let neural: NeuralSwipeDecoder? = FileManager.default.fileExists(atPath: neuralURL.path)
            ? NeuralSwipeDecoder(modelURL: neuralURL, computeUnits: .cpuOnly) : nil

        print("\n=== REAL HUMAN MOBILE SWIPES BENCHMARK (UNTOUCHED HELD-OUT SESSIONS) ===")
        try evaluateHumanSamples(jsonPath: deJSON, layout: deLayout, dict: TestDicts.de, lm: nil, neural: nil, label: "REAL DE (elastic)")
        try evaluateHumanSamples(jsonPath: deJSON, layout: deLayout, dict: TestDicts.de, lm: deLM, neural: nil, label: "REAL DE (elastic+LM)")
        if let neural {
            try evaluateHumanSamples(jsonPath: deJSON, layout: deLayout, dict: TestDicts.de, lm: nil, neural: neural, label: "REAL DE (neural)")
            try evaluateHumanSamples(jsonPath: deJSON, layout: deLayout, dict: TestDicts.de, lm: deLM, neural: neural, label: "REAL DE (neural+LM)")
        }

        try evaluateHumanSamples(jsonPath: enJSON, layout: enLayout, dict: TestDicts.en, lm: nil, neural: nil, label: "REAL EN (elastic)")
        if let neural {
            try evaluateHumanSamples(jsonPath: enJSON, layout: enLayout, dict: TestDicts.en, lm: nil, neural: neural, label: "REAL EN (neural)")
        }
    }
}
