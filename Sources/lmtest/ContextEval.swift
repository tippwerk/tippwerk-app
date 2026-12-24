// Can the sentence tell an English word typed on purpose from a typo? (typing log experiment)
//   lmtest --context-eval <log-eval dump.tsv> --lm de.gguf --dict main_de.dict --supplement de_extended.dict
//          --en main_en.dict [--out features.tsv]
// Takes every word of the dump that the keyboard changed although it is a valid English word (and
// not German), and scores the typed word against the correction with the German model: left
// context, the following word (right context) and the correction head's own verdict. Writes one
// row per case: label keep (meant as typed) / fix (meant the correction) plus the features.
import Foundation
import KeyboardEngine

func runContextEval(dumpPath: String, lmPath: String, dictPath: String, supplement: String?, enPath: String,
                    outPath: String) {
    guard let text = try? String(contentsOfFile: dumpPath, encoding: .utf8),
          let de = LatinDictionary(path: dictPath, locale: "de"),
          let en = LatinDictionary(path: enPath, locale: "en"),
          let lm = TransformerLM(path: lmPath) else { fputs("cannot open inputs\n", stderr); exit(1) }
    let sup = supplement.flatMap { LatinDictionary(path: $0, locale: "de") }
    func german(_ w: String) -> Bool {
        for f in [w, w.lowercased(), w.prefix(1).uppercased() + w.dropFirst()] {
            if de.isValidWord(f) || sup?.isValidWord(f) == true { return true }
        }
        return false
    }
    let rows = text.split(separator: "\n").dropFirst().map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
    var out = "label\tkind\tcontext\ttyped\tcommitted\tnext\tleft\tright\tright2\tcorrKeep\tcorrFix\tenFreq\tprevEnglish\n"
    var n = 0
    for (i, f) in rows.enumerated() where f.count >= 5 {
        let (kind, context, typed, truth, committed) = (f[0], f[1], f[2], f[3], f[4])
        guard committed != typed, committed.lowercased() != typed.lowercased() else { continue }
        let lower = typed.lowercased()
        guard en.isValidWord(lower) || en.isValidWord(typed), !german(typed) else { continue }
        let label: String
        if truth == typed || truth.lowercased() == lower { label = "keep" }
        else if truth == committed || truth.lowercased() == committed.lowercased() { label = "fix" }
        else { continue }
        // Following words (right context): the next rows continue this context with the meant word.
        var next: [String] = []
        var j = i + 1
        while next.count < 2, j < rows.count, rows[j].count >= 5, rows[j][1].hasSuffix(truth + " ") || (!next.isEmpty && rows[j][1].hasSuffix(next.last! + " ")) {
            next.append(rows[j][3]); j += 1
        }
        let left = lm.logProbabilities(context: context, words: [typed, committed])
        var right: Float = 0, right2: Float = 0
        if let n1 = next.first {
            let a = lm.logProbabilities(context: context + typed + " ", words: [n1])[0]
            let b = lm.logProbabilities(context: context + committed + " ", words: [n1])[0]
            right = a - b
            if next.count > 1 {
                let a2 = lm.logProbabilities(context: context + typed + " " + n1 + " ", words: [next[1]])[0]
                let b2 = lm.logProbabilities(context: context + committed + " " + n1 + " ", words: [next[1]])[0]
                right2 = a2 - b2
            }
        }
        let corr = lm.corrections(context: context, typed: typed, count: 8)
        let keep = corr.first { $0.word == typed || $0.word.lowercased() == lower }?.probability ?? 0
        let fix = corr.first { $0.word == committed }?.probability ?? 0
        let prev = context.split(separator: " ").last.map(String.init) ?? ""
        let prevEn = !prev.isEmpty && en.isValidWord(prev.lowercased()) && !german(prev)
        func s(_ x: Float) -> String { String(format: "%.3f", x) }
        out += [label, kind, context.replacingOccurrences(of: "\t", with: " "), typed, committed, next.joined(separator: " "),
                s(left[0] - left[1]), s(right), s(right2), s(keep), s(fix), String(en.probability(of: lower)), prevEn ? "1" : "0"]
            .joined(separator: "\t") + "\n"
        n += 1
    }
    try? out.write(toFile: outPath, atomically: true, encoding: .utf8)
    print("\(n) cases -> \(outPath)")
}
