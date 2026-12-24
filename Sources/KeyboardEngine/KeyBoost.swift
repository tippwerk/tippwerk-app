import Foundation

/// Dictionary-based key boosting ("smart hit zones"): letters that continue the likely
/// words get a slightly larger touch area, so a tap on the border between two keys goes to the
/// one that makes a word.
extension SuggestedWords {
    /// Next-letter weights (0…1, best = 1) from the candidates that extend the typed word;
    /// at a word start, the first letters of the predicted words.
    public func nextLetterWeights() -> [String: Double] {
        guard !isGestureResult else { return [:] }
        let typed = isPrediction ? "" : typedWord.lowercased()
        var weights: [String: Double] = [:]
        for (rank, word) in candidates.prefix(12).enumerated() {
            let w = word.lowercased()
            guard w.count > typed.count, w.hasPrefix(typed) else { continue }
            let next = String(w[w.index(w.startIndex, offsetBy: typed.count)])
            weights[next, default: 0] += 1 / Double(rank + 1)
        }
        guard let top = weights.values.max(), top > 0 else { return [:] }
        return weights.mapValues { $0 / top }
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
