import UIKit

/// The voice panel's animation inside its pill: three travelling waves lit up in a grid of dots
/// that follows the pill's rounded outline, higher with the voice, coloured from a palette.
final class VoiceVisualizer: UIView {
    enum Mode { case idle, listening, thinking }

    var mode: Mode = .idle {
        didSet { if mode != .listening { target = 0 } }
    }
    /// The unlit dots.
    var ink: UIColor = .white
    /// Colour stops spread across the pill (and drifting slowly).
    var palette: Dictation.Palette = .rainbow {
        didSet {
            stops = palette.rgb.map { (CGFloat($0.0), CGFloat($0.1), CGFloat($0.2)) }
            setNeedsDisplay()
        }
    }
    private lazy var stops: [(CGFloat, CGFloat, CGFloat)] = palette.rgb.map { (CGFloat($0.0), CGFloat($0.1), CGFloat($0.2)) }

    /// A still frame for the previews in Settings: loud, at a moment when the three waves run
    /// clearly apart, so the palette shows on each of them. No animation.
    func showStill() {
        mode = .listening
        isRunning = false
        time = 5.99
        amplitude = 0.85
        setNeedsDisplay()
    }

    private var target: CGFloat = 0
    private var amplitude: CGFloat = 0
    private var time: CGFloat = 0
    private var link: CADisplayLink?

    /// (cycles across the pill, speed, phase, weight, palette offset)
    private static let waves: [(f: CGFloat, v: CGFloat, p: CGFloat, w: CGFloat, shift: CGFloat)] = [
        (1.3, 2.4, 0.0, 1.0, 0.0), (2.2, -1.8, 1.7, 0.75, 0.33), (3.4, 3.1, 4.0, 0.5, 0.66),
    ]

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Loudness 0…1 from the microphone.
    func setLevel(_ level: CGFloat) {
        guard mode == .listening else { return }
        target = level
    }

    /// Cleared by a container that is hidden (the keyboard's voice panel), which a hidden ancestor
    /// can't tell this view by itself. The animation only runs while it can be seen.
    var isRunning = true {
        didSet { updateLink() }
    }

    override var isHidden: Bool {
        didSet { updateLink() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateLink()
    }

    private func updateLink() {
        let wanted = window != nil && isRunning && !isHidden
        guard wanted != (link != nil) else { return }
        link?.invalidate()
        link = nil
        guard wanted else { return }
        let l = CADisplayLink(target: WeakLink(self), selector: #selector(WeakLink.tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
    }

    fileprivate func tick(_ link: CADisplayLink) {
        guard !isHidden, window != nil else { return }
        let dt = CGFloat(min(max(link.targetTimestamp - link.timestamp, 1.0 / 120), 1.0 / 20))
        time += dt
        let rate: CGFloat = target > amplitude ? 14 : 4
        amplitude += (target - amplitude) * min(1, rate * dt)
        setNeedsDisplay()
    }

    /// Half the pill's inner height at `x` (smaller towards the rounded ends).
    private func halfHeight(at x: CGFloat) -> CGFloat {
        let r = bounds.height / 2
        let d = min(x, bounds.width - x)
        guard d < r else { return r }
        let dx = r - max(d, 0)
        return sqrt(max(r * r - dx * dx, 0))
    }

    /// The palette looked up cyclically at `t` (0…1 wraps), blended smoothly between stops.
    private func paletteColor(_ stops: [(CGFloat, CGFloat, CGFloat)], at t: CGFloat) -> (CGFloat, CGFloat, CGFloat) {
        guard stops.count > 1 else { return stops.first ?? (1, 1, 1) }
        let x = (t.truncatingRemainder(dividingBy: 1) + 1).truncatingRemainder(dividingBy: 1) * CGFloat(stops.count)
        let i = Int(x) % stops.count, j = (i + 1) % stops.count
        let f = x - floor(x)
        let s = f * f * (3 - 2 * f)
        let a = stops[i], b = stops[j]
        return (a.0 + (b.0 - a.0) * s, a.1 + (b.1 - a.1) * s, a.2 + (b.2 - a.2) * s)
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), bounds.width > 0 else { return }
        let w = bounds.width, h = bounds.height, mid = h / 2
        let spacing: CGFloat = 4.5
        let cols = Int((w - spacing) / spacing)
        let rows = Int((h - spacing) / spacing) | 1
        let x0 = (w - CGFloat(cols - 1) * spacing) / 2
        let y0 = mid - CGFloat(rows / 2) * spacing
        let amp: CGFloat = mode == .thinking ? 0.18 : 0.06 + amplitude * 0.94
        let sweep = (sin(time * 2.2) + 1) / 2
        let drift = time * 0.06

        // Unlit dots all share one colour: collected into one path and filled once. Lit dots set
        // their colour by components (no UIColor per dot); the palette is looked up per column.
        let unlit = CGMutablePath()
        let dim: CGFloat = 1.1
        for c in 0..<cols {
            let x = x0 + CGFloat(c) * spacing
            // Only dots inside the pill's rounded outline, a little in from its edge.
            let room = halfHeight(at: x) - 3.5
            guard room > 0 else { continue }
            let u = x / w
            let envelope = pow(sin(CGFloat.pi * min(max(u, 0), 1)), 1.4)
            var heights: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
            var colors: [(CGFloat, CGFloat, CGFloat)] = []
            colors.reserveCapacity(3)
            for (i, wave) in Self.waves.enumerated() {
                let height = amp * envelope * wave.w * sin(2 * CGFloat.pi * wave.f * u + wave.v * time + wave.p) * room
                if i == 0 { heights.0 = height } else if i == 1 { heights.1 = height } else { heights.2 = height }
                colors.append(paletteColor(stops, at: u * 0.7 + wave.shift + drift))
            }
            var glow: CGFloat = 1
            if mode == .thinking {
                let d = u - sweep
                glow = 0.35 + 0.65 * exp(-d * d / 0.012)
            } else if mode == .idle {
                glow = 0.45
            }
            for r in 0..<rows {
                let y = y0 + CGFloat(r) * spacing
                let dy = abs(y - mid)
                guard dy <= room else { continue }
                // Each wave lights the dots near it in its own part of the palette; where waves
                // cross, the colours mix.
                var total: CGFloat = 0, cr: CGFloat = 0, cg: CGFloat = 0, cb: CGFloat = 0
                for i in 0..<3 {
                    let height = i == 0 ? heights.0 : i == 1 ? heights.1 : heights.2
                    let d = (y - mid - height) / spacing
                    let v = exp(-d * d / 0.45) * (i == 0 ? 0.9 : 0.6)
                    guard v > 0.01 else { continue }
                    let col = colors[i]
                    total += v
                    cr += v * col.0; cg += v * col.1; cb += v * col.2
                }
                // Dots near the outline glow a little less, which rounds the shape off.
                let edge = min(1, (room - dy) / 4 + 0.35)
                let level = min(1, total * glow) * edge
                if level < 0.14 || total <= 0 {
                    unlit.addEllipse(in: CGRect(x: x - dim, y: y - dim, width: dim * 2, height: dim * 2))
                    continue
                }
                let radius: CGFloat = level > 0.6 ? 1.6 : level > 0.3 ? 1.35 : 1.1
                ctx.setFillColor(red: cr / total, green: cg / total, blue: cb / total, alpha: 0.25 + 0.75 * level)
                ctx.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
            }
        }
        ctx.addPath(unlit)
        ctx.setFillColor(ink.withAlphaComponent(0.09).cgColor)
        ctx.fillPath()
    }
}

/// CADisplayLink retains its target; this breaks the cycle.
private final class WeakLink: NSObject {
    weak var view: VoiceVisualizer?
    init(_ view: VoiceVisualizer) { self.view = view }
    @objc func tick(_ link: CADisplayLink) {
        if let view { view.tick(link) } else { link.invalidate() }
    }
}
