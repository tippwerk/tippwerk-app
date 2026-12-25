import UIKit
import CoreText
import KeyboardEngine

protocol KeyboardViewDelegate: AnyObject {
    /// A key was tapped. `point` is the touch-down location in this view's coordinates.
    func keyboardView(_ view: KeyboardView, didTap key: KeySpec, at point: CGPoint)
    func keyboardView(_ view: KeyboardView, didSelectMoreKey text: String)
    func keyboardViewDidDeleteRepeat(_ view: KeyboardView)
    func keyboardView(_ view: KeyboardView, moveCursorBy offset: Int)
    /// Sub-character horizontal glide progress (-1…+1) for smooth continuous loupe scrolling.
    func keyboardView(_ view: KeyboardView, didUpdateCursorGlide fraction: CGFloat)
    /// Trackpad vertical glide: move cursor up or down one line.
    func keyboardView(_ view: KeyboardView, moveCursorVertical up: Bool)
    /// Space-bar trackpad mode entered or exited (hides keys & fades out suggestion strip).
    func keyboardView(_ view: KeyboardView, didChangeCursorMode active: Bool)
    /// Finger slid on backspace by `steps` (negative = left = delete more).
    func keyboardView(_ view: KeyboardView, deleteSwipeBy steps: Int)
    func keyboardViewDidEndDeleteSwipe(_ view: KeyboardView)
    /// Finger lifted after a delete auto-repeat or a space-bar cursor drag.
    func keyboardViewDidEndRepeatOrDrag(_ view: KeyboardView)
    /// Finger began gliding fast across letter keys: warm up the neural swipe decoder while gliding.
    func keyboardViewMayStartGesture(_ view: KeyboardView)
    /// Swipe typing: finger path in keyboard pixels (points x scale), ms since touch-down.
    func keyboardView(_ view: KeyboardView, didGesture xs: [Int32], ys: [Int32], times: [Int32])
    /// Long-press on space: index into `languageNames`.
    func keyboardView(_ view: KeyboardView, didSelectLanguage index: Int)
    /// Emoji key (or the action key in its place) held: open the actions.
    func keyboardViewDidLongPressActionKey(_ view: KeyboardView)
    /// Finished a Stock-iOS modifier drag (touch down on `123` or `Shift`, slide to a key, lift).
    func keyboardViewDidFinishModifierDrag(_ view: KeyboardView, action: KeyAction)
}

/// Draws the keys itself (one view, Core Graphics) and does its own multi-touch tracking:
/// rollover typing, long-press popups (moreKeys), delete auto-repeat and space-bar cursor drag.
final class KeyboardView: UIView, UIInputViewAudioFeedback {
    weak var delegate: KeyboardViewDelegate?
    var theme = Theme.current(for: UITraitCollection.current) {
        didSet {
            guard theme != oldValue else { return }
            symbolCache.removeAll()
            textCache.removeAll()
            trail.fillColor = theme.accent.withAlphaComponent(0.78).cgColor
            setNeedsDisplay()
            updatePressedOverlays()
        }
    }

    var placed: PlacedLayout? { didSet { setNeedsDisplay(); updatePressedOverlays(); placedDidChangeForAccessibility() } }
    var shift: ShiftState = .off { didSet { if shift != oldValue { setNeedsDisplay(); refreshVisiblePressedOverlays() } } }
    /// Offered by long-pressing the space bar; `currentLanguage` indexes into it.
    var languageNames: [String] = []
    var currentLanguage = 0
    var showsKeyPreview = true
    /// Long-press duration (setting, default 300 ms).
    var longPressDelay: TimeInterval = 0.3
    /// Long-press character as a small hint in the key corner (long-press hints).
    var showsKeyHints = false
    enum SpaceSwipe { case cursor, language, off }
    var spaceSwipe = SpaceSwipe.cursor
    /// Space bar hold: language popup, or cursor mode (drag moves the cursor).
    enum SpaceHold { case language, cursor }
    var spaceHold = SpaceHold.language
    /// Held backspace deletes whole words, slowing the repeat down accordingly.
    var deleteHoldWords = false
    /// Swipe typing over the letters.
    var gestureTypingEnabled = true
    var showsGestureTrail = true
    /// Maximum visible length of the swipe trail in points (`nil` = unlimited).
    var gestureTrailMaxLength: CGFloat? = CGFloat(SwipeTrail.defaultMaxLength)
    private let trail = CAShapeLayer()
    /// Swipe on backspace: points per step, nil = off. 16 per character, 32 per word.
    var deleteSwipeStep: CGFloat? = 16
    var spaceLabel = "Deutsch" { didSet { if spaceLabel != oldValue { setNeedsDisplay() } } }
    /// Dictionary key boosting: next-letter weights (0…1) that widen likely letters' touch areas.
    var keyBoost: [String: Double] = [:]
    var touchCalibrator: TouchOffsetCalibrator?
    private var touchOrientation: String { bounds.width > bounds.height ? "landscape" : "portrait" }
    var returnSymbol = "return" { didSet { if returnSymbol != oldValue { setNeedsDisplay() } } }
    /// VoiceOver name of the return key (its type: "Send", "Search", …).
    var returnKeyTitle = String(localized: "Return")
    /// Blue return key (send / done / go), like the iOS system keyboard.
    var returnKeyHighlighted = false { didSet { if returnKeyHighlighted != oldValue { setNeedsDisplay() } } }
    var isLettersPage = true
    /// SF Symbol of the configurable action key left of the space bar.
    var quickActionSymbol = "face.smiling"
    /// SF Symbol in the action key's corner for what holding it does; nil: the action bar (grid).
    var quickActionHoldSymbol: String? = "mic" {
        didSet { if quickActionHoldSymbol != oldValue { setNeedsDisplay() } }
    }
    /// VoiceOver name of the action key.
    var quickActionTitle = KeyboardActionInfo.title("emoji")
    /// Quick period key: slide on the period for `! , ?` without waiting.
    var quickPeriod = false
    /// Key borders: off draws only the labels (the space bar keeps its background).
    var keyBorders = true { didSet { if keyBorders != oldValue { setNeedsDisplay() } } }
    var returnAlwaysColored = false { didSet { if returnAlwaysColored != oldValue { setNeedsDisplay() } } }
    /// Touch typing mode (developer option): no letters on the keys; the other labels stay
    /// faintly visible as landmarks and the return key loses its colour.
    var hiddenKeys = false { didSet { if hiddenKeys != oldValue { setNeedsDisplay() } } }

    var enableInputClicksWhenVisible: Bool { true }

    private final class TouchState {
        let key: PlacedKey
        let down: CGPoint
        /// Latest finger position.
        var last: CGPoint
        var longPressTimer: Timer?
        var repeatTimer: Timer?
        var popup: MoreKeysPopup?
        var isLanguagePopup = false
        /// Quick period popup: selection follows the slide distance, not the popup position.
        var isFlickPopup = false
        var preview: KeyPreview?
        /// Character key the finger slid onto (iOS: the key under the finger at lift wins).
        /// `key` stays the touch-down key, which swipe typing measures from.
        var slid: PlacedKey?
        /// Stock-iOS modifier drag (`123` or `Shift`): finger pressed modifier and slid to a key.
        var isModifierDragSource = false
        var modifierDragTarget: PlacedKey?
        /// The key a tap types: where the finger is, or where it went down.
        var target: PlacedKey { modifierDragTarget ?? slid ?? key }
        var spaceDragAnchorX: CGFloat?
        var spaceDragLastX: CGFloat = 0
        var spaceDragLastY: CGFloat = 0
        var spaceDragLastTime: TimeInterval = 0
        /// Sub-character fractional accumulator for smooth 1:1 linear cursor gliding.
        var cursorAccumX: CGFloat = 0
        var cursorAccumY: CGFloat = 0
        /// Continuous auto-scroll timer when holding near the left/right edge in cursor mode.
        var edgeScrollTimer: Timer?
        var edgeScrollAccum: CGFloat = 0
        var spaceDragActive: Bool { spaceDragAnchorX != nil }
        var deleteSwipeAnchorX: CGFloat?
        /// Backspace auto-repeat fired at least once.
        var didRepeatDelete = false
        var path: [(CGPoint, TimeInterval)] = []
        var downTime: TimeInterval = 0
        var isGesture = false
        var consumed = false
        /// Finger went down shortly after a typed letter, so a gesture needs more proof.
        var afterFastTyping = false
        /// First point where the finger moved faster than 1.5 key widths per second.
        var fastMove: (CGPoint, TimeInterval)?
        init(key: PlacedKey, down: CGPoint) { self.key = key; self.down = down; self.last = down }
        func hidePreview() { preview?.isHidden = true; preview = nil }
        func invalidate() {
            longPressTimer?.invalidate(); repeatTimer?.invalidate(); edgeScrollTimer?.invalidate()
            popup?.removeFromSuperview(); hidePreview()
        }
    }
    private var touches: [ObjectIdentifier: TouchState] = [:]
    /// Reusable key preview overlay (avoids allocating/destroying a UIView + UILabel per keystroke).
    private var sharedPreview: KeyPreview?
    /// Time (touch clock) of the last letter typed by a tap.
    private var lastLetterTime: TimeInterval = -1
    /// Reusable pool of tiny single-key pressed highlight overlays (~64 KB each vs 3.3 MB full
    /// keyboard backing store) so key presses/releases trigger ZERO `KeyboardView.draw(_:)` redraws!
    private final class PressedKeyOverlay: UIView {
        weak var owner: KeyboardView?
        var key: PlacedKey?
        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            backgroundColor = .clear
            contentMode = .redraw
        }
        required init?(coder: NSCoder) { fatalError() }
        override func draw(_ rect: CGRect) {
            guard let ctx = UIGraphicsGetCurrentContext(), let owner, let key else { return }
            owner.drawPressedOverlay(for: key, in: bounds, ctx: ctx)
        }
    }
    private var pressedOverlays: [PressedKeyOverlay] = []

    /// Updates the reusable pressed-key overlay views with ZERO invalidation of `KeyboardView`.
    private func updatePressedOverlays() {
        let trackpadActive = touches.values.contains { $0.spaceDragActive }
        var activeKeys: [PlacedKey] = []
        if !trackpadActive {
            for state in touches.values {
                let k = state.target
                if !activeKeys.contains(where: { $0.frame == k.frame }) {
                    activeKeys.append(k)
                }
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, k) in activeKeys.enumerated() {
            let overlay: PressedKeyOverlay
            if i < pressedOverlays.count {
                overlay = pressedOverlays[i]
            } else {
                overlay = PressedKeyOverlay(frame: .zero)
                overlay.owner = self
                addSubview(overlay)
                pressedOverlays.append(overlay)
            }
            let targetFrame = CGRect(x: k.frame.x, y: k.frame.y, width: k.frame.width, height: k.frame.height)
            let changed = overlay.isHidden || overlay.frame != targetFrame || overlay.key?.frame != k.frame
            overlay.key = k
            overlay.frame = targetFrame
            overlay.isHidden = false
            if changed { overlay.setNeedsDisplay() }
        }
        for i in activeKeys.count..<pressedOverlays.count {
            pressedOverlays[i].isHidden = true
            pressedOverlays[i].key = nil
        }
        CATransaction.commit()
    }

    /// Refreshes visible pressed overlays after shift/theme/layout changes without full redraws on tap.
    private func refreshVisiblePressedOverlays() {
        for overlay in pressedOverlays where !overlay.isHidden {
            overlay.setNeedsDisplay()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isOpaque = false
        backgroundColor = Theme.touchableClear  // gaps between keys must still take touches
        contentMode = .redraw
        trail.fillColor = theme.accent.withAlphaComponent(0.78).cgColor
        trail.strokeColor = nil
        trail.fillRule = .nonZero
        trail.zPosition = 10
        layer.addSublayer(trail)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        trail.frame = bounds
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Drawing

    fileprivate func drawPressedOverlay(for k: PlacedKey, in r: CGRect, ctx: CGContext) {
        let path = CGPath(roundedRect: r, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.setFillColor(theme.keyPressed.cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        drawingPressedKey = true
        if hiddenKeys {
            if isCharacterKey(k.spec) { return }
            ctx.saveGState()
            ctx.setAlpha(0.2)
            drawLabel(for: k.spec, in: r, ctx: ctx)
            ctx.restoreGState()
        } else {
            drawLabel(for: k.spec, in: r, ctx: ctx)
        }
        drawingPressedKey = false
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        guard let placed else { return }
        let trackpadActive = touches.values.contains { $0.spaceDragActive }
        let shadowCG = theme.shadow.cgColor
        for k in placed.keys {
            let r = CGRect(x: k.frame.x, y: k.frame.y, width: k.frame.width, height: k.frame.height)
            // Partial redraw: skip keys outside the invalidated dirty rect.
            if !CGRect(x: r.minX - 2, y: r.minY - 2, width: r.width + 4, height: r.height + 5).intersects(rect) {
                continue
            }
            let special = !isCharacterKey(k.spec) && k.spec.action != .space
            var fill = special ? theme.specialKey : theme.key
            if k.spec.action == .shift && shift == .locked { fill = theme.key }
            let accentReturn = coloredReturn && !trackpadActive && k.spec.action == .enter
            if accentReturn { fill = returnFill }
            let hasBackground = !k.spec.noBackground && (keyBorders || k.spec.action == .space || accentReturn)
            if hasBackground {
                let path = CGPath(roundedRect: r, cornerWidth: 6, cornerHeight: 6, transform: nil)
                if trackpadActive {
                    ctx.saveGState()
                    ctx.setAlpha(0.55)
                    ctx.setFillColor(fill.cgColor)
                    ctx.addPath(path)
                    ctx.fillPath()
                    ctx.restoreGState()
                } else {
                    // Direct 1pt offset fill replaces CGContext.setShadow (3-4x faster, pixel-identical).
                    let shadowPath = CGPath(roundedRect: r.offsetBy(dx: 0, dy: 1), cornerWidth: 6, cornerHeight: 6, transform: nil)
                    ctx.setFillColor(shadowCG)
                    ctx.addPath(shadowPath)
                    ctx.fillPath()
                    ctx.setFillColor(fill.cgColor)
                    ctx.addPath(path)
                    ctx.fillPath()
                }
            }
            if trackpadActive { continue }
            drawingPressedKey = false
            if hiddenKeys {
                if isCharacterKey(k.spec) { continue }
                ctx.saveGState()
                ctx.setAlpha(0.2)
                drawLabel(for: k.spec, in: r, ctx: ctx)
                ctx.restoreGState()
            } else {
                drawLabel(for: k.spec, in: r, ctx: ctx)
            }
        }
    }

    /// Cached fonts for keycap rendering (avoids ~40 font descriptor lookups per draw pass).
    private static let fontLetter24 = UIFont.systemFont(ofSize: 24, weight: .regular)
    private static let fontChar22 = UIFont.systemFont(ofSize: 22, weight: .regular)
    private static let fontNoBg19 = UIFont.systemFont(ofSize: 19, weight: .regular)
    private static let fontSpecial16 = UIFont.systemFont(ofSize: 16)
    private static let fontSpace14 = UIFont.systemFont(ofSize: 14)
    private static let fontHint10 = UIFont.systemFont(ofSize: 10)

    /// The system keyboard's blue key (UIKBColorKeyBlueKeyBackground): #007AFF in light and dark.
    private var drawingPressedKey = false
    private let returnBlue = UIColor(red: 0, green: 122 / 255, blue: 1, alpha: 1)
    /// The return key in colour: iOS blue in the system theme, otherwise the theme's accent
    /// (editable in custom themes).
    private var returnFill: UIColor { theme.isSystem ? returnBlue : theme.accent }
    private var coloredReturn: Bool { (returnKeyHighlighted || returnAlwaysColored) && !hiddenKeys }

    private func isCharacterKey(_ s: KeySpec) -> Bool {
        if case .character = s.action { return true }
        return false
    }

    /// SF Symbols and pre-shaped CoreText lines as drawn on the keys (dropped with the theme).
    private struct SymbolKey: Hashable { let name: String; let size: CGFloat; let weight: UIImage.SymbolWeight; let color: UIColor }
    private var symbolCache: [SymbolKey: UIImage] = [:]
    private struct TextKey: Hashable { let text: String; let font: UIFont; let color: UIColor }
    private struct TextEntry { let line: CTLine; let width: CGFloat; let height: CGFloat; let ascender: CGFloat }
    private var textCache: [TextKey: TextEntry] = [:]

    private func symbol(_ name: String, size: CGFloat, weight: UIImage.SymbolWeight, color: UIColor) -> UIImage? {
        let key = SymbolKey(name: name, size: size, weight: weight, color: color)
        if let img = symbolCache[key] { return img }
        guard let img = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))?
            .withTintColor(color, renderingMode: .alwaysOriginal) else { return nil }
        symbolCache[key] = img
        return img
    }

    private func drawLabel(for spec: KeySpec, in r: CGRect, ctx: CGContext) {
        var text: String
        var font = Self.fontSpecial16
        var color = theme.label
        var symbol: String?
        switch spec.action {
        case .character(let s):
            text = (shift.isShifted && isLettersPage) ? s.uppercased() : s
            font = spec.isLetter ? Self.fontLetter24 : (spec.noBackground ? Self.fontNoBg19 : Self.fontChar22)
            if !spec.moreKeys.isEmpty && (!spec.isLetter || showsKeyHints),
               var hint = spec.moreKeys.first(where: { Layouts.quickActionId($0) == nil }) {
                if shift.isShifted && isLettersPage { hint = hint.uppercased() }
                drawText(hint, font: Self.fontHint10, color: theme.secondaryLabel,
                         in: CGRect(x: r.maxX - 14, y: r.minY + 2, width: 12, height: 12), ctx: ctx)
            }
        case .shift:
            text = ""
            symbol = shift == .locked ? "capslock.fill" : (shift.isShifted ? "shift.fill" : "shift")
        case .delete: text = ""; symbol = "delete.left"
        case .space:
            // Narrow space keys (e.g. split keyboard): show the space icon instead of the label.
            if r.width < 90 { text = ""; symbol = "space" } else { text = spaceLabel; font = Self.fontSpace14; color = theme.secondaryLabel }
        case .enter: text = ""; symbol = returnSymbol
        case .symbols: text = "123"; font = Self.fontSpecial16
        case .symbolsShift: text = "#+="; font = Self.fontSpecial16
        case .alphabet: text = "ABC"; font = Self.fontSpecial16
        case .emoji: text = ""; symbol = "face.smiling"; drawActionsHint(in: r)
        case .nextKeyboard: text = ""; symbol = "globe"
        case .quickAction: text = ""; symbol = quickActionSymbol; drawActionsHint(in: r)
        }
        var symbolColor = theme.label
        if spec.action == .enter && !hiddenKeys && !drawingPressedKey {
            if coloredReturn { symbolColor = theme.isSystem ? .white : theme.onAccent }
        } else if spec.action == .shift && shift.isShifted && theme.accentKeys {
            symbolColor = theme.accent
        }
        if let symbol, let img = self.symbol(symbol, size: 18, weight: .regular, color: symbolColor) {
            img.draw(at: CGPoint(x: r.midX - img.size.width / 2, y: r.midY - img.size.height / 2))
            return
        }
        drawText(text, font: font, color: color, in: r, ctx: ctx)
    }

    /// Long-press hint like the letters' ones, in the top-right corner: the held action's symbol,
    /// or a tiny "all actions" grid for the action bar.
    private func drawActionsHint(in r: CGRect) {
        let img = if let s = quickActionHoldSymbol { symbol(s, size: 8, weight: .semibold, color: theme.secondaryLabel) }
                  else { symbol("square.grid.2x2.fill", size: 7, weight: .semibold, color: theme.secondaryLabel) }
        guard let img else { return }
        img.draw(at: CGPoint(x: r.maxX - img.size.width - 4, y: r.minY + 4))
    }

    private func drawText(_ text: String, font: UIFont, color: UIColor, in r: CGRect, ctx: CGContext) {
        guard !text.isEmpty else { return }
        let key = TextKey(text: text, font: font, color: color)
        let entry: TextEntry
        if let c = textCache[key] {
            entry = c
        } else {
            let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
            let line = CTLineCreateWithAttributedString(attr)
            let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let e = TextEntry(line: line, width: w, height: font.lineHeight, ascender: font.ascender)
            if textCache.count > 500 { textCache.removeAll(keepingCapacity: true) }
            textCache[key] = e
            entry = e
        }
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: r.midX - entry.width / 2,
                                   y: r.midY - entry.height / 2 + entry.ascender)
        CTLineDraw(entry.line, ctx)
    }

    // MARK: - Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let placed else { return }
        // Rollover: a new finger commits any pending character taps first.
        for (id, state) in self.touches where !state.consumed && state.popup == nil && isCharacterKey(state.key.spec) {
            state.invalidate()
            fire(state)
            self.touches[id]?.consumed = true
        }
        self.touches.values.forEach { $0.hidePreview() }
        for t in touches {
            let p = t.location(in: self)
            let calibrated: CGPoint
            if let cal = touchCalibrator {
                let adj = cal.adjust(x: Double(p.x), y: Double(p.y), on: placed, orientation: touchOrientation)
                calibrated = CGPoint(x: adj.x, y: adj.y)
            } else {
                calibrated = p
            }
            let reach = keyBoost.isEmpty ? 0 : (placed.unitWidth) * 0.18
            guard let key = placed.key(at: Double(calibrated.x), Double(calibrated.y), boost: keyBoost, reach: reach) else { continue }
            let state = TouchState(key: key, down: calibrated)
            state.downTime = t.timestamp
            state.afterFastTyping = t.timestamp - lastLetterTime < 0.35
            state.path = [(p, t.timestamp)]
            self.touches[ObjectIdentifier(t)] = state
            clickFeedback(for: key.spec)
            switch key.spec.action {
            case .delete:
                fire(state)
                state.consumed = true
                state.longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
                    self?.scheduleDeleteRepeat(state, count: 1)
                }
            case .shift, .symbols:
                fire(state)  // react immediately, like the system keyboard
                state.consumed = true
                state.isModifierDragSource = true
            case .symbolsShift, .alphabet:
                fire(state)  // react immediately, like the system keyboard
                state.consumed = true
            case .space:
                state.spaceDragAnchorX = nil
                let holdDelay = longPressDelay + 0.15
                if spaceHold == .cursor {
                    state.longPressTimer = Timer.scheduledTimer(withTimeInterval: holdDelay, repeats: false) { [weak self] _ in
                        self?.startSpaceCursorMode(state)
                    }
                } else if languageNames.count > 1 {
                    state.longPressTimer = Timer.scheduledTimer(withTimeInterval: holdDelay, repeats: false) { [weak self] _ in
                        self?.showLanguagePopup(for: state)
                    }
                }
            case .emoji, .quickAction:
                state.longPressTimer = Timer.scheduledTimer(withTimeInterval: longPressDelay + 0.1, repeats: false) { [weak self] _ in
                    guard let self, !state.consumed else { return }
                    state.consumed = true
                    Feedback.haptic(intensity: 1)
                    self.delegate?.keyboardViewDidLongPressActionKey(self)
                    self.updatePressedOverlays()
                }
            default:
                if isCharacterKey(key.spec) && showsKeyPreview { showPreview(for: state) }
                if isQuickPeriod(key.spec) {
                    state.longPressTimer = Timer.scheduledTimer(withTimeInterval: self.longPressDelay, repeats: false) { [weak self] _ in
                        self?.showFlickPopup(for: state)
                    }
                } else if !key.spec.moreKeys.isEmpty {
                    state.longPressTimer = Timer.scheduledTimer(withTimeInterval: self.longPressDelay, repeats: false) { [weak self] _ in
                        self?.showPopup(for: state)
                    }
                }
            }
        }
        updatePressedOverlays()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var overlaysDirty = false
        for t in touches {
            guard let state = self.touches[ObjectIdentifier(t)] else { continue }
            let p = t.location(in: self)
            state.last = p
            if state.isModifierDragSource {
                if let placed, let k = placed.key(at: Double(p.x), Double(p.y)), isCharacterKey(k.spec) {
                    if state.modifierDragTarget?.frame != k.frame {
                        state.modifierDragTarget = k
                        state.hidePreview()
                        if showsKeyPreview { showPreview(for: state) }
                        overlaysDirty = true
                    }
                } else if state.modifierDragTarget != nil {
                    state.modifierDragTarget = nil
                    state.hidePreview()
                    overlaysDirty = true
                }
                continue
            }
            if canGesture(state) {
                let unit = CGFloat(placed?.unitWidth ?? 36)
                for c in event?.coalescedTouches(for: t) ?? [t] {
                    let q = c.location(in: self)
                    if state.fastMove == nil, let (lp, lt) = state.path.last, c.timestamp > lt,
                       hypot(q.x - lp.x, q.y - lp.y) / (c.timestamp - lt) > 1.5 * unit {
                        state.fastMove = (q, c.timestamp)
                        delegate?.keyboardViewMayStartGesture(self)
                    }
                    state.path.append((q, c.timestamp))
                }
                if !state.isGesture, shouldStartGesture(state, at: p) {
                    state.isGesture = true
                    state.consumed = true
                    state.longPressTimer?.invalidate()
                    state.hidePreview()
                    delegate?.keyboardViewMayStartGesture(self)
                    overlaysDirty = true
                }
                if state.isGesture { updateTrail(state); continue }
            }
            if !state.spaceDragActive {
                if slideToNeighbour(state, at: p) { overlaysDirty = true }
            }
            if state.popup == nil, !state.consumed, isQuickPeriod(state.key.spec), hypot(p.x - state.down.x, p.y - state.down.y) > 10 {
                state.longPressTimer?.invalidate()
                showFlickPopup(for: state)
            }
            if let popup = state.popup {
                // Language popup: ignore jitter so a plain hold + release keeps the preselection.
                if state.isLanguagePopup && abs(p.x - state.down.x) < 20 { continue }
                if state.isFlickPopup {
                    let center = Layouts.quickPeriodKeys.firstIndex(of: ".") ?? 0
                    let i = center + Int(((p.x - state.down.x) / 26).rounded())
                    popup.select(index: min(max(i, 0), Layouts.quickPeriodKeys.count - 1))
                    continue
                }
                popup.updateSelection(at: convert(p, to: popup))
            } else if state.key.spec.action == .delete, let step = deleteSwipeStep {
                // Only before auto-repeat kicks in.
                if state.deleteSwipeAnchorX == nil, state.repeatTimer == nil, abs(p.x - state.down.x) > 14 {
                    state.longPressTimer?.invalidate()
                    state.deleteSwipeAnchorX = state.down.x
                }
                if let anchor = state.deleteSwipeAnchorX {
                    let delta = Int((p.x - anchor) / step)
                    if delta != 0 {
                        delegate?.keyboardView(self, deleteSwipeBy: delta)
                        state.deleteSwipeAnchorX = anchor + CGFloat(delta) * step
                        Feedback.haptic(intensity: 0.4)
                    }
                }
            } else if state.key.spec.action == .space, spaceSwipe != .off || state.spaceDragAnchorX != nil {
                if spaceSwipe == .language && state.spaceDragAnchorX == nil {
                    if !state.consumed, abs(p.x - state.down.x) > 40 {
                        state.consumed = true
                        state.longPressTimer?.invalidate()
                        if languageNames.count > 1 {
                            delegate?.keyboardView(self, didSelectLanguage: (currentLanguage + 1) % languageNames.count)
                            Feedback.haptic()
                        }
                    }
                    continue
                }
                if state.spaceDragAnchorX == nil, abs(p.x - state.down.x) > 10 {
                    beginSpaceCursorDrag(state, at: p, timestamp: t.timestamp, initialDeltaX: p.x - state.down.x)
                } else if state.spaceDragActive {
                    updateSpaceCursorDrag(state, at: p, timestamp: t.timestamp)
                }
            }
        }
        if overlaysDirty { updatePressedOverlays() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        var needsFullRedraw = false
        for t in touches {
            let id = ObjectIdentifier(t)
            guard let state = self.touches[id] else { continue }
            let wasTrackpad = state.spaceDragActive
            if wasTrackpad { needsFullRedraw = true }
            state.longPressTimer?.invalidate()
            state.repeatTimer?.invalidate()
            state.edgeScrollTimer?.invalidate()
            state.hidePreview()
            if state.deleteSwipeAnchorX != nil { delegate?.keyboardViewDidEndDeleteSwipe(self) }
            if state.didRepeatDelete || state.spaceDragAnchorX != nil { delegate?.keyboardViewDidEndRepeatOrDrag(self) }
            if state.isGesture {
                state.path.append((t.location(in: self), t.timestamp))
                finishGesture(state)
            }
            if let popup = state.popup {
                if state.isLanguagePopup {
                    if let i = popup.selectedIndex { delegate?.keyboardView(self, didSelectLanguage: i) }
                } else if let sel = popup.selected {
                    delegate?.keyboardView(self, didSelectMoreKey: sel)
                }
                popup.removeFromSuperview()
            } else if state.isModifierDragSource, let target = state.modifierDragTarget {
                clickFeedback(for: target.spec)
                fire(target, at: t.location(in: self))
                delegate?.keyboardViewDidFinishModifierDrag(self, action: state.key.spec.action)
            } else if !state.consumed {
                fire(state)
            }
            self.touches[id] = nil
            if wasTrackpad && !self.touches.values.contains(where: { $0.spaceDragActive }) {
                delegate?.keyboardView(self, didChangeCursorMode: false)
            }
        }
        updatePressedOverlays()
        if needsFullRedraw { setNeedsDisplay() }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        var needsFullRedraw = false
        for t in touches {
            let id = ObjectIdentifier(t)
            let state = self.touches[id]
            let wasTrackpad = state?.spaceDragActive == true
            if wasTrackpad { needsFullRedraw = true }
            // iOS may cancel a long touch near the bottom edge (system gestures): an open language
            // popup still switches, as if the finger had been lifted.
            if let state, state.isLanguagePopup, let i = state.popup?.selectedIndex {
                state.popup?.removeFromSuperview()
                delegate?.keyboardView(self, didSelectLanguage: i)
            }
            if state?.deleteSwipeAnchorX != nil { delegate?.keyboardViewDidEndDeleteSwipe(self) }
            if let state, state.didRepeatDelete || state.spaceDragAnchorX != nil {
                delegate?.keyboardViewDidEndRepeatOrDrag(self)
            }
            if state?.isGesture == true { clearTrail() }
            state?.invalidate()
            self.touches[id] = nil
            if wasTrackpad && !self.touches.values.contains(where: { $0.spaceDragActive }) {
                delegate?.keyboardView(self, didChangeCursorMode: false)
            }
        }
        updatePressedOverlays()
        if needsFullRedraw { setNeedsDisplay() }
    }

    /// Space held in cursor mode: from here on, dragging moves the cursor across the whole keyboard.
    private func startSpaceCursorMode(_ state: TouchState) {
        guard touches.values.contains(where: { $0 === state }), !state.spaceDragActive else { return }
        beginSpaceCursorDrag(state, at: state.last, timestamp: ProcessInfo.processInfo.systemUptime, initialDeltaX: 0)
    }

    private func beginSpaceCursorDrag(_ state: TouchState, at p: CGPoint, timestamp: TimeInterval, initialDeltaX: CGFloat) {
        let alreadyActive = touches.values.contains { $0.spaceDragActive }
        state.spaceDragAnchorX = p.x
        state.spaceDragLastX = p.x
        state.spaceDragLastY = p.y
        state.spaceDragLastTime = timestamp
        state.cursorAccumX = 0
        state.cursorAccumY = 0
        state.consumed = true
        state.longPressTimer?.invalidate()
        state.hidePreview()
        Feedback.cursorTick(minInterval: 0)
        if !alreadyActive {
            delegate?.keyboardView(self, didChangeCursorMode: true)
        }
        updatePressedOverlays()
        setNeedsDisplay()
    }

    /// Predictable 1:1 linear horizontal cursor glide (zero jumpiness) + gentle vertical line stepping +
    /// calm edge auto-scroll when held near the screen edges.
    private func updateSpaceCursorDrag(_ state: TouchState, at p: CGPoint, timestamp: TimeInterval) {
        let dx = p.x - state.spaceDragLastX
        let dy = p.y - state.spaceDragLastY
        state.spaceDragLastX = p.x
        state.spaceDragLastY = p.y
        state.spaceDragLastTime = timestamp

        // Strictly linear 1:1 mapping (~9.5 pt per character): completely predictable, never jumps whole words.
        // Do NOT snap cursorAccumX to 0 on direction reversal so sub-character glide reverses smoothly.
        let step: CGFloat = 9.5
        state.cursorAccumX += dx / step
        let charSteps = Int(state.cursorAccumX)
        if charSteps != 0 {
            state.cursorAccumX -= CGFloat(charSteps)
            state.cursorAccumY = 0 // horizontal motion resets vertical accumulator so lines never jump accidentally
            delegate?.keyboardView(self, moveCursorBy: charSteps)
            Feedback.cursorTick(minInterval: 0.05)
        }
        delegate?.keyboardView(self, didUpdateCursorGlide: state.cursorAccumX)

        // Only step vertically on a clearly deliberate vertical drag (>44 pt, strongly vertical).
        if abs(dy) > abs(dx) * 2.0 {
            if (dy > 0 && state.cursorAccumY < 0) || (dy < 0 && state.cursorAccumY > 0) {
                state.cursorAccumY = 0
            }
            state.cursorAccumY += dy
            let lineStep: CGFloat = 44.0
            if abs(state.cursorAccumY) >= lineStep {
                let up = state.cursorAccumY < 0
                state.cursorAccumY = 0
                state.cursorAccumX = 0
                delegate?.keyboardView(self, moveCursorVertical: up)
                Feedback.cursorTick(minInterval: 0.08)
            }
        }

        updateEdgeAutoScroll(for: state, at: p)
    }

    private func updateEdgeAutoScroll(for state: TouchState, at p: CGPoint) {
        let margin: CGFloat = 22
        let inLeft = p.x < margin
        let inRight = bounds.width > 0 && p.x > bounds.width - margin
        if inLeft || inRight {
            if state.edgeScrollTimer == nil {
                state.edgeScrollAccum = 0
                state.edgeScrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self, weak state] _ in
                    guard let self, let state, self.touches.values.contains(where: { $0 === state }), state.spaceDragActive else {
                        state?.edgeScrollTimer?.invalidate()
                        state?.edgeScrollTimer = nil
                        return
                    }
                    let x = state.last.x
                    let dir: CGFloat
                    let depth: CGFloat
                    if x < margin {
                        dir = -1
                        depth = min(max((margin - x) / margin, 0), 1)
                    } else if self.bounds.width > 0 && x > self.bounds.width - margin {
                        dir = 1
                        depth = min(max((x - (self.bounds.width - margin)) / margin, 0), 1)
                    } else {
                        state.edgeScrollTimer?.invalidate()
                        state.edgeScrollTimer = nil
                        return
                    }
                    // Calm ramp from ~5 chars/s to ~13 chars/s right at screen edge.
                    let charsPerSec: CGFloat = 5.0 + 8.0 * depth
                    state.edgeScrollAccum += (charsPerSec / 60.0) * dir
                    let step = Int(state.edgeScrollAccum)
                    if step != 0 {
                        state.edgeScrollAccum -= CGFloat(step)
                        self.delegate?.keyboardView(self, moveCursorBy: step)
                        Feedback.cursorTick(minInterval: 0.065)
                    }
                    self.delegate?.keyboardView(self, didUpdateCursorGlide: state.edgeScrollAccum)
                }
            }
        } else {
            state.edgeScrollTimer?.invalidate()
            state.edgeScrollTimer = nil
        }
    }

    // MARK: - Swipe typing

    private func canGesture(_ state: TouchState) -> Bool {
        gestureTypingEnabled && isLettersPage && state.key.spec.isLetter && state.popup == nil
            && (state.isGesture || !state.consumed)
    }

    /// Starts a swipe once the finger moves across onto another letter key with enough travel.
    /// Right after rapid tapping, requires a briefly longer travel window so sloppy taps don't
    /// accidentally trigger a swipe.
    private func shouldStartGesture(_ state: TouchState, at p: CGPoint) -> Bool {
        let unit = CGFloat(placed?.unitWidth ?? 36)
        guard let (fp, ft) = state.fastMove, let last = state.path.last,
              hypot(p.x - state.down.x, p.y - state.down.y) > unit * 0.6,
              let other = placed?.key(at: Double(p.x), Double(p.y)), other.spec.isLetter,
              other.frame != state.key.frame else { return false }
        let elapsed = last.1 - ft
        let cooldown = 0.4
        let guardFactor = state.afterFastTyping && elapsed < cooldown ? (1.0 - elapsed / cooldown) : 0.0
        let minDuration = 0.02 + 0.24 * guardFactor
        let minDistance = unit * CGFloat(0.4 + 4.8 * guardFactor)
        return elapsed >= minDuration && hypot(last.0.x - fp.x, last.0.y - fp.y) >= minDistance
    }

    private func updateTrail(_ state: TouchState) {
        guard showsGestureTrail else { return }
        let path = SwipeTrail.path(from: state.path.map(\.0), maxLength: gestureTrailMaxLength)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trail.removeAnimation(forKey: "fade")
        trail.opacity = 1
        trail.path = path
        CATransaction.commit()
    }

    private func clearTrail() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trail.removeAnimation(forKey: "fade")
        trail.opacity = 0
        trail.path = nil
        CATransaction.commit()
    }

    private func finishGesture(_ state: TouchState) {
        let scale = UIScreen.main.scale
        let xs = state.path.map { Int32($0.0.x * scale) }
        let ys = state.path.map { Int32($0.0.y * scale) }
        let ts = state.path.map { Int32(($0.1 - state.downTime) * 1000) }
        if showsGestureTrail {
            updateTrail(state)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.25
            trail.add(fade, forKey: "fade")
            trail.opacity = 0
        } else {
            clearTrail()
        }
        delegate?.keyboardView(self, didGesture: xs, ys: ys, times: ts)
    }

    /// Auto-repeat of a held backspace: steady 60 ms per character, or gently accelerating from
    /// 260 ms down to 90 ms when deleting whole words.
    private func scheduleDeleteRepeat(_ state: TouchState, count: Int) {
        guard self.touches.values.contains(where: { $0 === state }) else { return }
        state.didRepeatDelete = true
        delegate?.keyboardViewDidDeleteRepeat(self)
        let delay: TimeInterval = deleteHoldWords ? max(0.09, 0.26 - Double(count - 1) * 0.03) : 0.06
        state.repeatTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.scheduleDeleteRepeat(state, count: count + 1)
        }
    }

    private func isQuickPeriod(_ spec: KeySpec) -> Bool {
        quickPeriod && isLettersPage && spec.action == .character(".") && spec.moreKeys == Layouts.quickPeriodKeys
    }

    /// Quick period key: `! , . ?` with the period preselected; sliding picks without waiting.
    private func showFlickPopup(for state: TouchState) {
        guard state.popup == nil, !state.consumed, let host = superview else { return }
        state.hidePreview()
        state.isFlickPopup = true
        let popup = MoreKeysPopup(options: Layouts.quickPeriodKeys, theme: theme)
        present(popup, for: state, itemWidth: nil, in: host)
        popup.select(index: Layouts.quickPeriodKeys.firstIndex(of: ".") ?? 0)
    }

    private func fire(_ state: TouchState) {
        fire(state.target, at: state.slid == nil ? state.down : state.last)
    }

    private func fire(_ key: PlacedKey, at point: CGPoint) {
        if key.spec.isLetter { lastLetterTime = ProcessInfo.processInfo.systemUptime }
        delegate?.keyboardView(self, didTap: key.spec, at: point)
    }

    private func clickFeedback(for spec: KeySpec) {
        switch spec.action {
        case .delete: Feedback.click(.delete)
        case .shift, .symbols, .symbolsShift, .alphabet, .space, .enter, .nextKeyboard: Feedback.click(.modifier)
        default: Feedback.click()
        }
    }

    // MARK: - Accessibility

    /// One VoiceOver element per key (the keys are drawn, not views). Rebuilt when the layout
    /// changes; labels and traits are read live, so shift and the return key stay current.
    private var keyElements: [KeyElement]?
    /// Frame of the key VoiceOver was on, to stay on the key in the same place after a page switch.
    fileprivate var focusedKeyFrame: Rect?

    override var accessibilityElements: [Any]? {
        get {
            if keyElements == nil { keyElements = placed?.keys.map { KeyElement(key: $0, in: self) } }
            return keyElements
        }
        set {}
    }

    private func placedDidChangeForAccessibility() {
        keyElements = nil
        guard UIAccessibility.isVoiceOverRunning else { return }
        let elements = accessibilityElements as? [KeyElement] ?? []
        let focus = focusedKeyFrame.flatMap { f in
            elements.first { $0.key.frame == f } ?? elements.first { k in
                CGRect(x: k.key.frame.x, y: k.key.frame.y, width: k.key.frame.width, height: k.key.frame.height)
                    .contains(CGPoint(x: f.x + f.width / 2, y: f.y + f.height / 2))
            }
        }
        UIAccessibility.post(notification: .layoutChanged, argument: focus)
    }

    /// VoiceOver activation (double tap, or lifting the finger in touch typing): the same as a tap.
    fileprivate func accessibilityTap(_ key: PlacedKey) {
        clickFeedback(for: key.spec)
        fire(key, at: CGPoint(x: key.frame.x + key.frame.width / 2, y: key.frame.y + key.frame.height / 2))
        setNeedsDisplay()
    }

    fileprivate func accessibilityLabel(for spec: KeySpec) -> String {
        switch spec.action {
        case .character(let s): return (shift.isShifted && isLettersPage) ? s.uppercased() : s
        case .shift: return String(localized: "Shift")
        case .delete: return String(localized: "Delete")
        case .space: return String(localized: "Space")
        case .enter: return returnKeyTitle
        case .symbols: return String(localized: "Numbers")
        case .symbolsShift: return String(localized: "More symbols")
        case .alphabet: return String(localized: "Letters")
        case .emoji: return KeyboardActionInfo.title("emoji")
        case .nextKeyboard: return String(localized: "Next keyboard")
        case .quickAction: return quickActionTitle
        }
    }

    /// What a long press offers, as VoiceOver actions: the alternatives of a key, the languages on
    /// the space bar, the actions on the emoji / action key.
    fileprivate func accessibilityActions(for spec: KeySpec) -> [UIAccessibilityCustomAction]? {
        switch spec.action {
        case .character where !spec.moreKeys.isEmpty:
            let shifted = shift.isShifted && isLettersPage
            return spec.moreKeys.map { more in
                let action = Layouts.quickActionId(more)
                let text = shifted && action == nil ? more.uppercased() : more
                return UIAccessibilityCustomAction(name: action.map(KeyboardActionInfo.title) ?? text) { [weak self] _ in
                    guard let self else { return false }
                    self.delegate?.keyboardView(self, didSelectMoreKey: text)
                    return true
                }
            }
        case .space where languageNames.count > 1:
            return languageNames.enumerated().compactMap { i, name in
                guard i != currentLanguage else { return nil }
                return UIAccessibilityCustomAction(name: name) { [weak self] _ in
                    guard let self else { return false }
                    self.delegate?.keyboardView(self, didSelectLanguage: i)
                    return true
                }
            }
        case .emoji, .quickAction:
            return [UIAccessibilityCustomAction(name: String(localized: "Actions")) { [weak self] _ in
                guard let self else { return false }
                self.delegate?.keyboardViewDidLongPressActionKey(self)
                return true
            }]
        default: return nil
        }
    }

    /// A plain character tap follows the finger to a neighbouring character key, once it is a
    /// few points past the current key (so jitter on an edge doesn't flip back and forth). Not
    /// for swipes, popups, the quick period key or keys that act on touch-down.
    @discardableResult
    private func slideToNeighbour(_ state: TouchState, at p: CGPoint) -> Bool {
        guard let placed, state.popup == nil, !state.consumed, !state.isGesture,
              isCharacterKey(state.key.spec), !isQuickPeriod(state.key.spec),
              // Key boosting may pick a key just beside the finger: small moves keep it.
              state.slid != nil || hypot(p.x - state.down.x, p.y - state.down.y) > 10 else { return false }
        let f = state.target.frame
        guard !CGRect(x: f.x, y: f.y, width: f.width, height: f.height).insetBy(dx: -5, dy: -5).contains(p),
              let k = placed.key(at: Double(p.x), Double(p.y)), k.frame != f,
              isCharacterKey(k.spec), !isQuickPeriod(k.spec) else { return false }
        state.slid = k.frame == state.key.frame ? nil : k
        state.longPressTimer?.invalidate()
        state.hidePreview()
        if showsKeyPreview { showPreview(for: state) }
        if !k.spec.moreKeys.isEmpty {
            state.longPressTimer = Timer.scheduledTimer(withTimeInterval: longPressDelay, repeats: false) { [weak self] _ in
                self?.showPopup(for: state)
            }
        }
        return true
    }

    private func showPopup(for state: TouchState) {
        guard state.popup == nil, !state.consumed, let host = superview else { return }
        state.hidePreview()
        var options: [String] = []
        if case .character(let s) = state.target.spec.action { options = [s] + state.target.spec.moreKeys }
        if shift.isShifted && isLettersPage { options = options.map { Layouts.quickActionId($0) == nil ? $0.uppercased() : $0 } }
        present(MoreKeysPopup(options: options, theme: theme), for: state, itemWidth: nil, in: host)
    }

    /// Language list above the space bar; the current language is preselected, so hold + release keeps it.
    private func showLanguagePopup(for state: TouchState) {
        guard state.popup == nil, !state.consumed, state.spaceDragAnchorX == nil, let host = superview else { return }
        let popup = MoreKeysPopup(options: languageNames, theme: theme, fontSize: 17)
        state.isLanguagePopup = true
        present(popup, for: state, itemWidth: 96, in: host)
        popup.select(index: min(max(currentLanguage, 0), languageNames.count - 1))
        Feedback.haptic(intensity: 1)
    }

    private func present(_ popup: MoreKeysPopup, for state: TouchState, itemWidth: CGFloat?, in host: UIView) {
        let frame = state.target.frame
        let keyFrame = convert(CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height), to: host)
        let size = popup.preferredSize(keyWidth: itemWidth ?? keyFrame.width, maxWidth: host.bounds.width - 8,
                                       minItemWidth: itemWidth == nil ? 28 : 64)
        var x = keyFrame.midX - size.width / 2
        x = min(max(4, x), host.bounds.width - size.width - 4)
        let y = max(0, keyFrame.minY - size.height - 4)
        popup.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        host.addSubview(popup)
        state.popup = popup
        if !state.isLanguagePopup && !state.isFlickPopup { popup.updateSelection(at: convert(state.last, to: popup)) }
    }
}

extension KeyboardView {
    /// Enlarged key above the finger, like the system keyboard. Lives in the superview so it can
    /// overlap the suggestion strip; clamped to stay inside the keyboard (extensions can't draw
    /// outside their own view).
    private func showPreview(for state: TouchState) {
        guard let host = superview, case .character(let s) = state.target.spec.action else { return }
        let text = (shift.isShifted && isLettersPage) ? s.uppercased() : s
        let frame = state.target.frame
        let key = convert(CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height), to: host)
        let width = max(key.width + 14, 44)
        let height: CGFloat = 58
        var x = key.midX - width / 2
        x = min(max(2, x), host.bounds.width - width - 2)
        let y = max(0, key.minY - height + 4)
        let preview = sharedPreview ?? {
            let p = KeyPreview(text: text, theme: theme)
            sharedPreview = p
            return p
        }()
        preview.configure(text: text, theme: theme)
        preview.frame = CGRect(x: x, y: y, width: width, height: height)
        if preview.superview !== host { host.addSubview(preview) } else { host.bringSubviewToFront(preview) }
        preview.isHidden = false
        state.preview = preview
    }
}

final class KeyPreview: UIView {
    private let label = UILabel()
    private var lastShadowBounds: CGRect = .zero

    init(text: String, theme: Theme) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.cornerRadius = 10
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 3
        layer.shadowOffset = CGSize(width: 0, height: 1)
        label.font = .systemFont(ofSize: 34)
        label.textAlignment = .center
        label.frame = bounds
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(label)
        configure(text: text, theme: theme)
    }

    func configure(text: String, theme: Theme) {
        backgroundColor = theme.keyPressed
        label.text = text
        label.textColor = theme.label
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds != lastShadowBounds {
            lastShadowBounds = bounds
            layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 10).cgPath
        }
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Long-press alternatives row.
final class MoreKeysPopup: UIView {
    private let options: [String]
    private var labels: [UILabel] = []
    private let theme: Theme
    private(set) var selectedIndex: Int?
    var selected: String? { selectedIndex.map { options[$0] } }

    init(options: [String], theme: Theme, fontSize: CGFloat = 22) {
        self.options = options
        self.theme = theme
        self.fontSize = fontSize
        super.init(frame: .zero)
        backgroundColor = theme.key
        layer.cornerRadius = 8
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.3
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 2)
        for o in options {
            let l = UILabel()
            l.textAlignment = .center
            l.font = .systemFont(ofSize: fontSize)
            setContent(l, o, color: theme.label)
            l.layer.cornerRadius = 6
            l.clipsToBounds = true
            l.adjustsFontSizeToFitWidth = true
            l.minimumScaleFactor = 0.5
            labels.append(l)
            addSubview(l)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private let fontSize: CGFloat

    /// Text, or the symbol of a quick action ("Copy" on c).
    private func setContent(_ l: UILabel, _ option: String, color: UIColor) {
        guard let id = Layouts.quickActionId(option) else { l.text = option; l.textColor = color; return }
        let config = UIImage.SymbolConfiguration(pointSize: fontSize * 0.8, weight: .regular)
        let image = UIImage(systemName: KeyboardActionInfo.symbol(id), withConfiguration: config)?
            .withTintColor(color, renderingMode: .alwaysOriginal)
        let a = NSTextAttachment()
        a.image = image
        l.attributedText = NSAttributedString(attachment: a)
        l.accessibilityLabel = KeyboardActionInfo.title(id)
    }

    private var columns = 1
    private static let rowHeight: CGFloat = 42

    /// Stays within `maxWidth`: items first get narrower (down to `minItemWidth`), then wrap into
    /// more rows. The first row is the bottom one, next to the finger.
    func preferredSize(keyWidth: CGFloat, maxWidth: CGFloat = .greatestFiniteMagnitude, minItemWidth: CGFloat = 28) -> CGSize {
        let n = max(options.count, 1)
        let available = maxWidth - 8
        var w = max(keyWidth, 34)
        columns = n
        if CGFloat(n) * w > available {
            w = max(minItemWidth, available / CGFloat(n))
            columns = max(1, min(n, Int(available / w)))
        }
        let rows = (n + columns - 1) / columns
        return CGSize(width: CGFloat(columns) * w + 8, height: CGFloat(rows) * Self.rowHeight + 8)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 8).cgPath
        let w = (bounds.width - 8) / CGFloat(columns)
        for (i, l) in labels.enumerated() {
            let row = i / columns
            l.frame = CGRect(x: 4 + CGFloat(i % columns) * w, y: bounds.height - 4 - CGFloat(row + 1) * Self.rowHeight,
                             width: w, height: Self.rowHeight)
        }
    }

    func updateSelection(at p: CGPoint) {
        layoutIfNeeded()
        guard !labels.isEmpty else { return }
        let w = (bounds.width - 8) / CGFloat(columns)
        let rows = (labels.count + columns - 1) / columns
        let column = min(max(Int((p.x - 4) / w), 0), columns - 1)
        let row = min(max(Int((bounds.height - 4 - p.y) / Self.rowHeight), 0), rows - 1)
        select(index: min(row * columns + column, labels.count - 1))
    }

    func select(index idx: Int) {
        layoutIfNeeded()
        selectedIndex = idx
        for (i, l) in labels.enumerated() {
            l.backgroundColor = i == idx ? theme.accent : .clear
            setContent(l, options[i], color: i == idx ? theme.onAccent : theme.label)
        }
    }
}

/// A drawn key for VoiceOver. `.keyboardKey` lets VoiceOver's touch typing type it on lift.
private final class KeyElement: UIAccessibilityElement {
    let key: PlacedKey
    private weak var view: KeyboardView?

    init(key: PlacedKey, in view: KeyboardView) {
        self.key = key
        self.view = view
        super.init(accessibilityContainer: view)
        let f = key.frame
        accessibilityFrameInContainerSpace = CGRect(x: f.x, y: f.y, width: f.width, height: f.height)
    }

    override var accessibilityLabel: String? {
        get { view?.accessibilityLabel(for: key.spec) }
        set {}
    }

    override var accessibilityValue: String? {
        get {
            guard let view else { return nil }
            switch key.spec.action {
            case .shift: return view.shift == .locked ? String(localized: "Caps Lock") : nil
            case .space: return view.languageNames.count > 1 ? view.spaceLabel : nil
            default: return nil
            }
        }
        set {}
    }

    override var accessibilityTraits: UIAccessibilityTraits {
        get { key.spec.action == .shift && view?.shift.isShifted == true ? [.keyboardKey, .selected] : .keyboardKey }
        set {}
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get { view?.accessibilityActions(for: key.spec) }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        view?.accessibilityTap(key)
        return view != nil
    }

    override func accessibilityElementDidBecomeFocused() {
        view?.focusedKeyFrame = key.frame
    }
}
