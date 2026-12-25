import CoreML
import Foundation

/// Layout- and language-agnostic neural swipe decoder powered by Apple CoreML.
///
/// Runs `TippwerkSwipe` (a compact ~1.5 MB FP16 Conformer-lite + Spatial-RBF CTC encoder) to
/// produce per-timestep log-probabilities over `[blank, key_0 ... key_{K-1}]` for ANY keyboard
/// layout (DE QWERTZ with ä/ö/ü, EN QWERTY, FR AZERTY, ES, split keyboard, portrait/landscape,
/// with or without number/arrow rows), then runs exact dictionary-constrained CTC prefix beam
/// search over a compact flat key-trie.
public final class NeuralSwipeDecoder {
    private static let tSteps = 64
    private static let maxKeys = 48
    private static let beamWidth = 48
    private static let maxActiveKeysPerFrame = 8
    /// Default cap on indexed dictionary words to keep iOS Jetsam RAM ultra-low (~5 MB/trie)
    /// while covering > 99.9% of everyday vocabulary uniformly across the entire alphabet.
    public static let defaultMaxWords = 95_000

    private let model: MLModel
    /// Number of input channels expected by the loaded CoreML model (8 for v1, 10 for v2 with timing).
    private let inputChannels: Int
    /// Reusable pre-allocated CoreML input buffers & provider (engine queue is serial, so zero per-swipe allocs).
    private let trajArray: MLMultiArray
    private let keysArray: MLMultiArray
    private let maskArray: MLMultiArray
    private let inputProvider: MLDictionaryFeatureProvider

    // MARK: - Compact Bit-Packed UTF-8 Arena Key-Trie

    /// 4-byte packed edge: top 6 bits = keyIdx (0..<48), bottom 26 bits = child node index.
    private struct PackedEdge {
        let raw: UInt32
        @inline(__always) var keyIdx: UInt8 { UInt8(raw >> 26) }
        @inline(__always) var child: Int32 { Int32(raw & 0x03FF_FFFF) }
        @inline(__always) init(keyIdx: UInt8, child: Int32) {
            self.raw = (UInt32(keyIdx) << 26) | UInt32(bitPattern: child)
        }
    }

    /// 12-byte packed trie node (down from 16 bytes).
    private struct TrieNode {
        var edgeOffset: UInt32
        var wordOffset: UInt32
        var lastKey: Int8        // -1 for root, else 0..<48
        var edgeCount: UInt8
        var wordCount: UInt8     // capped at 6 words per node
    }

    struct LayoutInfo {
        /// Ordered deduplicated letter keys (up to 48).
        let keyChars: [Character]
        let charToIdx: [Character: UInt8]
        /// Normalized key centers in [-1, 1] x [-1, 1] matching the letter grid bounding box.
        let normX: [Float]
        let normY: [Float]
        /// Letter-grid bounding box in keyboard pixel coordinates.
        let minX: Float
        let maxX: Float
        let minY: Float
        let maxY: Float
    }

    /// Zero-String-allocation flat trie backed by a single contiguous `NSData` (mmapped from disk
    /// for static `.dict` files -> ~0.2 ms open time and 0.0 MB dirty Jetsam RAM, or compact
    /// in-memory `NSData` for dynamic `userHistory` dictionaries).
    private final class TrieIndex {
        /// Owns the backing memory (clean file-mapped pages or compact Data buffer).
        let storage: NSData
        let nodes: UnsafeBufferPointer<TrieNode>
        let edges: UnsafeBufferPointer<PackedEdge>
        /// Length = wordFreqs.count + 1 (sentinel). Word `i` is `wordBytes[offsets[i]..<offsets[i+1]]`.
        let wordByteOffsets: UnsafeBufferPointer<UInt32>
        let wordFreqs: UnsafeBufferPointer<UInt8>
        let wordBytes: UnsafeBufferPointer<UInt8>

        private static let magic: UInt64 = 0x4B545249_45563100 // "KTRIEV1\0"
        private static let headerSize = 64

        init?(data: NSData) {
            let len = data.length
            guard len >= Self.headerSize else { return nil }
            let base = data.bytes
            func readU64(_ off: Int) -> UInt64 {
                base.advanced(by: off).assumingMemoryBound(to: UInt64.self).pointee
            }
            func readU32(_ off: Int) -> UInt32 {
                base.advanced(by: off).assumingMemoryBound(to: UInt32.self).pointee
            }
            guard readU64(0) == Self.magic,
                  Int(readU32(8)) == MemoryLayout<TrieNode>.stride,
                  Int(readU32(12)) == MemoryLayout<PackedEdge>.stride else {
                return nil
            }
            let nodeCount = Int(readU32(16))
            let edgeCount = Int(readU32(20))
            let wordCount = Int(readU32(24))
            let wordBytesCount = Int(readU32(28))
            let nodesOff = Int(readU32(32))
            let edgesOff = Int(readU32(36))
            let offsetsOff = Int(readU32(40))
            let freqsOff = Int(readU32(44))
            let bytesOff = Int(readU32(48))
            let totalSize = Int(readU32(52))

            guard totalSize == len,
                  nodeCount >= 1,
                  nodesOff >= Self.headerSize,
                  nodesOff % MemoryLayout<TrieNode>.alignment == 0,
                  edgesOff % MemoryLayout<PackedEdge>.alignment == 0,
                  offsetsOff % MemoryLayout<UInt32>.alignment == 0,
                  nodesOff + nodeCount * MemoryLayout<TrieNode>.stride <= len,
                  edgesOff + edgeCount * MemoryLayout<PackedEdge>.stride <= len,
                  offsetsOff + (wordCount + 1) * MemoryLayout<UInt32>.stride <= len,
                  freqsOff + wordCount <= len,
                  bytesOff + wordBytesCount <= len else {
                return nil
            }

            self.storage = data
            self.nodes = UnsafeBufferPointer(
                start: base.advanced(by: nodesOff).assumingMemoryBound(to: TrieNode.self),
                count: nodeCount
            )
            self.edges = UnsafeBufferPointer(
                start: base.advanced(by: edgesOff).assumingMemoryBound(to: PackedEdge.self),
                count: edgeCount
            )
            self.wordByteOffsets = UnsafeBufferPointer(
                start: base.advanced(by: offsetsOff).assumingMemoryBound(to: UInt32.self),
                count: wordCount + 1
            )
            self.wordFreqs = UnsafeBufferPointer(
                start: base.advanced(by: freqsOff).assumingMemoryBound(to: UInt8.self),
                count: wordCount
            )
            self.wordBytes = UnsafeBufferPointer(
                start: base.advanced(by: bytesOff).assumingMemoryBound(to: UInt8.self),
                count: wordBytesCount
            )
        }

        static func serialize(nodes: [TrieNode], edges: [PackedEdge],
                              wordByteOffsets: [UInt32], wordFreqs: [UInt8],
                              wordBytes: [UInt8]) -> Data {
            @inline(__always) func align4(_ n: Int) -> Int { (n + 3) & ~3 }
            let nodesOff = Self.headerSize
            let edgesOff = align4(nodesOff + nodes.count * MemoryLayout<TrieNode>.stride)
            let offsetsOff = align4(edgesOff + edges.count * MemoryLayout<PackedEdge>.stride)
            let freqsOff = offsetsOff + wordByteOffsets.count * MemoryLayout<UInt32>.stride
            let bytesOff = freqsOff + wordFreqs.count
            let totalSize = bytesOff + wordBytes.count

            var data = Data(count: totalSize)
            data.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                func writeU64(_ off: Int, _ v: UInt64) {
                    base.advanced(by: off).assumingMemoryBound(to: UInt64.self).pointee = v
                }
                func writeU32(_ off: Int, _ v: UInt32) {
                    base.advanced(by: off).assumingMemoryBound(to: UInt32.self).pointee = v
                }
                writeU64(0, Self.magic)
                writeU32(8, UInt32(MemoryLayout<TrieNode>.stride))
                writeU32(12, UInt32(MemoryLayout<PackedEdge>.stride))
                writeU32(16, UInt32(nodes.count))
                writeU32(20, UInt32(edges.count))
                writeU32(24, UInt32(wordFreqs.count))
                writeU32(28, UInt32(wordBytes.count))
                writeU32(32, UInt32(nodesOff))
                writeU32(36, UInt32(edgesOff))
                writeU32(40, UInt32(offsetsOff))
                writeU32(44, UInt32(freqsOff))
                writeU32(48, UInt32(bytesOff))
                writeU32(52, UInt32(totalSize))
                writeU64(56, 0)

                if !nodes.isEmpty {
                    nodes.withUnsafeBytes { src in
                        _ = memcpy(base.advanced(by: nodesOff), src.baseAddress!, src.count)
                    }
                }
                if !edges.isEmpty {
                    edges.withUnsafeBytes { src in
                        _ = memcpy(base.advanced(by: edgesOff), src.baseAddress!, src.count)
                    }
                }
                if !wordByteOffsets.isEmpty {
                    wordByteOffsets.withUnsafeBytes { src in
                        _ = memcpy(base.advanced(by: offsetsOff), src.baseAddress!, src.count)
                    }
                }
                if !wordFreqs.isEmpty {
                    wordFreqs.withUnsafeBytes { src in
                        _ = memcpy(base.advanced(by: freqsOff), src.baseAddress!, src.count)
                    }
                }
                if !wordBytes.isEmpty {
                    wordBytes.withUnsafeBytes { src in
                        _ = memcpy(base.advanced(by: bytesOff), src.baseAddress!, src.count)
                    }
                }
            }
            return data
        }
    }

    private struct CacheKey: Hashable {
        /// File path for static `.dict` files (shared across independent mmap prewarm handles),
        /// or ObjectIdentifier string for in-memory / updatable dictionaries.
        let dictKey: String
        let generation: Int
        /// Deterministic FNV-1a signature of `layout.keyChars` (independent of pixel dimensions so
        /// portrait, landscape, split, and resized keyboards share the exact same `.ktrie`!).
        let keyCharsSig: UInt64
        let extraWordsHash: Int
        let extraURL: URL?
        let minProb: Int
        let maxWords: Int
    }

    private let cacheLock = NSLock()
    private var cachedLayout: (kb: WeakGeometry, layout: LayoutInfo, keyCharsSig: UInt64)?
    private final class WeakGeometry { weak var value: KeyboardGeometry?; init(_ v: KeyboardGeometry) { value = v } }
    private var trieCache: [CacheKey: TrieIndex] = [:]
    private var trieCacheOrder: [CacheKey] = []
    /// Enough slots for primary + userHistory + extras + secondary dicts (mmapped `.ktrie` files
    /// use ~0 MB dirty RAM and ~40 KB for userHistory, so 6 slots stays tiny and never thrashes).
    private static let maxCachedTries = 6

    /// Loads a compiled `.mlmodelc` bundle (preferred in iOS app bundle — zero compile time)
    /// or compiles an `.mlpackage` on demand (convenient for macOS tests).
    /// Defaults to `.cpuOnly` to guarantee tiny iOS extension `phys_footprint` (< 5 MB, no Metal
    /// shader cache bloat) while still running in ~2 ms on Apple Silicon.
    public init?(modelURL: URL, computeUnits: MLComputeUnits = .cpuOnly) {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        let loaded: MLModel
        do {
            if modelURL.pathExtension == "mlmodelc" {
                loaded = try MLModel(contentsOf: modelURL, configuration: config)
            } else {
                let compiled = try MLModel.compileModel(at: modelURL)
                loaded = try MLModel(contentsOf: compiled, configuration: config)
            }
        } catch {
            return nil
        }

        let detectedChannels = loaded.modelDescription.inputDescriptionsByName["trajectory"]?
            .multiArrayConstraint?.shape[1].intValue ?? 8
        let channels = (detectedChannels == 10) ? 10 : 8

        guard let traj = try? MLMultiArray(shape: [1, NSNumber(value: channels), NSNumber(value: Self.tSteps)], dataType: .float32),
              let keys = try? MLMultiArray(shape: [1, NSNumber(value: Self.maxKeys), 2], dataType: .float32),
              let mask = try? MLMultiArray(shape: [1, NSNumber(value: Self.maxKeys)], dataType: .float32),
              let provider = try? MLDictionaryFeatureProvider(dictionary: [
                  "trajectory": MLFeatureValue(multiArray: traj),
                  "key_coords": MLFeatureValue(multiArray: keys),
                  "key_mask": MLFeatureValue(multiArray: mask),
              ]) else {
            return nil
        }
        self.model = loaded
        self.inputChannels = channels
        self.trajArray = traj
        self.keysArray = keys
        self.maskArray = mask
        self.inputProvider = provider

        // Warm up CoreML execution plan once on this background thread so the user's very first
        // swipe never pays CoreML's ~150-300 ms cold-start compilation latency.
        _ = try? loaded.prediction(from: provider)
    }

    /// Releases cached dictionary tries on low-memory warnings (rebuilt lazily/in background).
    public func clearCache() {
        cacheLock.lock()
        cachedLayout = nil
        trieCache.removeAll()
        trieCacheOrder.removeAll()
        cacheLock.unlock()
    }

    /// Pre-builds and caches the dictionary key-trie for a static `.dict` file path on ANY
    /// background thread (using a short-lived read-only mmap handle that shares OS clean pages,
    /// so the serial `engine` queue is blocked for 0 ms!).
    public func prewarmFile(path: String, locale: String, keyboard: KeyboardGeometry,
                            extraWordsURL: URL? = nil, minProb: Int = 1,
                            maxWords: Int = defaultMaxWords) {
        guard keyboard.width > 0, keyboard.height > 0 else { return }
        let (layout, keyCharsSig) = layoutFor(keyboard)
        guard layout.keyChars.count >= 10 else { return }
        // Fast path: if the persistent `.ktrie` already exists on disk (or in memory),
        // we don't even need to open a temporary `LatinDictionary` mmap handle!
        let key = CacheKey(dictKey: path, generation: 0, keyCharsSig: keyCharsSig,
                           extraWordsHash: 0, extraURL: extraWordsURL,
                           minProb: minProb, maxWords: maxWords)
        cacheLock.lock()
        let alreadyCached = trieCache[key] != nil
        cacheLock.unlock()
        if alreadyCached { return }
        if let cacheURL = Self.diskCacheURL(dictPath: path, extraURL: extraWordsURL,
                                            keyCharsSig: keyCharsSig, minProb: minProb, maxWords: maxWords),
           let mapped = try? NSData(contentsOf: cacheURL, options: .mappedIfSafe),
           let loaded = TrieIndex(data: mapped) {
            storeInCache(key: key, trie: loaded)
            return
        }
        guard let dict = LatinDictionary(path: path, locale: locale) else { return }
        _ = trieIndex(for: dict, layout: layout, keyCharsSig: keyCharsSig,
                      extraWords: [], extraWordsURL: extraWordsURL,
                      minProb: minProb, maxWords: maxWords)
    }

    /// Pre-builds and caches the dictionary key-trie for `(dict, keyboard)` off the swipe hot path.
    public func prewarm(dict: LatinDictionary, keyboard: KeyboardGeometry,
                        extraWords: [(word: String, freq: UInt8)] = [],
                        extraWordsURL: URL? = nil,
                        minProb: Int = 1, maxWords: Int = defaultMaxWords) {
        guard keyboard.width > 0, keyboard.height > 0 else { return }
        let (layout, keyCharsSig) = layoutFor(keyboard)
        guard layout.keyChars.count >= 10 else { return }
        _ = trieIndex(for: dict, layout: layout, keyCharsSig: keyCharsSig,
                      extraWords: extraWords, extraWordsURL: extraWordsURL,
                      minProb: minProb, maxWords: maxWords)
    }

    private func layoutFor(_ keyboard: KeyboardGeometry) -> (LayoutInfo, UInt64) {
        cacheLock.lock()
        if let c = cachedLayout, c.kb.value === keyboard {
            cacheLock.unlock()
            return (c.layout, c.keyCharsSig)
        }
        cacheLock.unlock()
        let extracted = Self.extractLayout(keyboard)
        cacheLock.lock()
        cachedLayout = (WeakGeometry(keyboard), extracted.0, extracted.1)
        cacheLock.unlock()
        return extracted
    }

    /// Runs the neural encoder ONCE for a swipe trajectory and returns the per-timestep log-probs
    /// `[T * (1 + maxKeys)]` plus layout metadata so multiple dictionaries (primary, userHistory,
    /// secondary) can share a single CoreML forward pass!
    struct EncodedSwipe {
        let layout: LayoutInfo
        let keyCharsSig: UInt64
        /// Flattened `[T, 1 + maxKeys]` float32 log-probabilities (index 0 = blank, 1+k = key k).
        let logProbs: [Float]
        let stride: Int
    }

    func encode(xs: [Int32], ys: [Int32], times: [Int32] = [], keyboard: KeyboardGeometry) -> EncodedSwipe? {
        let n = min(xs.count, ys.count)
        guard n >= 2, keyboard.width > 0, keyboard.height > 0 else { return nil }

        let (layout, keyCharsSig) = layoutFor(keyboard)
        let K = layout.keyChars.count
        guard K >= 10 else { return nil }

        let spanX = max(layout.maxX - layout.minX, 1)
        let spanY = max(layout.maxY - layout.minY, 1)
        let invSpanX = 2.0 / spanX
        let invSpanY = 2.0 / spanY

        var rawX = [Float](repeating: 0, count: n)
        var rawY = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let nx = (Float(xs[i]) - layout.minX) * invSpanX - 1.0
            let ny = (Float(ys[i]) - layout.minY) * invSpanY - 1.0
            rawX[i] = min(max(nx, -1.6), 1.6)
            rawY[i] = min(max(ny, -1.6), 1.6)
        }

        let T = Self.tSteps
        let (px, py, pt, totalLen) = Self.resampleWithTime(xs: rawX, ys: rawY, times: times, count: T)

        // Fill trajectory [1, C, 64] matching Python `train_neural_swipe.py` bit-for-bit
        // (C = 8 for v1, C = 10 for v2 with t_norm + dt_rel dwell timing).
        let tPtr = trajArray.dataPointer.bindMemory(to: Float.self, capacity: inputChannels * T)
        let logLenVal = log1pf(max(totalLen, 0)) - 1.0
        let invTm1 = 2.0 / Float(T - 1)
        for t in 0..<T {
            let prev = t > 0 ? t - 1 : 0
            let next = t + 1 < T ? t + 1 : T - 1
            let x = px[t], y = py[t]
            let dx = (px[next] - px[prev]) * 8.0
            let dy = (py[next] - py[prev]) * 8.0
            let ddx = (px[next] - 2.0 * x + px[prev]) * 20.0
            let ddy = (py[next] - 2.0 * y + py[prev]) * 20.0
            let prog = Float(t) * invTm1 - 1.0

            tPtr[0 * T + t] = x
            tPtr[1 * T + t] = y
            tPtr[2 * T + t] = dx
            tPtr[3 * T + t] = dy
            tPtr[4 * T + t] = ddx
            tPtr[5 * T + t] = ddy
            tPtr[6 * T + t] = prog
            tPtr[7 * T + t] = logLenVal
            if inputChannels >= 10 {
                let tNorm = pt[t] * 2.0 - 1.0
                let dtRel = min(max((pt[next] - pt[prev]) * 31.5 - 1.0, -2.0), 5.0)
                tPtr[8 * T + t] = tNorm
                tPtr[9 * T + t] = dtRel
            }
        }

        // Fill key_coords [1, 48, 2] and key_mask [1, 48].
        let kPtr = keysArray.dataPointer.bindMemory(to: Float.self, capacity: Self.maxKeys * 2)
        let mPtr = maskArray.dataPointer.bindMemory(to: Float.self, capacity: Self.maxKeys)
        for k in 0..<Self.maxKeys {
            if k < K {
                kPtr[k * 2] = layout.normX[k]
                kPtr[k * 2 + 1] = layout.normY[k]
                mPtr[k] = 1.0
            } else {
                kPtr[k * 2] = 0
                kPtr[k * 2 + 1] = 0
                mPtr[k] = 0
            }
        }

        guard let out = try? model.prediction(from: inputProvider),
              let lpArr = out.featureValue(for: "log_probs")?.multiArrayValue else {
            return nil
        }

        let vocab = Self.maxKeys + 1 // 49
        var logProbs = [Float](repeating: -1e4, count: T * vocab)
        // Handle both contiguous Float32 and Float16 CoreML outputs cleanly.
        let s1 = lpArr.strides[1].intValue
        let s2 = lpArr.strides[2].intValue
        if lpArr.dataType == .float32 {
            let p = lpArr.dataPointer.bindMemory(to: Float.self, capacity: lpArr.count)
            for t in 0..<T {
                let srcRow = t * s1
                let dstRow = t * vocab
                for v in 0..<vocab {
                    logProbs[dstRow + v] = p[srcRow + v * s2]
                }
            }
        } else if lpArr.dataType == .float16 {
            let p = lpArr.dataPointer.bindMemory(to: Float16.self, capacity: lpArr.count)
            for t in 0..<T {
                let srcRow = t * s1
                let dstRow = t * vocab
                for v in 0..<vocab {
                    logProbs[dstRow + v] = Float(p[srcRow + v * s2])
                }
            }
        } else {
            for t in 0..<T {
                let dstRow = t * vocab
                for v in 0..<vocab {
                    logProbs[dstRow + v] = lpArr[[0, NSNumber(value: t), NSNumber(value: v)]].floatValue
                }
            }
        }

        return EncodedSwipe(layout: layout, keyCharsSig: keyCharsSig, logProbs: logProbs, stride: vocab)
    }

    /// Runs exact dictionary-constrained CTC prefix beam search for `dict` using `encoded`.
    /// Returns candidates on a natural log-likelihood scale (`rawFloat * 100_000`) for clean
    /// Bayesian combination with `TransformerLM`.
    /// When `allowGermanCompounds` is true on a German dictionary and no single dictionary word
    /// explains the CTC path well, runs a zero-extra-RAM 2-part German compound beam search
    /// (`Bananen` + `Brot` -> `Bananenbrot`, `Geburtstag` + `s` + `Kuchen` -> `Geburtstagskuchen`).
    func decode(encoded: EncodedSwipe, dict: LatinDictionary, weightForLocale: Float = 1.0,
                maxResults: Int = 18, extraWords: [(word: String, freq: UInt8)] = [],
                extraWordsURL: URL? = nil, minProb: Int = 1,
                maxWords: Int = defaultMaxWords,
                allowGermanCompounds: Bool = true,
                supplementCheck: ((String) -> Bool)? = nil) -> [RawSuggestion] {
        let trie = self.trieIndex(for: dict, layout: encoded.layout, keyCharsSig: encoded.keyCharsSig,
                                  extraWords: extraWords, extraWordsURL: extraWordsURL,
                                  minProb: minProb, maxWords: maxWords)
        let K = encoded.layout.keyChars.count
        let T = Self.tSteps
        let stride = encoded.stride
        let lp = encoded.logProbs
        let nodes = trie.nodes
        let edges = trie.edges

        let negInf: Float = -1e30

        struct BeamState {
            var pBlank: Float
            var pNonBlank: Float
            @inline(__always) var total: Float { NeuralSwipeDecoder.logAddExp(pBlank, pNonBlank) }
            @inline(__always) mutating func mergeBlank(_ lp: Float) {
                pBlank = NeuralSwipeDecoder.logAddExp(pBlank, lp)
            }
            @inline(__always) mutating func mergeNonBlank(_ lp: Float) {
                pNonBlank = NeuralSwipeDecoder.logAddExp(pNonBlank, lp)
            }
        }
        let emptyState = BeamState(pBlank: negInf, pNonBlank: negInf)

        var beam: [Int32: BeamState] = [0: BeamState(pBlank: 0, pNonBlank: negInf)]
        beam.reserveCapacity(Self.beamWidth * 2)
        var nextBeam: [Int32: BeamState] = [:]
        nextBeam.reserveCapacity(Self.beamWidth * 4)
        var pruneBuf: [(id: Int32, st: BeamState, total: Float)] = []
        pruneBuf.reserveCapacity(Self.beamWidth * 4)

        // Scratch array for top active keys at frame t.
        var activeKeys: [(key: UInt8, lp: Float)] = []
        activeKeys.reserveCapacity(K)
        var activeLookup = [Float](repeating: negInf, count: K)
        var freeCTC: Float = 0

        for t in 0..<T {
            let row = t * stride
            let lpBlank = lp[row]
            var frameBest = lpBlank

            activeKeys.removeAll(keepingCapacity: true)
            for k in 0..<K {
                let v = lp[row + 1 + k]
                if v > frameBest { frameBest = v }
                activeLookup[k] = negInf
                if v > -11.5 {
                    activeKeys.append((UInt8(k), v))
                }
            }
            freeCTC += frameBest
            if activeKeys.count > Self.maxActiveKeysPerFrame {
                activeKeys.sort { $0.lp > $1.lp }
                activeKeys.removeSubrange(Self.maxActiveKeysPerFrame...)
            }
            for item in activeKeys {
                activeLookup[Int(item.key)] = item.lp
            }

            nextBeam.removeAll(keepingCapacity: true)

            for (nodeId, st) in beam {
                let total = st.total
                let node = nodes[Int(nodeId)]

                // 1) Blank transition -> stays at nodeId (blank).
                if lpBlank > -14.0 {
                    nextBeam[nodeId, default: emptyState].mergeBlank(total + lpBlank)
                }

                // 2) Repeat current key -> stays at nodeId (non-blank only!).
                if node.lastKey >= 0 && st.pNonBlank > negInf * 0.5 {
                    let lpRep = lp[row + 1 + Int(node.lastKey)]
                    if lpRep > -12.0 {
                        nextBeam[nodeId, default: emptyState].mergeNonBlank(st.pNonBlank + lpRep)
                    }
                }

                // 3) Advance to child trie edges matching an active key at frame t.
                //    Because the trie indexes deduplicated key sequences, edge.keyIdx != node.lastKey
                //    always holds, so both blank and non-blank states transition via `total`.
                let eStart = Int(node.edgeOffset)
                let eEnd = eStart + Int(node.edgeCount)
                for ei in eStart..<eEnd {
                    let edge = edges[ei]
                    let kLP = activeLookup[Int(edge.keyIdx)]
                    if kLP <= negInf * 0.5 { continue }
                    nextBeam[edge.child, default: emptyState].mergeNonBlank(total + kLP)
                }
            }

            // Prune to top `beamWidth` hypotheses (precomputing `total` once per node instead of
            // calling expf+log1pf on every comparator evaluation).
            if nextBeam.count > Self.beamWidth {
                pruneBuf.removeAll(keepingCapacity: true)
                for (id, st) in nextBeam {
                    pruneBuf.append((id, st, st.total))
                }
                pruneBuf.sort { $0.total > $1.total }
                beam.removeAll(keepingCapacity: true)
                for i in 0..<Self.beamWidth {
                    let item = pruneBuf[i]
                    beam[item.id] = item.st
                }
            } else {
                swap(&beam, &nextBeam)
            }
        }

        // Collect all terminal words from final beam + combine CTC log-prob with unigram prior.
        // Only materialize Swift Strings for the ~5-30 surviving beam hypotheses (zero trie String RAM).
        var scored: [(word: String, score: Float)] = []
        scored.reserveCapacity(64)
        var bestSingleCTC: Float = negInf
        let wordBytes = trie.wordBytes
        let wordByteOffsets = trie.wordByteOffsets
        let wordFreqs = trie.wordFreqs
        for (nodeId, st) in beam {
            let node = nodes[Int(nodeId)]
            guard node.wordCount > 0 else { continue }
            let ctcLP = st.total
            guard ctcLP > -40.0 else { continue }
            if ctcLP > bestSingleCTC { bestSingleCTC = ctcLP }
            let wStart = Int(node.wordOffset)
            let wEnd = wStart + Int(node.wordCount)
            for wi in wStart..<wEnd {
                let bStart = Int(wordByteOffsets[wi])
                let bEnd = Int(wordByteOffsets[wi + 1])
                let word = String(decoding: wordBytes[bStart..<bEnd], as: UTF8.self)
                // AOSP freq is quantized log-frequency in [0, 255].
                let freqPrior = (Float(wordFreqs[wi]) / 255.0) * 5.2
                let combined = (ctcLP + freqPrior) * weightForLocale
                scored.append((word, combined))
            }
        }

        // Productive German compound decoding (e.g. "Bananenbrot", "Passwortmanager",
        // "Geburtstagskuchen"): triggers ONLY when no single dictionary word explains the CTC path
        // well (gap > 4.0 log-prob), so normal single-word swipes pay 0.00 ms overhead.
        if allowGermanCompounds, dict.locale.hasPrefix("de"), (freeCTC - bestSingleCTC) > 4.0 {
            let compounds = decodeGermanCompounds(encoded: encoded, trie: trie,
                                                  weightForLocale: weightForLocale,
                                                  supplementCheck: supplementCheck)
            if !compounds.isEmpty {
                scored.append(contentsOf: compounds)
            }
        }

        scored.sort { $0.score > $1.score }
        return scored.prefix(maxResults).map {
            let clamped = min(max($0.score, -100), 100)
            return RawSuggestion(word: $0.word, score: Int32((clamped * 100_000).rounded()),
                                 kindAndFlags: SuggestionKind.correction)
        }
    }

    /// Scores a small dynamic list of words (personal dictionary + session-recent words) directly
    /// with exact 1D CTC forward scoring over `encoded`, taking < 0.1 ms with zero trie allocation
    /// and never invalidating the persistent mmapped `.ktrie` disk cache of the main dictionary!
    func decodeWords(encoded: EncodedSwipe, words: [(word: String, freq: UInt8)],
                     weightForLocale: Float = 1.0, maxResults: Int = 8) -> [RawSuggestion] {
        guard !words.isEmpty else { return [] }
        let charToIdx = encoded.layout.charToIdx
        let sIdx = charToIdx["s"]
        let T = Self.tSteps
        let stride = encoded.stride
        let lp = encoded.logProbs
        let negInf: Float = -1e30

        var scored: [(word: String, score: Float)] = []
        scored.reserveCapacity(min(words.count, maxResults * 2))

        for item in words {
            var seq: [UInt8] = []
            seq.reserveCapacity(item.word.count)
            var ok = true
            for ch in item.word.lowercased() {
                if let k = charToIdx[ch] {
                    seq.append(k)
                } else if ch == "ß", let sIdx {
                    seq.append(sIdx)
                } else {
                    let folded = String(ch).folding(options: [.diacriticInsensitive], locale: nil)
                    if let f = folded.first, let k = charToIdx[f] {
                        seq.append(k)
                    } else {
                        ok = false
                        break
                    }
                }
            }
            let L = seq.count
            guard ok, L >= 2, L <= T else { continue }

            let S = 2 * L + 1
            var prev = [Float](repeating: negInf, count: S)
            var curr = [Float](repeating: negInf, count: S)
            prev[0] = lp[0]
            prev[1] = lp[1 + Int(seq[0])]

            for t in 1..<T {
                let row = t * stride
                let lpBlank = lp[row]
                curr[0] = prev[0] + lpBlank
                for s in 1..<S {
                    if (s & 1) == 0 {
                        curr[s] = Self.logAddExp(prev[s], prev[s - 1]) + lpBlank
                    } else {
                        let i = s >> 1
                        var acc = Self.logAddExp(prev[s], prev[s - 1])
                        if i > 0 && seq[i] != seq[i - 1] {
                            acc = Self.logAddExp(acc, prev[s - 2])
                        }
                        curr[s] = acc + lp[row + 1 + Int(seq[i])]
                    }
                }
                swap(&prev, &curr)
            }

            let ctcLP = Self.logAddExp(prev[S - 1], prev[S - 2])
            guard ctcLP > -40.0 else { continue }
            let freqPrior = (Float(item.freq) / 255.0) * 5.2
            let combined = (ctcLP + freqPrior) * weightForLocale
            scored.append((item.word, combined))
        }

        scored.sort { $0.score > $1.score }
        return scored.prefix(maxResults).map {
            let clamped = min(max($0.score, -100), 100)
            return RawSuggestion(word: $0.word, score: Int32((clamped * 100_000).rounded()),
                                 kindAndFlags: SuggestionKind.correction)
        }
    }

    /// Common German function words excluded as Part 1 of a compound swipe (prevents joining
    /// two ordinary words like "ichbin" or "dasist" when a space was missed).
    private static let germanCompoundStopwords: Set<String> = [
        "ich", "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer",
        "und", "oder", "aber", "ist", "bin", "war", "hat", "nicht", "auch", "noch", "nur", "wie",
        "was", "wer", "von", "mit", "auf", "für", "aus", "bei", "nach", "über", "dass", "wenn",
        "weil", "mal", "man", "mir", "dir", "uns", "euch", "sich", "hier", "dort", "dann", "denn",
        "schon", "sehr", "mehr", "viel", "ganz", "kann", "wird", "sind", "sein", "haben", "hatte",
        "wäre", "würde", "soll", "muss", "will", "darf", "mag", "zum", "zur", "vom", "beim", "ins",
        "ans", "sie", "wir", "ihr", "ihn", "ihm", "ihre", "mein", "dein", "sein", "kein", "keine",
        "alle", "alles", "dies", "diese", "dieser", "jeder", "immer", "jetzt", "heute", "morgen",
    ]

    /// 2-phase trie-constrained CTC compound beam search over the existing packed UTF-8 trie
    /// (zero extra RAM): Phase 0 walks Part 1, bridges into Phase 1 at any valid content word
    /// (directly, via merged double-letter seam, or via Fugenlaut s/n/e), and Phase 1 walks
    /// Part 2 requiring a capitalized German noun head (`Brot`, `Kuchen`, `Manager`, `Becher`, ...).
    private func decodeGermanCompounds(encoded: EncodedSwipe, trie: TrieIndex,
                                       weightForLocale: Float,
                                       supplementCheck: ((String) -> Bool)?) -> [(word: String, score: Float)] {
        let K = encoded.layout.keyChars.count
        let T = Self.tSteps
        let stride = encoded.stride
        let lp = encoded.logProbs
        let nodes = trie.nodes
        let edges = trie.edges
        let wordBytes = trie.wordBytes
        let wordByteOffsets = trie.wordByteOffsets
        let wordFreqs = trie.wordFreqs
        let negInf: Float = -1e30

        // Fast root child lookup: keyIdx -> child node of trie root.
        var rootChild = [Int32](repeating: -1, count: K)
        do {
            let root = nodes[0]
            let s = Int(root.edgeOffset), e = s + Int(root.edgeCount)
            for ei in s..<e {
                let edge = edges[ei]
                if Int(edge.keyIdx) < K { rootChild[Int(edge.keyIdx)] = edge.child }
            }
        }

        // Optional Fugenlaut key indices: 1 = "s", 2 = "n", 3 = "e".
        var fugenList: [(code: UInt8, keyIdx: UInt8)] = []
        var fugenKeyByCode: [Int8] = [-1, -1, -1, -1]
        for (ch, code): (Character, UInt8) in [("s", 1), ("n", 2), ("e", 3)] {
            if let ki = encoded.layout.charToIdx[ch] {
                fugenList.append((code, ki))
                fugenKeyByCode[Int(code)] = Int8(ki)
            }
        }

        @inline(__always)
        func pack(_ part1: Int32, _ fugen: UInt8, _ node2: Int32) -> UInt64 {
            (UInt64(UInt32(bitPattern: part1)) << 24) | (UInt64(fugen) << 20) | UInt64(UInt32(bitPattern: node2))
        }

        // Memoized Part 1 eligibility per trie node during this single decode.
        var part1Cache: [Int32: Bool] = [:]
        part1Cache.reserveCapacity(128)
        func isEligiblePart1(_ nodeId: Int32) -> Bool {
            if let cached = part1Cache[nodeId] { return cached }
            let node = nodes[Int(nodeId)]
            guard node.wordCount > 0 else { part1Cache[nodeId] = false; return false }
            let wStart = Int(node.wordOffset)
            let wEnd = wStart + Int(node.wordCount)
            var ok = false
            for wi in wStart..<wEnd {
                guard wordFreqs[wi] >= 25 else { continue }
                let bStart = Int(wordByteOffsets[wi])
                let bEnd = Int(wordByteOffsets[wi + 1])
                guard bEnd - bStart >= 3 else { continue }
                let w = String(decoding: wordBytes[bStart..<bEnd], as: UTF8.self)
                if w.count >= 3, w.allSatisfy(\.isLetter),
                   !(w == w.uppercased() && w != w.lowercased()),
                   !Self.germanCompoundStopwords.contains(w.lowercased()) {
                    ok = true
                    break
                }
            }
            part1Cache[nodeId] = ok
            return ok
        }

        struct BeamState {
            var pBlank: Float
            var pNonBlank: Float
            @inline(__always) var total: Float { NeuralSwipeDecoder.logAddExp(pBlank, pNonBlank) }
            @inline(__always) mutating func mergeBlank(_ lp: Float) {
                pBlank = NeuralSwipeDecoder.logAddExp(pBlank, lp)
            }
            @inline(__always) mutating func mergeNonBlank(_ lp: Float) {
                pNonBlank = NeuralSwipeDecoder.logAddExp(pNonBlank, lp)
            }
        }
        let emptyState = BeamState(pBlank: negInf, pNonBlank: negInf)

        let p0Width = 40
        let p1Width = 128
        let compoundMaxActiveKeys = 12
        var p0Beam: [Int32: BeamState] = [0: BeamState(pBlank: 0, pNonBlank: negInf)]
        var nextP0: [Int32: BeamState] = [:]
        var p1Beam: [UInt64: BeamState] = [:]
        var nextP1: [UInt64: BeamState] = [:]
        p0Beam.reserveCapacity(p0Width * 2)
        nextP0.reserveCapacity(p0Width * 4)
        p1Beam.reserveCapacity(p1Width * 2)
        nextP1.reserveCapacity(p1Width * 4)

        var pruneP0: [(id: Int32, st: BeamState, total: Float)] = []
        var pruneP1: [(id: UInt64, st: BeamState, total: Float)] = []
        pruneP0.reserveCapacity(p0Width * 4)
        pruneP1.reserveCapacity(p1Width * 4)

        var activeKeys: [(key: UInt8, lp: Float)] = []
        activeKeys.reserveCapacity(K)
        var activeLookup = [Float](repeating: negInf, count: K)

        for t in 0..<T {
            let row = t * stride
            let lpBlank = lp[row]

            activeKeys.removeAll(keepingCapacity: true)
            for k in 0..<K {
                let v = lp[row + 1 + k]
                activeLookup[k] = negInf
                if v > -13.5 { activeKeys.append((UInt8(k), v)) }
            }
            if activeKeys.count > compoundMaxActiveKeys {
                activeKeys.sort { $0.lp > $1.lp }
                activeKeys.removeSubrange(compoundMaxActiveKeys...)
            }
            for item in activeKeys { activeLookup[Int(item.key)] = item.lp }

            nextP0.removeAll(keepingCapacity: true)
            nextP1.removeAll(keepingCapacity: true)

            // 1) Advance Phase 0 (Part 1) + bridge valid Part 1 terminals into Phase 1 (Part 2).
            for (nodeId, st) in p0Beam {
                let total = st.total
                let node = nodes[Int(nodeId)]

                if lpBlank > -14.0 {
                    nextP0[nodeId, default: emptyState].mergeBlank(total + lpBlank)
                }
                if node.lastKey >= 0 && st.pNonBlank > negInf * 0.5 {
                    let lpRep = lp[row + 1 + Int(node.lastKey)]
                    if lpRep > -12.0 {
                        nextP0[nodeId, default: emptyState].mergeNonBlank(st.pNonBlank + lpRep)
                    }
                }
                let eStart = Int(node.edgeOffset)
                let eEnd = eStart + Int(node.edgeCount)
                for ei in eStart..<eEnd {
                    let edge = edges[ei]
                    let kLP = activeLookup[Int(edge.keyIdx)]
                    if kLP <= negInf * 0.5 { continue }
                    nextP0[edge.child, default: emptyState].mergeNonBlank(total + kLP)
                }

                // Bridge Part 1 -> Part 2 if nodeId holds a valid German content word.
                if isEligiblePart1(nodeId) {
                    // (a) Direct transition into Part 2's first key.
                    for item in activeKeys {
                        let c2 = rootChild[Int(item.key)]
                        guard c2 >= 0 else { continue }
                        if Int8(item.key) != node.lastKey {
                            nextP1[pack(nodeId, 0, c2), default: emptyState].mergeNonBlank(total + item.lp)
                        } else if st.pBlank > negInf * 0.5 {
                            nextP1[pack(nodeId, 0, c2), default: emptyState].mergeNonBlank(st.pBlank + item.lp)
                        }
                    }
                    // (b) Merged double-letter seam (e.g. "Brot"+"Toaster" swiped with a single "t"):
                    //     reuse Part 1's final key as Part 2's initial key and advance directly to its child.
                    if node.lastKey >= 0, st.pNonBlank > negInf * 0.5 {
                        let sameC2 = rootChild[Int(node.lastKey)]
                        if sameC2 >= 0 {
                            let sNode = nodes[Int(sameC2)]
                            let seStart = Int(sNode.edgeOffset)
                            let seEnd = seStart + Int(sNode.edgeCount)
                            for ei in seStart..<seEnd {
                                let edge = edges[ei]
                                let kLP = activeLookup[Int(edge.keyIdx)]
                                if kLP <= negInf * 0.5 { continue }
                                nextP1[pack(nodeId, 0, edge.child), default: emptyState].mergeNonBlank(total + kLP)
                            }
                        }
                    }
                    // (c) Optional Fugenlaut ("s", "n", "e") before Part 2.
                    for f in fugenList {
                        let fLP = activeLookup[Int(f.keyIdx)]
                        guard fLP > negInf * 0.5 else { continue }
                        if Int8(f.keyIdx) != node.lastKey {
                            nextP1[pack(nodeId, f.code, 0), default: emptyState].mergeNonBlank(total + fLP)
                        } else if st.pBlank > negInf * 0.5 {
                            nextP1[pack(nodeId, f.code, 0), default: emptyState].mergeNonBlank(st.pBlank + fLP)
                        }
                    }
                }
            }

            // 2) Advance Phase 1 (Part 2).
            for (packed, st) in p1Beam {
                let total = st.total
                let part1 = Int32(bitPattern: UInt32(packed >> 24))
                let fugen = UInt8((packed >> 20) & 0xF)
                let node2 = Int32(bitPattern: UInt32(packed & 0xF_FFFF))
                let node = nodes[Int(node2)]
                let effLastKey: Int8 = (node2 == 0 && fugen > 0) ? fugenKeyByCode[Int(fugen)] : node.lastKey

                if lpBlank > -14.0 {
                    nextP1[packed, default: emptyState].mergeBlank(total + lpBlank)
                }
                if effLastKey >= 0 && st.pNonBlank > negInf * 0.5 {
                    let lpRep = lp[row + 1 + Int(effLastKey)]
                    if lpRep > -12.0 {
                        nextP1[packed, default: emptyState].mergeNonBlank(st.pNonBlank + lpRep)
                    }
                }
                let eStart = Int(node.edgeOffset)
                let eEnd = eStart + Int(node.edgeCount)
                for ei in eStart..<eEnd {
                    let edge = edges[ei]
                    let kLP = activeLookup[Int(edge.keyIdx)]
                    if kLP <= negInf * 0.5 { continue }
                    if Int8(edge.keyIdx) != effLastKey {
                        nextP1[pack(part1, fugen, edge.child), default: emptyState].mergeNonBlank(total + kLP)
                    } else if st.pBlank > negInf * 0.5 {
                        nextP1[pack(part1, fugen, edge.child), default: emptyState].mergeNonBlank(st.pBlank + kLP)
                    }
                }
            }

            // Prune Phase 0.
            if nextP0.count > p0Width {
                pruneP0.removeAll(keepingCapacity: true)
                for (id, st) in nextP0 { pruneP0.append((id, st, st.total)) }
                pruneP0.sort { $0.total > $1.total }
                p0Beam.removeAll(keepingCapacity: true)
                for i in 0..<p0Width { p0Beam[pruneP0[i].id] = pruneP0[i].st }
            } else {
                swap(&p0Beam, &nextP0)
            }

            // Prune Phase 1.
            if nextP1.count > p1Width {
                pruneP1.removeAll(keepingCapacity: true)
                for (id, st) in nextP1 { pruneP1.append((id, st, st.total)) }
                pruneP1.sort { $0.total > $1.total }
                p1Beam.removeAll(keepingCapacity: true)
                for i in 0..<p1Width { p1Beam[pruneP1[i].id] = pruneP1[i].st }
            } else {
                swap(&p1Beam, &nextP1)
            }
        }

        // Assemble valid German compound nouns (Capitalized Part1 + optional Fugenlaut + lowercase Noun Part2).
        let fugenStrings = ["", "s", "n", "e"]
        var out: [(word: String, score: Float)] = []
        out.reserveCapacity(16)

        for (packed, st) in p1Beam {
            let ctcLP = st.total
            guard ctcLP > -32.0 else { continue }
            let part1Id = Int32(bitPattern: UInt32(packed >> 24))
            let fugen = Int((packed >> 20) & 0xF)
            let part2Id = Int32(bitPattern: UInt32(packed & 0xF_FFFF))
            guard part2Id > 0 else { continue }
            let n1 = nodes[Int(part1Id)]
            let n2 = nodes[Int(part2Id)]
            guard n1.wordCount > 0, n2.wordCount > 0 else { continue }

            // Best valid Part 1 content word.
            var bestW1: String?
            var bestF1: UInt8 = 0
            for wi in Int(n1.wordOffset)..<(Int(n1.wordOffset) + Int(n1.wordCount)) {
                let f = wordFreqs[wi]
                guard f >= 25 else { continue }
                let w = String(decoding: wordBytes[Int(wordByteOffsets[wi])..<Int(wordByteOffsets[wi + 1])], as: UTF8.self)
                if w.count >= 3, w.allSatisfy(\.isLetter),
                   !(w == w.uppercased() && w != w.lowercased()),
                   !Self.germanCompoundStopwords.contains(w.lowercased()) {
                    bestW1 = w
                    bestF1 = f
                    break
                }
            }
            guard let w1 = bestW1 else { continue }

            // Avoid redundant double Fugenlaut (e.g. "Bananen" + "n" + "brot").
            let fugenStr = fugenStrings[fugen]
            if !fugenStr.isEmpty {
                let low1 = w1.lowercased()
                if (fugen == 1 && (low1.hasSuffix("s") || low1.hasSuffix("ß") || low1.hasSuffix("z")))
                    || (fugen == 2 && low1.hasSuffix("n"))
                    || (fugen == 3 && low1.hasSuffix("e")) {
                    continue
                }
            }

            // Best German noun head for Part 2: capitalized in `main_de.dict`, or lowercase in
            // 2014 `main_de.dict` (e.g. "salat", "manager") when `de_extended.dict` confirms the
            // capitalized noun form ("Salat", "Manager") or the full compound.
            let capW1 = w1.prefix(1).uppercased() + w1.dropFirst()
            var bestW2: String?
            var bestF2: UInt8 = 0
            for wi in Int(n2.wordOffset)..<(Int(n2.wordOffset) + Int(n2.wordCount)) {
                let f = wordFreqs[wi]
                guard f >= 35 else { continue }
                let w = String(decoding: wordBytes[Int(wordByteOffsets[wi])..<Int(wordByteOffsets[wi + 1])], as: UTF8.self)
                guard w.count >= 3, w.allSatisfy(\.isLetter),
                      !(w == w.uppercased() && w != w.lowercased()) else { continue }
                if w.first?.isUppercase == true {
                    bestW2 = w
                    bestF2 = f
                    break
                } else if !Self.germanCompoundStopwords.contains(w),
                          let sup = supplementCheck {
                    let capW2 = w.prefix(1).uppercased() + w.dropFirst()
                    if sup(capW2) || sup(capW1 + fugenStr + w) {
                        bestW2 = w
                        bestF2 = f
                        break
                    }
                }
            }
            guard let w2 = bestW2 else { continue }

            let compound = capW1 + fugenStr + w2.lowercased()
            let freqPrior = (Float(Int(bestF1) + Int(bestF2)) / 510.0) * 5.2
            var penalty: Float = fugen == 0 ? 6.0 : 6.5
            if supplementCheck?(compound) == true {
                // Attested compound in de_extended.dict (1.34M German corpus): strong preference
                // over random unattested part-pairs while still requiring good CTC fit.
                penalty -= 5.5
            }
            let combined = (ctcLP + freqPrior - penalty) * weightForLocale
            out.append((compound, combined))
        }
        return out
    }

    /// Convenience single-dictionary entry point (used in tests).
    public func suggest(xs: [Int32], ys: [Int32], times: [Int32] = [], dict: LatinDictionary,
                        keyboard: KeyboardGeometry, weightForLocale: Float = 1.0,
                        maxResults: Int = 18, extraWords: [(word: String, freq: UInt8)] = []) -> [RawSuggestion] {
        guard let enc = encode(xs: xs, ys: ys, times: times, keyboard: keyboard) else { return [] }
        return decode(encoded: enc, dict: dict, weightForLocale: weightForLocale,
                      maxResults: maxResults, extraWords: extraWords)
    }

    // MARK: - Layout Extraction & Persistent Memory-Mapped Trie Builder

    private static func extractLayout(_ keyboard: KeyboardGeometry) -> (LayoutInfo, UInt64) {
        var letterKeys: [(ch: Character, x: Float, y: Float, w: Float, h: Float)] = []
        letterKeys.reserveCapacity(48)
        var seen = Set<Character>()

        for k in keyboard.keys {
            guard let scalar = Unicode.Scalar(UInt32(bitPattern: k.code)),
                  CharacterSet.letters.contains(scalar) else { continue }
            let lower = Character(String(scalar).lowercased())
            guard seen.insert(lower).inserted, letterKeys.count < Self.maxKeys else { continue }
            letterKeys.append((lower, Float(k.x), Float(k.y), Float(k.width), Float(k.height)))
        }

        var minX = Float.greatestFiniteMagnitude, maxX = -Float.greatestFiniteMagnitude
        var minY = Float.greatestFiniteMagnitude, maxY = -Float.greatestFiniteMagnitude
        for lk in letterKeys {
            if lk.x < minX { minX = lk.x }
            if lk.x + lk.w > maxX { maxX = lk.x + lk.w }
            if lk.y < minY { minY = lk.y }
            if lk.y + lk.h > maxY { maxY = lk.y + lk.h }
        }
        let spanX = max(maxX - minX, 1)
        let spanY = max(maxY - minY, 1)

        var keyChars: [Character] = []
        var charToIdx: [Character: UInt8] = [:]
        var normX: [Float] = []
        var normY: [Float] = []
        keyChars.reserveCapacity(letterKeys.count)
        normX.reserveCapacity(letterKeys.count)
        normY.reserveCapacity(letterKeys.count)

        // Deterministic FNV-1a 64-bit hash over ordered `keyChars` (stable across processes,
        // orientations, and resize drags so one `.ktrie` file serves all of them).
        var sig: UInt64 = 14695981039346656037
        for (i, lk) in letterKeys.enumerated() {
            let cx = lk.x + lk.w * 0.5
            let cy = lk.y + lk.h * 0.5
            keyChars.append(lk.ch)
            charToIdx[lk.ch] = UInt8(i)
            normX.append(2.0 * (cx - minX) / spanX - 1.0)
            normY.append(2.0 * (cy - minY) / spanY - 1.0)
            for s in String(lk.ch).unicodeScalars {
                sig = (sig ^ UInt64(s.value)) &* 1099511628211
            }
            sig = (sig ^ 0xFF) &* 1099511628211
        }

        let info = LayoutInfo(
            keyChars: keyChars, charToIdx: charToIdx,
            normX: normX, normY: normY,
            minX: minX, maxX: maxX, minY: minY, maxY: maxY
        )
        return (info, sig)
    }

    /// Deterministic disk cache URL in `Library/Caches/TippwerkSwipeTrie/` for a static `.dict` file.
    private static func diskCacheURL(dictPath: String, extraURL: URL?,
                                     keyCharsSig: UInt64, minProb: Int, maxWords: Int) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = caches.appendingPathComponent("TippwerkSwipeTrie", isDirectory: true)
        let fm = FileManager.default
        var h: UInt64 = 14695981039346656037
        @inline(__always) func mix(_ v: UInt64) { h = (h ^ v) &* 1099511628211 }
        @inline(__always) func mixStr(_ s: String) {
            for b in s.utf8 { mix(UInt64(b)) }
            mix(0xFF)
        }
        mixStr("KTRIEV1")
        mixStr(dictPath)
        if let attrs = try? fm.attributesOfItem(atPath: dictPath) {
            if let sz = attrs[.size] as? NSNumber { mix(sz.uint64Value) }
            if let dt = attrs[.modificationDate] as? Date { mix(UInt64(bitPattern: Int64(dt.timeIntervalSince1970))) }
        }
        if let extraURL {
            mixStr(extraURL.path)
            if let attrs = try? fm.attributesOfItem(atPath: extraURL.path) {
                if let sz = attrs[.size] as? NSNumber { mix(sz.uint64Value) }
                if let dt = attrs[.modificationDate] as? Date { mix(UInt64(bitPattern: Int64(dt.timeIntervalSince1970))) }
            }
        }
        mix(keyCharsSig)
        mix(UInt64(bitPattern: Int64(minProb)))
        mix(UInt64(bitPattern: Int64(maxWords)))
        return dir.appendingPathComponent(String(format: "v1_%016llx.ktrie", h))
    }

    private static func pruneDiskCacheIfNeeded(in dir: URL, keepMax: Int = 10) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
                                                      options: .skipsHiddenFiles),
              files.count > keepMax else { return }
        let sorted = files.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for old in sorted.dropFirst(keepMax) { try? fm.removeItem(at: old) }
    }

    private func storeInCache(key: CacheKey, trie: TrieIndex) {
        cacheLock.lock()
        if let stale = trieCache.keys.first(where: { $0.dictKey == key.dictKey && $0.keyCharsSig == key.keyCharsSig }) {
            trieCache.removeValue(forKey: stale)
            trieCacheOrder.removeAll { $0 == stale }
        }
        if trieCache.count >= Self.maxCachedTries, let oldest = trieCacheOrder.first {
            trieCacheOrder.removeFirst()
            trieCache.removeValue(forKey: oldest)
        }
        trieCache[key] = trie
        trieCacheOrder.append(key)
        cacheLock.unlock()
    }

    private func trieIndex(for dict: LatinDictionary, layout: LayoutInfo, keyCharsSig: UInt64,
                           extraWords: [(word: String, freq: UInt8)] = [],
                           extraWordsURL: URL? = nil,
                           minProb: Int = 1, maxWords: Int = defaultMaxWords) -> TrieIndex {
        let dictKey = dict.filePath ?? "obj:\(UInt(bitPattern: ObjectIdentifier(dict)))"
        let extraHash: Int
        if extraWords.isEmpty {
            extraHash = 0
        } else {
            var h = Hasher()
            h.combine(extraWords.count)
            for item in extraWords { h.combine(item.word); h.combine(item.freq) }
            extraHash = h.finalize()
        }
        let key = CacheKey(dictKey: dictKey, generation: dict.generation,
                           keyCharsSig: keyCharsSig, extraWordsHash: extraHash,
                           extraURL: extraWordsURL, minProb: minProb, maxWords: maxWords)
        cacheLock.lock()
        if let cached = trieCache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        // Try persistent memory-mapped `.ktrie` cache for static `.dict` files (~0.2 ms, 0 MB dirty RAM).
        let cacheURL: URL? = (dict.filePath != nil && extraWords.isEmpty)
            ? Self.diskCacheURL(dictPath: dict.filePath!, extraURL: extraWordsURL,
                                keyCharsSig: keyCharsSig, minProb: minProb, maxWords: maxWords)
            : nil
        if let cacheURL,
           let mapped = try? NSData(contentsOf: cacheURL, options: .mappedIfSafe),
           let loaded = TrieIndex(data: mapped) {
            storeInCache(key: key, trie: loaded)
            return loaded
        }

        // Build inside an autoreleasepool and serialize to one flat binary blob.
        let blob: Data = autoreleasepool {
            Self.buildTrieBlob(for: dict, layout: layout, extraWords: extraWords,
                               extraWordsURL: extraWordsURL, minProb: minProb, maxWords: maxWords)
        }

        // Persist static `.dict` tries to disk and reopen via `.mappedIfSafe` so dirty RAM drops to 0 MB!
        let built: TrieIndex
        if let cacheURL {
            let dir = cacheURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if (try? blob.write(to: cacheURL, options: .atomic)) != nil,
               let mapped = try? NSData(contentsOf: cacheURL, options: .mappedIfSafe),
               let loaded = TrieIndex(data: mapped) {
                Self.pruneDiskCacheIfNeeded(in: dir)
                built = loaded
            } else {
                built = TrieIndex(data: blob as NSData)!
            }
        } else {
            built = TrieIndex(data: blob as NSData)!
        }

        storeInCache(key: key, trie: built)
        return built
    }

    private static func buildTrieBlob(for dict: LatinDictionary, layout: LayoutInfo,
                                      extraWords: [(word: String, freq: UInt8)],
                                      extraWordsURL: URL?,
                                      minProb: Int, maxWords: Int) -> Data {
        // Fast direct Unicode scalar -> keyIdx lookup table (avoids per-char String allocations
        // for ASCII + common Latin-1 umlauts/accents).
        var fastLUT = [UInt8](repeating: 0xFF, count: 256)
        for (ch, idx) in layout.charToIdx {
            for s in String(ch).unicodeScalars where s.value < 256 {
                fastLUT[Int(s.value)] = idx
            }
            for s in String(ch).uppercased().unicodeScalars where s.value < 256 {
                if fastLUT[Int(s.value)] == 0xFF { fastLUT[Int(s.value)] = idx }
            }
        }
        // Map German ß (0xDF) to ß key if present, else s.
        if fastLUT[0xDF] == 0xFF, let sIdx = layout.charToIdx["s"] {
            fastLUT[0xDF] = sIdx
        }
        // Pre-populate folded Latin-1 accented letters (À..ÿ) into the 256-entry LUT.
        for cp in 0xC0...0xFF where fastLUT[cp] == 0xFF {
            if let u = Unicode.Scalar(cp) {
                let folded = String(u).lowercased().folding(options: [.diacriticInsensitive], locale: nil)
                if let f = folded.first, let ki = layout.charToIdx[f] {
                    fastLUT[cp] = ki
                }
            }
        }

        let charToIdx = layout.charToIdx
        @inline(__always)
        func keyIndex(forCodePoint cp: Int32) -> UInt8? {
            if cp >= 0 && cp < 256 {
                let v = fastLUT[Int(cp)]
                return v == 0xFF ? nil : v
            }
            guard let scalar = Unicode.Scalar(UInt32(bitPattern: cp)) else { return nil }
            let ch = Character(scalar)
            if let i = charToIdx[ch] { return i }
            let lower = String(ch).lowercased()
            if let f = lower.first, let i = charToIdx[f] { return i }
            let folded = lower.folding(options: [.diacriticInsensitive], locale: nil)
            if let f = folded.first, let i = charToIdx[f] { return i }
            return nil
        }

        // Single-pass scan over the C++ Patricia trie (~2x faster than 2 native passes!):
        // buffer compact (keySeq, utf8Bytes, freq) in flat arenas, compute the frequency cutoff
        // from the in-memory histogram in 0.01 ms, then insert only kept words into the trie.
        struct RawEntry {
            let seqOff: UInt32
            let byteOff: UInt32
            let seqLen: UInt8
            let byteLen: UInt16
            let freq: UInt8
        }
        var rawEntries: [RawEntry] = []
        var rawSeqs: [UInt8] = []
        var tWordBytes: [UInt8] = []
        rawEntries.reserveCapacity(min(maxWords * 2, 160_000))
        rawSeqs.reserveCapacity(min(maxWords * 10, 900_000))
        tWordBytes.reserveCapacity(min(maxWords * 12, 1_200_000))

        var hist = [Int](repeating: 0, count: 256)
        var seq = [UInt8](repeating: 0, count: 24)

        dict.forEachWordWithProbability { cps, prob in
            guard prob >= minProb else { return }
            let len = cps.count
            guard len >= 2, len <= 24 else { return }

            var seqLen = 0
            var last: Int16 = -1
            for i in 0..<len {
                let cp = cps[i]
                if cp == 0x27 || cp == 0x2D || cp == 0x2019 { continue }
                guard let ki = keyIndex(forCodePoint: cp) else { return }
                if Int16(ki) == last { continue }
                last = Int16(ki)
                seq[seqLen] = ki
                seqLen += 1
            }
            guard seqLen >= 2 else { return }

            let sOff = UInt32(rawSeqs.count)
            for i in 0..<seqLen { rawSeqs.append(seq[i]) }

            let bOff = UInt32(tWordBytes.count)
            for i in 0..<len {
                let u = UInt32(bitPattern: cps[i])
                if u < 0x80 {
                    tWordBytes.append(UInt8(u))
                } else if u < 0x800 {
                    tWordBytes.append(UInt8(0xC0 | (u >> 6)))
                    tWordBytes.append(UInt8(0x80 | (u & 0x3F)))
                } else if u < 0x10000 {
                    tWordBytes.append(UInt8(0xE0 | (u >> 12)))
                    tWordBytes.append(UInt8(0x80 | ((u >> 6) & 0x3F)))
                    tWordBytes.append(UInt8(0x80 | (u & 0x3F)))
                } else if u <= 0x10FFFF {
                    tWordBytes.append(UInt8(0xF0 | (u >> 18)))
                    tWordBytes.append(UInt8(0x80 | ((u >> 12) & 0x3F)))
                    tWordBytes.append(UInt8(0x80 | ((u >> 6) & 0x3F)))
                    tWordBytes.append(UInt8(0x80 | (u & 0x3F)))
                }
            }
            let bLen = UInt16(min(tWordBytes.count - Int(bOff), Int(UInt16.max)))
            let f = UInt8(min(max(prob, 0), 255))
            hist[Int(f)] += 1
            rawEntries.append(RawEntry(seqOff: sOff, byteOff: bOff, seqLen: UInt8(seqLen), byteLen: bLen, freq: f))
        }

        // Pick a strict uniform frequency threshold `effectiveMinProb` (never cutting mid-alphabet).
        var effectiveMinProb = minProb
        if rawEntries.count > maxWords {
            var acc = 0
            for p in stride(from: 255, through: minProb, by: -1) {
                let c = hist[p]
                if acc + c > maxWords && acc >= maxWords / 2 {
                    effectiveMinProb = min(p + 1, 255)
                    break
                }
                acc += c
            }
        }

        // Zero-class, zero-String-allocation flat builder using the contiguous UTF-8 byte arena.
        struct TempNode {
            let lastKey: Int8
            var firstEdge: Int32 = -1
            var edgeCount: UInt8 = 0
            var firstWord: Int32 = -1
            var wordCount: UInt16 = 0
        }
        struct TempEdge {
            let keyIdx: UInt8
            let child: Int32
            let nextEdge: Int32
        }
        struct TempWord {
            let byteOffset: UInt32
            let byteLen: UInt16
            let freq: UInt8
            let nextWord: Int32
        }

        let estWords = min(rawEntries.count, maxWords) + extraWords.count + (extraWordsURL != nil ? 12_000 : 0)
        var tNodes: [TempNode] = [TempNode(lastKey: -1)]
        var tEdges: [TempEdge] = []
        var tWords: [TempWord] = []
        tNodes.reserveCapacity(min(estWords * 3, 240_000))
        tEdges.reserveCapacity(min(estWords * 3, 240_000))
        tWords.reserveCapacity(estWords)

        @inline(__always)
        func insertPathSlice(seqStart: Int, seqLen: Int, byteOffset: UInt32, byteLen: UInt16, freq: UInt8, from source: [UInt8]) {
            var cur: Int32 = 0
            for i in 0..<seqLen {
                let ki = source[seqStart + i]
                var e = tNodes[Int(cur)].firstEdge
                var found: Int32 = -1
                while e >= 0 {
                    let edge = tEdges[Int(e)]
                    if edge.keyIdx == ki { found = edge.child; break }
                    e = edge.nextEdge
                }
                if found >= 0 {
                    cur = found
                } else {
                    let nextId = Int32(tNodes.count)
                    tNodes.append(TempNode(lastKey: Int8(ki)))
                    let edgeIdx = Int32(tEdges.count)
                    tEdges.append(TempEdge(keyIdx: ki, child: nextId, nextEdge: tNodes[Int(cur)].firstEdge))
                    tNodes[Int(cur)].firstEdge = edgeIdx
                    tNodes[Int(cur)].edgeCount &+= 1
                    cur = nextId
                }
            }
            let wIdx = Int32(tWords.count)
            tWords.append(TempWord(
                byteOffset: byteOffset,
                byteLen: byteLen,
                freq: freq,
                nextWord: tNodes[Int(cur)].firstWord
            ))
            tNodes[Int(cur)].firstWord = wIdx
            tNodes[Int(cur)].wordCount &+= 1
        }

        for entry in rawEntries where Int(entry.freq) >= effectiveMinProb {
            insertPathSlice(seqStart: Int(entry.seqOff), seqLen: Int(entry.seqLen),
                            byteOffset: entry.byteOff, byteLen: entry.byteLen,
                            freq: entry.freq, from: rawSeqs)
        }
        rawEntries.removeAll(keepingCapacity: false)
        rawSeqs.removeAll(keepingCapacity: false)

        // Helper to insert a UTF-8 word slice (used for both `extraWords` and streamed `extraWordsURL`).
        func insertExtraWord<S: StringProtocol>(_ w: S, freq: UInt8) {
            guard w.count >= 2, w.count <= 24 else { return }
            var seqLen = 0
            var last: Int16 = -1
            for s in w.unicodeScalars {
                let cp = Int32(bitPattern: s.value)
                if cp == 0x27 || cp == 0x2D || cp == 0x2019 { continue }
                guard let ki = keyIndex(forCodePoint: cp) else { return }
                if Int16(ki) == last { continue }
                last = Int16(ki)
                seq[seqLen] = ki
                seqLen += 1
                if seqLen >= 24 { break }
            }
            guard seqLen >= 2 else { return }
            let bOff = UInt32(tWordBytes.count)
            tWordBytes.append(contentsOf: w.utf8)
            let bLen = UInt16(min(tWordBytes.count - Int(bOff), Int(UInt16.max)))
            insertPathSlice(seqStart: 0, seqLen: seqLen, byteOffset: bOff, byteLen: bLen, freq: freq, from: seq)
        }

        for item in extraWords {
            insertExtraWord(item.word, freq: item.freq)
        }
        // Stream curated modern/umlaut supplement words directly from disk (e.g. `de_modern_swipe.txt`)
        // keeping words with prob >= 50 (~10k everyday umlaut/modern words) and freeing the buffer immediately.
        if let extraWordsURL, let text = try? String(contentsOf: extraWordsURL, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                guard let tab = line.firstIndex(of: "\t") else { continue }
                let f = Int(line[line.index(after: tab)...]) ?? 80
                if f < 50 { continue }
                insertExtraWord(line[..<tab], freq: UInt8(min(max(f, 1), 255)))
            }
        }

        // Flatten into contiguous bit-packed arrays + UTF-8 byte arena, then pack into one blob.
        var flatNodes: [TrieNode] = []
        var flatEdges: [PackedEdge] = []
        var flatWordBytes: [UInt8] = []
        var flatWordOffsets: [UInt32] = []
        var flatWordFreqs: [UInt8] = []
        flatNodes.reserveCapacity(tNodes.count)
        flatEdges.reserveCapacity(tEdges.count)
        flatWordBytes.reserveCapacity(tWordBytes.count)
        flatWordOffsets.reserveCapacity(tWords.count + 1)
        flatWordFreqs.reserveCapacity(tWords.count)

        var tmpW: [TempWord] = []
        tmpW.reserveCapacity(8)

        for tn in tNodes {
            let eOff = UInt32(flatEdges.count)
            var e = tn.firstEdge
            while e >= 0 {
                let te = tEdges[Int(e)]
                flatEdges.append(PackedEdge(keyIdx: te.keyIdx, child: te.child))
                e = te.nextEdge
            }
            let wOff = UInt32(flatWordFreqs.count)
            if tn.wordCount > 0 {
                tmpW.removeAll(keepingCapacity: true)
                var wi = tn.firstWord
                while wi >= 0 {
                    let tw = tWords[Int(wi)]
                    tmpW.append(tw)
                    wi = tw.nextWord
                }
                if tmpW.count > 1 { tmpW.sort { $0.freq > $1.freq } }
                let keepCount = min(tmpW.count, 6)
                for k in 0..<keepCount {
                    let tw = tmpW[k]
                    flatWordOffsets.append(UInt32(flatWordBytes.count))
                    let s = Int(tw.byteOffset)
                    flatWordBytes.append(contentsOf: tWordBytes[s..<(s + Int(tw.byteLen))])
                    flatWordFreqs.append(tw.freq)
                }
                flatNodes.append(TrieNode(
                    edgeOffset: eOff, wordOffset: wOff,
                    lastKey: tn.lastKey, edgeCount: tn.edgeCount,
                    wordCount: UInt8(keepCount)
                ))
            } else {
                flatNodes.append(TrieNode(
                    edgeOffset: eOff, wordOffset: wOff,
                    lastKey: tn.lastKey, edgeCount: tn.edgeCount,
                    wordCount: 0
                ))
            }
        }
        flatWordOffsets.append(UInt32(flatWordBytes.count))

        tNodes.removeAll(keepingCapacity: false)
        tEdges.removeAll(keepingCapacity: false)
        tWords.removeAll(keepingCapacity: false)
        tWordBytes.removeAll(keepingCapacity: false)

        return TrieIndex.serialize(
            nodes: flatNodes,
            edges: flatEdges,
            wordByteOffsets: flatWordOffsets,
            wordFreqs: flatWordFreqs,
            wordBytes: flatWordBytes
        )
    }

    // MARK: - Math Helpers

    @inline(__always)
    private static func logAddExp(_ a: Float, _ b: Float) -> Float {
        if a <= -1e20 { return b }
        if b <= -1e20 { return a }
        if a > b {
            return a + log1pf(expf(b - a))
        } else {
            return b + log1pf(expf(a - b))
        }
    }

    private static func resampleWithTime(xs: [Float], ys: [Float], times: [Int32], count: Int) -> ([Float], [Float], [Float], Float) {
        let m = xs.count
        var linT = [Float](repeating: 0, count: count)
        let invCm1: Float = count > 1 ? 1.0 / Float(count - 1) : 0
        for i in 0..<count { linT[i] = Float(i) * invCm1 }

        var cum = [Float](repeating: 0, count: m)
        for i in 1..<m {
            cum[i] = cum[i - 1] + hypotf(xs[i] - xs[i - 1], ys[i] - ys[i - 1])
        }
        let total = cum[m - 1]
        if total < 1e-6 {
            return ([Float](repeating: xs[0], count: count), [Float](repeating: ys[0], count: count), linT, 0)
        }

        let hasTimes = times.count >= m && (times[m - 1] - times[0]) > 1
        let t0 = hasTimes ? Float(times[0]) : 0
        let invTSpan = hasTimes ? 1.0 / Float(times[m - 1] - times[0]) : 0

        var outX = [Float](repeating: 0, count: count)
        var outY = [Float](repeating: 0, count: count)
        var outT = [Float](repeating: 0, count: count)
        var seg = 0
        for i in 0..<count {
            let target = total * Float(i) * invCm1
            while seg + 1 < m - 1 && cum[seg + 1] < target { seg += 1 }
            let segLen = cum[seg + 1] - cum[seg]
            let frac = segLen > 1e-6 ? min(max((target - cum[seg]) / segLen, 0), 1) : 0
            outX[i] = xs[seg] + (xs[seg + 1] - xs[seg]) * frac
            outY[i] = ys[seg] + (ys[seg + 1] - ys[seg]) * frac
            if hasTimes {
                let ta = min(max((Float(times[seg]) - t0) * invTSpan, 0), 1)
                let tb = min(max((Float(times[seg + 1]) - t0) * invTSpan, 0), 1)
                outT[i] = ta + (tb - ta) * frac
            } else {
                outT[i] = linT[i]
            }
        }
        return (outX, outY, outT, total)
    }

    /// Loads a lightweight `word\tfreq` supplement word list (e.g. `de_modern_swipe.txt`).
    public static func loadSupplementWords(from url: URL) -> [(word: String, freq: UInt8)] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var out: [(word: String, freq: UInt8)] = []
        out.reserveCapacity(24_000)
        for line in text.split(separator: "\n") {
            guard let tab = line.firstIndex(of: "\t") else { continue }
            let w = String(line[..<tab])
            let f = Int(line[line.index(after: tab)...]) ?? 80
            if w.count >= 2 {
                out.append((w, UInt8(min(max(f, 1), 255))))
            }
        }
        return out
    }
}
