import Foundation

/// Typed letters as weighted mixes of the keys near each touch point, for the LM's in-model
/// correction (models fine-tuned with `scripts/typo_noise.py` key mixes). Must match
/// `typo_noise.key_mix`: Gaussian in key units, the `keys` nearest keys, weights below `floor` dropped.
public enum KeyMix {
    public static let alphabet: [Character] = Array("abcdefghijklmnopqrstuvwxyzäöüß")
    static let index: [Character: Int] = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($1, $0) })
    public static var keys = 4
    public static var floor: Float = 0.03

    /// Precomputed per-layout letter key centres & median key size (cached on `KeyboardGeometry`).
    struct LayoutCache {
        let centres: [(index: Int, cx: Float, cy: Float)]
        let presentMask: UInt32 // bit `i` set if `alphabet[i]` has a key on this layout
        let invUnitW: Float
        let invUnitH: Float
    }

    static func buildLayoutCache(for keyboard: KeyboardGeometry) -> LayoutCache {
        var centres: [(Int, Float, Float)] = []
        centres.reserveCapacity(alphabet.count)
        var mask: UInt32 = 0
        var widths: [Float] = []
        var heights: [Float] = []
        widths.reserveCapacity(alphabet.count)
        heights.reserveCapacity(alphabet.count)
        for k in keyboard.keys {
            guard let u = Unicode.Scalar(UInt32(k.code)), let i = index[Character(u)] else { continue }
            centres.append((i, Float(k.x) + Float(k.width) / 2, Float(k.y) + Float(k.height) / 2))
            mask |= (1 << UInt32(i))
            widths.append(Float(k.width))
            heights.append(Float(k.height))
        }
        let unitW = widths.isEmpty ? 1 : median(widths)
        let unitH = heights.isEmpty ? 1 : median(heights)
        return LayoutCache(centres: centres, presentMask: mask,
                           invUnitW: unitW > 0 ? 1 / unitW : 0,
                           invUnitH: unitH > 0 ? 1 / unitH : 0)
    }

    /// Fast Unicode scalar -> KeyMix alphabet index (0..<30) without String allocations.
    @inline(__always)
    private static func alphabetIndex(for cp: Int32) -> Int? {
        if cp >= 0x61 && cp <= 0x7A { return Int(cp - 0x61) }        // a..z
        if cp >= 0x41 && cp <= 0x5A { return Int(cp - 0x41) }        // A..Z
        switch cp {
        case 0xE4, 0xC4: return 26 // ä Ä
        case 0xF6, 0xD6: return 27 // ö Ö
        case 0xFC, 0xDC: return 28 // ü Ü
        case 0xDF: return 29       // ß
        default: return nil
        }
    }

    /// Per typed letter the weights over `alphabet`, or nil if a letter is outside it.
    /// Letters without a touch point (or without a key, like long-pressed ß) are one-hot.
    public static func weights(composer: WordComposer, count: Int, keyboard: KeyboardGeometry?,
                               sigma: Float) -> [[Float]]? {
        let cps = composer.codePoints
        guard count > 0, cps.count >= count else { return nil }
        let cache = keyboard?.keyMixGeometry
        let invTwo = -1.0 / (2 * sigma * sigma)
        let topK = keys
        var out: [[Float]] = []
        out.reserveCapacity(count)
        var near = [(Int, Float)]()
        near.reserveCapacity(topK + 1)

        for j in 0..<count {
            guard let typed = alphabetIndex(for: cps[j]) else { return nil }
            var row = [Float](repeating: 0, count: alphabet.count)
            let x = composer.xs[j], y = composer.ys[j]
            guard let cache, !cache.centres.isEmpty, x >= 0, y >= 0,
                  cache.invUnitW > 0, cache.invUnitH > 0,
                  (cache.presentMask & (1 << UInt32(typed))) != 0 else {
                row[typed] = 1
                out.append(row)
                continue
            }
            let px = Float(x), py = Float(y)
            let invW = cache.invUnitW, invH = cache.invUnitH
            near.removeAll(keepingCapacity: true)
            // Keep top-K nearest keys in a tiny sorted insertion array (no full 30-element sort!).
            for c in cache.centres {
                let dx = (c.cx - px) * invW, dy = (c.cy - py) * invH
                let w = expf((dx * dx + dy * dy) * invTwo)
                if near.count < topK || w > near[near.count - 1].1 {
                    if near.count < topK { near.append((c.index, w)) }
                    else { near[topK - 1] = (c.index, w) }
                    var k = near.count - 1
                    while k > 0 && near[k].1 > near[k - 1].1 {
                        near.swapAt(k, k - 1)
                        k -= 1
                    }
                }
            }
            var total: Float = 0
            for item in near { total += item.1 }
            guard total > 0 else { row[typed] = 1; out.append(row); continue }
            let minW = floor * total
            var keptTotal: Float = 0
            for item in near where item.1 >= minW { keptTotal += item.1 }
            guard keptTotal > 0 else { row[typed] = 1; out.append(row); continue }
            let invKept = 1.0 / keptTotal
            for item in near where item.1 >= minW { row[item.0] += item.1 * invKept }
            out.append(row)
        }
        return out
    }

    private static func median(_ v: [Float]) -> Float {
        let s = v.sorted()
        return s[s.count / 2]
    }
}
