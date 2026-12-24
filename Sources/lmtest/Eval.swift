// Corpus evaluation: `lmtest --eval sentences.txt model.gguf [--limit N]`
// Measures what the suggestion bar actually shows (lm_predict_next) on held-out sentences, so
// models with different tokenizers (GerPT2 vs. Tippwerk LMs) are compared on equal terms.
import Foundation
import LatinLM

private func stripPunct(_ w: Substring) -> String {
    let edge = CharacterSet.punctuationCharacters.union(.symbols).union(.whitespaces)
    return String(w).trimmingCharacters(in: edge)
}

private func resultWord(_ r: LMResult) -> String {
    var r = r
    return withUnsafePointer(to: &r.word) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(LM_MAX_WORD_BYTES)) { String(cString: $0) }
    }
}

func runEval(modelPath: String, evalPath: String, limit: Int) {
    guard let text = try? String(contentsOfFile: evalPath, encoding: .utf8) else {
        fputs("Cannot read \(evalPath)\n", stderr); exit(1)
    }
    let sentences = text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }.prefix(limit)
    guard let model = lm_open(modelPath, 1) else { fputs("FAILED to open \(modelPath)\n", stderr); exit(1) }
    defer { lm_close(model) }
    var desc = [CChar](repeating: 0, count: 512)
    lm_describe(model, &desc, desc.count)
    print("== \((modelPath as NSString).lastPathComponent) on \((evalPath as NSString).lastPathComponent)")
    print(String(cString: desc))

    var positions = 0, top1 = 0, top3 = 0, top3ci = 0
    var charsTotal = 0, charsSaved = 0
    var logProbSum = 0.0, scored = 0
    var times: [Double] = []
    var out = [LMResult](repeating: LMResult(), count: 3)

    for s in sentences {
        let words = s.split(separator: " ")
        guard words.count >= 2 else { continue }
        for i in 1..<words.count {
            let target = stripPunct(words[i])
            guard !target.isEmpty, target.contains(where: { $0.isLetter }) else { continue }
            let ctx = words[0..<i].joined(separator: " ") + " "
            let t0 = now()
            let n = Int(lm_predict_next(model, ctx, &out, 3))
            times.append(now() - t0)
            let preds = (0..<n).map { stripPunct(Substring(resultWord(out[$0]))) }
            positions += 1
            charsTotal += target.count + 1  // + space
            if preds.first == target { top1 += 1 }
            if preds.contains(target) {
                top3 += 1
                charsSaved += target.count  // one tap replaces typing the word + space
            }
            if preds.contains(where: { $0.lowercased() == target.lowercased() }) { top3ci += 1 }

            var lp: Float = 0
            let cstr = strdup(target)
            var ptr: UnsafePointer<CChar>? = UnsafePointer(cstr)
            if lm_score_words(model, ctx, &ptr, 1, &lp) == 1, lp.isFinite {
                logProbSum += Double(lp); scored += 1
            }
            free(cstr)
        }
    }
    let pct = { (a: Int, b: Int) in b > 0 ? 100.0 * Double(a) / Double(b) : 0 }
    times.sort()
    let median = times.isEmpty ? 0 : times[times.count / 2]
    print(String(format: "Sentences %d | word positions %d", sentences.count, positions))
    print(String(format: "Next-word Top-1 %.2f%% | Top-3 %.2f%% | Top-3 (case-insens.) %.2f%%",
                 pct(top1, positions), pct(top3, positions), pct(top3ci, positions)))
    print(String(format: "Keystroke savings from suggestion taps: %.2f%%", pct(charsSaved, charsTotal)))
    if scored > 0 {
        let mean = logProbSum / Double(scored)
        print(String(format: "Mean log P(word|ctx) %.3f | word-level perplexity %.1f", mean, exp(-mean)))
    }
    print(String(format: "Median predict latency %.2f ms", median))
}
