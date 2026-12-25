import Foundation

/// Offline post-processor for dictated transcripts that restores the user's preferred spelling
/// of personal words, names, and domain terms using exact matching, adjacent-word merging
/// ("Tipp Werk" -> "Tippwerk"), and phonetic + edit-distance matching (Cologne Phonetics for
/// German, consonant-skeleton phonetics for English).
public enum VoiceVocabularyCorrector {
    /// Corrects `transcript` against `personalWords` (exact preferred casing preserved).
    /// - Parameters:
    ///   - transcript: Raw text produced by the speech recognizer.
    ///   - personalWords: User's personal dictionary words (e.g. names, brands, jargon).
    ///   - language: ISO language code ("de", "en", …).
    ///   - isCommonWord: Returns `true` for high-frequency standard words that must not be
    ///     overwritten by a merely phonetically similar personal word (exact case-insensitive
    ///     matches still apply).
    public static func apply(
        to transcript: String,
        personalWords: [String],
        language: String,
        isCommonWord: (String) -> Bool = { _ in false }
    ) -> String {
        guard !transcript.isEmpty else { return transcript }
        // Deduplicate personal words (keep first spelling, require >= 3 chars).
        var seen = Set<String>()
        var entries: [Entry] = []
        entries.reserveCapacity(personalWords.count)
        for raw in personalWords {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3, !trimmed.contains(" ") else { continue }
            let lower = trimmed.lowercased()
            guard seen.insert(lower).inserted else { continue }
            entries.append(Entry(
                word: trimmed,
                lower: lower,
                phonetic: phoneticKey(lower, language: language),
                collapsed: collapseForDistance(lower)
            ))
        }
        guard !entries.isEmpty else { return transcript }

        var byLower: [String: Entry] = [:]
        byLower.reserveCapacity(entries.count)
        var byPhonetic: [String: [Entry]] = [:]
        for e in entries {
            byLower[e.lower] = e
            if !e.phonetic.isEmpty {
                byPhonetic[e.phonetic, default: []].append(e)
            }
        }

        // Split into whitespace-delimited chunks while preserving exact whitespace separators.
        let segments = splitKeepingWhitespace(transcript)
        var words: [WordSegment] = []
        for seg in segments {
            words.append(WordSegment(raw: seg.text, isSpace: seg.isSpace))
        }

        // Pass 1: adjacent-word merge ("Tipp Werk" -> "Tippwerk", "Tip Werk" -> "Tippwerk").
        var merged: [WordSegment] = []
        merged.reserveCapacity(words.count)
        var i = 0
        while i < words.count {
            if !words[i].isSpace,
               i + 2 < words.count,
               words[i + 1].isSpace, words[i + 1].raw == " ",
               !words[i + 2].isSpace {
                let first = stripPunctuation(words[i].raw)
                let second = stripPunctuation(words[i + 2].raw)
                // Only merge when there is no punctuation stuck between the two words.
                if first.trailing.isEmpty && second.leading.isEmpty,
                   !first.core.isEmpty && !second.core.isEmpty {
                    let joinedLower = (first.core + second.core).lowercased()
                    let hyphenLower = (first.core + "-" + second.core).lowercased()
                    if let hit = byLower[joinedLower] ?? byLower[hyphenLower] {
                        merged.append(WordSegment(raw: first.leading + hit.word + second.trailing, isSpace: false))
                        i += 3
                        continue
                    }
                    let joinedPhon = phoneticKey(joinedLower, language: language)
                    if let hit = bestPhoneticMatch(
                        for: joinedLower,
                        phonetic: joinedPhon,
                        candidates: byPhonetic[joinedPhon],
                        maxDistance: 1
                    ) {
                        merged.append(WordSegment(raw: first.leading + hit.word + second.trailing, isSpace: false))
                        i += 3
                        continue
                    }
                }
            }
            merged.append(words[i])
            i += 1
        }

        // Pass 2: single-word exact & phonetic correction.
        var out = String()
        out.reserveCapacity(transcript.count + 16)
        for seg in merged {
            if seg.isSpace {
                out.append(seg.raw)
                continue
            }
            let parts = stripPunctuation(seg.raw)
            guard parts.core.count >= 3 else {
                out.append(seg.raw)
                continue
            }
            let lower = parts.core.lowercased()
            // 1. Exact case-insensitive hit -> enforce user's preferred casing.
            if let exact = byLower[lower] {
                out.append(parts.leading)
                out.append(exact.word)
                out.append(parts.trailing)
                continue
            }
            // 2. Phonetic + edit-distance hit (skip common everyday words).
            if !isCommonWord(lower) {
                let phon = phoneticKey(lower, language: language)
                let maxDist = lower.count >= 5 ? 2 : 1
                if let hit = bestPhoneticMatch(
                    for: lower,
                    phonetic: phon,
                    candidates: byPhonetic[phon],
                    maxDistance: maxDist
                ) {
                    out.append(parts.leading)
                    out.append(hit.word)
                    out.append(parts.trailing)
                    continue
                }
            }
            out.append(seg.raw)
        }
        return out
    }

    // MARK: - Phonetics

    /// Computes a language-appropriate phonetic key for matching homophones and near-homophones.
    public static func phoneticKey(_ word: String, language: String) -> String {
        if language == "de" {
            return colognePhonetics(word)
        }
        return englishPhonetics(word)
    }

    /// Hans Joachim Postel's Cologne Phonetics (Kölner Phonetik) for German names and words.
    public static func colognePhonetics(_ raw: String) -> String {
        let normalized = normalizeForPhonetics(raw)
        let chars = Array(normalized)
        guard !chars.isEmpty else { return "" }
        var digits: [Character] = []
        digits.reserveCapacity(chars.count)

        for i in chars.indices {
            let c = chars[i]
            let prev: Character? = i > 0 ? chars[i - 1] : nil
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            switch c {
            case "a", "e", "i", "j", "o", "u", "y":
                digits.append("0")
            case "h":
                continue
            case "b":
                digits.append("1")
            case "p":
                digits.append(next == "h" ? "3" : "1")
            case "d", "t":
                if let next, next == "c" || next == "s" || next == "z" {
                    digits.append("8")
                } else {
                    digits.append("2")
                }
            case "f", "v", "w":
                digits.append("3")
            case "g", "k", "q":
                digits.append("4")
            case "c":
                if i == 0 {
                    if let next, "ahkloqrux".contains(next) {
                        digits.append("4")
                    } else {
                        digits.append("8")
                    }
                } else if prev == "s" || prev == "z" {
                    digits.append("8")
                } else if let next, "ahkoqux".contains(next) {
                    digits.append("4")
                } else {
                    digits.append("8")
                }
            case "x":
                if prev == "c" || prev == "k" || prev == "q" {
                    digits.append("8")
                } else {
                    digits.append("4")
                    digits.append("8")
                }
            case "l":
                digits.append("5")
            case "m", "n":
                digits.append("6")
            case "r":
                digits.append("7")
            case "s", "z":
                digits.append("8")
            default:
                continue
            }
        }

        // Collapse consecutive identical codes, then drop non-leading 0s.
        var out: [Character] = []
        out.reserveCapacity(digits.count)
        var last: Character?
        for d in digits {
            if d == last { continue }
            last = d
            if d == "0" && !out.isEmpty { continue }
            out.append(d)
        }
        return String(out)
    }

    /// Lightweight consonant-skeleton phonetic key for English and other Latin-script languages.
    public static func englishPhonetics(_ raw: String) -> String {
        let s = normalizeForPhonetics(raw)
        let chars = Array(s)
        guard !chars.isEmpty else { return "" }
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            let mapped: Character?
            if c == "p" && next == "h" {
                mapped = "f"; i += 2
            } else if c == "c" && next == "k" {
                mapped = "k"; i += 2
            } else if c == "c" && next == "h" {
                mapped = "x"; i += 2
            } else if c == "s" && next == "h" {
                mapped = "x"; i += 2
            } else if c == "t" && next == "h" {
                mapped = "0"; i += 2
            } else if c == "c" {
                mapped = (next == "e" || next == "i" || next == "y") ? "s" : "k"
                i += 1
            } else if c == "q" {
                mapped = "k"; i += 1
            } else if c == "z" {
                mapped = "s"; i += 1
            } else if c == "w" || c == "h" {
                mapped = (i == 0) ? c : nil; i += 1
            } else if "aeiouy".contains(c) {
                mapped = (i == 0) ? "a" : nil; i += 1
            } else if c.isASCII && c.isLetter {
                mapped = c; i += 1
            } else {
                mapped = nil; i += 1
            }
            if let m = mapped, out.last != m {
                out.append(m)
            }
        }
        return String(out)
    }

    // MARK: - Helpers

    private struct Entry {
        let word: String
        let lower: String
        let phonetic: String
        let collapsed: String
    }

    private struct WordSegment {
        let raw: String
        let isSpace: Bool
    }

    /// Normalizes common multi-letter sound spellings (`ph`->`f`, `ck`->`k`, doubled letters)
    /// so genuine phonetic variants like `Filip`/`Phillip` or `Matias`/`Matthias` aren't
    /// penalized by raw character-length differences.
    private static func collapseForDistance(_ lower: String) -> String {
        let s = lower
            .replacingOccurrences(of: "ph", with: "f")
            .replacingOccurrences(of: "ck", with: "k")
            .replacingOccurrences(of: "ß", with: "s")
        var out = String()
        out.reserveCapacity(s.count)
        for c in s where out.last != c {
            out.append(c)
        }
        return out
    }

    private static func bestPhoneticMatch(
        for lower: String,
        phonetic: String,
        candidates: [Entry]?,
        maxDistance: Int
    ) -> Entry? {
        guard !phonetic.isEmpty, let candidates, !candidates.isEmpty else { return nil }
        let collapsed = collapseForDistance(lower)
        var best: Entry?
        var bestDist = Int.max
        var tie = false
        for c in candidates {
            // Length guard avoids matching wildly different word lengths with the same short code.
            guard abs(c.collapsed.count - collapsed.count) <= maxDistance else { continue }
            let d = damerauLevenshtein(collapsed, c.collapsed, maxDistance: maxDistance)
            guard d <= maxDistance else { continue }
            if d < bestDist {
                bestDist = d
                best = c
                tie = false
            } else if d == bestDist {
                tie = true
            }
        }
        // Only apply when unambiguous.
        return tie ? nil : best
    }

    private static func normalizeForPhonetics(_ raw: String) -> String {
        var out = String()
        out.reserveCapacity(raw.count + 2)
        for ch in raw.lowercased() {
            switch ch {
            case "ä": out.append("a")
            case "ö": out.append("o")
            case "ü": out.append("u")
            case "ß": out.append("ss")
            default:
                if ch.isASCII && ch.isLetter {
                    out.append(ch)
                } else {
                    let folded = String(ch).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                    for fc in folded where fc.isASCII && fc.isLetter { out.append(fc) }
                }
            }
        }
        return out
    }

    private static func splitKeepingWhitespace(_ s: String) -> [(text: String, isSpace: Bool)] {
        var out: [(String, Bool)] = []
        var cur = String()
        var curSpace: Bool?
        for c in s {
            let sp = c.isWhitespace
            if let cs = curSpace, cs != sp {
                out.append((cur, cs))
                cur = String(c)
                curSpace = sp
            } else {
                cur.append(c)
                curSpace = sp
            }
        }
        if let cs = curSpace, !cur.isEmpty { out.append((cur, cs)) }
        return out
    }

    private static func stripPunctuation(_ token: String) -> (leading: String, core: String, trailing: String) {
        let chars = Array(token)
        var start = 0
        while start < chars.count && !isCoreChar(chars[start]) { start += 1 }
        var end = chars.count
        while end > start && !isCoreChar(chars[end - 1]) { end -= 1 }
        return (
            String(chars[0..<start]),
            String(chars[start..<end]),
            String(chars[end..<chars.count])
        )
    }

    private static func isCoreChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "-" || c == "'" || c == "’"
    }

    /// Optimal string alignment (Damerau-Levenshtein) distance, early-exiting past `maxDistance`.
    static func damerauLevenshtein(_ a: String, _ b: String, maxDistance: Int) -> Int {
        let s = Array(a), t = Array(b)
        let n = s.count, m = t.count
        if abs(n - m) > maxDistance { return maxDistance + 1 }
        if n == 0 { return m }
        if m == 0 { return n }
        var prev2 = [Int](repeating: 0, count: m + 1)
        var prev = Array(0...m)
        var cur = [Int](repeating: 0, count: m + 1)
        for i in 1...n {
            cur[0] = i
            var rowMin = cur[0]
            for j in 1...m {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                var val = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
                if i > 1 && j > 1 && s[i - 1] == t[j - 2] && s[i - 2] == t[j - 1] {
                    val = min(val, prev2[j - 2] + 1)
                }
                cur[j] = val
                if val < rowMin { rowMin = val }
            }
            if rowMin > maxDistance { return maxDistance + 1 }
            swap(&prev2, &prev)
            swap(&prev, &cur)
        }
        return prev[m]
    }
}
