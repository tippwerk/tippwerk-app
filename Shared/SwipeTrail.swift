import CoreGraphics
import Foundation

/// Builds the tapered swipe-typing trail: thick under the thumb and smoothly narrowing toward the
/// trailing end, optionally capped to a configurable maximum arc length.
enum SwipeTrail {
    /// Radius directly under the thumb (9.5 pt diameter).
    static let headRadius: CGFloat = 4.75
    /// Radius at the trailing tip (1.2 pt diameter).
    static let tailRadius: CGFloat = 0.6
    /// Taper curve exponent (> 1 keeps the tail slender and swells smoothly toward the thumb).
    static let taperExponent: CGFloat = 1.25
    /// Default maximum visible trail length in points.
    static let defaultMaxLength: Double = 220
    /// Configurable bounds in points; stored value <= 0 means unlimited.
    static let minLength: Double = 60
    static let maxLength: Double = 600
    static let step: Double = 20
    /// One slider step past `maxLength` represents an unlimited trail.
    static let unlimitedSliderValue: Double = maxLength + step

    private static let minSampleSpacing: CGFloat = 3.0
    /// Caps smoothed vertices on unlimited trails so extreme swipes stay fast without shifting spacing.
    private static let maxUnlimitedSmoothedPoints = 260

    /// Slices `points` (ordered oldest -> newest) from the thumb backwards so the total arc length
    /// does not exceed `maxLength`, linearly interpolating the exact tail endpoint so it glides
    /// smoothly instead of popping vertex by vertex. `nil` or `<= 0` keeps the full path.
    static func trimmedPoints(from points: [CGPoint], maxLength: CGFloat?) -> [CGPoint] {
        guard points.count > 1, let maxLength, maxLength > 0 else { return points }
        var reversed: [CGPoint] = []
        reversed.reserveCapacity(min(points.count, 128))
        reversed.append(points[points.count - 1])
        var accumulated: CGFloat = 0
        var i = points.count - 1
        while i > 0 {
            let curr = points[i]
            let prev = points[i - 1]
            let seg = hypot(curr.x - prev.x, curr.y - prev.y)
            i -= 1
            if seg < 0.001 { continue }
            if accumulated + seg >= maxLength {
                let frac = (maxLength - accumulated) / seg
                let tail = CGPoint(
                    x: curr.x + (prev.x - curr.x) * frac,
                    y: curr.y + (prev.y - curr.y) * frac
                )
                reversed.append(tail)
                break
            }
            accumulated += seg
            reversed.append(prev)
        }
        return reversed.reversed()
    }

    /// Returns a filled non-zero-winding `CGPath` forming the exact variable-radius envelope of the
    /// swipe trail (thickest at `rawPoints.last`, tapering smoothly toward the tail).
    ///
    /// Decimation and Chaikin smoothing run *before* arc-length trimming, anchored to the fixed
    /// gesture start `rawPoints[0]` with constant `minSampleSpacing`. That keeps every interior
    /// vertex stationary in screen space as the trail grows past `maxLength` — eliminating the
    /// whole-curve jitter/twitching that occurs when decimation re-phases from a moving tail.
    static func path(from rawPoints: [CGPoint], maxLength: CGFloat?) -> CGPath {
        let path = CGMutablePath()
        guard let head = rawPoints.last else { return path }

        let decimated = decimateStable(rawPoints)
        let smoothed = smooth(decimated)
        let points: [CGPoint]
        if let maxLength, maxLength > 0 {
            points = trimmedPoints(from: smoothed, maxLength: maxLength)
        } else if smoothed.count > maxUnlimitedSmoothedPoints {
            points = Array(smoothed.suffix(maxUnlimitedSmoothedPoints))
        } else {
            points = smoothed
        }
        guard points.count > 1 else {
            addCircle(to: path, center: head, radius: headRadius)
            return path
        }

        var cumLen = [CGFloat](repeating: 0, count: points.count)
        for i in 1..<points.count {
            cumLen[i] = cumLen[i - 1] + hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)
        }
        let totalLen = cumLen[points.count - 1]
        guard totalLen >= 0.5 else {
            addCircle(to: path, center: head, radius: headRadius)
            return path
        }

        let span = headRadius - tailRadius
        var radii = [CGFloat](repeating: 0, count: points.count)
        for i in 0..<points.count {
            let t = cumLen[i] / totalLen
            radii[i] = tailRadius + span * pow(t, taperExponent)
        }

        // Every disk and external-bitangent trapezoid uses positive orientation so overlapping
        // joints and 180-degree hairpins union cleanly under `.nonZero` fill with uniform opacity.
        for i in 0..<points.count {
            addCircle(to: path, center: points[i], radius: radii[i])
        }
        for i in 0..<(points.count - 1) {
            let p0 = points[i], p1 = points[i + 1]
            let r0 = radii[i], r1 = radii[i + 1]
            let dx = p1.x - p0.x
            let dy = p1.y - p0.y
            let d = hypot(dx, dy)
            // When one disk encloses the other, no connecting trapezoid is needed.
            guard d > abs(r1 - r0) + 1e-4 else { continue }
            let ux = dx / d
            let uy = dy / d
            let cosA = max(-1, min(1, (r0 - r1) / d))
            let sinA = sqrt(max(0, 1 - cosA * cosA))
            let px = -uy
            let py = ux
            let nLx = cosA * ux + sinA * px
            let nLy = cosA * uy + sinA * py
            let nRx = cosA * ux - sinA * px
            let nRy = cosA * uy - sinA * py
            let a = CGPoint(x: p0.x + r0 * nLx, y: p0.y + r0 * nLy)
            let b = CGPoint(x: p1.x + r1 * nLx, y: p1.y + r1 * nLy)
            let c = CGPoint(x: p1.x + r1 * nRx, y: p1.y + r1 * nRy)
            let dPt = CGPoint(x: p0.x + r0 * nRx, y: p0.y + r0 * nRy)
            path.move(to: a)
            path.addLine(to: dPt)
            path.addLine(to: c)
            path.addLine(to: b)
            path.closeSubpath()
        }
        return path
    }

    private static func addCircle(to path: CGMutablePath, center: CGPoint, radius: CGFloat) {
        guard radius > 0.05 else { return }
        path.move(to: CGPoint(x: center.x + radius, y: center.y))
        path.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        path.closeSubpath()
    }

    /// Removes sub-pixel touch jitter using a fixed spacing anchored to `points[0]` so previously
    /// accepted vertices never shift as new touch samples arrive.
    static func decimateStable(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var out: [CGPoint] = []
        out.reserveCapacity(min(points.count, 256))
        var last = points[0]
        out.append(last)
        for i in 1..<(points.count - 1) {
            let p = points[i]
            if hypot(p.x - last.x, p.y - last.y) >= minSampleSpacing {
                out.append(p)
                last = p
            }
        }
        let head = points[points.count - 1]
        if hypot(head.x - last.x, head.y - last.y) >= 0.25 {
            out.append(head)
        }
        return out
    }

    /// One endpoint-preserving Chaikin corner-cutting pass for fluid curves without faceting.
    static func smooth(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count >= 3 else { return points }
        var out: [CGPoint] = []
        out.reserveCapacity(points.count * 2)
        out.append(points[0])
        for i in 0..<(points.count - 1) {
            let a = points[i]
            let b = points[i + 1]
            if i > 0 {
                out.append(CGPoint(x: 0.75 * a.x + 0.25 * b.x, y: 0.75 * a.y + 0.25 * b.y))
            }
            if i < points.count - 2 {
                out.append(CGPoint(x: 0.25 * a.x + 0.75 * b.x, y: 0.25 * a.y + 0.75 * b.y))
            }
        }
        out.append(points[points.count - 1])
        return out
    }
}
