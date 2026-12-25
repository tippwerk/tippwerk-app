import Foundation

/// Dictionary-based key boosting ("smart hit zones"): letters that continue the likely
/// words get a slightly larger touch area, so a tap on the border between two keys goes to the
/// one that makes a word.
extension SuggestedWords {
    /// Next-letter weights (0…1, best = 1) from the candidates that extend the typed word
    /// (plus contextual LM completions weighted higher, and 1-edit prefix fallback when a typo
    /// already occurred); at a word start, the first letters of the predicted words.
    public func nextLetterWeights() -> [String: Double] {
        guard !isGestureResult else { return [:] }
        let typed = isPrediction ? "" : typedWord.lowercased()
        let typedChars = Array(typed)
        var weights: [String: Double] = [:]

        // Context-aware LM completions get a strong boost so the keys that fit the current
        // sentence become gently more magnetic than out-of-context dictionary words.
        for (rank, word) in lmCompletionWords.prefix(4).enumerated() {
            let w = word.lowercased()
            let wChars = Array(w)
            guard wChars.count > typedChars.count else { continue }
            if typedChars.isEmpty || w.hasPrefix(typed) {
                weights[String(wChars[typedChars.count]), default: 0] += 2.0 / Double(rank + 1)
            } else if typedChars.count >= 2 && Self.prefixWithinOneEdit(typedChars, wChars) {
                weights[String(wChars[typedChars.count]), default: 0] += 1.0 / Double(rank + 1)
            }
        }

        for (rank, word) in candidates.prefix(12).enumerated() {
            let w = word.lowercased()
            let wChars = Array(w)
            guard wChars.count > typedChars.count else { continue }
            if w.hasPrefix(typed) {
                weights[String(wChars[typedChars.count]), default: 0] += 1.0 / Double(rank + 1)
            } else if rank < 3 && typedChars.count >= 2 && Self.prefixWithinOneEdit(typedChars, wChars) {
                weights[String(wChars[typedChars.count]), default: 0] += 0.5 / Double(rank + 1)
            }
        }
        guard let top = weights.values.max(), top > 0 else { return [:] }
        return weights.mapValues { $0 / top }
    }

    /// True if `typed` matches the prefix of `candidate` with at most 1 substitution or transposition.
    private static func prefixWithinOneEdit(_ typed: [Character], _ candidate: [Character]) -> Bool {
        let n = typed.count
        guard candidate.count > n else { return false }
        var diffs = 0
        var i = 0
        while i < n {
            if typed[i] != candidate[i] {
                if i + 1 < n && typed[i] == candidate[i + 1] && typed[i + 1] == candidate[i] {
                    diffs += 1
                    i += 2
                    continue
                }
                diffs += 1
                if diffs > 1 { return false }
            }
            i += 1
        }
        return diffs <= 1
    }
}

extension Rect {
    /// Distance from a point to this rectangle (0 inside).
    func distance(_ px: Double, _ py: Double) -> Double {
        let dx = max(x - px, 0, px - maxX), dy = max(y - py, 0, py - maxY)
        return (dx * dx + dy * dy).squareRoot()
    }
}

extension PlacedLayout {
    /// `key(at:)` with boosted letters: a neighbouring letter whose visible key is at most `reach`
    /// away wins if its boost outweighs the distance (score = distance − boost × reach).
    /// Taps inside the central 55% core of a key are never stolen, so deliberate taps on new
    /// words/names stay 100% accurate while sloppy edge taps snap to the intended letter.
    public func key(at x: Double, _ y: Double, boost: [String: Double], reach: Double) -> PlacedKey? {
        guard let base = key(at: x, y), base.spec.isLetter, !boost.isEmpty, reach > 0 else { return key(at: x, y) }
        // Protect the inner core of `base` so intentional centre taps are never hijacked.
        let coreInsetX = base.frame.width * 0.22
        let coreInsetY = base.frame.height * 0.22
        if x >= base.frame.x + coreInsetX && x <= base.frame.maxX - coreInsetX
            && y >= base.frame.y + coreInsetY && y <= base.frame.maxY - coreInsetY {
            return base
        }
        func letter(_ k: PlacedKey) -> String? {
            if case .character(let s) = k.spec.action { return s.lowercased() }
            return nil
        }
        var best = base
        var bestScore = base.frame.distance(x, y) - (letter(base).flatMap { boost[$0] } ?? 0) * reach
        for k in keys where k.spec.isLetter && k != base {
            let d = k.frame.distance(x, y)
            guard d < reach else { continue }
            let score = d - (letter(k).flatMap { boost[$0] } ?? 0) * reach
            if score < bestScore { best = k; bestScore = score }
        }
        return best
    }
}
