import UIKit
import UniformTypeIdentifiers
import KeyboardEngine

/// Three-slot suggestion strip: centre = best candidate (bold when it will
/// auto-correct), left = what was typed (in quotes when it would be corrected), right = next.
final class SuggestionStripView: UIView {
    /// Action bar: the button at the left swaps the suggestions for a row of actions.
    enum Action: String, CaseIterable {
        case textEdit, undo, redo, oneHanded, language, emoji, voice, dismiss
        case wordStyles, themeSwitch, settings, allActions, keyboardMode, resize
        case arrowLeft, arrowRight, arrowUp, arrowDown
        var symbol: String { KeyboardActionInfo.symbol(rawValue) }
        var title: String { KeyboardActionInfo.title(rawValue) }
        /// Held down, the action repeats (arrow actions).
        var repeats: Bool { [.arrowLeft, .arrowRight, .arrowUp, .arrowDown].contains(self) }
    }
    var onAction: ((Action) -> Void)?
    /// Suggestion bar mode after a swipe: three alternatives instead of the used word.
    var gestureShowsAlternatives = false
    private let toggleButton = UIButton(type: .custom)
    private var actionButtons: [ActionBarButton] = []
    private var actionButtonsLoaded = false
    private var disabledActions: Set<Action> = []
    /// The action whose panel is open (shown as selected, like a tab).
    private var activeAction: Action?
    private var actionRepeatTimer: Timer?
    private(set) var isShowingActions = false
    static let toggleWidth: CGFloat = 34
    /// The › at the left that opens the actions (setting). It never moves the suggestions: it
    /// only fades out while the left word would reach under it.
    var showsActionToggle = false {
        didSet { if showsActionToggle != oldValue { setNeedsLayout() } }
    }
    private var leftWordOverlapsToggle = false
    /// A word is being typed (not yet: the › always shows, see `showsToggle`).
    private var isComposing = false
    static let actionMargin: CGFloat = 10

    var onPick: ((String) -> Void)?
    /// Tapped the text a delete swipe removed (left slot): put it back.
    var onRestore: (() -> Void)?
    /// Long-press on a suggestion, confirmed: never suggest it again (word blacklist).
    var onBlock: ((String) -> Void)?
    /// User tapped "Undo" on the inline "Word blocked" confirmation banner.
    var onUnblock: ((String) -> Void)?
    private var holdTimer: Timer?
    /// Hold on a suggestion to block it: twice the long-press setting (0.6 s by default), as an
    /// accidental block prompt is more disruptive than an accent popup.
    var holdDelay: TimeInterval = 0.6
    private enum BlockBanner: Equatable {
        case none
        case confirm(String)
        case blocked(String)
    }
    private var blockBanner: BlockBanner = .none
    private var isShowingBlockBanner: Bool { blockBanner != .none }
    private var blockTimeout: Timer?
    private var blockBannerLoaded = false
    private let blockBannerView = UIView()
    private let blockDivider = UIView()
    private let blockProgressBar = UIView()
    private let blockCancelButton = UIButton(type: .system)
    private let blockConfirmButton = UIButton(type: .system)
    private let blockedStatusIcon = UIImageView()
    private let blockedStatusLabel = UILabel()
    private let blockUndoButton = UIButton(type: .system)
    /// Text delivered by the system paste control (no "allow paste" prompt).
    var onPasteText: ((String) -> Void)?
    /// Tapping the AutoFill chip switches to the next keyboard (Apple's, which shows AutoFill).
    var onAutoFill: (() -> Void)?
    var theme = Theme.current(for: UITraitCollection.current) {
        didSet { if theme != oldValue { applyTheme() } }
    }

    /// Plain labels; the strip tracks touches itself: the whole width counts (no dead gaps between
    /// buttons) and the word under the finger at touch-down is what gets picked, even if the
    /// suggestions change before the finger lifts.
    private let labels: [UILabel] = (0..<3).map { _ in UILabel() }
    /// Old endings shrinking out and new endings growing in while a word changes (see `morph`).
    private let ghosts: [UILabel] = (0..<3).map { _ in UILabel() }
    private let incoming: [UILabel] = (0..<3).map { _ in UILabel() }
    private var morphGeneration = [0, 0, 0]
    /// One clipping box per slot: words too long for their slot run out of it and are cut off
    /// like on the system keyboard (left slot: start cut, right slot: end cut), not shrunk or "…".
    private let clips: [UIView] = (0..<3).map { _ in
        let v = UIView()
        v.clipsToBounds = true
        v.isUserInteractionEnabled = false
        return v
    }
    private let highlight = UIView()
    private var activeTouch: (touch: UITouch, slot: Int, word: String, restores: Bool)?
    private let separators: [UIView] = (0..<2).map { _ in UIView() }
    private var words: [String?] = [nil, nil, nil]
    /// The left slot holds the text to put back, not a suggestion.
    private var leftSlotRestores = false
    /// Keyboard-switch chip for fields where Apple's keyboard shows AutoFill (third-party
    /// keyboards can't display iOS AutoFill themselves).
    enum AutoFillKind: Equatable {
        case passwords, autoFill, creditCard
        var symbol: String {
            switch self {
            case .passwords, .autoFill: "key.fill"
            case .creditCard: "creditcard.fill"
            }
        }
        var title: String {
            switch self {
            case .passwords: String(localized: "Passwords")
            case .autoFill, .creditCard: String(localized: "AutoFill")
            }
        }
    }
    /// Clipboard chip, shown instead of the suggestions while nothing is being typed.
    /// System paste button: iOS renders it and grants access on tap, so no permission alert.
    /// Its configuration is immutable after init (setting it asserts), so a theme change rebuilds it.
    private var pasteControl: UIPasteControl?
    private var isShowingPaste = false
    /// AutoFill chip (tapping switches to the next keyboard, where iOS shows AutoFill).
    private let autoFillButton = StripChipButton(type: .custom)
    private var autoFillKind: AutoFillKind?
    private var isShowingAutoFill: Bool { autoFillKind != nil }
    private(set) var isCursorMode = false
    /// Compact inline cursor bar (`⇤ ← → ⇥ ⤢ ✕`) directly in the strip so the keyboard stays open.
    private(set) var isShowingCursorBar = false
    var onCursorCommand: ((TextEditPanel.Command) -> Void)?
    var onExpandTextEdit: (() -> Void)?
    var onCloseCursorBar: (() -> Void)?
    private var cursorBarLoaded = false
    private let cursorBarView = UIView()
    private var cursorBarButtons: [ActionBarButton] = []
    private let cursorBarDivider = UIView()
    private var cursorBarRepeatTimer: Timer?

    /// Centered live text loupe shown during spacebar trackpad gliding (`… before | after …`).
    /// Uses one continuous text label anchored at the exact pixel width of `before` plus sub-pixel
    /// translation from the thumb's fractional glide progress so scrolling is 120 Hz and jump-free.
    private var cursorLoupeLoaded = false
    private let cursorLoupeView = UIView()
    private let cursorTextLabel = UILabel()
    private let cursorCaretView = UIView()
    private let cursorLoupeMask = CAGradientLayer()
    private var loupeBeforeWidth: CGFloat = 0
    private var loupeTotalWidth: CGFloat = 0
    private var loupePrevCharWidth: CGFloat = 0
    private var loupeNextCharWidth: CGFloat = 0
    private var loupeHasBefore = false
    private var loupeHasAfter = false
    private var loupeGlideFraction: CGFloat = 0
    private var loupeLastBefore = ""
    private var loupeLastAfter = ""

    /// Smoothly hides the suggestion words, toggle, and chips while space-bar cursor scrolling is
    /// active — revealing the centered live text loupe — and fades them back in once the finger lifts.
    func setCursorMode(_ active: Bool, animated: Bool = true) {
        guard active != isCursorMode else { return }
        isCursorMode = active
        if active {
            ensureCursorLoupe()
            endTouch()
            dismissBlockBanner(animated: false)
            labels.indices.forEach { finishMorph(slot: $0) }
            cursorLoupeView.isHidden = false
            bringSubviewToFront(cursorLoupeView)
            setNeedsLayout()
            layoutIfNeeded()
        }
        isUserInteractionEnabled = !active
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let targetAlpha: CGFloat = active ? 0 : 1
        let targetTransform: CGAffineTransform = (active && !reduceMotion)
            ? CGAffineTransform(translationX: 0, y: 3)
            : .identity
        let apply = {
            for clip in self.clips {
                clip.alpha = targetAlpha
                clip.transform = targetTransform
            }
            self.toggleButton.alpha = self.showsToggle ? 1 : 0
            for b in self.actionButtons {
                b.alpha = active ? 0 : (b.isEnabled ? 1 : 0.35)
                b.transform = targetTransform
            }
            if self.cursorBarLoaded {
                self.cursorBarView.alpha = targetAlpha
                self.cursorBarView.transform = targetTransform
            }
            self.pasteControl?.alpha = targetAlpha
            self.pasteControl?.transform = targetTransform
            self.autoFillButton.alpha = targetAlpha
            self.autoFillButton.transform = targetTransform
            for s in self.separators {
                s.alpha = targetAlpha
            }
            if self.cursorLoupeLoaded {
                self.cursorLoupeView.alpha = active ? 1 : 0
            }
        }
        let completion: (Bool) -> Void = { _ in
            if !self.isCursorMode && self.cursorLoupeLoaded {
                self.cursorLoupeView.isHidden = true
            }
        }
        guard animated else {
            clips.forEach { $0.layer.removeAllAnimations() }
            toggleButton.layer.removeAllAnimations()
            actionButtons.forEach { $0.layer.removeAllAnimations() }
            if cursorBarLoaded { cursorBarView.layer.removeAllAnimations() }
            pasteControl?.layer.removeAllAnimations()
            autoFillButton.layer.removeAllAnimations()
            separators.forEach { $0.layer.removeAllAnimations() }
            if cursorLoupeLoaded { cursorLoupeView.layer.removeAllAnimations() }
            apply()
            completion(true)
            return
        }
        UIView.animate(withDuration: active ? 0.16 : 0.22, delay: 0,
                       options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction],
                       animations: apply, completion: completion)
    }

    /// Updates the centered live text loupe shown during spacebar trackpad gliding.
    func updateCursorPreview(before: String, after: String, fraction: CGFloat = 0, animated: Bool = false) {
        if !cursorLoupeLoaded { ensureCursorLoupe() }
        // Current line around the caret (36 chars each side easily covers full iPhone width).
        let beforeLine = before.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let afterLine = after.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let bSlice = beforeLine.count > 36 ? String(beforeLine.suffix(36)) : beforeLine
        let aSlice = afterLine.count > 36 ? String(afterLine.prefix(36)) : afterLine

        let textChanged = bSlice != loupeLastBefore || aSlice != loupeLastAfter
        if textChanged {
            loupeLastBefore = bSlice
            loupeLastAfter = aSlice
            loupeHasBefore = !bSlice.isEmpty
            loupeHasAfter = !aSlice.isEmpty
            let full = bSlice + aSlice
            let attrs: [NSAttributedString.Key: Any] = [.font: Self.fontRegular17]
            let beforeW = bSlice.isEmpty ? 0 : (bSlice as NSString).size(withAttributes: attrs).width
            let totalW = full.isEmpty ? 0 : (full as NSString).size(withAttributes: attrs).width
            let prevW: CGFloat
            if bSlice.isEmpty {
                prevW = 0
            } else {
                let withoutLast = String(bSlice.dropLast())
                let withoutLastW = withoutLast.isEmpty ? 0 : (withoutLast as NSString).size(withAttributes: attrs).width
                prevW = max(1, beforeW - withoutLastW)
            }
            let nextW: CGFloat
            if let firstAfter = aSlice.first {
                let withNext = bSlice + String(firstAfter)
                let withNextW = (withNext as NSString).size(withAttributes: attrs).width
                nextW = max(1, withNextW - beforeW)
            } else {
                nextW = 0
            }
            loupeBeforeWidth = beforeW
            loupeTotalWidth = totalW
            loupePrevCharWidth = prevW
            loupeNextCharWidth = nextW
            cursorTextLabel.text = full
        }

        loupeGlideFraction = min(max(fraction, -1), 1)
        cursorTextLabel.layer.removeAllAnimations()
        if animated && textChanged && !UIAccessibility.isReduceMotionEnabled {
            UIView.transition(with: cursorTextLabel, duration: 0.08,
                              options: [.transitionCrossDissolve, .beginFromCurrentState, .allowUserInteraction]) {
                self.positionCursorTextLabel()
            }
        } else {
            positionCursorTextLabel()
        }
    }

    /// Smoothly translates the text tape by the thumb's sub-character glide progress (-1…+1)
    /// without re-measuring text or touching layout, achieving continuous 120 Hz scrolling.
    func updateCursorGlideFraction(_ fraction: CGFloat) {
        guard cursorLoupeLoaded else { return }
        loupeGlideFraction = min(max(fraction, -1), 1)
        let tx = loupeSubPixelOffset(for: loupeGlideFraction)
        cursorTextLabel.transform = CGAffineTransform(translationX: tx, y: 0)
    }

    private func loupeSubPixelOffset(for frac: CGFloat) -> CGFloat {
        if frac > 0, loupeHasAfter {
            return -frac * loupeNextCharWidth
        } else if frac < 0, loupeHasBefore {
            return -frac * loupePrevCharWidth
        }
        return 0
    }

    private func positionCursorTextLabel() {
        let midX = bounds.width / 2
        let w = ceil(loupeTotalWidth) + 2
        // Set bounds/center instead of frame while a transform may be active.
        cursorTextLabel.transform = .identity
        cursorTextLabel.frame = CGRect(x: midX - loupeBeforeWidth, y: 0, width: w, height: bounds.height)
        let tx = loupeSubPixelOffset(for: loupeGlideFraction)
        cursorTextLabel.transform = CGAffineTransform(translationX: tx, y: 0)
    }

    private func ensureCursorLoupe() {
        guard !cursorLoupeLoaded else { return }
        cursorLoupeLoaded = true
        cursorLoupeView.isUserInteractionEnabled = false
        cursorLoupeView.isHidden = true
        cursorLoupeView.alpha = 0
        cursorLoupeView.clipsToBounds = true

        cursorTextLabel.font = Self.fontRegular17
        cursorTextLabel.textAlignment = .left
        cursorTextLabel.lineBreakMode = .byClipping
        cursorCaretView.layer.cornerRadius = 1.25

        cursorLoupeView.addSubview(cursorTextLabel)
        cursorLoupeView.addSubview(cursorCaretView)

        cursorLoupeMask.startPoint = CGPoint(x: 0, y: 0.5)
        cursorLoupeMask.endPoint = CGPoint(x: 1, y: 0.5)
        cursorLoupeMask.colors = [
            UIColor.clear.cgColor,
            UIColor.black.cgColor,
            UIColor.black.cgColor,
            UIColor.clear.cgColor,
        ]
        cursorLoupeMask.locations = [0.0, 0.10, 0.90, 1.0]
        cursorLoupeView.layer.mask = cursorLoupeMask
        addSubview(cursorLoupeView)
        applyCursorLoupeTheme()
    }

    private func applyCursorLoupeTheme() {
        cursorTextLabel.textColor = theme.label
        cursorCaretView.backgroundColor = theme.accent
    }

    private func layoutCursorLoupe() {
        guard cursorLoupeLoaded else { return }
        cursorLoupeView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLoupeMask.frame = cursorLoupeView.bounds
        CATransaction.commit()
        let midX = bounds.width / 2
        let caretW: CGFloat = 2.2
        let caretH = min(22, bounds.height - 12)
        cursorCaretView.frame = CGRect(x: midX - caretW / 2, y: (bounds.height - caretH) / 2, width: caretW, height: caretH)
        positionCursorTextLabel()
    }

    /// Shows or hides the compact inline cursor bar (`⇤ ← → ⇥ ⤢ ✕`) right inside the strip.
    func setCursorBarVisible(_ visible: Bool) {
        if visible {
            ensureCursorBar()
            dismissBlockBanner(animated: false)
            if isShowingActions {
                isShowingActions = false
                actionButtons.forEach { $0.isHidden = true }
                updateToggleIcon()
            }
            labels.indices.forEach { finishMorph(slot: $0) }
        } else {
            cursorBarRepeatTimer?.invalidate()
            cursorBarRepeatTimer = nil
        }
        guard visible != isShowingCursorBar else { return }
        isShowingCursorBar = visible
        if cursorBarLoaded {
            cursorBarView.isHidden = !visible
            if visible { bringSubviewToFront(cursorBarView) }
        }
        let showingChip = isShowingPaste || isShowingAutoFill
        labels.forEach { $0.isHidden = visible || isShowingActions || showingChip || isShowingBlockBanner }
        pasteControl?.isHidden = visible || isShowingActions || !isShowingPaste || isShowingBlockBanner
        autoFillButton.isHidden = visible || isShowingActions || !isShowingAutoFill || isShowingBlockBanner
        if visible {
            separators.forEach { $0.isHidden = true }
        } else {
            update(lastSuggestions, force: true)
            updateChipsVisibility()
        }
        setNeedsLayout()
    }

    private func ensureCursorBar() {
        guard !cursorBarLoaded else { return }
        cursorBarLoaded = true
        cursorBarView.isHidden = true
        cursorBarDivider.isUserInteractionEnabled = false
        cursorBarDivider.layer.cornerRadius = 0.5
        cursorBarView.addSubview(cursorBarDivider)

        enum Item {
            case command(symbol: String, title: String, cmd: TextEditPanel.Command)
            case expand
            case close
        }
        let items: [Item] = [
            .command(symbol: "arrow.left.to.line", title: String(localized: "Previous word"), cmd: .wordLeft),
            .command(symbol: "arrow.left", title: String(localized: "Previous character"), cmd: .left),
            .command(symbol: "arrow.right", title: String(localized: "Next character"), cmd: .right),
            .command(symbol: "arrow.right.to.line", title: String(localized: "Next word"), cmd: .wordRight),
            .expand,
            .close,
        ]
        cursorBarButtons = items.map { item in
            let b = ActionBarButton(type: .custom)
            switch item {
            case .command(let sym, let title, let cmd):
                b.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)), for: .normal)
                b.accessibilityLabel = title
                b.addAction(UIAction { [weak self] _ in
                    guard let self else { return }
                    Feedback.click()
                    self.onCursorCommand?(cmd)
                    self.cursorBarRepeatTimer?.invalidate()
                    self.cursorBarRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.38, repeats: false) { [weak self] _ in
                        self?.cursorBarRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.065, repeats: true) { [weak self] _ in
                            self?.onCursorCommand?(cmd)
                            Feedback.cursorTick(minInterval: 0.06)
                        }
                    }
                }, for: .touchDown)
                b.addAction(UIAction { [weak self] _ in
                    self?.cursorBarRepeatTimer?.invalidate()
                    self?.cursorBarRepeatTimer = nil
                }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
            case .expand:
                b.setImage(UIImage(systemName: "square.grid.2x2", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)), for: .normal)
                b.accessibilityLabel = String(localized: "More text editing tools")
                b.addAction(UIAction { [weak self] _ in
                    Feedback.click()
                    self?.onExpandTextEdit?()
                }, for: .touchUpInside)
            case .close:
                b.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
                b.accessibilityLabel = String(localized: "Close")
                b.addAction(UIAction { [weak self] _ in
                    Feedback.click()
                    self?.onCloseCursorBar?()
                }, for: .touchUpInside)
            }
            b.apply(theme: theme)
            cursorBarView.addSubview(b)
            return b
        }
        addSubview(cursorBarView)
        applyCursorBarTheme()
    }

    private func applyCursorBarTheme() {
        cursorBarDivider.backgroundColor = theme.label.withAlphaComponent(0.12)
        cursorBarButtons.forEach { $0.apply(theme: theme) }
    }

    private func layoutCursorBar() {
        guard cursorBarLoaded else { return }
        cursorBarView.frame = bounds
        let m = Self.actionMargin
        let usable = max(0, bounds.width - 2 * m)
        let divGap: CGFloat = 10
        let count = cursorBarButtons.count
        guard count == 6 else { return }
        let bw = (usable - divGap) / CGFloat(count)
        for i in 0..<4 {
            cursorBarButtons[i].frame = CGRect(x: m + CGFloat(i) * bw, y: 0, width: bw, height: bounds.height)
        }
        let divX = m + 4 * bw + divGap / 2
        let divH = min(22, bounds.height - 12)
        cursorBarDivider.frame = CGRect(x: divX - 0.5, y: (bounds.height - divH) / 2, width: 1, height: divH)
        for i in 4..<6 {
            cursorBarButtons[i].frame = CGRect(x: m + CGFloat(i) * bw + divGap, y: 0, width: bw, height: bounds.height)
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        highlight.layer.cornerRadius = 8
        highlight.isHidden = true
        addSubview(highlight)
        clips.forEach(addSubview)
        for (i, l) in labels.enumerated() {
            l.textAlignment = .center
            l.lineBreakMode = .byClipping
            clips[i].addSubview(l)
        }
        for (i, g) in zip([0, 1, 2, 0, 1, 2], ghosts + incoming) {
            g.textAlignment = .center
            g.lineBreakMode = .byClipping
            g.isUserInteractionEnabled = false
            g.isHidden = true
            clips[i].addSubview(g)
        }
        separators.forEach { $0.isUserInteractionEnabled = false; $0.layer.cornerRadius = 0.5 }
        separators.forEach(addSubview)
        toggleButton.addTarget(self, action: #selector(toggleActions), for: .touchUpInside)
        toggleButton.accessibilityLabel = String(localized: "Actions")
        addSubview(toggleButton)
        autoFillButton.layer.cornerRadius = 17
        autoFillButton.layer.cornerCurve = .continuous
        autoFillButton.clipsToBounds = true
        autoFillButton.isHidden = true
        autoFillButton.addAction(UIAction { [weak self] _ in Feedback.click(); self?.onAutoFill?() }, for: .touchUpInside)
        addSubview(autoFillButton)
        updateToggleIcon()
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [
            UTType.plainText.identifier, UTType.utf8PlainText.identifier, UTType.url.identifier])
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Word slots start right of the action toggle and keep the same margin on the right, so the
    /// middle suggestion sits exactly in the middle of the keyboard.
    private var slotsX: CGFloat { showsToggle ? Self.actionMargin + Self.toggleWidth : 0 }
    /// The toggle closes open actions; with the setting on it also opens them. Before a word is
    /// typed it always shows (a long left suggestion moves right for it); while typing it steps
    /// aside when the left word needs the room, so the typed word never moves.
    private var showsToggle: Bool {
        !isCursorMode && !isShowingBlockBanner && !isShowingCursorBar && (isShowingActions || (showsActionToggle && (!isComposing || !leftWordOverlapsToggle)))
    }
    /// The left suggestion moves right to make room for the › (before a word is typed).
    private var leftSlotMakesRoom: Bool {
        showsActionToggle && !isShowingActions && !isComposing && leftWordOverlapsToggle
    }
    private var toggleEnd: CGFloat { Self.actionMargin + Self.toggleWidth + 2 }
    private var nominalLeftClip: CGRect {
        let r = slotRange(0)
        return CGRect(x: r.x, y: 0, width: r.width, height: bounds.height).insetBy(dx: 2, dy: 0)
    }
    /// Swipe down on the strip: close the keyboard.
    var onSwipeDown: (() -> Void)?
    private var swipeStart: (touch: UITouch, point: CGPoint)?
    /// The middle slot is always the middle third of the strip (so it stays centred); only the
    /// left slot gives up room for the action toggle, the right one reaches the edge.
    private func slotRange(_ i: Int) -> (x: CGFloat, width: CGFloat) {
        let third = bounds.width / 3
        switch i {
        case 0: return (0, third)
        case 1: return (third, third)
        default: return (2 * third, third)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Inset from the keyboard's rounded corners, about as far as the keys' labels.
        let m = Self.actionMargin
        toggleButton.frame = CGRect(x: m, y: 0, width: Self.toggleWidth, height: bounds.height)
        toggleButton.alpha = showsToggle ? 1 : 0
        toggleButton.isUserInteractionEnabled = showsToggle
        let start = m + Self.toggleWidth
        let aw = (bounds.width - start - m) / CGFloat(max(actionButtons.count, 1))
        for (i, b) in actionButtons.enumerated() {
            b.frame = CGRect(x: start + CGFloat(i) * aw, y: 0, width: aw, height: bounds.height)
        }
        leftWordOverlapsToggle = leftWordReachesToggle()
        for i in clips.indices {
            let r = slotRange(i)
            var frame = CGRect(x: r.x, y: 0, width: r.width, height: bounds.height).insetBy(dx: 2, dy: 0)
            if i == 0 && leftSlotMakesRoom {
                frame = CGRect(x: toggleEnd, y: 0, width: frame.maxX - toggleEnd, height: frame.height)
            }
            clips[i].frame = frame
            placeLabel(i)
        }
        if let slot = activeTouch?.slot { highlight.frame = slotFrame(slot) }
        let chipY = (bounds.height - 34) / 2
        let autoW = min(max(ceil(autoFillButton.intrinsicContentSize.width), 116), 176)
        if isShowingPaste && isShowingAutoFill {
            let gap: CGFloat = 10, pasteW: CGFloat = 136
            let total = autoW + gap + pasteW
            let minX = showsToggle ? toggleEnd : 8
            let x = max(minX, (bounds.width - total) / 2)
            autoFillButton.frame = CGRect(x: x, y: chipY, width: autoW, height: 34)
            pasteControl?.frame = CGRect(x: x + autoW + gap, y: chipY, width: pasteW, height: 34)
        } else {
            autoFillButton.frame = CGRect(x: (bounds.width - autoW) / 2, y: chipY, width: autoW, height: 34)
            pasteControl?.frame = CGRect(x: (bounds.width - 150) / 2, y: chipY, width: 150, height: 34)
        }
        for (i, s) in separators.enumerated() {
            // System keyboard: 1 pt wide, ~24 pt long, rounded, barely lighter than the background.
            let h = min(24, bounds.height - 8)
            s.frame = CGRect(x: CGFloat(i + 1) * bounds.width / 3 - 0.5, y: (bounds.height - h) / 2, width: 1, height: h)
        }
        layoutBlockBanner()
        layoutCursorBar()
        layoutCursorLoupe()
    }

    private var lastSuggestions = SuggestedWords.empty
    /// Quotation marks around the typed word, in the language's style.
    var quotes = (open: "“", close: "”")

    /// Inset of a word that fits; overflowing words use the whole slot.
    private static let labelInset: CGFloat = 4

    private struct WidthKey: Hashable { let text: String; let bold: Bool }
    private var widthCache: [WidthKey: CGFloat] = [:]

    private func rawTextWidth(_ t: String, _ f: UIFont) -> CGFloat {
        guard !t.isEmpty else { return 0 }
        let key = WidthKey(text: t, bold: f == Self.fontSemibold17)
        if let w = widthCache[key] { return w }
        let w = (t as NSString).size(withAttributes: [.font: f]).width
        if widthCache.count >= 256 { widthCache.removeAll(keepingCapacity: true) }
        widthCache[key] = w
        return w
    }

    /// "↺ Hallo zus…": one line, cut at the end so the beginning is readable in the left slot.
    private func restoreTitle(_ text: String, composing: Bool) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // The › takes its room only before a word is typed (see `leftSlotMakesRoom`).
        let start = showsActionToggle && !composing ? toggleEnd : 0
        let room = slotRange(0).width - start - 4 - 2 * Self.labelInset
        func width(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: [.font: Self.fontRegular17]).width }
        guard room > 0, line.count > 40 || width("↺ " + line) > room else { return "↺ " + line }
        var shown = String(line.prefix(40))
        while shown.count > 1, width("↺ " + shown + "…") > room { shown.removeLast() }
        return "↺ " + shown.trimmingCharacters(in: .whitespaces) + "…"
    }

    private func textWidth(_ t: String?, _ f: UIFont) -> CGFloat {
        guard let t, !t.isEmpty else { return 1 }
        return ceil(rawTextWidth(t, f)) + 1
    }

    /// Fitting words: centred in the slot. Longer ones: as wide as the text, aligned towards the
    /// middle of the strip and cut off by the slot (outer edge for the side slots).
    private func placeLabel(_ i: Int) {
        let l = labels[i], b = clips[i].bounds
        let fit = b.insetBy(dx: Self.labelInset, dy: 0)
        let tw = textWidth(l.text, l.font)
        guard tw > fit.width else { l.frame = fit; return }
        let x: CGFloat = i == 0 ? b.width - tw : i == 2 ? 0 : (b.width - tw) / 2
        l.frame = CGRect(x: x, y: 0, width: tw, height: b.height)
    }

    /// Whether the left word, placed in its full third, would reach under the ›.
    private func leftWordReachesToggle() -> Bool {
        let l = labels[0]
        guard bounds.width > 0, !l.isHidden, let t = l.text, !t.isEmpty else { return false }
        let c = nominalLeftClip
        let tw = textWidth(t, l.font)
        let fits = tw <= c.width - 2 * Self.labelInset
        let left = c.minX + (fits ? (c.width - tw) / 2 : c.width - tw)
        return left < toggleEnd
    }

    private func updateToggleForLeftWord(composing: Bool) {
        let overlaps = leftWordReachesToggle()
        guard overlaps != leftWordOverlapsToggle || composing != isComposing else { return }
        leftWordOverlapsToggle = overlaps
        isComposing = composing
        UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.setNeedsLayout()
            self.layoutIfNeeded()
        }
    }

    private static let fontRegular17 = UIFont.systemFont(ofSize: 17, weight: .regular)
    private static let fontSemibold17 = UIFont.systemFont(ofSize: 17, weight: .semibold)
    private static let toggleCloseImage = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
    private static let toggleOpenImage = UIImage(systemName: "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))

    func update(_ s: SuggestedWords, force: Bool = false) {
        if isShowingBlockBanner {
            // Quietly store fresh engine results underneath the confirmation/blocked banner so
            // they appear immediately once the banner dismisses (never flashing stale words).
            lastSuggestions = s
            return
        }
        if !force && s == lastSuggestions {
            return
        }
        lastSuggestions = s
        var slots: [(String, display: String, bold: Bool)?] = [nil, nil, nil]
        let typed = s.typedWord
        var rest = s.candidates[...]
        if s.isGestureResult && gestureShowsAlternatives {
            // Top-4 mode: alternative 2, 1, 3 (the swiped word itself is already in the text).
            let c = s.candidates
            for (slot, idx) in [(1, 0), (0, 1), (2, 2)] where idx < c.count { slots[slot] = (c[idx], c[idx], false) }
        } else if s.isPrediction {
            for i in [1, 0, 2] { if let w = rest.popFirst() { slots[i] = (w, w, false) } }
        } else if s.willAutoCorrect, let auto = rest.popFirst() {
            slots[1] = (auto, auto, true)
            slots[0] = (typed, quotes.open + typed + quotes.close, false)
            if let w = rest.popFirst() { slots[2] = (w, w, false) }
        } else if !typed.isEmpty {
            if s.isTypedWordValid {
                slots[1] = (typed, typed, s.isTypedWordRecognized)
                if let w = rest.popFirst() { slots[0] = (w, w, false) }
                if let w = rest.popFirst() { slots[2] = (w, w, false) }
            } else {
                if let w = rest.popFirst() { slots[1] = (w, w, false) }
                slots[0] = (typed, quotes.open + typed + quotes.close, false)
                if let w = rest.popFirst() { slots[2] = (w, w, false) }
            }
        }
        // Emoji suggestion takes the right slot.
        if let e = s.emoji { slots[2] = (e, e, false) }
        // Text removed by a delete swipe takes the left slot.
        leftSlotRestores = s.restorable != nil
        if let r = s.restorable { slots[0] = (r, restoreTitle(r, composing: !s.isPrediction && !typed.isEmpty), false) }
        for (i, l) in labels.enumerated() {
            words[i] = slots[i]?.0
            l.font = slots[i]?.bold == true ? Self.fontSemibold17 : Self.fontRegular17
            // System keyboard: suggestions in a soft grey, not full white; the auto-correction
            // (bold) keeps the full label colour.
            l.textColor = slots[i]?.bold == true ? (theme.accentKeys ? theme.accent : theme.label) : theme.suggestion
            guard l.text != slots[i]?.display else { placeLabel(i); continue }
            morph(slot: i, to: slots[i]?.display)
        }
        updateToggleForLeftWord(composing: !s.isPrediction && !s.typedWord.isEmpty)
        let showingChip = isShowingPaste || isShowingAutoFill
        separators[0].isHidden = isShowingActions || isShowingCursorBar || showingChip || slots[0] == nil || slots[1] == nil
        separators[1].isHidden = isShowingActions || isShowingCursorBar || showingChip || slots[1] == nil || slots[2] == nil
    }

    /// Only the letters that change are animated: the beginning both words share stays still,
    /// the old ending shrinks away while the new one grows in (Lass → Laus → Laura).
    /// A completely different word crossfades instead (`sweep`).
    private func morph(slot i: Int, to text: String?) {
        let l = labels[i], g = ghosts[i], n = incoming[i]
        let old = l.text, oldFont = l.font!, oldColor = l.textColor
        let oldFrame = l.frame
        finishMorph(slot: i)
        l.text = text
        placeLabel(i)
        // The action row, cursor bar, a chip, or cursor-scroll mode hides the slots: no morph copies needed.
        guard !isCursorMode, !isShowingActions, !isShowingCursorBar, !isShowingPaste, !isShowingAutoFill, !UIAccessibility.isReduceMotionEnabled, l.bounds.width > 0,
              old?.isEmpty == false || text?.isEmpty == false else { return }

        let font = l.font!, w = l.bounds.width, h = l.bounds.height
        let newText = text ?? "", oldText = old ?? ""
        let newW = rawTextWidth(newText, font), oldW = rawTextWidth(oldText, oldFont)
        let fitW = clips[i].bounds.width - 2 * Self.labelInset
        // A word that overflows its slot: plain crossfade (the cut-off letters can't slide).
        if newW > fitW || oldW > fitW {
            crossfade(slot: i, old: old, oldFont: oldFont, oldColor: oldColor, oldFrame: oldFrame)
            return
        }
        let measurable = font == oldFont
        let prefix = measurable ? String(zip(oldText, newText).prefix { $0 == $1 }.map(\.0)) : ""
        let newX = (w - newW) / 2
        // A whole new word: soft left-to-right crossfade instead.
        if prefix.isEmpty {
            sweep(slot: i, old: old, oldFont: oldFont, oldColor: oldColor,
                  start: newX, end: max(newX + newW, (w + oldW) / 2))
            return
        }
        // Centered text: a longer or shorter word moves the shared beginning. It slides from
        // where it was to where it ends up, carrying the endings with it.
        let oldX = (w - oldW) / 2, shift = oldX - newX
        let prefixW = rawTextWidth(prefix, font)
        // The beginning: the real label, cut off after the shared letters.
        let m = CALayer()
        m.backgroundColor = UIColor.black.cgColor
        m.frame = CGRect(x: -w, y: -h, width: w + newX + prefixW, height: 3 * h)
        l.layer.mask = m
        // The endings as separate labels, so each can shrink or grow around its own centre.
        func ending(_ v: UILabel, _ t: String, x: CGFloat, color: UIColor?) {
            v.text = t
            v.font = font
            v.textColor = color
            v.textAlignment = .left
            v.frame = CGRect(x: l.frame.minX + x, y: l.frame.minY, width: rawTextWidth(t, font) + 1, height: h)
            v.isHidden = t.isEmpty
        }
        ending(g, String(oldText.dropFirst(prefix.count)), x: oldX + prefixW, color: oldColor)
        ending(n, String(newText.dropFirst(prefix.count)), x: newX + prefixW, color: l.textColor)

        let slide = 0.24, now = CACurrentMediaTime()
        func animate(_ v: UIView, key: String, from: Any, to: Any, additive: Bool = false,
                     delay: Double = 0, duration: Double, ease: CAMediaTimingFunctionName = .easeInEaseOut) {
            let a = CABasicAnimation(keyPath: key)
            a.fromValue = from
            a.toValue = to
            a.isAdditive = additive
            a.beginTime = now + delay
            a.duration = duration
            a.timingFunction = CAMediaTimingFunction(name: ease)
            a.fillMode = .both
            a.isRemovedOnCompletion = false
            v.layer.add(a, forKey: "morph-" + key)
        }
        CATransaction.begin()
        let generation = morphGeneration[i]
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.morphGeneration[i] == generation else { return }
            self.finishMorph(slot: i)
        }
        if shift != 0 {
            animate(l, key: "position.x", from: shift, to: 0, additive: true, duration: slide)
            animate(n, key: "position.x", from: shift, to: 0, additive: true, duration: slide)
            animate(g, key: "position.x", from: 0, to: -shift, additive: true, duration: slide)
        }
        // Old letters shrink away quickly, the new ones grow in right behind them. Both scale
        // towards the baseline, so the letters stay standing on the line.
        let baseline = (h - font.lineHeight) / 2 + font.ascender - h / 2   // from the layer centre
        var t = CATransform3DMakeTranslation(0, baseline, 0)
        t = CATransform3DScale(t, 0.5, 0.5, 1)
        t = CATransform3DTranslate(t, 0, -baseline, 0)
        let identity = NSValue(caTransform3D: CATransform3DIdentity)
        let shrunk = NSValue(caTransform3D: t)
        if !g.isHidden {
            animate(g, key: "transform", from: identity, to: shrunk, duration: 0.14, ease: .easeIn)
            animate(g, key: "opacity", from: 1, to: 0, duration: 0.14, ease: .easeIn)
        }
        if !n.isHidden {
            animate(n, key: "transform", from: shrunk, to: identity, delay: 0.06, duration: 0.2, ease: .easeOut)
            animate(n, key: "opacity", from: 0, to: 1, delay: 0.06, duration: 0.2, ease: .easeOut)
        }
        CATransaction.commit()
    }

    /// Whole-word change: a soft edge sweeps left to right, fading the old word out and the new
    /// one in.
    private func sweep(slot i: Int, old: String?, oldFont: UIFont, oldColor: UIColor?, start: CGFloat, end: CGFloat) {
        let l = labels[i], g = ghosts[i]
        let w = l.bounds.width
        g.textAlignment = .center
        g.text = old
        g.font = oldFont
        g.textColor = oldColor
        g.frame = l.frame
        g.isHidden = old == nil

        let band: CGFloat = 22
        let duration = 0.22 + 0.2 * Double(min(1, max(0.2, (end - start) / 80)))
        func mask(showLeft: Bool) -> CAGradientLayer {
            let m = CAGradientLayer()
            m.frame = CGRect(x: -band, y: 0, width: w + 2 * band, height: l.bounds.height)
            m.startPoint = CGPoint(x: 0, y: 0.5)
            m.endPoint = CGPoint(x: 1, y: 0.5)
            let on = UIColor.black.cgColor, off = UIColor.clear.cgColor
            m.colors = showLeft ? [on, on, off, off] : [off, off, on, on]
            // Edge positions in mask coordinates (the mask is `band` wider on both sides).
            func loc(_ x: CGFloat) -> [NSNumber] {
                let a = (x + band) / m.frame.width, b = (x + 2 * band) / m.frame.width
                return [0, NSNumber(value: Double(a)), NSNumber(value: Double(b)), 1]
            }
            let from = loc(start - band), to = loc(end)
            m.locations = to
            let anim = CABasicAnimation(keyPath: "locations")
            anim.fromValue = from
            anim.toValue = to
            anim.duration = duration
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            m.add(anim, forKey: "sweep")
            return m
        }
        CATransaction.begin()
        let generation = morphGeneration[i]
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.morphGeneration[i] == generation else { return }
            self.finishMorph(slot: i)
        }
        l.layer.mask = mask(showLeft: true)
        if !g.isHidden { g.layer.mask = mask(showLeft: false) }
        CATransaction.commit()
    }

    private func crossfade(slot i: Int, old: String?, oldFont: UIFont, oldColor: UIColor?, oldFrame: CGRect) {
        let l = labels[i], g = ghosts[i]
        g.text = old
        g.font = oldFont
        g.textColor = oldColor
        g.textAlignment = .center
        g.frame = oldFrame
        g.isHidden = old?.isEmpty != false
        CATransaction.begin()
        let generation = morphGeneration[i]
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.morphGeneration[i] == generation else { return }
            self.finishMorph(slot: i)
        }
        for (v, from, to) in [(g, 1.0, 0.0), (l, 0.0, 1.0)] as [(UILabel, Double, Double)] where !v.isHidden {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = from
            a.toValue = to
            a.duration = 0.18
            a.fillMode = .both
            a.isRemovedOnCompletion = false
            v.layer.add(a, forKey: "morph-opacity")
        }
        CATransaction.commit()
    }

    private func finishMorph(slot i: Int) {
        morphGeneration[i] += 1
        labels[i].layer.mask = nil
        labels[i].layer.removeAllAnimations()
        for v in [ghosts[i], incoming[i]] {
            v.layer.removeAllAnimations()
            v.layer.mask = nil
            v.isHidden = true
        }
    }

    /// The user closed the action bar with its toggle (the controller closes an open panel too).
    var onCloseActions: (() -> Void)?

    @objc private func toggleActions() {
        Feedback.click()
        let closing = isShowingActions
        setActionsVisible(!isShowingActions)
        if closing { onCloseActions?() }
    }

    /// The action bar opened (the controller may get voice input ready).
    var onActionsShown: (() -> Void)?

    func setActionsVisible(_ visible: Bool) {
        if visible {
            dismissBlockBanner()
            if isShowingCursorBar { setCursorBarVisible(false) }
            if !actionButtonsLoaded { rebuildActionButtons() }
        }
        if visible && !isShowingActions { onActionsShown?() }
        isShowingActions = visible
        setNeedsLayout()
        if visible { labels.indices.forEach { finishMorph(slot: $0) } }
        let showingChip = isShowingPaste || isShowingAutoFill
        actionButtons.forEach { $0.isHidden = !visible }
        labels.forEach { $0.isHidden = visible || showingChip || isShowingBlockBanner }
        pasteControl?.isHidden = visible || !isShowingPaste || isShowingBlockBanner
        autoFillButton.isHidden = visible || !isShowingAutoFill || isShowingBlockBanner
        updateToggleIcon()
        if visible { separators.forEach { $0.isHidden = true } } else { update(lastSuggestions, force: true); updateChipsVisibility() }
    }

    /// The pinned actions shown when the bar is open (action bar), in order.
    var actions: [Action] = KeyboardActionInfo.defaultBar.compactMap(Action.init) {
        didSet { if actions != oldValue && actionButtonsLoaded { rebuildActionButtons() } }
    }

    private func rebuildActionButtons() {
        actionButtonsLoaded = true
        actionButtons.forEach { $0.removeFromSuperview() }
        actionButtons = actions.map { a in
            let b = ActionBarButton(type: .custom)
            b.setImage(UIImage(systemName: a.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18)), for: .normal)
            if a.repeats {
                // Like a held key: once on touch-down, then repeating after a short delay.
                b.addAction(UIAction { [weak self] _ in
                    guard let self else { return }
                    Feedback.click()
                    self.onAction?(a)
                    self.actionRepeatTimer?.invalidate()
                    self.actionRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
                        self?.actionRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { _ in self?.onAction?(a) }
                    }
                }, for: .touchDown)
                b.addAction(UIAction { [weak self] _ in self?.actionRepeatTimer?.invalidate(); self?.actionRepeatTimer = nil },
                            for: [.touchUpInside, .touchUpOutside, .touchCancel])
            } else {
                b.addAction(UIAction { [weak self] _ in Feedback.click(); self?.onAction?(a) }, for: .touchUpInside)
            }
            b.accessibilityLabel = a.title
            b.isHidden = !isShowingActions
            b.apply(theme: theme)
            b.isActive = a == activeAction
            let enabled = !disabledActions.contains(a)
            b.isEnabled = enabled
            b.alpha = enabled ? 1 : 0.35
            addSubview(b)
            return b
        }
        setNeedsLayout()
    }

    /// Marks the action whose panel is open; nil when none (the keys are showing).
    func setActiveAction(_ action: Action?) {
        activeAction = action
        guard actionButtonsLoaded else { return }
        for (a, b) in zip(actions, actionButtons) { b.isActive = a == action }
    }

    func setActionEnabled(_ action: Action, _ enabled: Bool) {
        if enabled { disabledActions.remove(action) } else { disabledActions.insert(action) }
        guard actionButtonsLoaded, let i = actions.firstIndex(of: action) else { return }
        actionButtons[i].isEnabled = enabled
        actionButtons[i].alpha = enabled ? 1 : 0.35
    }

    private func updateToggleIcon() {
        toggleButton.accessibilityLabel = isShowingActions ? String(localized: "Close") : String(localized: "Actions")
        toggleButton.setImage(isShowingActions ? Self.toggleCloseImage : Self.toggleOpenImage, for: .normal)
    }

    /// Show the "Einfügen" chip (hides the word slots) or go back to suggestions.
    /// `UIPasteControl` is created lazily on first `visible == true` to avoid a remote XPC slot-view
    /// roundtrip during cold keyboard launch when the clipboard is empty.
    func setPasteVisible(_ visible: Bool) {
        if visible && pasteControl == nil { rebuildPasteControl() }
        if visible != isShowingPaste { setNeedsLayout() }
        isShowingPaste = visible
        updateChipsVisibility()
    }

    /// Show an AutoFill keyboard-switch chip (e.g. "Passwörter" in username fields).
    func setAutoFill(_ kind: AutoFillKind?) {
        if kind != autoFillKind {
            autoFillKind = kind
            if let kind { configureAutoFillButton(for: kind) }
            setNeedsLayout()
        }
        updateChipsVisibility()
    }

    private func configureAutoFillButton(for kind: AutoFillKind) {
        var c = UIButton.Configuration.plain()
        c.image = UIImage(systemName: kind.symbol)
        c.title = kind.title
        c.imagePadding = 6
        c.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
        c.baseForegroundColor = theme.label
        c.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        c.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = .systemFont(ofSize: 15, weight: .medium)
            return out
        }
        autoFillButton.configuration = c
        autoFillButton.accessibilityLabel = kind.title
        autoFillButton.accessibilityHint = String(localized: "Switch keyboard for AutoFill")
    }

    private func updateChipsVisibility() {
        guard !isShowingActions, !isShowingBlockBanner, !isShowingCursorBar else { return }
        let showingChip = isShowingPaste || isShowingAutoFill
        if showingChip { labels.indices.forEach { finishMorph(slot: $0) } }
        pasteControl?.isHidden = !isShowingPaste
        autoFillButton.isHidden = !isShowingAutoFill
        labels.forEach { $0.isHidden = showingChip }
        if showingChip { separators.forEach { $0.isHidden = true } }
    }

    /// Colours the paste control was built with; a new one only when they change.
    private var pasteControlColors: (background: UIColor, foreground: UIColor)?

    private func rebuildPasteControl() {
        if let c = pasteControlColors, pasteControl != nil, c.background == theme.key, c.foreground == theme.label { return }
        pasteControlColors = (theme.key, theme.label)
        let wasHidden = pasteControl?.isHidden ?? true
        pasteControl?.removeFromSuperview()
        let c = UIPasteControl.Configuration()
        c.displayMode = .iconAndLabel
        c.cornerStyle = .capsule
        c.baseBackgroundColor = theme.key
        c.baseForegroundColor = theme.label
        let control = UIPasteControl(configuration: c)
        control.target = self
        control.isHidden = wasHidden
        addSubview(control)
        pasteControl = control
        setNeedsLayout()
    }

    override func paste(itemProviders: [NSItemProvider]) {
        guard let p = itemProviders.first else { return }
        let deliver: (String) -> Void = { text in DispatchQueue.main.async { self.onPasteText?(text) } }
        if p.canLoadObject(ofClass: String.self) {
            _ = p.loadObject(ofClass: String.self) { s, _ in if let s { deliver(s) } }
        } else if p.canLoadObject(ofClass: URL.self) {
            _ = p.loadObject(ofClass: URL.self) { u, _ in if let u { deliver(u.absoluteString) } }
        }
    }

    private func applyTheme() {
        backgroundColor = Theme.touchableClear
        if pasteControl != nil || isShowingPaste { rebuildPasteControl() }
        autoFillButton.apply(theme: theme)
        if let autoFillKind { configureAutoFillButton(for: autoFillKind) }
        separators.forEach { $0.backgroundColor = theme.label.withAlphaComponent(0.08) }
        highlight.backgroundColor = theme.key.withAlphaComponent(0.8)
        toggleButton.tintColor = theme.secondaryLabel
        actionButtons.forEach { $0.apply(theme: theme) }
        if blockBannerLoaded { applyBlockBannerTheme() }
        if cursorBarLoaded { applyCursorBarTheme() }
        if cursorLoupeLoaded { applyCursorLoupeTheme() }
        // Recolour the words on screen (light/dark switching while the keyboard is open).
        if !isShowingBlockBanner { update(lastSuggestions, force: true) }
    }

    private func slotFrame(_ slot: Int) -> CGRect {
        let r = slotRange(slot)
        return CGRect(x: r.x, y: 0, width: r.width, height: bounds.height).insetBy(dx: 3, dy: 4)
    }

    // MARK: - Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if swipeStart == nil, let t = touches.first { swipeStart = (t, t.location(in: self)) }
        guard !isShowingBlockBanner, !isShowingCursorBar, !isShowingPaste, !isShowingAutoFill, !isShowingActions,
              activeTouch == nil, let t = touches.first,
              t.location(in: self).x >= slotsX else { return }
        let slot = min(max(Int(t.location(in: self).x / (bounds.width / 3)), 0), 2)
        guard let word = words[slot] else { return }
        let restores = slot == 0 && leftSlotRestores
        activeTouch = (t, slot, word, restores)
        Feedback.prepare()
        highlight.frame = slotFrame(slot)
        highlight.isHidden = false
        holdTimer?.invalidate()
        guard !restores, word != lastSuggestions.emoji else { return }
        holdTimer = Timer.scheduledTimer(withTimeInterval: holdDelay, repeats: false) { [weak self] _ in
            guard let self, let active = self.activeTouch, active.touch === t else { return }
            self.endTouch()
            Feedback.haptic(intensity: 1)
            self.setBlockBanner(.confirm(active.word), animated: true)
        }
    }

    // MARK: - Block word confirmation & inline undo banner

    private func setUpBlockBanner() {
        blockBannerView.isHidden = true
        addSubview(blockBannerView)

        blockDivider.isUserInteractionEnabled = false
        blockDivider.layer.cornerRadius = 0.5

        blockProgressBar.isUserInteractionEnabled = false
        blockProgressBar.layer.cornerRadius = 0.75

        blockCancelButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .regular)
        blockCancelButton.addAction(UIAction { [weak self] _ in
            Feedback.click()
            self?.dismissBlockBanner(animated: true)
        }, for: .touchUpInside)

        blockConfirmButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        blockConfirmButton.titleLabel?.lineBreakMode = .byTruncatingMiddle
        blockConfirmButton.titleLabel?.textAlignment = .center
        blockConfirmButton.addAction(UIAction { [weak self] _ in
            guard let self, case .confirm(let word) = self.blockBanner else { return }
            Feedback.click()
            Feedback.success()
            self.setBlockBanner(.blocked(word), animated: true)
            self.onBlock?(word)
            UIAccessibility.post(notification: .announcement, argument: String(localized: "“\(word)” blocked"))
        }, for: .touchUpInside)

        blockedStatusIcon.image = UIImage(systemName: "checkmark",
                                          withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .bold))
        blockedStatusIcon.tintColor = .systemGreen
        blockedStatusIcon.contentMode = .scaleAspectFit
        blockedStatusIcon.isUserInteractionEnabled = false

        blockedStatusLabel.font = .systemFont(ofSize: 15, weight: .regular)
        blockedStatusLabel.lineBreakMode = .byTruncatingMiddle
        blockedStatusLabel.isUserInteractionEnabled = false

        blockUndoButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        blockUndoButton.addAction(UIAction { [weak self] _ in
            guard let self, case .blocked(let word) = self.blockBanner else { return }
            Feedback.click()
            self.dismissBlockBanner(animated: true)
            self.onUnblock?(word)
        }, for: .touchUpInside)

        [blockDivider, blockProgressBar, blockCancelButton, blockConfirmButton,
         blockedStatusIcon, blockedStatusLabel, blockUndoButton]
            .forEach(blockBannerView.addSubview)
    }

    private func applyBlockBannerTheme() {
        blockDivider.backgroundColor = theme.label.withAlphaComponent(0.10)
        blockProgressBar.backgroundColor = theme.accent.withAlphaComponent(0.35)

        blockCancelButton.setTitle(String(localized: "Cancel"), for: .normal)
        blockCancelButton.setTitleColor(theme.secondaryLabel, for: .normal)
        blockCancelButton.tintColor = theme.secondaryLabel

        blockConfirmButton.setTitleColor(.systemRed, for: .normal)
        blockConfirmButton.tintColor = .systemRed
        if case .confirm(let word) = blockBanner {
            blockConfirmButton.setTitle(String(localized: "Block “\(word)”"), for: .normal)
        }

        blockedStatusLabel.textColor = theme.label

        blockUndoButton.setTitle(String(localized: "Undo"), for: .normal)
        blockUndoButton.setTitleColor(theme.accent, for: .normal)
        blockUndoButton.tintColor = theme.accent
    }

    private func ensureBlockBanner() {
        guard !blockBannerLoaded else { return }
        blockBannerLoaded = true
        setUpBlockBanner()
        applyBlockBannerTheme()
    }

    private func layoutBlockBanner() {
        guard blockBannerLoaded else { return }
        blockBannerView.frame = bounds
        let bw = bounds.width, bh = bounds.height
        guard bw > 0, bh > 0 else { return }
        let divH = min(22, bh - 12)
        let divY = (bh - divH) / 2
        switch blockBanner {
        case .confirm:
            let splitX = round(bw * 0.34)
            blockCancelButton.frame = CGRect(x: 4, y: 0, width: max(0, splitX - 8), height: bh)
            blockDivider.frame = CGRect(x: splitX - 0.5, y: divY, width: 1, height: divH)
            blockConfirmButton.frame = CGRect(x: splitX + 8, y: 0, width: max(0, bw - splitX - 16), height: bh)
            blockProgressBar.isHidden = true
        case .blocked:
            let splitX = round(bw * 0.67)
            blockDivider.frame = CGRect(x: splitX - 0.5, y: divY, width: 1, height: divH)
            blockUndoButton.frame = CGRect(x: splitX, y: 0, width: bw - splitX, height: bh)
            let iconW: CGFloat = 15, gap: CGFloat = 6, sidePad: CGFloat = 12
            let maxLabelW = max(0, splitX - sidePad * 2 - iconW - gap)
            let measured = min(maxLabelW, ceil(blockedStatusLabel.sizeThatFits(CGSize(width: maxLabelW, height: bh)).width))
            let groupW = iconW + gap + measured
            let startX = max(sidePad, (splitX - groupW) / 2)
            blockedStatusIcon.frame = CGRect(x: startX, y: (bh - iconW) / 2, width: iconW, height: iconW)
            blockedStatusLabel.frame = CGRect(x: startX + iconW + gap, y: 0, width: measured, height: bh)
        case .none:
            break
        }
    }

    private func setBlockBanner(_ state: BlockBanner, animated: Bool) {
        blockTimeout?.invalidate()
        blockTimeout = nil
        let previous = blockBanner
        blockBanner = state
        let active = state != .none
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        if active {
            ensureBlockBanner()
            bringSubviewToFront(blockBannerView)
            labels.indices.forEach { finishMorph(slot: $0) }
            labels.forEach { $0.isHidden = true }
            separators.forEach { $0.isHidden = true }
            pasteControl?.isHidden = true
            autoFillButton.isHidden = true
            blockBannerView.layer.removeAllAnimations()
            blockBannerView.isHidden = false
            blockDivider.isHidden = false
            switch state {
            case .confirm(let word):
                blockConfirmButton.setTitle(String(localized: "Block “\(word)”"), for: .normal)
                blockCancelButton.isHidden = false
                blockConfirmButton.isHidden = false
                blockedStatusIcon.isHidden = true
                blockedStatusLabel.isHidden = true
                blockUndoButton.isHidden = true
                blockProgressBar.isHidden = true
                blockProgressBar.layer.removeAllAnimations()
                blockTimeout = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
                    guard let self, self.blockBanner == state else { return }
                    self.dismissBlockBanner(animated: true)
                }
            case .blocked(let word):
                blockedStatusLabel.text = String(localized: "“\(word)” blocked")
                blockCancelButton.isHidden = true
                blockConfirmButton.isHidden = true
                blockedStatusIcon.isHidden = false
                blockedStatusLabel.isHidden = false
                blockUndoButton.isHidden = false
                blockTimeout = Timer.scheduledTimer(withTimeInterval: 2.6, repeats: false) { [weak self] _ in
                    guard let self, self.blockBanner == state else { return }
                    self.dismissBlockBanner(animated: true)
                }
            case .none:
                break
            }
            setNeedsLayout()
            layoutIfNeeded()
            if animated && !reduceMotion {
                blockBannerView.alpha = 0
                blockBannerView.transform = CGAffineTransform(translationX: 0, y: previous == .none ? 5 : 3)
                UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.88, initialSpringVelocity: 0.3,
                               options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.blockBannerView.alpha = 1
                    self.blockBannerView.transform = .identity
                }
                if case .blocked = state {
                    blockedStatusIcon.transform = CGAffineTransform(scaleX: 0.35, y: 0.35)
                    UIView.animate(withDuration: 0.32, delay: 0.04, usingSpringWithDamping: 0.58, initialSpringVelocity: 0.5,
                                   options: [.beginFromCurrentState, .allowUserInteraction]) {
                        self.blockedStatusIcon.transform = .identity
                    }
                    startBlockProgressAnimation(duration: 2.6)
                }
            } else {
                blockBannerView.alpha = 1
                blockBannerView.transform = .identity
                blockedStatusIcon.transform = .identity
                blockProgressBar.isHidden = true
            }
        } else {
            blockProgressBar.layer.removeAllAnimations()
            let finishHide = {
                guard !self.isShowingBlockBanner else { return }
                self.blockBannerView.isHidden = true
                self.blockBannerView.alpha = 1
                self.blockBannerView.transform = .identity
                self.blockProgressBar.isHidden = true
                let showingChip = self.isShowingPaste || self.isShowingAutoFill
                self.labels.forEach { $0.isHidden = self.isShowingActions || showingChip }
                self.pasteControl?.isHidden = self.isShowingActions || !self.isShowingPaste
                self.autoFillButton.isHidden = self.isShowingActions || !self.isShowingAutoFill
                self.update(self.lastSuggestions, force: true)
                self.setNeedsLayout()
                if animated && !reduceMotion && !self.isShowingActions && !showingChip {
                    self.labels.forEach { $0.alpha = 0 }
                    UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                        self.labels.forEach { $0.alpha = 1 }
                    }
                }
            }
            if animated && !reduceMotion {
                UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: {
                    self.blockBannerView.alpha = 0
                    self.blockBannerView.transform = CGAffineTransform(translationX: 0, y: -3)
                }, completion: { _ in finishHide() })
            } else {
                finishHide()
            }
        }
    }

    private func startBlockProgressAnimation(duration: TimeInterval) {
        blockProgressBar.layer.removeAllAnimations()
        let pad: CGFloat = 14
        let fullW = max(0, bounds.width - 2 * pad)
        guard fullW > 0 else { blockProgressBar.isHidden = true; return }
        blockProgressBar.isHidden = false
        blockProgressBar.frame = CGRect(x: pad, y: bounds.height - 2, width: fullW, height: 1.5)
        UIView.animate(withDuration: duration, delay: 0, options: [.curveLinear, .allowUserInteraction]) {
            self.blockProgressBar.frame = CGRect(x: pad, y: self.bounds.height - 2, width: 0, height: 1.5)
        }
    }

    /// Dismisses any visible block confirmation or "word blocked" undo banner (e.g. when the user
    /// resumes typing/swiping or leaves the keyboard).
    func dismissBlockBanner(animated: Bool = false) {
        guard isShowingBlockBanner else { return }
        setBlockBanner(.none, animated: animated)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let start = swipeStart, touches.contains(start.touch) else { return }
        let p = start.touch.location(in: self)
        let dx = p.x - start.point.x, dy = p.y - start.point.y
        if dy > 30, dy > abs(dx) * 1.5 {
            swipeStart = nil
            endTouch()
            onSwipeDown?()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let start = swipeStart, touches.contains(start.touch) { swipeStart = nil }
        guard let active = activeTouch, touches.contains(active.touch) else { return }
        endTouch()
        // Generous: anywhere in (or just below) the strip still counts as the slot touched down on.
        let p = active.touch.location(in: self)
        if p.y < bounds.height + 30 {
            Feedback.click()
            if active.restores { onRestore?() } else { onPick?(active.word) }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let start = swipeStart, touches.contains(start.touch) { swipeStart = nil }
        guard let active = activeTouch, touches.contains(active.touch) else { return }
        endTouch()
    }

    private func endTouch() {
        holdTimer?.invalidate()
        activeTouch = nil
        highlight.isHidden = true
    }

    // MARK: - Accessibility

    /// The strip tracks touches itself, so VoiceOver gets the visible parts explicitly: the
    /// toggle, then the action buttons, the paste control or one element per suggestion.
    override var accessibilityElements: [Any]? {
        get {
            switch blockBanner {
            case .confirm: return [blockCancelButton, blockConfirmButton]
            case .blocked: return [blockedStatusLabel, blockUndoButton]
            case .none: break
            }
            var out: [Any] = []
            if isShowingCursorBar { return cursorBarButtons }
            if showsToggle { out.append(toggleButton) }
            if isShowingActions { return out + actionButtons }
            if isShowingPaste || isShowingAutoFill {
                if isShowingAutoFill { out.append(autoFillButton) }
                if isShowingPaste, let pasteControl { out.append(pasteControl) }
                return out
            }
            for i in 0..<3 {
                guard let word = words[i], let text = labels[i].text, !text.isEmpty else { continue }
                let e = slotElements[i]
                e.accessibilityCustomActions = nil
                e.accessibilityFrameInContainerSpace = clips[i].frame
                e.accessibilityTraits = .button
                let restores = i == 0 && leftSlotRestores
                e.accessibilityLabel = restores ? String(localized: "Restore “\(word)”") : word
                if !restores, word != lastSuggestions.emoji {
                    e.accessibilityCustomActions = [UIAccessibilityCustomAction(name: String(localized: "Block “\(word)”")) { [weak self] _ in
                        guard let self else { return false }
                        Feedback.success()
                        self.setBlockBanner(.blocked(word), animated: true)
                        self.onBlock?(word)
                        return true
                    }]
                }
                out.append(e)
            }
            return out
        }
        set {}
    }

    /// Kept, not rebuilt per query: VoiceOver holds on to the elements it was given.
    private lazy var slotElements: [SuggestionElement] = (0..<3).map { i in
        let e = SuggestionElement(accessibilityContainer: self)
        e.activate = { [weak self] in self?.accessibilityPick(slot: i) ?? false }
        return e
    }

    private func accessibilityPick(slot: Int) -> Bool {
        guard !isShowingBlockBanner, let word = words[slot] else { return false }
        Feedback.click()
        if slot == 0 && leftSlotRestores { onRestore?() } else { onPick?(word) }
        return true
    }
}

/// A suggestion for VoiceOver: activating it picks it like a tap.
private final class SuggestionElement: UIAccessibilityElement {
    var activate: (() -> Bool)?
    override func accessibilityActivate() -> Bool { activate?() ?? false }
}

/// Capsule chip in the strip (AutoFill keyboard switch), styled like the system paste control.
private final class StripChipButton: UIButton {
    private var normalBackground: UIColor = .clear
    private var pressedBackground: UIColor = .clear
    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { updateBackground() } } }
    func apply(theme: Theme) {
        normalBackground = theme.key
        pressedBackground = theme.keyPressed
        tintColor = theme.label
        updateBackground()
    }
    private func updateBackground() {
        backgroundColor = isHighlighted ? pressedBackground : normalBackground
    }
}

/// An action bar icon: a rounded backdrop while pressed (touch feedback) and while its panel is open.
final class ActionBarButton: UIButton {
    private let backdrop = UIView()
    private var theme: Theme?
    var isActive = false { didSet { if isActive != oldValue { refresh(animated: true) } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backdrop.isUserInteractionEnabled = false
        backdrop.layer.cornerRadius = 8
        backdrop.layer.cornerCurve = .continuous
        insertSubview(backdrop, at: 0)
        refresh(animated: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func apply(theme: Theme) { self.theme = theme; refresh(animated: false) }

    /// VoiceOver: the action whose panel is open reads as selected.
    override var accessibilityTraits: UIAccessibilityTraits {
        get { isActive ? super.accessibilityTraits.union(.selected) : super.accessibilityTraits }
        set { super.accessibilityTraits = newValue }
    }

    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { refresh(animated: !isHighlighted) } } }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = min(bounds.width - 6, 44), h = min(bounds.height - 8, 34)
        backdrop.frame = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
        sendSubviewToBack(backdrop)
    }

    private func refresh(animated: Bool) {
        guard let theme else { return }
        let bg: UIColor = isHighlighted ? theme.keyPressed : isActive ? theme.key : .clear
        let tint: UIColor = isActive ? theme.accent : theme.label
        let change = { self.backdrop.backgroundColor = bg; self.tintColor = tint }
        if animated { UIView.animate(withDuration: 0.15, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState], animations: change) } else { change() }
    }
}
