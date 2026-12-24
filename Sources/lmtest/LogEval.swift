// Autocorrect evaluation on real typing from the app's "Typing data" export (TypingRecorder JSONL):
//   swift run -c release lmtest --log-eval <export dir or .jsonl files...> [--lm model.gguf] [--dict main_de.dict]
//       [--lang de] [--dump misses.tsv] [--export typos_real.tsv]
// Replays each recorded word with its real taps on the recorded keyboard layout through the current
// Suggester. What the user meant is inferred from what they did next (see TypingLog). `--export`
// writes the samples in the scripts/typo_noise.py testset format (tap offsets in key units), for
// `--typo-eval` / `--raw` and as training data.
import Foundation
import KeyboardEngine

func runLogEval(paths: [String], lmPath: String?, dictPath: String, lang: String, limit: Int,
                dumpPath: String?, exportPath: String?) {
    var files: [URL] = []
    for p in paths {
        let url = URL(fileURLWithPath: p)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir) else { fputs("missing \(p)\n", stderr); exit(1) }
        files += isDir.boolValue ? TypingRecorder.files(in: url) : [url]
    }
    let log = TypingLog.parse(files: files)
    let wanted = log.samples.filter { ($0.lang.isEmpty || $0.lang.hasPrefix(lang)) && $0.kind != "rewrite" }.prefix(limit)
    let rewrites = log.samples.filter { $0.kind == "rewrite" }.count

    var geometries: [Int: KeyboardGeometry] = [:]
    func geometry(_ i: Int) -> KeyboardGeometry? {
        guard log.layouts.indices.contains(i) else { return nil }
        if let g = geometries[i] { return g }
        let l = log.layouts[i]
        let letters = l.keys.filter { Unicode.Scalar(UInt32($0.code)).map { CharacterSet.letters.contains($0) } ?? false }
        func median(_ v: [Int32]) -> Int32 { v.isEmpty ? 1 : v.sorted()[v.count / 2] }
        let g = KeyboardGeometry(width: l.width, height: l.height, mostCommonKeyWidth: median(letters.map(\.width)),
                                 mostCommonKeyHeight: median(letters.map(\.height)), keys: l.keys)
        geometries[i] = g
        return g
    }

    var samples: [EvalSample] = []
    var tsv = "kind\tcontext\ttyped\ttaps\ttruth\n"
    for s in wanted {
        var composer = WordComposer()
        for t in s.taps { composer.add(codePoint: Int32(t.text.unicodeScalars.first!.value), x: t.x, y: t.y) }
        // shift state as on the keyboard (auto-capitalisation, shift lock)
        let letters = s.taps.map(\.text).joined()
        if letters.count > 1, letters == letters.uppercased(), letters != letters.lowercased() { composer.capitalizedMode = .allCaps }
        else if letters.first?.isUppercase == true { composer.capitalizedMode = .firstChar }
        samples.append(EvalSample(kind: s.kind, context: s.context, typed: s.typed, composer: composer,
                                  geometry: geometry(s.layout), truth: s.truth, capitalizes: s.capitalizes))
        if exportPath != nil {
            let keys = log.layouts.indices.contains(s.layout) ? log.layouts[s.layout].keys : []
            let offsets = s.taps.map { t -> String in
                let code = Int32(t.text.lowercased().unicodeScalars.first!.value)
                guard t.x >= 0, let k = keys.first(where: { $0.code == code }), k.width > 0, k.height > 0 else { return "0,0" }
                let dx = (Double(t.x) - Double(k.x) - Double(k.width) / 2) / Double(k.width)
                let dy = (Double(t.y) - Double(k.y) - Double(k.height) / 2) / Double(k.height)
                return String(format: "%.3f,%.3f", dx, dy)
            }
            let clean = { (v: String) in v.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
            tsv += "\(s.kind)\t\(clean(s.context))\t\(s.typed)\t\(offsets.joined(separator: ";"))\t\(s.truth)\n"
        }
    }
    if let exportPath {
        do { try tsv.write(toFile: exportPath, atomically: true, encoding: .utf8) }
        catch { fputs("cannot write \(exportPath)\n", stderr); exit(1) }
        print("exported \(samples.count) samples -> \(exportPath)")
    }

    let (suggester, _) = makeSuggester(lmPath: lmPath, dictPath: dictPath)
    print("Log eval: \(files.count) day files, \(log.layouts.count) layouts  LM: \(lmPath.map { ($0 as NSString).lastPathComponent } ?? "none")")
    print("clean/reverted must stay as typed; autocorr = corrections the user kept; selffix = words the user")
    print("retyped similarly; pick = suggestions tapped; partial = wrong prefix (top-3 while typing is what counts)")
    if rewrites > 0 { print("\(rewrites) words replaced by unrelated ones (changes of mind) left out") }
    evaluate(samples, suggester: suggester, skipped: log.skipped, dumpPath: dumpPath,
             noTypo: ["clean", "reverted"], order: ["clean", "reverted", "autocorr", "selffix", "pick", "partial"])
    let words = samples.filter { $0.kind != "partial" }
    predictionReport(words, suggester: suggester,
                     dumpPath: dumpPath.map { ($0 as NSString).deletingPathExtension + ".pred.tsv" }, learn: false)
    predictionReport(words, suggester: suggester,
                     dumpPath: dumpPath.map { ($0 as NSString).deletingPathExtension + ".predlearn.tsv" }, learn: true)
}

/// Suggestion strip on real typing: for each word the user meant (truth), after how many of their
/// own taps it first appeared among the top 3 suggestions (0 = predicted before the first letter),
/// and the letters a tap on it would have saved. Words with digits or a space are left out.
func predictionReport(_ samples: [EvalSample], suggester: Suggester, dumpPath: String?, learn: Bool) {
    // learn: replay in order with a fresh user history that learns each word after it was typed,
    // as the keyboard does (sentence-initial words in their de-capitalised form where that exists).
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("lmtest-history-\(getpid())")
    try? FileManager.default.removeItem(at: tmp)
    let history = learn ? LatinDictionary.openUserHistory(directory: tmp.appendingPathComponent("de"), locale: "de") : nil
    suggester.userHistory = history
    defer { suggester.userHistory = nil; try? FileManager.default.removeItem(at: tmp) }
    func learned(_ s: EvalSample, prev: [PrevWord]) {
        guard let history, s.truth.contains(where: { $0.isLetter }), !s.truth.contains(where: { $0.isNumber }),
              !s.truth.contains(" ") else { return }
        let form = prev.first?.isBeginningOfSentence == true ? suggester.learnedForm(ofAutoCapitalized: s.truth) : s.truth
        let valid = suggester.isValidInMainDictionaries(form) || suggester.isValidInMainDictionaries(form.lowercased())
        history.learn(form, after: suggester.historyContext(prev), isValid: valid)
    }
    var dump = "first\tcontext\ttruth\tnext-word top 3\n"
    var n = 0, chars = 0, saved = 0
    var firstAt: [Int: Int] = [:]  // taps before it appeared -> count; -1 = never
    for s in samples {
        let truth = s.truth
        let prev = InputLogic.previousWords(contextBefore: s.context, composing: "")
        defer { learned(s, prev: prev) }
        guard !truth.isEmpty, truth.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "'" }) else { continue }
        n += 1
        chars += truth.count + 1  // + space
        let taps = s.composer.codePoints.count
        var found = -1
        var predicted: [String] = []
        for k in 0...max(0, min(taps, truth.count) - 1) {
            var c = WordComposer()
            for i in 0..<k { c.add(codePoint: s.composer.codePoints[i], x: s.composer.xs[i], y: s.composer.ys[i]) }
            if k > 0 { c.capitalizedMode = s.composer.capitalizedMode == .allCaps && k == 1 ? .firstChar : s.composer.capitalizedMode }
            suggester.capitalizesNouns = s.capitalizes
            let r = suggester.suggest(composer: c, prevWords: prev, keyboard: s.geometry,
                                      autoCorrectEnabled: true, context: s.context)
            if k == 0 { predicted = Array(r.candidates.prefix(3)) }
            if r.candidates.prefix(3).contains(truth) { found = k; break }
        }
        dump += "\(found)\t\(s.context.suffix(60))\t\(truth)\t\(predicted.joined(separator: "|"))\n"
        firstAt[found, default: 0] += 1
        if found >= 0 { saved += truth.count - found }  // the tap also adds the space
    }
    guard n > 0 else { return }
    if let dumpPath { try? dump.write(toFile: dumpPath, atomically: true, encoding: .utf8) }
    let pct = { (a: Int) in 100 * Double(a) / Double(n) }
    print("\nSuggestion strip (top 3), \(n) words\(learn ? ", learning as it goes" : ""):")
    print(String(format: "  before the first letter (next word): %5.1f%%", pct(firstAt[0] ?? 0)))
    var cum = firstAt[0] ?? 0
    for k in 1...4 {
        cum += firstAt[k] ?? 0
        print(String(format: "  after %d letter%@:                   %5.1f%%", k, k == 1 ? " " : "s", pct(cum)))
    }
    print(String(format: "  never (before the last letter):      %5.1f%%", pct(firstAt[-1] ?? 0)))
    print(String(format: "  keystrokes a tap at first sight would save: %.1f%%", 100 * Double(saved) / Double(chars)))
}
