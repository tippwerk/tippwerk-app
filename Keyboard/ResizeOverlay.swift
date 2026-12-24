import UIKit

/// Resize mode inside the keyboard: an overlay over the whole keyboard with drag handles
/// for the height (top edge), the one-handed width (inner edge) and the split gap (inner edges of
/// both halves), plus reset and done. The controller applies the sizes; this view only reports
/// where the finger is.
final class ResizeOverlay: UIView {
    enum Handle { case top, oneHandedEdge, splitLeft, splitRight }

    /// Finger position as (x, distance from the bottom edge). The keyboard grows upwards and its
    /// bottom stays put, so this stays meaningful while the overlay's own height changes.
    var onDrag: ((Handle, CGPoint, UIGestureRecognizer.State) -> Void)?
    var onReset: (() -> Void)?
    var onDone: (() -> Void)?

    /// Frame of the keys in this view's coordinates.
    var keysFrame: CGRect = .zero { didSet { if keysFrame != oldValue { setNeedsLayout() } } }
    /// x of the one-handed keys' inner edge, if the one-handed mode is on.
    var oneHandedEdge: CGFloat? { didSet { if oneHandedEdge != oldValue { setNeedsLayout() } } }
    /// x of the left half's right edge and the right half's left edge in split mode.
    var splitEdges: (left: CGFloat, right: CGFloat)? {
        didSet { if splitEdges?.left != oldValue?.left || splitEdges?.right != oldValue?.right { setNeedsLayout() } }
    }
    var valueText: String? { get { value.text } set { value.text = newValue } }

    private let outline = UIView()
    private let topBand = UIView()
    private let topPill = UIImageView()
    private let value = UILabel()
    private let sideHandle = UIView()
    private let splitLeftHandle = UIView()
    private let splitRightHandle = UIView()
    private let reset = UIButton(type: .custom)
    private let done = UIButton(type: .custom)

    init(theme: Theme) {
        super.init(frame: .zero)
        // Dims the keys (dark mode first: a black veil reads well on both) and takes every touch.
        backgroundColor = UIColor.black.withAlphaComponent(0.45)
        outline.layer.borderColor = theme.accent.cgColor
        outline.layer.borderWidth = 2
        outline.layer.cornerRadius = 8
        outline.layer.cornerCurve = .continuous
        outline.isUserInteractionEnabled = false
        addSubview(outline)

        topBand.backgroundColor = Theme.touchableClear
        let config = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        topPill.image = UIImage(systemName: "arrow.up.and.down", withConfiguration: config)
        topPill.contentMode = .center
        topPill.tintColor = theme.onAccent
        topPill.backgroundColor = theme.accent
        topPill.layer.cornerRadius = 14
        topBand.addSubview(topPill)
        value.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        value.textColor = .white
        value.textAlignment = .center
        value.adjustsFontSizeToFitWidth = true
        value.minimumScaleFactor = 0.7
        topBand.addSubview(value)
        addSubview(topBand)
        addPan(to: topBand, .top)

        for (v, h) in [(sideHandle, Handle.oneHandedEdge), (splitLeftHandle, .splitLeft), (splitRightHandle, .splitRight)] {
            v.backgroundColor = Theme.touchableClear
            let grip = UIImageView(image: UIImage(systemName: "arrow.left.and.right", withConfiguration: config))
            grip.contentMode = .center
            grip.tintColor = theme.onAccent
            grip.backgroundColor = theme.accent
            grip.layer.cornerRadius = 14
            grip.tag = 1
            v.addSubview(grip)
            addSubview(v)
            addPan(to: v, h)
        }

        for (b, title, filled) in [(reset, String(localized: "Reset"), false), (done, String(localized: "Done"), true)] {
            b.setTitle(title, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 16, weight: filled ? .semibold : .regular)
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            b.setTitleColor(filled ? theme.onAccent : theme.label, for: .normal)
            b.backgroundColor = filled ? theme.accent : theme.key
            b.layer.cornerRadius = 10
            b.layer.cornerCurve = .continuous
            addSubview(b)
        }
        reset.addAction(UIAction { [weak self] _ in Feedback.click(); self?.onReset?() }, for: .touchUpInside)
        done.addAction(UIAction { [weak self] _ in Feedback.click(); self?.onDone?() }, for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func addPan(to v: UIView, _ handle: Handle) {
        let pan = UIPanGestureRecognizer(target: nil, action: nil)
        pan.maximumNumberOfTouches = 1
        pan.addTarget(self, action: #selector(panned(_:)))
        v.addGestureRecognizer(pan)
        handles[ObjectIdentifier(pan)] = handle
    }

    private var handles: [ObjectIdentifier: Handle] = [:]

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        guard let handle = handles[ObjectIdentifier(g)] else { return }
        let p = g.location(in: self)
        if g.state == .began { Feedback.click() }
        onDrag?(handle, CGPoint(x: p.x, y: bounds.height - p.y), g.state)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let keys = keysFrame.isEmpty ? bounds : keysFrame
        outline.frame = keys.insetBy(dx: 1, dy: 1)
        topBand.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(44, keys.minY))
        topPill.frame = CGRect(x: (bounds.width - 56) / 2, y: 8, width: 56, height: 28)
        value.frame = CGRect(x: topPill.frame.maxX + 10, y: 8, width: bounds.width - topPill.frame.maxX - 20, height: 28)

        let handleHeight = min(keys.height - 16, 120)
        func place(_ v: UIView, at x: CGFloat?) {
            v.isHidden = x == nil
            guard let x else { return }
            v.frame = CGRect(x: x - 22, y: keys.midY - handleHeight / 2, width: 44, height: handleHeight)
            v.viewWithTag(1)?.frame = CGRect(x: 8, y: (handleHeight - 56) / 2, width: 28, height: 56)
        }
        place(sideHandle, at: oneHandedEdge)
        place(splitLeftHandle, at: splitEdges?.left)
        place(splitRightHandle, at: splitEdges?.right)

        // Buttons in the middle of the keys (in split mode: in the gap if it is wide enough).
        let gapWidth = splitEdges.map { $0.right - $0.left } ?? 0
        let stacked = gapWidth > 0 && gapWidth < 260
        let w: CGFloat = stacked ? max(60, min(120, gapWidth - 56)) : 120, h: CGFloat = 44
        if stacked {
            reset.frame = CGRect(x: keys.midX - w / 2, y: keys.midY - h - 4, width: w, height: h)
            done.frame = CGRect(x: keys.midX - w / 2, y: keys.midY + 4, width: w, height: h)
        } else {
            reset.frame = CGRect(x: keys.midX - w - 6, y: keys.midY - h / 2, width: w, height: h)
            done.frame = CGRect(x: keys.midX + 6, y: keys.midY - h / 2, width: w, height: h)
        }
    }
}
