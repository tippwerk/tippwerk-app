import UIKit
import UniformTypeIdentifiers
import KeyboardEngine

/// Panels have no title bar (the action bar above shows which one is open, ✕ closes it); content
/// starts this far from the top.
private let panelTop: CGFloat = 8

/// Scroll view whose drags win over the buttons inside: by default a scroll view never cancels a
/// touch on a UIControl, so a swipe starting on a button didn't scroll (most of the panel is buttons).
final class PanelScrollView: UIScrollView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        disableSystemEdgeEffects()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}

extension UIScrollView {
    /// iOS 26+ darkens and blurs the edges of a scrolled scroll view ("scroll edge effect"); in
    /// the keyboard that showed up as a dark band under the action bar. Also no automatic insets.
    func disableSystemEdgeEffects() {
        contentInsetAdjustmentBehavior = .never
        if #available(iOS 26.0, *) {
            topEdgeEffect.isHidden = true
            bottomEdgeEffect.isHidden = true
            leftEdgeEffect.isHidden = true
            rightEdgeEffect.isHidden = true
        }
    }

    /// Panels open at the top, not where they were last scrolled to.
    func scrollToTop() {
        setContentOffset(CGPoint(x: 0, y: -adjustedContentInset.top), animated: false)
    }
}

/// Former title bar; kept hidden so panels can still close via `back` programmatically.
private final class PanelHeader: UIView {
    let title = UILabel()
    let back = UIButton(type: .custom)
    let extra = UIButton(type: .custom)

    init(title text: String, theme: Theme) {
        super.init(frame: .zero)
        title.text = text
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = theme.secondaryLabel
        addSubview(title)
        back.setTitle("ABC", for: .normal)
        back.titleLabel?.font = .systemFont(ofSize: 16, weight: .medium)
        back.setTitleColor(theme.label, for: .normal)
        back.backgroundColor = theme.specialKey
        back.layer.cornerRadius = 6
        addSubview(back)
        extra.tintColor = theme.secondaryLabel
        addSubview(extra)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        title.frame = CGRect(x: 12, y: 0, width: bounds.width - 160, height: bounds.height)
        back.frame = CGRect(x: bounds.width - 66, y: (bounds.height - 32) / 2, width: 60, height: 32)
        extra.frame = CGRect(x: bounds.width - 66 - 44, y: 0, width: 40, height: bounds.height)
    }
}

/// A rounded key-like button with an SF Symbol and/or a label; optional auto-repeat while held.
final class PanelButton: UIControl {
    private let icon = UIImageView()
    private let label = UILabel()
    private var repeatTimer: Timer?
    var repeats = false
    var action: (() -> Void)?
    private let theme: Theme
    private lazy var lock: UIImageView = {
        let v = UIImageView(image: UIImage(systemName: "lock.fill",
                                           withConfiguration: UIImage.SymbolConfiguration(pointSize: 9, weight: .semibold)))
        v.tintColor = theme.secondaryLabel
        addSubview(v)
        return v
    }()
    /// Greyed out with a small lock: the button needs "Allow Full Access", which is off.
    var lacksFullAccess = false {
        didSet {
            isEnabled = !lacksFullAccess
            icon.alpha = lacksFullAccess ? 0.35 : 1
            label.alpha = lacksFullAccess ? 0.35 : 1
            lock.isHidden = !lacksFullAccess
            accessibilityValue = lacksFullAccess ? String(localized: "Requires Full Access") : nil
            setNeedsLayout()
        }
    }

    init(symbol: String?, title: String?, theme: Theme) {
        self.theme = theme
        super.init(frame: .zero)
        backgroundColor = theme.key
        layer.cornerRadius = 8
        if let symbol {
            icon.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular))
        }
        icon.tintColor = theme.label
        icon.contentMode = .center
        addSubview(icon)
        label.text = title
        label.font = .systemFont(ofSize: 12)
        label.textColor = theme.secondaryLabel
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        addSubview(label)
        isAccessibilityElement = true
        accessibilityLabel = title
        addTarget(self, action: #selector(down), for: .touchDown)
        addTarget(self, action: #selector(tapped), for: .touchUpInside)
        addTarget(self, action: #selector(up), for: [.touchUpInside, .touchUpOutside, .touchCancel])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let hasTitle = label.text != nil
        icon.frame = CGRect(x: 0, y: hasTitle ? 4 : 0, width: bounds.width, height: bounds.height - (hasTitle ? 20 : 0))
        label.frame = CGRect(x: 2, y: bounds.height - 20, width: bounds.width - 4, height: 16)
        label.isHidden = !hasTitle
        if lacksFullAccess { lock.frame = CGRect(x: bounds.width - 16, y: 5, width: 11, height: 11) }
    }

    override var isHighlighted: Bool { didSet { backgroundColor = isHighlighted ? theme.keyPressed : theme.key } }

    override var accessibilityTraits: UIAccessibilityTraits {
        get {
            var t: UIAccessibilityTraits = .button
            if !isEnabled { t.insert(.notEnabled) }
            if isSelected { t.insert(.selected) }
            return t
        }
        set {}
    }

    /// VoiceOver: one step, also for repeating buttons (no touch to end the repeat).
    override func accessibilityActivate() -> Bool {
        guard isEnabled else { return false }
        Feedback.click()
        action?()
        return true
    }

    /// Repeating buttons (cursor, delete) act at once; others on lift, so a scroll in
    /// "All actions" that starts on a button (and cancels the touch) doesn't trigger it.
    @objc private func down() {
        guard repeats else { Feedback.prepare(); return }
        Feedback.click()
        action?()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { _ in self?.action?() }
        }
    }

    @objc private func tapped() {
        guard !repeats else { return }
        Feedback.click()
        action?()
    }

    @objc private func up() { repeatTimer?.invalidate(); repeatTimer = nil }
}

/// Text-editing panel: cursor by character / word / line, copy, cut, paste, delete.
/// (iOS gives keyboards no way to select text, so there is no selection mode.)
final class TextEditPanel: UIView {
    enum Command { case left, right, up, down, wordLeft, wordRight, lineStart, lineEnd, textStart, textEnd, copy, cut, delete }
    var onCommand: ((Command) -> Void)?
    var onPaste: ((String) -> Void)?
    var onClose: (() -> Void)?
    private let header: PanelHeader
    private var buttons: [PanelButton] = []
    private let paste: UIPasteControl
    /// Copy and cut write the pasteboard, which keyboards may only use with Full Access.
    var hasFullAccess = true {
        didSet { for (b, cmd) in zip(buttons, commands) where cmd == .copy || cmd == .cut { b.lacksFullAccess = !hasFullAccess } }
    }
    private var commands: [Command] = []

    init(theme: Theme) {
        header = PanelHeader(title: String(localized: "Text editing"), theme: theme)
        let c = UIPasteControl.Configuration()
        c.displayMode = .iconAndLabel
        c.cornerStyle = .medium
        c.baseBackgroundColor = theme.key
        c.baseForegroundColor = theme.label
        paste = UIPasteControl(configuration: c)
        super.init(frame: .zero)
        backgroundColor = Theme.touchableClear
        addSubview(header)
        header.back.addAction(UIAction { [weak self] _ in Feedback.click(); self?.onClose?() }, for: .touchUpInside)
        // VoiceOver: the direction, which the arrow shows but the title doesn't.
        let spoken: [Command: String] = [
            .wordLeft: String(localized: "Previous word"), .wordRight: String(localized: "Next word"),
            .left: String(localized: "Previous character"), .right: String(localized: "Next character"),
            .up: String(localized: "Previous line"), .down: String(localized: "Next line"),
        ]
        let spec: [(String, String, Command, Bool)] = [
            ("arrow.left.to.line", String(localized: "Word"), .wordLeft, true), ("arrow.left", String(localized: "Characters"), .left, true),
            ("arrow.right", String(localized: "Characters"), .right, true), ("arrow.right.to.line", String(localized: "Word"), .wordRight, true),
            ("increase.indent", String(localized: "Start of line"), .lineStart, false), ("arrow.up", String(localized: "Line"), .up, true),
            ("arrow.down", String(localized: "Line"), .down, true), ("decrease.indent", String(localized: "End of line"), .lineEnd, false),
            ("arrow.up.to.line", String(localized: "Start of text"), .textStart, false), ("arrow.down.to.line", String(localized: "End of text"), .textEnd, false),
            ("doc.on.doc", String(localized: "Copy"), .copy, false), ("scissors", String(localized: "Cut"), .cut, false),
            ("delete.left", String(localized: "Delete"), .delete, true),
        ]
        for (sym, title, cmd, rep) in spec {
            let b = PanelButton(symbol: sym, title: title, theme: theme)
            b.repeats = rep
            if let label = spoken[cmd] { b.accessibilityLabel = label }
            b.action = { [weak self] in self?.onCommand?(cmd) }
            buttons.append(b)
            commands.append(cmd)
            addSubview(b)
        }
        paste.target = self
        addSubview(paste)
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.plainText.identifier, UTType.url.identifier])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func paste(itemProviders: [NSItemProvider]) {
        loadText(itemProviders) { [weak self] in self?.onPaste?($0) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0)
        let cols = 4, gap: CGFloat = 6, side: CGFloat = 6
        let rows = 4
        let w = (bounds.width - 2 * side - CGFloat(cols - 1) * gap) / CGFloat(cols)
        let h = (bounds.height - panelTop - 8 - CGFloat(rows - 1) * gap) / CGFloat(rows)
        var frames: [CGRect] = []
        for r in 0..<rows { for c in 0..<cols {
            frames.append(CGRect(x: side + CGFloat(c) * (w + gap), y: panelTop + CGFloat(r) * (h + gap), width: w, height: h))
        } }
        // Rows: words/characters, lines, text start/end + copy/cut, then paste and delete (2 wide each).
        for (i, b) in buttons.enumerated() where i < 12 { b.frame = frames[i] }
        paste.frame = frames[12].union(frames[13])
        buttons.last?.frame = frames[14].union(frames[15])
    }
}

/// Text from the system paste control's item providers, delivered on the main queue.
func loadText(_ providers: [NSItemProvider], _ deliver: @escaping (String) -> Void) {
    guard let p = providers.first else { return }
    let main: (String) -> Void = { t in DispatchQueue.main.async { deliver(t) } }
    if p.canLoadObject(ofClass: String.self) {
        _ = p.loadObject(ofClass: String.self) { s, _ in if let s { main(s) } }
    } else if p.canLoadObject(ofClass: URL.self) {
        _ = p.loadObject(ofClass: URL.self) { u, _ in if let u { main(u.absoluteString) } }
    }
}

/// "All Actions" grid: every action with its name; tap runs it.
final class AllActionsPanel: UIView {
    var onAction: ((SuggestionStripView.Action) -> Void)?
    var onClose: (() -> Void)?
    private let header: PanelHeader
    private let scroll = PanelScrollView()
    private var buttons: [PanelButton] = []

    init(theme: Theme) {
        header = PanelHeader(title: String(localized: "All Actions"), theme: theme)
        self.theme = theme
        super.init(frame: .zero)
        backgroundColor = Theme.touchableClear
        addSubview(header)
        header.back.addAction(UIAction { [weak self] _ in Feedback.click(); self?.onClose?() }, for: .touchUpInside)
        scroll.delaysContentTouches = false
        addSubview(scroll)
    }

    private let theme: Theme
    private var shown: [SuggestionStripView.Action] = []

    /// Shows the actions that aren't already in the action bar above.
    func show(excluding bar: [SuggestionStripView.Action]) {
        scroll.scrollToTop()
        let list = SuggestionStripView.Action.allCases.filter { $0 != .allActions && !bar.contains($0) }
        guard list != shown else { return }
        shown = list
        buttons.forEach { $0.removeFromSuperview() }
        buttons = list.map { a in
            let b = PanelButton(symbol: a.symbol, title: a.title, theme: theme)
            b.repeats = a.repeats
            b.action = { [weak self] in self?.onAction?(a) }
            scroll.addSubview(b)
            return b
        }
        setNeedsLayout()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0)
        scroll.frame = CGRect(x: 0, y: panelTop, width: bounds.width, height: bounds.height - panelTop)
        let cols = 4, gap: CGFloat = 6, side: CGFloat = 6
        let w = (bounds.width - 2 * side - CGFloat(cols - 1) * gap) / CGFloat(cols)
        let h: CGFloat = 54
        for (i, b) in buttons.enumerated() {
            b.frame = CGRect(x: side + CGFloat(i % cols) * (w + gap), y: CGFloat(i / cols) * (h + gap), width: w, height: h)
        }
        let rows = (buttons.count + cols - 1) / cols
        scroll.contentSize = CGSize(width: bounds.width, height: CGFloat(rows) * (h + gap) + 6)
    }
}

/// Word styles: pick a decorative Unicode style; typing uses it until "Normal" is picked.
final class WordStylePanel: UIView {
    var onPick: ((WordStyle?) -> Void)?
    var onClose: (() -> Void)?
    private let header: PanelHeader
    private let scroll = PanelScrollView()
    private var buttons: [(style: WordStyle?, view: UIButton)] = []
    private let theme: Theme

    init(theme: Theme) {
        self.theme = theme
        header = PanelHeader(title: String(localized: "Word styles"), theme: theme)
        super.init(frame: .zero)
        backgroundColor = Theme.touchableClear
        addSubview(header)
        header.back.addAction(UIAction { [weak self] _ in Feedback.click(); self?.onClose?() }, for: .touchUpInside)
        scroll.delaysContentTouches = false
        addSubview(scroll)
        for style in [nil] + WordStyle.allCases.map(Optional.some) {
            let b = UIButton(type: .custom)
            b.setTitle(style.map { $0.apply($0.localizedTitle) } ?? String(localized: "Normal"), for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 17)
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            b.titleLabel?.minimumScaleFactor = 0.6
            b.setTitleColor(theme.label, for: .normal)
            b.layer.cornerRadius = 8
            b.accessibilityLabel = style?.localizedTitle ?? String(localized: "Normal")
            b.addAction(UIAction { [weak self] _ in Feedback.click(); self?.onPick?(style) }, for: .touchUpInside)
            buttons.append((style, b))
            scroll.addSubview(b)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Highlights the active style.
    func show(active: WordStyle?) {
        scroll.scrollToTop()
        for (style, b) in buttons {
            b.isSelected = style == active
            b.backgroundColor = style == active ? theme.keyPressed : theme.key
            b.layer.borderWidth = style == active ? 1.5 : 0
            b.layer.borderColor = theme.label.withAlphaComponent(0.6).cgColor
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0)
        scroll.frame = CGRect(x: 0, y: panelTop, width: bounds.width, height: bounds.height - panelTop)
        let cols = 3, gap: CGFloat = 6, side: CGFloat = 6, h: CGFloat = 44
        let w = (bounds.width - 2 * side - CGFloat(cols - 1) * gap) / CGFloat(cols)
        for (i, item) in buttons.enumerated() {
            item.view.frame = CGRect(x: side + CGFloat(i % cols) * (w + gap), y: CGFloat(i / cols) * (h + gap), width: w, height: h)
        }
        let rows = (buttons.count + cols - 1) / cols
        scroll.contentSize = CGSize(width: bounds.width, height: CGFloat(rows) * (h + gap) + 6)
    }
}

extension WordStyle {
    /// The engine's (German) title as the catalog key, looked up in the keyboard's strings.
    var localizedTitle: String { String(localized: String.LocalizationValue(title)) }
}

/// Theme picker (the theme action): every preset and custom theme with its name and a small colour preview
/// (dark variant, like the app); tap applies and saves it.
final class ThemePanel: UIView {
    var onPick: ((String) -> Void)?
    var onClose: (() -> Void)?
    private let header: PanelHeader
    private let scroll = PanelScrollView()
    private var buttons: [(id: String, view: UIButton)] = []
    private let theme: Theme

    init(theme: Theme) {
        self.theme = theme
        header = PanelHeader(title: String(localized: "Theme"), theme: theme)
        super.init(frame: .zero)
        backgroundColor = Theme.touchableClear
        addSubview(header)
        header.back.addAction(UIAction { [weak self] _ in Feedback.click(); self?.onClose?() }, for: .touchUpInside)
        scroll.delaysContentTouches = false
        addSubview(scroll)
        for t in ThemeInfo.available {
            let b = UIButton(type: .custom)
            b.layer.cornerRadius = 8
            b.accessibilityLabel = t.title
            b.addAction(UIAction { [weak self] _ in Feedback.click(); self?.onPick?(t.id) }, for: .touchUpInside)
            let swatch = UIStackView(arrangedSubviews: t.preview.map { hex in
                let v = UIView()
                v.backgroundColor = UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                                            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
                v.layer.cornerRadius = 3
                v.widthAnchor.constraint(equalToConstant: 9).isActive = true
                return v
            })
            swatch.spacing = 2
            swatch.isLayoutMarginsRelativeArrangement = true
            swatch.directionalLayoutMargins = .init(top: 3, leading: 3, bottom: 3, trailing: 3)
            swatch.backgroundColor = .black
            swatch.layer.cornerRadius = 5
            swatch.isUserInteractionEnabled = false
            swatch.tag = 1
            let label = UILabel()
            label.text = t.title
            label.font = .systemFont(ofSize: 14)
            label.textColor = theme.label
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.7
            label.tag = 2
            b.addSubview(swatch)
            b.addSubview(label)
            buttons.append((t.id, b))
            scroll.addSubview(b)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Highlights the active theme.
    func show(active: String) {
        scroll.scrollToTop()
        for (id, b) in buttons {
            b.isSelected = id == active
            b.backgroundColor = id == active ? theme.keyPressed : theme.key
            b.layer.borderWidth = id == active ? 1.5 : 0
            b.layer.borderColor = theme.label.withAlphaComponent(0.6).cgColor
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 0)
        scroll.frame = CGRect(x: 0, y: panelTop, width: bounds.width, height: bounds.height - panelTop)
        let cols = 2, gap: CGFloat = 6, side: CGFloat = 6, h: CGFloat = 44
        let w = (bounds.width - 2 * side - CGFloat(cols - 1) * gap) / CGFloat(cols)
        for (i, item) in buttons.enumerated() {
            let b = item.view
            b.frame = CGRect(x: side + CGFloat(i % cols) * (w + gap), y: CGFloat(i / cols) * (h + gap), width: w, height: h)
            let swatch = b.viewWithTag(1)!, label = b.viewWithTag(2)!
            swatch.frame = CGRect(x: 8, y: (h - 26) / 2, width: 3 * 9 + 2 * 2 + 6, height: 26)
            label.frame = CGRect(x: swatch.frame.maxX + 8, y: 0, width: w - swatch.frame.maxX - 16, height: h)
        }
        let rows = (buttons.count + cols - 1) / cols
        scroll.contentSize = CGSize(width: bounds.width, height: CGFloat(rows) * (h + gap) + 6)
    }
}

/// "Keyboard Modes" action: standard, one-handed or split (split per orientation), and
/// the resize mode.
final class KeyboardModePanel: UIView {
    var onPick: ((KeyboardViewController.KeyboardMode) -> Void)?
    var onResize: (() -> Void)?
    private var buttons: [(mode: KeyboardViewController.KeyboardMode, view: PanelButton)] = []
    private let resize: PanelButton
    private let theme: Theme

    init(theme: Theme) {
        self.theme = theme
        resize = PanelButton(symbol: KeyboardActionInfo.symbol("resize"), title: KeyboardActionInfo.title("resize"), theme: theme)
        super.init(frame: .zero)
        backgroundColor = Theme.touchableClear
        resize.action = { [weak self] in self?.onResize?() }
        addSubview(resize)
        let spec: [(KeyboardViewController.KeyboardMode, String, String)] = [
            (.normal, "keyboard", String(localized: "Normal")),
            (.oneHanded, "hand.raised", String(localized: "One Hand")),
            (.split, "rectangle.split.2x1", String(localized: "Split")),
        ]
        for (mode, symbol, title) in spec {
            let b = PanelButton(symbol: symbol, title: title, theme: theme)
            b.action = { [weak self] in self?.onPick?(mode) }
            buttons.append((mode, b))
            addSubview(b)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Outlines the active mode.
    func show(active: KeyboardViewController.KeyboardMode) {
        for (mode, b) in buttons {
            b.isSelected = mode == active
            b.layer.borderWidth = mode == active ? 1.5 : 0
            b.layer.borderColor = theme.label.withAlphaComponent(0.6).cgColor
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let gap: CGFloat = 6, side: CGFloat = 6
        let views = buttons.map(\.view) + [resize]
        let cols = CGFloat(views.count)
        let w = (bounds.width - 2 * side - (cols - 1) * gap) / cols
        let h = min(72, bounds.height - panelTop - 8)
        for (i, v) in views.enumerated() {
            v.frame = CGRect(x: side + CGFloat(i) * (w + gap), y: panelTop, width: w, height: h)
        }
    }
}
