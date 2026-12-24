import Foundation

/// Labelled words from a `TypingRecorder` log (the app's "Typing data" export), to replay real
/// typing through the Suggester (`lmtest --log-eval`). The log doesn't say what the user meant, so
/// that is inferred from what they did next:
///
/// - `clean`: committed as typed and left alone (truth = typed).
/// - `autocorr`: auto-corrected and left alone (truth = the correction).
/// - `reverted`: auto-correction undone by backspace, or deleted and typed again as before
///   (truth = typed).
/// - `selffix`: deleted and replaced by a similar word at the same place (truth = the new word).
/// - `rewrite`: replaced by an unrelated word (a change of mind, not a typo; not for evaluation).
/// - `pick`: a suggestion tapped while typing (truth = the suggestion).
/// - `partial`: letters deleted mid-word because they were wrong; the letters up to there are the
///   typed prefix and the finished word is the truth (for completion while typing).
///
/// Only words whose every tap is in the log are used (not resumed words or swipes).
public enum TypingLog {
    public struct Layout {
        public let width: Int32, height: Int32
        public let keys: [GeometryKey]
    }

    public struct Tap {
        public let text: String
        public let x: Int32, y: Int32
    }

    public struct Sample {
        public let kind: String
        public let lang: String
        /// Text before the word (up to `TypingRecorder.contextChars`).
        public let context: String
        public let typed: String
        public let taps: [Tap]
        public let truth: String
        /// What the keyboard committed back then.
        public let committed: String
        /// Index into `Result.layouts` for the taps, -1 if none was recorded.
        public let layout: Int
        /// The field capitalises (not a web search field, auto-capitalisation on); see FieldTraits.
        public var capitalizes = true
    }

    public struct Result {
        public var layouts: [Layout] = []
        public var samples: [Sample] = []
        /// Commits that couldn't be labelled or replayed (resumed words, swipes, unclear edits).
        public var skipped = 0
    }

    public static func parse(files: [URL]) -> Result {
        var lines: [Substring] = []
        for f in files {
            guard let text = try? String(contentsOf: f, encoding: .utf8) else { continue }
            lines += text.split(separator: "\n")
        }
        return parse(lines: lines)
    }

    public static func parse<S: Sequence>(lines: S) -> Result where S.Element: StringProtocol {
        var p = Parser()
        for line in lines {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let e = obj["e"] as? String else { continue }
            p.handle(e, obj)
        }
        p.settle()
        return p.result
    }

    private struct Word {
        var sample: Sample
        var keptKind: String
        var attempt: [Tap]?
        /// Backspaces after the commit (into the separator or the word).
        var back = 0
    }

    private struct Parser {
        var result = Result()
        var lang = ""
        var layout = -1
        var wordLayout = -1
        var taps: [Tap] = []
        var attempt: [Tap]?
        var pending: Word?
        var capitalizes = true

        mutating func handle(_ e: String, _ o: [String: Any]) {
            switch e {
            case "session":
                settle(); reset()
                lang = o["lang"] as? String ?? lang
                // UIKeyboardType.webSearch = 10, UITextAutocapitalizationType.none = 0 (logged since 2026-11-26)
                capitalizes = (o["kbType"] as? Int) != 10 && (o["autocap"] as? Int) != 0
            case "layout":
                let keys = (o["keys"] as? [[Int]] ?? []).compactMap { k -> GeometryKey? in
                    k.count == 5 ? GeometryKey(code: Int32(k[0]), x: Int32(k[1]), y: Int32(k[2]),
                                               width: Int32(k[3]), height: Int32(k[4])) : nil
                }
                result.layouts.append(Layout(width: Int32(o["w"] as? Int ?? 0), height: Int32(o["h"] as? Int ?? 0), keys: keys))
                layout = result.layouts.count - 1
                if let l = o["lang"] as? String, !l.isEmpty { lang = l }
            case "k":
                guard let c = o["c"] as? String, !c.isEmpty else { return }
                if c.count == 1, InputLogic.autocorrectSeparators.contains(c.first!) { return }  // commit follows
                if taps.isEmpty {
                    if pending?.back == 0 { settle() }  // the previous word stays as it is
                    wordLayout = layout
                }
                taps.append(Tap(text: c, x: Int32(o["x"] as? Int ?? -1), y: Int32(o["y"] as? Int ?? -1)))
            case "del":
                if !taps.isEmpty {
                    if attempt == nil { attempt = taps }
                    taps.removeLast()
                } else {
                    pending?.back += 1
                }
            case "commit", "pick":
                let typed = o["typed"] as? String ?? "", word = o["word"] as? String ?? ""
                let ctx = o["ctx"] as? String ?? ""
                let fresh = !typed.isEmpty && taps.map(\.text).joined() == typed
                if let p = pending {
                    pending = nil
                    if p.back == 0 || (ctx == p.sample.context && word == p.sample.committed) {
                        finish(p, truth: p.sample.committed, kind: p.keptKind)
                    } else if ctx == p.sample.context, fresh {
                        // Deleted and typed again at the same place.
                        let back = word == p.sample.typed && p.sample.committed != p.sample.typed
                        let near = TypingLog.distance(p.sample.typed.lowercased(), word.lowercased())
                            <= max(1, word.count / 3)
                        finish(p, truth: word, kind: back ? "reverted" : near ? "selffix" : "rewrite")
                    } else {
                        result.skipped += 1
                    }
                }
                if fresh {
                    let kind = e == "pick" ? (word == typed ? "clean" : "pick") : (word == typed ? "clean" : "autocorr")
                    pending = Word(sample: Sample(kind: kind, lang: lang, context: ctx, typed: typed, taps: taps,
                                                  truth: word, committed: word, layout: wordLayout, capitalizes: capitalizes),
                                   keptKind: kind, attempt: attempt)
                } else if !typed.isEmpty {
                    result.skipped += 1
                }
                reset()
            case "revert":
                if let p = pending, p.sample.committed == o["word"] as? String {
                    pending = nil
                    finish(p, truth: p.sample.typed, kind: "reverted")
                }
            case "swipe", "text", "ext":
                settle(); reset()
            default:
                break
            }
        }

        mutating func reset() { taps = []; attempt = nil }

        /// The last word, if nothing touched it since (else it's unclear what was meant).
        mutating func settle() {
            guard let p = pending else { return }
            pending = nil
            if p.back == 0 { finish(p, truth: p.sample.committed, kind: p.keptKind) } else { result.skipped += 1 }
        }

        mutating func finish(_ w: Word, truth: String, kind: String) {
            let s = w.sample
            result.samples.append(Sample(kind: kind, lang: s.lang, context: s.context, typed: s.typed, taps: s.taps,
                                         truth: truth, committed: s.committed, layout: s.layout, capitalizes: s.capitalizes))
            // Wrong letters noticed mid-word: the prefix before the first backspace.
            if let a = w.attempt, a.count >= 2 {
                let prefix = a.map(\.text).joined()
                if !truth.lowercased().hasPrefix(prefix.lowercased()) {
                    result.samples.append(Sample(kind: "partial", lang: s.lang, context: s.context, typed: prefix, taps: a,
                                                 truth: truth, committed: s.committed, layout: s.layout, capitalizes: s.capitalizes))
                }
            }
        }
    }

    /// Levenshtein distance with adjacent swaps (optimal string alignment).
    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var d = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { d[i][0] = i }
        for j in 0...b.count { d[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1) }
            }
        }
        return d[a.count][b.count]
    }
}
