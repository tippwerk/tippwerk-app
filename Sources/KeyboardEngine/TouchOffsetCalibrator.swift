import Foundation

/// On-device adaptive touch-offset calibration ("thumb bias learning").
///
/// People consistently tap keys slightly off-center depending on hand/thumb geometry (e.g. a few
/// points right and down). This learns a small, bounded per-key running average in normalized key
/// units from cleanly recognized words and gently shifts raw touches back toward the intended key.
/// Everything stays local and can be cleared with learned words.
public final class TouchOffsetCalibrator {
    public struct Entry: Codable, Equatable {
        public var dx: Double
        public var dy: Double
        public var count: Int
    }

    private var entries: [String: Entry] = [:]
    private let lock = NSLock()

    /// Maximum learned offset in key-width / key-height fractions (never drifts onto a neighbour).
    public static let maxOffset: Double = 0.28
    /// Touches farther than this from the tapped key center are treated as outliers and ignored.
    public static let outlierLimit: Double = 0.65
    /// Exponential moving average learning rate for established keys.
    public static let alpha: Double = 0.08
    /// Number of clean samples before applying full calibration weight.
    public static let rampSamples: Double = 8.0
    /// Minimum samples before applying any correction to a key.
    public static let minSamples: Int = 3
    /// Fraction of the learned offset applied back to touches (conservative to avoid overshoot).
    public static let applyFactor: Double = 0.6

    public init() {}

    private static func bucketKey(letter: String, orientation: String) -> String {
        "\(orientation):\(letter.lowercased())"
    }

    /// Returns a bias-compensated touch coordinate `(x, y)` in layout points.
    public func adjust(x: Double, y: Double, on layout: PlacedLayout, orientation: String) -> (x: Double, y: Double) {
        guard let rawKey = layout.key(at: x, y),
              rawKey.spec.isLetter,
              case .character(let ch) = rawKey.spec.action else {
            return (x, y)
        }
        let key = Self.bucketKey(letter: ch, orientation: orientation)
        let entry: Entry?
        lock.lock()
        entry = entries[key]
        lock.unlock()
        guard let entry, entry.count >= Self.minSamples else { return (x, y) }
        let weight = min(1.0, Double(entry.count) / Self.rampSamples) * Self.applyFactor
        let adjX = x - entry.dx * rawKey.frame.width * weight
        let adjY = y - entry.dy * rawKey.frame.height * weight
        return (adjX, adjY)
    }

    /// Records clean touch offsets from a word that was typed letter-by-letter and recognized
    /// without auto-correction. Coordinates in `composer` are in scaled `geometry` pixels.
    public func record(composer: WordComposer, geometry: KeyboardGeometry, orientation: String) {
        guard !composer.isResumed, composer.codePoints.count >= 3 else { return }
        var keyByCode: [Int32: GeometryKey] = [:]
        keyByCode.reserveCapacity(geometry.keys.count)
        for k in geometry.keys { keyByCode[k.code] = k }

        var updates: [(String, Double, Double)] = []
        updates.reserveCapacity(composer.codePoints.count)

        for i in 0..<composer.codePoints.count {
            let x = composer.xs[i], y = composer.ys[i]
            guard x >= 0, y >= 0 else { continue }
            guard let scalar = Unicode.Scalar(UInt32(composer.codePoints[i])) else { continue }
            let lower = String(Character(scalar)).lowercased()
            guard lower.count == 1, let lowerScalar = lower.unicodeScalars.first else { continue }
            let code = Int32(lowerScalar.value)
            guard let key = keyByCode[code], key.width > 0, key.height > 0 else { continue }
            let cx = Double(key.x) + Double(key.width) / 2.0
            let cy = Double(key.y) + Double(key.height) / 2.0
            let dx = (Double(x) - cx) / Double(key.width)
            let dy = (Double(y) - cy) / Double(key.height)
            guard abs(dx) <= Self.outlierLimit && abs(dy) <= Self.outlierLimit else { continue }
            updates.append((Self.bucketKey(letter: lower, orientation: orientation), dx, dy))
        }
        guard !updates.isEmpty else { return }

        lock.lock()
        for (bucket, dx, dy) in updates {
            if var e = entries[bucket] {
                let lr = max(Self.alpha, 1.0 / Double(e.count + 1))
                e.dx = Self.clamp(e.dx + lr * (dx - e.dx), limit: Self.maxOffset)
                e.dy = Self.clamp(e.dy + lr * (dy - e.dy), limit: Self.maxOffset)
                e.count = min(e.count + 1, 10_000)
                entries[bucket] = e
            } else {
                entries[bucket] = Entry(dx: Self.clamp(dx, limit: Self.maxOffset),
                                        dy: Self.clamp(dy, limit: Self.maxOffset),
                                        count: 1)
            }
        }
        lock.unlock()
    }

    public func entry(for letter: String, orientation: String) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return entries[Self.bucketKey(letter: letter, orientation: orientation)]
    }

    public func reset() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    public func encode() -> Data? {
        lock.lock()
        let copy = entries
        lock.unlock()
        return try? JSONEncoder().encode(copy)
    }

    public func load(from data: Data) {
        guard let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else { return }
        lock.lock()
        entries = decoded
        lock.unlock()
    }

    private static func clamp(_ v: Double, limit: Double) -> Double {
        min(max(v, -limit), limit)
    }
}
