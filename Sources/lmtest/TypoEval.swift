// Autocorrect evaluation on a synthetic typo set (scripts/typo_noise.py testset):
//   swift run -c release lmtest --typo-eval runs/typo/typos_de.tsv [--lm model.gguf] [--dict main_de.dict] [--limit N]
// Replays every typed word as taps (key centre + recorded offset) through the keyboard's Suggester
// after the clean context, and reports per error kind how often the committed word (auto-correction
// on space, else the typed word) equals the intended one, plus whether it was in the top 3.
import Foundation
import KeyboardEngine

func runTypoEval(tsvPath: String, lmPath: String?, dictPath: String, limit: Int, raw: Bool = false,
                 dumpPath: String? = nil) {
    guard let text = try? String(contentsOfFile: tsvPath, encoding: .utf8) else {
        fputs("cannot read \(tsvPath)\n", stderr); exit(1)
    }
    let (suggester, model) = makeSuggester(lmPath: lmPath, dictPath: dictPath)
    if raw {
        guard let model, model.supportsCorrection else { fputs("--raw needs a correction model\n", stderr); exit(1) }
        runRawCorrectionEval(text: text, model: model, limit: limit)
        return
    }
    let placed = PlacedLayout.place(Layouts.german(showGlobe: false), width: 402, rowHeight: 54)
    let scale = 3.0
    let geometry = placed.makeGeometry(scale: scale)
    var keyFor: [String: PlacedKey] = [:]
    for k in placed.keys {
        if case .character(let c) = k.spec.action { keyFor[c] = k }
    }
    keyFor["ß"] = keyFor["s"]  // long press

    var samples: [EvalSample] = []
    var skipped = 0
    for line in text.split(separator: "\n").dropFirst().prefix(limit) {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count == 5 else { skipped += 1; continue }
        let (kind, context, typed, truth) = (f[0], f[1], f[2], f[4])
        let taps = f[3].split(separator: ";").map { $0.split(separator: ",").compactMap { Double($0) } }
        guard taps.count == typed.count else { skipped += 1; continue }
        var composer = WordComposer()
        var ok = true
        for (ch, off) in zip(typed, taps) {
            guard let key = keyFor[String(ch).lowercased()], off.count == 2 else { ok = false; break }
            let x = (key.frame.midX + off[0] * key.hitBox.width) * scale
            let y = (key.frame.midY + off[1] * key.hitBox.height) * scale
            composer.add(codePoint: Int32(ch.unicodeScalars.first!.value), x: Int32(x), y: Int32(y))
        }
        guard ok else { skipped += 1; continue }
        samples.append(EvalSample(kind: kind, context: context, typed: typed, composer: composer,
                                  geometry: geometry, truth: truth))
    }
    print("Typo eval: \(tsvPath)  LM: \(lmPath.map { ($0 as NSString).lastPathComponent } ?? "none")")
    evaluate(samples, suggester: suggester, skipped: skipped, dumpPath: dumpPath)
}

/// Set from `--secondary` (repeatable): extra dictionaries like the multilingual bucket's.
var secondaryDictionaries: [String] = []
var supplementPath: String?
/// Set from `--mode` (modest / aggressive / veryAggressive): the keyboard's correction strength.
var correctionMode: AutoCorrectMode = .modest

func makeSuggester(lmPath: String?, dictPath: String) -> (Suggester, TransformerLM?) {
    guard let dict = LatinDictionary(path: dictPath, locale: "de") else {
        fputs("cannot open dictionary \(dictPath)\n", stderr); exit(1)
    }
    let suggester = Suggester(primary: dict)
    suggester.mode = correctionMode
    // Other enabled languages, as the keyboard's multilingual typing adds them (--secondary path[:locale]).
    suggester.secondary = secondaryDictionaries.compactMap { spec in
        let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
        guard let d = LatinDictionary(path: parts[0], locale: parts.count > 1 ? parts[1] : "en") else {
            fputs("cannot open dictionary \(parts[0])\n", stderr); exit(1)
        }
        return d
    }
    // The keyboard's modern German supplement (de_extended.dict), loaded like the app does.
    if let supplementPath {
        guard let d = LatinDictionary(path: supplementPath, locale: "de") else {
            fputs("cannot open dictionary \(supplementPath)\n", stderr); exit(1)
        }
        suggester.supplement = d
    }
    var model: TransformerLM?
    if let lmPath {
        guard let lm = TransformerLM(path: lmPath) else { fputs("cannot load \(lmPath)\n", stderr); exit(1) }
        suggester.languageModel = lm
        model = lm
    }
    return (suggester, model)
}

struct EvalSample {
    let kind: String, context: String, typed: String
    let composer: WordComposer
    let geometry: KeyboardGeometry?
    let truth: String
    var capitalizes = true
}

/// Replays each sample through the Suggester and reports per kind how often the committed word
/// (auto-correction on space, else the typed word) is the meant one, and whether it was in the top 3.
/// Kinds in `noTypo` are words that must stay as typed (their misses are false corrections).
func evaluate(_ samples: [EvalSample], suggester: Suggester, skipped: Int, dumpPath: String?,
              noTypo: Set<String> = ["clean"], order: [String] = ["clean", "touch", "swap", "drop", "extra", "umlaut",
                                                                  "case", "nospace", "spacehit"]) {
    struct Tally { var n = 0, committed = 0, top3 = 0 }
    var tallies: [String: Tally] = [:]
    var failures: [String: [String]] = [:]
    var keptChanged: [String: [String]] = [:]
    var latencies: [Double] = []
    var dump = "kind\tcontext\ttyped\ttruth\tcommitted\tcandidates\n"

    for s in samples {
        let prev = InputLogic.previousWords(contextBefore: s.context, composing: "")
        let t0 = now()
        suggester.capitalizesNouns = s.capitalizes
        let r = suggester.suggest(composer: s.composer, prevWords: prev, keyboard: s.geometry,
                                  autoCorrectEnabled: true, context: s.context)
        latencies.append(now() - t0)
        let committed = r.autoCorrection ?? s.typed
        if dumpPath != nil {
            dump += "\(s.kind)\t\(s.context)\t\(s.typed)\t\(s.truth)\t\(committed)\t\(r.candidates.prefix(4).joined(separator: "|"))\n"
        }
        var t = tallies[s.kind, default: Tally()]
        t.n += 1
        if committed == s.truth { t.committed += 1 }
        if committed == s.truth || r.candidates.prefix(3).contains(s.truth) { t.top3 += 1 }
        tallies[s.kind] = t
        if noTypo.contains(s.kind), committed != s.truth {
            // What kind of kept word got changed: a dictionary word (a real false correction),
            // only its case, or an unknown word (often a typo the user left in, or a name).
            let known = suggester.isValidInMainDictionaries(s.typed) || suggester.isValidInMainDictionaries(s.typed.lowercased())
            let key = committed.lowercased() == s.truth.lowercased() ? "case" : known ? "known" : "unknown"
            keptChanged[key, default: []].append("\(s.typed) -> \(committed)")
        }
        if committed != s.truth, failures[s.kind, default: []].count < 6 {
            failures[s.kind, default: []].append("\(s.typed) -> \(committed) (want \(s.truth))")
        }
    }

    let kinds = order.filter { tallies[$0] != nil } + tallies.keys.filter { !order.contains($0) }.sorted()
    print("kind        n   correct   top-3")
    var all = Tally(), errors = Tally(), keep = Tally()
    for k in kinds {
        let t = tallies[k]!
        print(String(format: "%-9@ %5d   %5.1f%%   %5.1f%%", k as NSString, t.n,
                     100 * Double(t.committed) / Double(max(1, t.n)), 100 * Double(t.top3) / Double(max(1, t.n))))
        all.n += t.n; all.committed += t.committed; all.top3 += t.top3
        if noTypo.contains(k) { keep.n += t.n; keep.committed += t.committed }
        else { errors.n += t.n; errors.committed += t.committed; errors.top3 += t.top3 }
    }
    print(String(format: "typos     %5d   %5.1f%%   %5.1f%%   (fixed on space / in top 3)", errors.n,
                 100 * Double(errors.committed) / Double(max(1, errors.n)), 100 * Double(errors.top3) / Double(max(1, errors.n))))
    print(String(format: "all       %5d   %5.1f%%", all.n, 100 * Double(all.committed) / Double(max(1, all.n))))
    if keep.n > 0 {
        print(String(format: "false corrections of correctly typed words: %.1f%%", 100 * Double(keep.n - keep.committed) / Double(keep.n)))
        let pct = { (k: String) in 100 * Double(keptChanged[k]?.count ?? 0) / Double(keep.n) }
        print(String(format: "  dictionary words changed: %.1f%%   case only: %.1f%%   unknown words changed: %.1f%% (typos left in, names)",
                     pct("known"), pct("case"), pct("unknown")))
        if let k = keptChanged["known"], !k.isEmpty { print("  dictionary words changed: " + k.prefix(20).joined(separator: ", ")) }
    }
    if let dumpPath { try? dump.write(toFile: dumpPath, atomically: true, encoding: .utf8) }
    latencies.sort()
    if !latencies.isEmpty {
        print(String(format: "suggest latency: median %.1f ms, p95 %.1f ms", latencies[latencies.count / 2],
                     latencies[min(latencies.count - 1, latencies.count * 95 / 100)]))
    }
    if skipped > 0 { print("skipped \(skipped) rows") }
    print("\nexamples of misses:")
    for k in kinds { for e in failures[k] ?? [] { print("  [\(k)] \(e)") } }
}

/// The model's own correction (top candidate after <XBC>), at several confidence thresholds:
/// below the threshold the typed word is kept.
func runRawCorrectionEval(text: String, model: TransformerLM, limit: Int) {
    let thresholds: [Float] = [0, 0.3, 0.5, 0.7, 0.85]
    struct Row { let kind: String; let typed: String; let truth: String; let cands: [(word: String, probability: Float)] }
    var rows: [Row] = []
    var latencies: [Double] = []
    for line in text.split(separator: "\n").dropFirst().prefix(limit) {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count == 5 else { continue }
        let t0 = now()
        let c = model.corrections(context: f[1], typed: f[2], count: 3)
        latencies.append(now() - t0)
        rows.append(Row(kind: f[0], typed: f[2], truth: f[4], cands: c))
    }
    let kinds = ["clean", "touch", "swap", "drop", "extra", "umlaut", "case", "nospace", "spacehit"]
    print("Raw in-model correction, correct after space per threshold (top-3 in brackets)")
    print("kind        n " + thresholds.map { String(format: "   p>=%.2f", $0) }.joined())
    for k in kinds + ["typos"] {
        let sel = rows.filter { k == "typos" ? $0.kind != "clean" : $0.kind == k }
        guard !sel.isEmpty else { continue }
        var line = String(format: "%-9@ %5d", k as NSString, sel.count)
        for th in thresholds {
            let ok = sel.filter { r in
                let top = r.cands.first.flatMap { $0.probability >= th ? $0.word : nil } ?? r.typed
                return top == r.truth
            }.count
            line += String(format: "   %6.1f%%", 100 * Double(ok) / Double(sel.count))
        }
        let top3 = sel.filter { r in r.cands.contains { $0.word == r.truth } }.count
        line += String(format: "   [%.1f%%]", 100 * Double(top3) / Double(sel.count))
        print(line)
    }
    latencies.sort()
    print(String(format: "latency: median %.1f ms, p95 %.1f ms", latencies[latencies.count / 2],
                 latencies[min(latencies.count - 1, latencies.count * 95 / 100)]))
    print("examples:")
    for r in rows.prefix(40) where r.cands.first?.word != r.truth {
        print("  [\(r.kind)] \(r.typed) -> \(r.cands.map { String(format: "%@ %.2f", $0.word, $0.probability) }) (want \(r.truth))")
    }
}
