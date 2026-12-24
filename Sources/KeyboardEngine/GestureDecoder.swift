import Foundation

/// Clean-room bidirectional elastic swipe (gesture) decoder over AOSP dictionaries.
///
/// Combines:
/// 1. Uniform key-width coordinate space (zero X/Y aspect distortion across portrait, landscape,
///    split keyboards, or extra number/arrow rows).
/// 2. Compact `(startKey, endKey)` bucket index with packed deduplicated key sequences.
/// 3. Forward elastic monotonic Viterbi alignment (Word -> Path, tolerant to variable finger
///    speed and corner rounding).
/// 4. Uniform-scale SHARK2 location distance (preserves temporal order / direction reversals like
///    `das` vs `da` and `wir` vs `weiter`).
/// 5. Reverse polyline & salient turn coverage (unexplained loops or sharp corners penalize
///    candidates that don't visit those keys).
/// 6. Calibrated Bayesian unigram log-frequency prior + Occam key-count tiebreaker.
final class GestureDecoder {
    private static let sampleCount = 32
    /// Cap huge supplement dictionaries (e.g. 1.34M entries) while indexing primary dicts in full.
    private static let maxIndexedWords = 250_000

    private struct Entry {
        let word: String
        let freq: UInt8
        let keyOffset: Int32
        let keyCount: UInt8
        let pathLen: Float
    }

    private struct KeyBucket: Hashable {
        let startIdx: Int16
        let endIdx: Int16
    }

    private struct Index {
        /// Key centers in uniform key-width units (`px / keyW`).
        let keyCentersX: [Float]
        let keyCentersY: [Float]
        /// Uniform scale factor (median letter key width in keyboard pixels).
        let keyW: Float
        /// Contiguous packed deduplicated key-index sequences for all indexed entries.
        let keyPool: [Int16]
        let buckets: [KeyBucket: [Entry]]
    }

    private struct TurnPoint {
        let x: Float
        let y: Float
        let weight: Float
    }

    private struct CacheKey: Hashable {
        let dictId: ObjectIdentifier
        let generation: Int
        let layoutSig: Int
    }

    private var cache: [CacheKey: Index] = [:]

    func prewarm(dict: LatinDictionary, keyboard: KeyboardGeometry) {
        guard keyboard.width > 0, keyboard.height > 0 else { return }
        _ = index(for: dict, keyboard: keyboard)
    }

    /// Returns scored swipe candidates for `dict`, best first.
    /// Scores are scaled (`rawFloat * 100_000`) so relative gaps reflect geometric + frequency
    /// confidence for downstream `TransformerLM` re-ranking.
    func suggest(xs: [Int32], ys: [Int32], dict: LatinDictionary, keyboard: KeyboardGeometry,
                 weightForLocale: Float = 1.0, maxResults: Int = 18) -> [RawSuggestion] {
        let n = min(xs.count, ys.count)
        guard n >= 2, keyboard.width > 0, keyboard.height > 0 else { return [] }

        let index = self.index(for: dict, keyboard: keyboard)
        let invKW = 1.0 / index.keyW

        var rawX = [Float](repeating: 0, count: n)
        var rawY = [Float](repeating: 0, count: n)
        for i in 0..<n {
            rawX[i] = Float(xs[i]) * invKW
            rawY[i] = Float(ys[i]) * invKW
        }

        // Light 1-pass smoothing (endpoints preserved) to suppress touch digitizer micro-jitter.
        if n >= 3 {
            var smX = rawX
            var smY = rawY
            for i in 1..<(n - 1) {
                smX[i] = 0.2 * rawX[i - 1] + 0.6 * rawX[i] + 0.2 * rawX[i + 1]
                smY[i] = 0.2 * rawY[i - 1] + 0.6 * rawY[i] + 0.2 * rawY[i + 1]
            }
            rawX = smX
            rawY = smY
        }

        let T = Self.sampleCount
        let (px, py) = Self.resample(xs: rawX, ys: rawY, count: T)
        let swipeLen = Self.pathLength(xs: px, ys: py)
        let turns = Self.detectTurns(xs: px, ys: py)

        // Subsampled 16-point swipe trajectory for fast SHARK2 location distance & reverse coverage.
        let L = 16
        var subX = [Float](repeating: 0, count: L)
        var subY = [Float](repeating: 0, count: L)
        for i in 0..<L {
            let idx = (i * (T - 1)) / (L - 1)
            subX[i] = px[idx]
            subY[i] = py[idx]
        }

        // Start & end points (with 1-step-in forgiveness for touchdown/liftoff hooks).
        let sx0 = px[0], sy0 = py[0], sx1 = px[1], sy1 = py[1]
        let ex0 = px[T - 1], ey0 = py[T - 1], ex1 = px[T - 2], ey1 = py[T - 2]

        let startRadius: Float = 2.10
        let endRadius: Float = 2.35
        var nearStart: [(idx: Int16, dist: Float)] = []
        var nearEnd: [(idx: Int16, dist: Float)] = []
        let kCount = index.keyCentersX.count
        nearStart.reserveCapacity(16)
        nearEnd.reserveCapacity(16)

        for i in 0..<kCount {
            let cx = index.keyCentersX[i], cy = index.keyCentersY[i]
            let sd = min(hypotf(sx0 - cx, sy0 - cy), hypotf(sx1 - cx, sy1 - cy) + 0.14)
            if sd <= startRadius { nearStart.append((Int16(i), sd)) }

            let ed = min(hypotf(ex0 - cx, ey0 - cy), hypotf(ex1 - cx, ey1 - cy) + 0.14)
            if ed <= endRadius { nearEnd.append((Int16(i), ed)) }
        }

        // Distance matrix [kCount * T] from every key center to every resampled path point.
        var keyToPath = [Float](repeating: 0, count: kCount * T)
        for k in 0..<kCount {
            let cx = index.keyCentersX[k], cy = index.keyCentersY[k]
            let base = k * T
            for t in 0..<T {
                let dx = cx - px[t], dy = cy - py[t]
                keyToPath[base + t] = sqrtf(dx * dx + dy * dy)
            }
        }

        // Distance matrix [turns.count * kCount] from each salient turn to every key center.
        var turnToKey = [Float](repeating: 0, count: turns.count * kCount)
        for j in 0..<turns.count {
            let tx = turns[j].x, ty = turns[j].y
            let base = j * kCount
            for k in 0..<kCount {
                let dx = tx - index.keyCentersX[k], dy = ty - index.keyCentersY[k]
                turnToKey[base + k] = sqrtf(dx * dx + dy * dy)
            }
        }

        // Reusable scratch buffers (zero allocations in inner loop).
        var prevDP = [Float](repeating: 0, count: T)
        var currDP = [Float](repeating: 0, count: T)
        var cumSeg = [Float](repeating: 0, count: 25)

        var scored: [(word: String, score: Float)] = []
        scored.reserveCapacity(128)
        var bestRawScore: Float = -10.0

        let keyPool = index.keyPool
        let kcx = index.keyCentersX
        let kcy = index.keyCentersY

        for (si, startDist) in nearStart {
            for (ei, endDist) in nearEnd {
                guard let entries = index.buckets[KeyBucket(startIdx: si, endIdx: ei)] else { continue }
                let endpointCost = startDist * 1.45 + endDist * 1.30

                for e in entries {
                    let tLen = e.pathLen
                    // Fast length prune.
                    if swipeLen > tLen * 1.75 + 2.4 || tLen > swipeLen * 2.15 + 3.0 { continue }

                    let freqPrior = (Float(e.freq) / 255.0) * 1.55
                    // Upper-bound prune using just endpoint cost + frequency prior.
                    if (4.5 - endpointCost + freqPrior) < bestRawScore - 3.6 { continue }

                    let m = Int(e.keyCount)
                    let kOff = Int(e.keyOffset)

                    // 1) Forward elastic monotonic Viterbi alignment (Word -> Path):
                    //    Requires each intermediate key to occur at a strictly non-decreasing point
                    //    along the swipe path, with worst-key penalty so stray letters cannot hide
                    //    in the mean.
                    var fwdErr: Float = 0
                    if m > 2 {
                        let k0Base = Int(keyPool[kOff]) * T
                        prevDP[0] = keyToPath[k0Base]
                        for t in 1..<T {
                            let lagPen = Float(t) * 0.28
                            prevDP[t] = min(prevDP[t - 1], keyToPath[k0Base + t] + lagPen)
                        }
                        var worstKeyMin: Float = 0
                        for r in 1..<(m - 1) {
                            let krBase = Int(keyPool[kOff + r]) * T
                            var runMin = Float.greatestFiniteMagnitude
                            var keyBest = Float.greatestFiniteMagnitude
                            for t in 0..<T {
                                let d = keyToPath[krBase + t]
                                if d < keyBest { keyBest = d }
                                let p = prevDP[t]
                                if p < runMin { runMin = p }
                                currDP[t] = runMin + d
                            }
                            if keyBest > worstKeyMin { worstKeyMin = keyBest }
                            swap(&prevDP, &currDP)
                        }
                        var bestInterior = Float.greatestFiniteMagnitude
                        for t in 0..<T {
                            let v = prevDP[t]
                            if v < bestInterior { bestInterior = v }
                        }
                        let meanInterior = max(0, bestInterior - keyToPath[k0Base]) / Float(m - 2)
                        fwdErr = meanInterior + max(0, worstKeyMin - 0.85) * 0.45
                        if (4.5 - endpointCost - fwdErr * 1.30 + freqPrior) < bestRawScore - 3.0 { continue }
                    }

                    // 2) Uniform-scale SHARK2 location distance (16 points):
                    //    Captures temporal ordering and reversals (e.g. `das` vs `da`, `wir` vs `weiter`).
                    var locDist: Float = 0
                    if m == 1 {
                        let ki = Int(keyPool[kOff])
                        let cx = kcx[ki], cy = kcy[ki]
                        for i in 0..<L {
                            locDist += hypotf(subX[i] - cx, subY[i] - cy)
                        }
                        locDist /= Float(L)
                    } else {
                        cumSeg[0] = 0
                        var ax = kcx[Int(keyPool[kOff])], ay = kcy[Int(keyPool[kOff])]
                        for r in 1..<m {
                            let ki = Int(keyPool[kOff + r])
                            let bx = kcx[ki], by = kcy[ki]
                            cumSeg[r] = cumSeg[r - 1] + hypotf(bx - ax, by - ay)
                            ax = bx; ay = by
                        }
                        let totalSeg = cumSeg[m - 1]
                        if totalSeg < 1e-5 {
                            let cx = kcx[Int(keyPool[kOff])], cy = kcy[Int(keyPool[kOff])]
                            for i in 0..<L { locDist += hypotf(subX[i] - cx, subY[i] - cy) }
                            locDist /= Float(L)
                        } else {
                            var seg = 0
                            for i in 0..<L {
                                let target = totalSeg * Float(i) / Float(L - 1)
                                while seg + 1 < m - 1 && cumSeg[seg + 1] < target { seg += 1 }
                                let segLen = cumSeg[seg + 1] - cumSeg[seg]
                                let frac = segLen > 1e-6 ? min(max((target - cumSeg[seg]) / segLen, 0), 1) : 0
                                let ka = Int(keyPool[kOff + seg])
                                let kb = Int(keyPool[kOff + seg + 1])
                                let tx = kcx[ka] + (kcx[kb] - kcx[ka]) * frac
                                let ty = kcy[ka] + (kcy[kb] - kcy[ka]) * frac
                                locDist += hypotf(subX[i] - tx, subY[i] - ty)
                            }
                            locDist /= Float(L)
                        }
                    }

                    // 3) Reverse polyline coverage (Path -> Word):
                    //    Every sample along the user's swipe should lie close to the word's polyline.
                    var revSum: Float = 0
                    var revMax: Float = 0
                    for s in 0..<L {
                        let sx = subX[s], sy = subY[s]
                        var bestSq = Float.greatestFiniteMagnitude
                        if m == 1 {
                            let ki = Int(keyPool[kOff])
                            let dx = sx - kcx[ki], dy = sy - kcy[ki]
                            bestSq = dx * dx + dy * dy
                        } else {
                            var ax = kcx[Int(keyPool[kOff])], ay = kcy[Int(keyPool[kOff])]
                            for r in 1..<m {
                                let ki = Int(keyPool[kOff + r])
                                let bx = kcx[ki], by = kcy[ki]
                                let dSq = Self.pointToSegmentDistSq(px: sx, py: sy, ax: ax, ay: ay, bx: bx, by: by)
                                if dSq < bestSq { bestSq = dSq }
                                ax = bx; ay = by
                            }
                        }
                        let d = sqrtf(bestSq)
                        revSum += d
                        if d > revMax { revMax = d }
                    }
                    let revErr = (revSum / Float(L)) + max(0, revMax - 1.15) * 0.55

                    // 4) Salient turn coverage:
                    //    Sharp turns in the swipe must be explained by a vertex (key) of the word.
                    var turnErr: Float = 0
                    if !turns.isEmpty {
                        for j in 0..<turns.count {
                            let tBase = j * kCount
                            var best = Float.greatestFiniteMagnitude
                            for r in 0..<m {
                                let d = turnToKey[tBase + Int(keyPool[kOff + r])]
                                if d < best { best = d }
                            }
                            if best > 0.45 {
                                turnErr += turns[j].weight * (best - 0.45)
                            }
                        }
                        turnErr /= Float(turns.count)
                    }

                    // 5) Path length fit (accounting for ~11% natural corner cutting).
                    let cutFactor: Float = m >= 4 ? 0.89 : (m == 3 ? 0.94 : 0.98)
                    let expectedLen = tLen * cutFactor
                    let absLenDiff = abs(swipeLen - expectedLen)
                    let relLenDiff = absLenDiff / max(expectedLen, 1.4)
                    let lenErr = relLenDiff * 0.70 + absLenDiff * 0.12

                    // 6) Mild Occam key-count penalty prevents incidental pass-through letters
                    //    (`dankte` over `danke`, `weiter` over `wir`) when geometry is tied.
                    let complexityPen = Float(max(m - 2, 0)) * 0.085

                    let geomCost = endpointCost
                        + fwdErr * 1.25
                        + locDist * 0.75
                        + revErr * 1.10
                        + turnErr * 1.15
                        + lenErr
                        + complexityPen
                    let rawScore = (4.5 - geomCost + freqPrior) * weightForLocale

                    if rawScore > bestRawScore { bestRawScore = rawScore }
                    if rawScore > -2.5 {
                        scored.append((e.word, rawScore))
                    }
                }
            }
        }

        scored.sort { $0.score > $1.score }
        return scored.prefix(maxResults).map {
            let clamped = min(max($0.score, -100), 100)
            return RawSuggestion(word: $0.word, score: Int32((clamped * 100_000).rounded()),
                                 kindAndFlags: SuggestionKind.correction)
        }
    }

    private func index(for dict: LatinDictionary, keyboard: KeyboardGeometry) -> Index {
        var hasher = Hasher()
        hasher.combine(keyboard.width)
        hasher.combine(keyboard.height)
        hasher.combine(keyboard.keys.count)
        for k in keyboard.keys {
            hasher.combine(k.code); hasher.combine(k.x); hasher.combine(k.y)
        }
        let key = CacheKey(dictId: ObjectIdentifier(dict), generation: dict.generation,
                           layoutSig: hasher.finalize())
        if let existing = cache[key] { return existing }

        var letterWidths: [Float] = []
        letterWidths.reserveCapacity(keyboard.keys.count)
        for k in keyboard.keys {
            if let scalar = Unicode.Scalar(UInt32(bitPattern: k.code)),
               CharacterSet.letters.contains(scalar), k.width > 0 {
                letterWidths.append(Float(k.width))
            }
        }
        let keyW: Float
        if !letterWidths.isEmpty {
            letterWidths.sort()
            keyW = max(letterWidths[letterWidths.count / 2], 1)
        } else {
            keyW = max(Float(keyboard.width) / 10.0, 1)
        }
        let invKW = 1.0 / keyW

        var keyCentersX: [Float] = []
        var keyCentersY: [Float] = []
        keyCentersX.reserveCapacity(keyboard.keys.count)
        keyCentersY.reserveCapacity(keyboard.keys.count)
        var charToIdx: [Character: Int16] = [:]

        for k in keyboard.keys {
            guard let scalar = Unicode.Scalar(UInt32(bitPattern: k.code)) else { continue }
            let ch = Character(scalar)
            let cx = (Float(k.x) + Float(k.width) * 0.5) * invKW
            let cy = (Float(k.y) + Float(k.height) * 0.5) * invKW
            let idx = Int16(keyCentersX.count)
            keyCentersX.append(cx)
            keyCentersY.append(cy)
            charToIdx[ch] = idx
            for l in String(ch).lowercased() {
                if charToIdx[l] == nil { charToIdx[l] = idx }
            }
        }

        func keyIndex(for ch: Character) -> Int16? {
            if let i = charToIdx[ch] { return i }
            let lower = String(ch).lowercased()
            if let f = lower.first, let i = charToIdx[f] { return i }
            let folded = lower.folding(options: [.diacriticInsensitive], locale: nil)
            if let f = folded.first, let i = charToIdx[f] { return i }
            return nil
        }

        var words = dict.allWords()
        let needsFilter = words.count > Self.maxIndexedWords
        var keyPool: [Int16] = []
        keyPool.reserveCapacity(min(words.count, Self.maxIndexedWords) * 7)
        var buckets: [KeyBucket: [Entry]] = [:]
        buckets.reserveCapacity(512)

        var tmpKeys: [Int16] = []
        tmpKeys.reserveCapacity(24)

        for w in words {
            guard w.count >= 2, w.count <= 24 else { continue }
            let p = dict.probability(of: w)
            if needsFilter && p < 45 { continue }
            guard p >= 1 else { continue }

            tmpKeys.removeAll(keepingCapacity: true)
            var lastIdx: Int16 = -1
            var ok = true
            for ch in w {
                guard let ki = keyIndex(for: ch) else { ok = false; break }
                if ki == lastIdx { continue } // collapse consecutive identical keys ("ll")
                lastIdx = ki
                tmpKeys.append(ki)
            }
            guard ok, !tmpKeys.isEmpty else { continue }

            let firstIdx = tmpKeys[0]
            let endIdx = tmpKeys[tmpKeys.count - 1]

            var tLen: Float = 0
            if tmpKeys.count >= 2 {
                var ax = keyCentersX[Int(tmpKeys[0])], ay = keyCentersY[Int(tmpKeys[0])]
                for r in 1..<tmpKeys.count {
                    let ki = Int(tmpKeys[r])
                    let bx = keyCentersX[ki], by = keyCentersY[ki]
                    tLen += hypotf(bx - ax, by - ay)
                    ax = bx; ay = by
                }
            }

            let offset = Int32(keyPool.count)
            keyPool.append(contentsOf: tmpKeys)
            let entry = Entry(
                word: w,
                freq: UInt8(min(max(p, 0), 255)),
                keyOffset: offset,
                keyCount: UInt8(min(tmpKeys.count, 255)),
                pathLen: tLen
            )
            buckets[KeyBucket(startIdx: firstIdx, endIdx: endIdx), default: []].append(entry)
        }

        words.removeAll()
        let idx = Index(
            keyCentersX: keyCentersX,
            keyCentersY: keyCentersY,
            keyW: keyW,
            keyPool: keyPool,
            buckets: buckets
        )
        if cache.count >= 8 { cache.removeAll() }
        cache[key] = idx
        return idx
    }

    @inline(__always)
    private static func pointToSegmentDistSq(px: Float, py: Float, ax: Float, ay: Float, bx: Float, by: Float) -> Float {
        let abx = bx - ax, aby = by - ay
        let apx = px - ax, apy = py - ay
        let abLenSq = abx * abx + aby * aby
        if abLenSq < 1e-8 {
            return apx * apx + apy * apy
        }
        let t = min(max((apx * abx + apy * aby) / abLenSq, 0), 1)
        let cx = ax + abx * t - px
        let cy = ay + aby * t - py
        return cx * cx + cy * cy
    }

    private static func pathLength(xs: [Float], ys: [Float]) -> Float {
        var total: Float = 0
        for i in 1..<xs.count {
            total += hypotf(xs[i] - xs[i - 1], ys[i] - ys[i - 1])
        }
        return total
    }

    /// Detects salient interior direction-change points (corners/reversals) along the resampled path.
    private static func detectTurns(xs: [Float], ys: [Float]) -> [TurnPoint] {
        let n = xs.count
        guard n >= 7 else { return [] }
        let stride = 2
        var angles = [Float](repeating: 0, count: n)
        for i in stride..<(n - stride) {
            let v1x = xs[i] - xs[i - stride], v1y = ys[i] - ys[i - stride]
            let v2x = xs[i + stride] - xs[i], v2y = ys[i + stride] - ys[i]
            let n1 = hypotf(v1x, v1y), n2 = hypotf(v2x, v2y)
            guard n1 > 0.12, n2 > 0.12 else { continue }
            let cosA = min(max((v1x * v2x + v1y * v2y) / (n1 * n2), -1), 1)
            angles[i] = acosf(cosA)
        }
        var turns: [TurnPoint] = []
        turns.reserveCapacity(10)
        for i in stride..<(n - stride) {
            let a = angles[i]
            guard a > 0.55 else { continue }
            if a >= angles[i - 1] && a > angles[i + 1]
                && (i - 2 < 0 || a >= angles[i - 2])
                && (i + 2 >= n || a >= angles[i + 2]) {
                let w = min(a / Float.pi, 1.0)
                turns.append(TurnPoint(x: xs[i], y: ys[i], weight: w))
            }
        }
        return turns
    }

    /// Resamples a polyline into `count` equidistant points along its arc length.
    private static func resample(xs: [Float], ys: [Float], count: Int) -> ([Float], [Float]) {
        let m = xs.count
        var cum = [Float](repeating: 0, count: m)
        for i in 1..<m {
            cum[i] = cum[i - 1] + hypotf(xs[i] - xs[i - 1], ys[i] - ys[i - 1])
        }
        let total = cum[m - 1]
        if total < 1e-6 {
            return ([Float](repeating: xs[0], count: count), [Float](repeating: ys[0], count: count))
        }
        var outX = [Float](repeating: 0, count: count)
        var outY = [Float](repeating: 0, count: count)
        var seg = 0
        for i in 0..<count {
            let target = total * Float(i) / Float(count - 1)
            while seg + 1 < m - 1 && cum[seg + 1] < target { seg += 1 }
            let segLen = cum[seg + 1] - cum[seg]
            let t = segLen > 1e-6 ? min(max((target - cum[seg]) / segLen, 0), 1) : 0
            outX[i] = xs[seg] + (xs[seg + 1] - xs[seg]) * t
            outY[i] = ys[seg] + (ys[seg + 1] - ys[seg]) * t
        }
        return (outX, outY)
    }
}
