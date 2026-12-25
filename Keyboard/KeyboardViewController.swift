import UIKit
import KeyboardEngine
import os

let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "app.tippwerk", category: "kb")

/// UITextDocumentProxy as the engine's TextDocument.
final class ProxyDocument: TextDocument {
    weak var controller: UIInputViewController?
    init(_ c: UIInputViewController) { controller = c }
    private var proxy: UITextDocumentProxy? { controller?.textDocumentProxy }
    var contextBefore: String? { proxy?.documentContextBeforeInput }
    var contextAfter: String? { proxy?.documentContextAfterInput }
    var selectedText: String? { proxy?.selectedText }
    func insertText(_ text: String) { proxy?.insertText(text) }
    func deleteBackward() { proxy?.deleteBackward() }
}

final class KeyboardViewController: UIInputViewController, KeyboardViewDelegate {
    /// Languages with a bundled AOSP LatinIME dictionary (`main_*.dict`).
    enum Language: String, CaseIterable {
        case de, en, es, fr, it, pt_br, ru
        var displayName: String {
            switch self {
            case .de: "Deutsch"
            case .en: "English"
            case .es: "Español"
            case .fr: "Français"
            case .it: "Italiano"
            case .pt_br: "Português"
            case .ru: "Русский"
            }
        }
        var locale: String { self == .pt_br ? "pt_BR" : rawValue }
        /// Locale code for iOS `UITextChecker` (OS system dictionary fallback).
        var checkerLocale: String {
            switch self {
            case .de: "de_DE"
            case .en: "en_US"
            case .es: "es_ES"
            case .fr: "fr_FR"
            case .it: "it_IT"
            case .pt_br: "pt_BR"
            case .ru: "ru_RU"
            }
        }
        /// Optional bundled extended dictionary (mmapped alongside `main_<lang>.dict`).
        var extendedDictFile: String? { self == .de ? "de_extended" : nil }
        /// Bundled open-license transformer LM (GGUF), if there is one for this language. German:
        /// Tippwerk's own model (scripts/train_tippwerk_lm.py).
        var modelFile: String? {
            switch self {
            case .de: "de_tippwerk_q4_0_emb8"
            case .en: "en_distilgpt2_q4_0"
            default: nil
            }
        }
    }

    /// Languages switched between (space long-press, action bar); set in the app.
    private var enabledLanguages: [Language] {
        let ids = KeyboardSettings.defaults.stringArray(forKey: KeyboardSettings.Key.enabledLanguages.rawValue) ?? ["en"]
        let list = Language.allCases.filter { ids.contains($0.rawValue) }
        return list.isEmpty ? [.de, .en] : list
    }

    private let strip = SuggestionStripView()
    private let keyboardView = KeyboardView()
    /// Created when the emoji panel opens and dropped when it closes: scrolling through all
    /// emoji fills ~55 MB of glyph images, which the system frees with the view (limit ~176 MB).
    private var emojiView: EmojiView?
    private var emojiBarIfLoaded: EmojiSearchBar?
    private var emojiBar: EmojiSearchBar { loaded(\.emojiBarIfLoaded, makeEmojiBar) }

    /// keys: normal typing. emoji: emoji grid (strip replaced by the search bar).
    /// emojiSearch: letter keys type into the emoji search query instead of the document.
    private enum Panel { case keys, emoji, emojiSearch, textEdit, allActions, wordStyles, themes, keyboardModes, voice }
    // Panels are created on first use. Hiding and theme rebuilds only touch the `…IfLoaded` ones,
    // so panels never opened stay unbuilt (the voice panel would otherwise run its animation).
    private var textEditPanelIfLoaded: TextEditPanel?
    private var allActionsPanelIfLoaded: AllActionsPanel?
    private var wordStylePanelIfLoaded: WordStylePanel?
    private var themePanelIfLoaded: ThemePanel?
    private var voicePanelIfLoaded: VoicePanel?
    private var keyboardModePanelIfLoaded: KeyboardModePanel?
    private var textEditPanel: TextEditPanel { loaded(\.textEditPanelIfLoaded, makeTextEditPanel) }
    private var allActionsPanel: AllActionsPanel { loaded(\.allActionsPanelIfLoaded, makeAllActionsPanel) }
    private var wordStylePanel: WordStylePanel { loaded(\.wordStylePanelIfLoaded, makeWordStylePanel) }
    private var themePanel: ThemePanel { loaded(\.themePanelIfLoaded, makeThemePanel) }
    private var voicePanel: VoicePanel { loaded(\.voicePanelIfLoaded, makeVoicePanel) }
    private var keyboardModePanel: KeyboardModePanel { loaded(\.keyboardModePanelIfLoaded, makeKeyboardModePanel) }
    private func loaded<T>(_ slot: ReferenceWritableKeyPath<KeyboardViewController, T?>, _ make: () -> T) -> T {
        if let v = self[keyPath: slot] { return v }
        let v = make()
        self[keyPath: slot] = v
        return v
    }
    private var panel: Panel = .keys
    private var heightConstraint: NSLayoutConstraint?
    private var keysHeightConstraint: NSLayoutConstraint?
    private var stripHeightConstraint: NSLayoutConstraint?

    private var dictionaries: [Language: LatinDictionary] = [:]
    /// Bundled extended dictionaries (e.g. modern 1.34M-word German corpus alongside `main_de.dict`).
    private var supplementDictionaries: [Language: LatinDictionary] = [:]
    /// Additional dictionaries imported in the app, per language (mmapped like the main ones).
    private var extraDictionaries: [Language: [LatinDictionary]] = [:]
    /// Learned words + word sequences per language (App Group with Full Access, else the
    /// extension's own container; see `userHistoryBase`).
    private var userHistories: [Language: LatinDictionary] = [:]
    private var loadingUserHistories = Set<Language>()
    /// On-device adaptive per-key thumb offset calibration.
    private let touchCalibrator = TouchOffsetCalibrator()
    /// Engine-queue-only lazy OS spell checker (keeps ProofReader XPC completely off the main thread).
    private let engineSpellChecker = EngineSpellChecker()
    /// Only the current language's transformer LM is kept (~25 MB each).
    private var languageModel: (language: Language, model: TransformerLM)?
    private var loadingModelFor: Language?
    /// Shared layout-agnostic CoreML neural swipe encoder (~4 MB, works for every language/layout).
    private var neuralSwipeLoaded = false
    /// Languages whose dictionaries are currently being opened off the main thread.
    private var loadingDictionaries = Set<Language>()
    /// True once `viewDidAppear` has run (defer heavy LM/CoreML init until after the slide-in animation).
    private var hasAppeared = false
    /// Defers `UIPasteboard` XPC check until right after the first frame commits in `viewDidAppear`.
    private var deferPasteboardCheck = false
    /// While the LM loads (~100 ms), next-word predictions would first come from the dictionary and
    /// then jump to the LM's: hold them back until the model is ready, at most `lmWaitLimit`.
    private var lmWaitExpired = false
    private let lmWaitLimit: TimeInterval = 0.8
    private var transformerEnabled = true
    private lazy var suggester = Suggester()
    /// The one queue for the native dictionaries, the LM and the swipe decoder (none is thread safe):
    /// suggestions and swipes are computed there, off the main thread. The main thread changes
    /// the suggester and opens/closes dictionaries only inside `engine.sync` (see `withEngine`).
    private let engine = EngineQueue()
    private lazy var logic: InputLogic = {
        let l = InputLogic(suggester: suggester)
        l.engine = engine
        return l
    }()

    /// Changes the suggester (or drops dictionaries it uses) between two pieces of engine work.
    private func withEngine(_ body: () -> Void) { engine.sync(body) }
    /// Our edits go through the undo recorder (undo/redo actions).
    private lazy var document = UndoableDocument(ProxyDocument(self))
    private enum EditKind { case typing, deleting, other }
    private var lastEditKind = EditKind.other

    /// Consecutive letters (or deletes) form one undo step; everything else is its own step.
    private func beginEdit(_ kind: EditKind) {
        // In order with the input (which waits while a swipe is being decoded).
        logic.whenIdle { [weak self] in
            guard let self else { return }
            if kind != self.lastEditKind || kind == .other { self.document.checkpoint() }
            self.lastEditKind = kind
        }
    }

    private var page: LayoutPage = .letters
    /// Number/phone pad, shown instead of the letters in numeric fields (until ABC).
    private var numberPad: Layouts.NumberPad?
    /// Letter layouts, long-press sources and languages the current layout was built with.
    private var layoutSignature = ""
    private var importsVersion: Double?
    private var lastKeyboardType: UIKeyboardType?
    /// Opt-in on-device typing log (Settings → Typing data), nil while off.
    private var typingRecorder: TypingRecorder?
    /// Shared with the app's settings (App Group; needs Full Access), local copy as fallback.
    private var language: Language = Language(rawValue: KeyboardSettings.defaults.string(forKey: KeyboardSettings.Key.language.rawValue)
                                              ?? UserDefaults.standard.string(forKey: "language") ?? "") ?? .en {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: "language")
            typingRecorder?.language = language.rawValue
            KeyboardSettings.defaults.set(language.rawValue, forKey: KeyboardSettings.Key.language.rawValue)
        }
    }
    /// Context we expect after our own edits; anything else in textDidChange is external.
    private var expectedContextBefore: String?
    private var lastSelectedText: String?
    private var lastLayoutWidth: CGFloat = 0

    /// Like the system keyboard: 51 pt from the top edge to the first key row (47 + keysTopPadding 4),
    /// measured on iPhone 17 Pro / iOS 26.
    /// iOS 26 bug (also Gboard etc., see D-016): after switching to another keyboard and back,
    /// the host adds an empty 17 pt band above any custom keyboard; nothing in the extension
    /// (height changes, constraints) removes it.
    private var stripHeight: CGFloat { showsSuggestionRow ? 47 : 0 }
    /// Show the action/suggestions bar.
    private var showsSuggestionRow = true
    private var compactNumberRow = true
    private var quickPeriod = false
    /// Action on the key left of the space bar (configurable action key).
    private var actionKey = SuggestionStripView.Action.emoji
    /// Action when that key is held; default is voice input, nil ("actionBar") shows the action bar.
    private var actionKeyHold: SuggestionStripView.Action? = .voice
    /// "Keyboard height" setting scales the rows.
    private var heightScale: CGFloat = 1
    private var rowHeight: CGFloat { baseRowHeight * heightScale }
    /// Row height at height factor 1. Landscape rows are much lower (like Apple's ~40 pt), so the
    /// keyboard leaves room for the text on a ~400 pt high screen.
    private var baseRowHeight: CGFloat { isLandscape ? 40 : 54 }

    // MARK: One-handed mode

    private enum OneHanded: String { case off, left, right }
    private var oneHanded = OneHanded.off
    private var keysLeading: NSLayoutConstraint?
    private var keysTrailing: NSLayoutConstraint?
    private var oneHandedBarIfLoaded: UIStackView?
    private var oneHandedBarLeading: NSLayoutConstraint?
    private var oneHandedBarTrailing: NSLayoutConstraint?
    private var oneHandedBarWidth: NSLayoutConstraint?
    /// Free resizing (per orientation): side and bottom padding, one-handed width.
    private var size = KeyboardSettings.Size()
    private var keysBottom: NSLayoutConstraint?
    private var isLandscape: Bool { UIScreen.main.bounds.width > UIScreen.main.bounds.height }
    private var oneHandedInset: CGFloat {
        let width = view.bounds.width > 0 ? view.bounds.width : UIScreen.main.bounds.width
        return max(48, (width - 2 * CGFloat(size.side)) * (1 - CGFloat(size.oneHandedWidth)))
    }

    private func ensureOneHandedBar() -> UIStackView {
        if let bar = oneHandedBarIfLoaded { return bar }
        let bar = UIStackView()
        bar.axis = .vertical
        bar.distribution = .fillEqually
        bar.spacing = 8
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.isHidden = true
        let sideButton = UIButton(type: .system)
        sideButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            Feedback.click()
            self.setOneHanded(self.oneHanded == .left ? .right : .left)
        }, for: .touchUpInside)
        sideButton.tag = 1
        let expand = UIButton(type: .system)
        expand.setImage(UIImage(systemName: "arrow.up.left.and.arrow.down.right"), for: .normal)
        expand.addAction(UIAction { [weak self] _ in Feedback.click(); self?.setOneHanded(.off) }, for: .touchUpInside)
        [sideButton, expand].forEach(bar.addArrangedSubview)
        view.addSubview(bar)
        oneHandedBarLeading = bar.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        oneHandedBarTrailing = bar.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        oneHandedBarWidth = bar.widthAnchor.constraint(equalToConstant: oneHandedInset)
        oneHandedBarWidth?.isActive = true
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: keyboardView.topAnchor, constant: 40),
            bar.bottomAnchor.constraint(equalTo: keyboardView.bottomAnchor, constant: -40),
        ])
        oneHandedBarIfLoaded = bar
        return bar
    }

    /// The split keyboard (per orientation) takes precedence over the one-handed mode.
    private var activeOneHanded: OneHanded { size.split ? .off : oneHanded }

    private func setOneHanded(_ stored: OneHanded, save: Bool = true) {
        oneHanded = stored
        if save { KeyboardSettings.defaults.set(stored.rawValue, forKey: KeyboardSettings.Key.oneHanded.rawValue) }
        let mode = activeOneHanded
        let side = CGFloat(size.side), inset = oneHandedInset
        keysLeading?.constant = side + (mode == .right ? inset : 0)
        keysTrailing?.constant = -side - (mode == .left ? inset : 0)
        if mode == .off && oneHandedBarIfLoaded == nil {
            view.setNeedsLayout()
            return
        }
        let bar = ensureOneHandedBar()
        oneHandedBarWidth?.constant = inset
        bar.isHidden = mode == .off
        oneHandedBarLeading?.constant = side
        oneHandedBarTrailing?.constant = -side
        oneHandedBarLeading?.isActive = mode == .right
        oneHandedBarTrailing?.isActive = mode == .left
        if let sideBtn = bar.arrangedSubviews.first(where: { $0.tag == 1 }) as? UIButton {
            sideBtn.setImage(UIImage(systemName: mode == .left ? "chevron.right.2" : "chevron.left.2"), for: .normal)
        }
        bar.arrangedSubviews.forEach { $0.tintColor = keyboardView.theme.secondaryLabel }
        view.setNeedsLayout()
    }

    // MARK: Resize mode

    private var resizeOverlay: ResizeOverlay?
    /// Orientation the overlay edits; rotating ends the resize mode.
    private var resizeLandscape = false
    private var isDraggingSize = false
    /// Size and finger position when the current drag began.
    private var dragStart: (size: KeyboardSettings.Size, point: CGPoint, keysWidth: CGFloat)?

    private func startResize() {
        guard resizeOverlay == nil else { return }
        setPanel(.keys)
        let o = ResizeOverlay(theme: keyboardView.theme)
        o.frame = view.bounds
        o.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        o.alpha = 0
        view.addSubview(o)
        resizeOverlay = o
        resizeLandscape = isLandscape
        o.onDrag = { [weak self] handle, point, state in self?.resizeDrag(handle, point, state) }
        o.onReset = { [weak self] in self?.resetSize() }
        o.onDone = { [weak self] in self?.endResize() }
        updateResizeOverlay()
        UIView.animate(withDuration: 0.15) { o.alpha = 1 }
    }

    private func endResize() {
        guard let o = resizeOverlay else { return }
        resizeOverlay = nil
        if isDraggingSize { isDraggingSize = false; rebuildLayout() }
        dragStart = nil
        UIView.animate(withDuration: 0.15) { o.alpha = 0 } completion: { _ in o.removeFromSuperview() }
    }

    /// Handles and the value line follow the current size (called after every layout pass).
    private func updateResizeOverlay() {
        guard let o = resizeOverlay else { return }
        let keys = keyboardView.frame
        o.keysFrame = keys
        let mode = activeOneHanded
        o.oneHandedEdge = mode == .right ? keys.minX : mode == .left ? keys.maxX : nil
        if size.split, keys.width > 0 {
            let gap = keys.width * CGFloat(size.splitGap)
            o.splitEdges = (keys.midX - gap / 2, keys.midX + gap / 2)
        } else {
            o.splitEdges = nil
        }
        func percent(_ v: Double) -> String { "\(Int((v * 100).rounded())) %" }
        var parts = ["\(String(localized: "Height")) \(percent(size.height))"]
        if mode != .off { parts.append("\(String(localized: "One-handed width")) \(percent(size.oneHandedWidth))") }
        if size.split { parts.append("\(String(localized: "Gap in the middle")) \(percent(size.splitGap))") }
        o.valueText = parts.joined(separator: " · ")
    }

    /// `point`: x and distance from the keyboard's bottom edge (which stays put while it grows).
    private func resizeDrag(_ handle: ResizeOverlay.Handle, _ point: CGPoint, _ state: UIGestureRecognizer.State) {
        if state == .began || dragStart == nil {
            dragStart = (size, point, keyboardView.bounds.width)
            isDraggingSize = true
        }
        guard let start = dragStart else { return }
        typealias S = KeyboardSettings.Size
        func clamp(_ v: Double, _ r: ClosedRange<Double>) -> Double { min(max((v * 100).rounded() / 100, r.lowerBound), r.upperBound) }
        var s = start.size
        let dx = Double(point.x - start.point.x)
        switch handle {
        case .top:
            // The keys' height grows linearly with the height factor (see keysHeight).
            let perUnit = keysRowUnits * Double(baseRowHeight)
            s.height = clamp(start.size.height + Double(point.y - start.point.y) / perUnit, S.heightRange)
        case .oneHandedEdge:
            let available = Double(view.bounds.width) - 2 * start.size.side
            guard available > 0 else { return }
            let keysWidth = available * start.size.oneHandedWidth
            let newWidth = activeOneHanded == .right ? keysWidth - dx : keysWidth + dx
            s.oneHandedWidth = clamp(newWidth / available, S.oneHandedWidthRange)
        case .splitLeft, .splitRight:
            let width = Double(start.keysWidth)
            guard width > 0 else { return }
            let change = 2 * dx / width
            s.splitGap = clamp(start.size.splitGap + (handle == .splitRight ? change : -change), S.splitGapRange)
        }
        let finished = state == .ended || state == .cancelled || state == .failed
        if finished {
            isDraggingSize = false
            dragStart = nil
        }
        if s != size {
            apply(size: s)
            updateResizeOverlay()
        } else if finished {
            rebuildLayout()
        }
        if finished { KeyboardSettings.setSize(size, landscape: resizeLandscape) }
    }

    /// Reset: default size for this orientation; the keyboard mode stays.
    private func resetSize() {
        var s = KeyboardSettings.Size()
        s.split = size.split
        KeyboardSettings.setSize(s, landscape: resizeLandscape)
        apply(size: s)
        updateResizeOverlay()
    }

    // MARK: Keyboard modes (standard / one-handed / split)

    enum KeyboardMode { case normal, oneHanded, split }

    private var keyboardMode: KeyboardMode {
        size.split ? .split : (oneHanded == .off ? .normal : .oneHanded)
    }

    /// Keyboard modes action: one mode at a time. One-handed is shared by both
    /// orientations (as before), split is stored per orientation.
    private func setKeyboardMode(_ mode: KeyboardMode) {
        var s = size
        s.split = mode == .split
        if s != size {
            KeyboardSettings.setSize(s, landscape: isLandscape)
            applySize()
        }
        switch mode {
        case .normal, .split: if oneHanded != .off { setOneHanded(.off) }
        case .oneHanded: setOneHanded(oneHanded == .off ? .right : oneHanded)
        }
    }

    /// Above the first / below the last key row; they replace the half row gap (5 pt) there.
    /// The bottom row sits as low as the extension allows: 1 pt left for the key shadow. iOS ends
    /// a third-party keyboard's view above where the system keyboard's bottom row would be, so it
    /// cannot go lower without being clipped (bottomPadding -4 cut off 4 pt of the bottom row).
    private let keysTopPadding: CGFloat = 4
    private let keysBottomPadding: CGFloat = 1
    private var showsNumberRow = false
    /// Every page has the letters page's height (compact number row is 0.8 of a row, or a full
    /// row in the "keys" style).
    private var keysRowUnits: Double {
        4 + (showsNumberRow ? (compactNumberRow ? 0.8 : 1) : 0)
    }
    private var keysHeight: CGFloat {
        CGFloat(PlacedLayout.height(rowUnits: keysRowUnits, rowHeight: Double(rowHeight),
                                    topPadding: Double(keysTopPadding), bottomPadding: Double(keysBottomPadding)))
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        _ = Self.processStart
        recordEvent("viewDidLoad")
        recordMemory("viewDidLoad")
        // Let our height constraint drive the keyboard height (otherwise iOS picks a default).
        (view as? UIInputView)?.allowsSelfSizing = true
        inputView?.allowsSelfSizing = true

        strip.translatesAutoresizingMaskIntoConstraints = false
        keyboardView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(strip)
        view.addSubview(keyboardView)
        // Strip at the top unless the view is shorter than requested (see keysHeightConstraint).
        let stripTop = strip.topAnchor.constraint(equalTo: view.topAnchor)
        stripTop.priority = .defaultHigh
        stripTop.isActive = true
        NSLayoutConstraint.activate([
            strip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            keyboardView.topAnchor.constraint(equalTo: strip.bottomAnchor),
        ])
        keysBottom = keyboardView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        keysBottom?.isActive = true
        keysLeading = keyboardView.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        keysTrailing = keyboardView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        keysLeading?.isActive = true
        keysTrailing?.isActive = true
        let sh = strip.heightAnchor.constraint(equalToConstant: stripHeight)
        sh.isActive = true
        stripHeightConstraint = sh
        let h = view.heightAnchor.constraint(equalToConstant: stripHeight + keysHeight)
        h.priority = UILayoutPriority(999)
        h.isActive = true
        heightConstraint = h
        // Keys have a fixed height and sit at the bottom, the strip on top of them. When opening,
        // iOS first lays the keyboard out at its 216 pt default and only then at our height: a
        // stretchy layout squeezed and then jumped; now the growing top just reveals the strip.
        let kh = keyboardView.heightAnchor.constraint(equalToConstant: keysHeight)
        kh.isActive = true
        keysHeightConstraint = kh

        keyboardView.delegate = self
        if let calData = KeyboardSettings.defaults.data(forKey: KeyboardSettings.Key.touchOffsets.rawValue) {
            touchCalibrator.load(from: calData)
        }
        keyboardView.touchCalibrator = touchCalibrator
        logic.touchCalibrator = touchCalibrator
        keyboardView.languageNames = enabledLanguages.map(\.displayName)
        strip.onPick = { [weak self] word in
            guard let self else { return }
            self.beginEdit(.other)
            if let e = self.logic.suggestions.emoji, word == e {
                EmojiRecents.use(e)
                self.logic.pickEmoji(e, in: self.document)
            } else {
                self.logic.pickSuggestion(word, in: self.document)
            }
        }
        strip.onRestore = { [weak self] in
            guard let self else { return }
            self.beginEdit(.other)
            self.logic.restoreDeleted(in: self.document)
        }
        strip.onPasteText = { [weak self] text in self?.insertPasted(text) }
        strip.onAutoFill = { [weak self] in self?.advanceToNextInputMode() }
        strip.onAction = { [weak self] in self?.perform($0) }
        strip.onCursorCommand = { [weak self] cmd in self?.textEdit(cmd) }
        strip.onExpandTextEdit = { [weak self] in
            guard let self else { return }
            self.strip.setCursorBarVisible(false)
            self.setPanel(.textEdit)
        }
        strip.onCloseCursorBar = { [weak self] in
            guard let self else { return }
            self.strip.setCursorBarVisible(false)
            self.render()
        }
        // The microphone is one tap away: load the speech model already.
        strip.onActionsShown = { [weak self] in self?.prepareDictation("action bar opened") }
        // Closing the action bar also closes a panel opened from it: otherwise the panel stayed
        // open below the word suggestions.
        strip.onCloseActions = { [weak self] in
            guard let self, self.panel != .keys, self.panel != .emoji, self.panel != .emojiSearch else { return }
            self.setPanel(.keys)
        }
        strip.onSwipeDown = { [weak self] in
            guard let self else { return }
            self.strip.setActionsVisible(false)
            self.dismissKeyboard()
        }
        strip.onBlock = { [weak self] word in
            guard let self else { return }
            self.blockWord(word)
        }
        strip.onUnblock = { [weak self] word in
            guard let self else { return }
            self.unblockWord(word)
        }
        logic.onChange = { [weak self] in
            guard let self else { return }
            self.render(contextBefore: self.logic.lastContextBefore)
        }
        // Safari's address bar ignores a return sent right after the space that ends its completion.
        logic.deferReturn = { body in DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: body) }
        logic.onLearn = { [weak self] in self?.scheduleLearnedWordsSave() }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, previous: UITraitCollection) in
            guard self.traitCollection.hasDifferentColorAppearance(comparedTo: previous) else { return }
            self.applyTheme()
            if previous.userInterfaceStyle != self.traitCollection.userInterfaceStyle {
                self.rebuildPanelsForTheme(includingOpen: true)
            }
        }
        applyTheme()
        if hasFullAccess { KeyboardSettings.defaults.set(Date().timeIntervalSince1970, forKey: KeyboardSettings.fullAccessSeenKey) }
        loadDictionaries()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        endResize()
        recordEvent("viewWillDisappear")
        // A result arriving later would land in whatever field comes next.
        if panel == .voice { cancelDictation() }
        // Free WebKit media capture and Parakeet when leaving the keyboard (reloading from iOS's
        // cache takes ~0.1 s; keeps background Jetsam footprint low).
        localDictation.tearDownCapture()
        SpeechModel.shared.unload()
        // Swipes and suggestions still being computed would land in the next field.
        logic.cancelPendingWork()
        // The process may be suspended right after: save now, not on the queue later.
        saveLearnedWords(wait: true)
        typingRecorder?.flush(wait: true)
        savePerfStats()
        // iOS shows a snapshot of the keyboard from its last appearance while the extension
        // starts (and a reused process renders before the new field's context is known): with old
        // words in the strip that looked like a flicker. Leave the strip empty; fresh suggestions
        // fade in.
        strip.setCursorMode(false, animated: false)
        strip.dismissBlockBanner()
        strip.setAutoFill(nil)
        strip.update(.empty)
    }

    /// The space bar sits at the bottom edge: ask iOS to hold back its edge gestures so long
    /// holds there aren't delayed or cancelled.
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .bottom }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        Self.updateDebugLogging()
        recordEvent("viewWillAppear")
        loadPerfStats()
        if hasFullAccess { KeyboardSettings.defaults.set(Date().timeIntervalSince1970, forKey: KeyboardSettings.fullAccessSeenKey) }
        deferPasteboardCheck = true
        cachedPasteEligible = nil
        applySettings()
        lastKeyboardType = nil
        applyTraits()
        configureTypingRecorder()
        // Set panel visibility first (avoiding a second back-to-back render when already on .keys),
        // then refresh suggestions once for the new field.
        if panel != .keys {
            setPanel(.keys)
        } else {
            updateKeysPanelConstraints()
        }
        logic.onExternalChange(in: document)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        recordEvent("viewDidAppear " + visibilityInfo())
        recordMemory("viewDidAppear")
        if deferPasteboardCheck {
            deferPasteboardCheck = false
            // Check pasteboard + wake Taptic Engine right after the first frame commits.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                Feedback.prepare()
                self.strip.setPasteVisible(self.shouldOfferPaste(refresh: true))
            }
        } else {
            Feedback.prepare()
        }
        if !hasAppeared {
            hasAppeared = true
            // Keyboard is now visible: spin up LM, emoji shortcuts, and neural swipe off the main
            // thread without slowing down the slide-in animation so even swipe #1 is instant.
            updateLanguageModel()
            updateEmojiShortcuts()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.loadNeuralSwipeIfNeeded()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.view.window != nil else { return }
            self.recordEvent("+1s " + self.visibilityInfo())
        }
        disableSystemEdgeTouchDelay()
    }

    /// iOS attaches edge-gesture recognizers to the keyboard window that delay touchesBegan
    /// near the screen edges (q, a, ü, ä) until the finger lifts -> no press feedback there.
    private func disableSystemEdgeTouchDelay() {
        var v: UIView? = view
        while let cur = v {
            cur.gestureRecognizers?.forEach { $0.delaysTouchesBegan = false }
            v = cur.superview
        }
        view.window?.gestureRecognizers?.forEach { $0.delaysTouchesBegan = false }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        recordHeight()
        if abs(keyboardView.bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = keyboardView.bounds.width
            if resizeOverlay != nil && isLandscape == resizeLandscape {
                rebuildLayout()  // the one-handed width being dragged
            } else {
                endResize()
                applySize()  // rotation: the other orientation's size
                rebuildLayout()
            }
        }
        updateResizeOverlay()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        if isDraggingCursor {
            // Many apps (Notes, Messages, Safari) fire textDidChange on every adjustTextPosition;
            // skip trait/suggestion/LM work until the finger lifts so trackpad gliding stays 120 Hz.
            // Do NOT overwrite the optimistic loupe buffer mid-drag (stale XPC replies cause jumps).
            if document.contextBefore != expectedContextBefore {
                document.reset()
                logic.deferringSuggestions { logic.onExternalChange(in: document) }
            }
            return
        }
        applyTraits()
        if document.contextBefore != expectedContextBefore {
            document.reset()
            logic.onExternalChange(in: document)
        }
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        // A word selected where the cursor was (e.g. double tap at its start) changes no context.
        let selection = textDocumentProxy.selectedText
        let selectionChanged = selection != lastSelectedText
        lastSelectedText = selection
        if document.contextBefore != expectedContextBefore || selectionChanged {
            document.reset()
            // While dragging the cursor, suggestions wait until the finger is lifted.
            if isDraggingCursor {
                logic.deferringSuggestions { logic.onExternalChange(in: document) }
            } else {
                logic.onExternalChange(in: document)
            }
        }
    }

    /// Space-bar cursor drag in progress (see keyboardViewDidEndRepeatOrDrag).
    private var isDraggingCursor = false
    /// Optimistic local mirror of the text around the caret during trackpad gliding so the loupe
    /// updates at 120 Hz with 0 XPC calls per step and never jumps backwards on delayed XPC replies.
    private var loupeBefore = ""
    private var loupeAfter = ""
    private var loupeResyncWork: DispatchWorkItem?

    // MARK: - Setup

    private func loadDictionaries() {
        let enabled = enabledLanguages
        let activeLang = language
        let needed = Language.allCases.filter {
            dictionaries[$0] == nil && !loadingDictionaries.contains($0) && (enabled.contains($0) || $0 == activeLang)
        }
        guard !needed.isEmpty else { return }
        for lang in needed { loadingDictionaries.insert(lang) }
        // Prioritize the active language's primary dict first (~8 ms) so typing & autocorrect are
        // live almost instantaneously, then open the 10 MB extended dict and secondary languages.
        // All filesystem checks (ImportedFiles, ExtraDictionary, Bundle) run off the main thread!
        let ordered = needed.sorted { ($0 == activeLang ? 0 : 1) < ($1 == activeLang ? 0 : 1) }
        let fullAccess = hasFullAccess
        let needActiveHistory = userHistories[activeLang] == nil && !loadingUserHistories.contains(activeLang)
        if needActiveHistory { loadingUserHistories.insert(activeLang) }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let specs: [(lang: Language, mainPath: String?, extPath: String?, extraPaths: [String])] = ordered.map { lang in
                let imported = ImportedFiles.existing(.dictionary, language: lang.rawValue)?.path
                let mainPath = imported ?? Bundle.main.path(forResource: "main_\(lang.rawValue)", ofType: "dict")
                let extPath = imported == nil
                    ? lang.extendedDictFile.flatMap { Bundle.main.path(forResource: $0, ofType: "dict") }
                    : nil
                let extraPaths = ExtraDictionary.active(language: lang.rawValue).map(\.path)
                return (lang, mainPath, extPath, extraPaths)
            }
            // Stage 1: active language main dict + user history right away (~8 ms, 0 ms main thread).
            if let first = specs.first, first.lang == activeLang,
               let p = first.mainPath, let d = LatinDictionary(path: p, locale: first.lang.locale) {
                var activeHist: LatinDictionary?
                if needActiveHistory, let base = Self.resolveUserHistoryBaseOffMain(hasFullAccess: fullAccess) {
                    let dir = base.appendingPathComponent(activeLang.rawValue)
                    activeHist = LatinDictionary.openUserHistory(directory: dir, locale: activeLang.locale)
                }
                log.info("loaded primary dict \(first.lang.rawValue, privacy: .public)")
                DispatchQueue.main.async {
                    guard let self else { return }
                    if needActiveHistory { self.loadingUserHistories.remove(activeLang) }
                    self.dictionaries[first.lang] = d
                    if let activeHist, self.userHistories[activeLang] == nil {
                        self.userHistories[activeLang] = activeHist
                    }
                    self.applyLanguage()
                }
            } else if needActiveHistory {
                DispatchQueue.main.async {
                    self?.loadingUserHistories.remove(activeLang)
                }
            }
            // Stage 2: extended dict + secondary languages + extras.
            var loadedMain: [Language: LatinDictionary] = [:]
            var loadedSup: [Language: LatinDictionary] = [:]
            var loadedExtra: [Language: [LatinDictionary]] = [:]
            for s in specs {
                if s.lang != activeLang {
                    if let p = s.mainPath, let d = LatinDictionary(path: p, locale: s.lang.locale) {
                        loadedMain[s.lang] = d
                        log.info("loaded dict \(s.lang.rawValue, privacy: .public)")
                    } else {
                        log.error("failed to load dict \(s.lang.rawValue, privacy: .public)")
                    }
                }
                if let p = s.extPath, let d = LatinDictionary(path: p, locale: s.lang.locale) {
                    loadedSup[s.lang] = d
                }
                loadedExtra[s.lang] = s.extraPaths.compactMap { LatinDictionary(path: $0, locale: s.lang.locale) }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                for lang in needed { self.loadingDictionaries.remove(lang) }
                for (lang, d) in loadedMain { self.dictionaries[lang] = d }
                for (lang, d) in loadedSup { self.supplementDictionaries[lang] = d }
                for (lang, ds) in loadedExtra { self.extraDictionaries[lang] = ds }
                self.recordEvent("dictionaries loaded")
                self.recordMemory("dictionaries loaded")
                self.applyLanguage()
                if self.hasAppeared {
                    self.logic.refreshSuggestions(in: self.document)
                }
            }
        }
    }

    /// Coalesces multiple `rebuildLayout()` requests during `applySettings()` into a single build.
    private var isApplyingSettings = false
    private var needsLayoutRebuild = false

    /// Reads the app's settings (they can change while the keyboard is hidden).
    private func applySettings() {
        isApplyingSettings = true
        needsLayoutRebuild = false
        defer {
            isApplyingSettings = false
            if needsLayoutRebuild {
                needsLayoutRebuild = false
                rebuildLayout()
            }
        }
        typealias K = KeyboardSettings.Key
        logic.autoCorrectEnabled = KeyboardSettings.bool(.autoCorrect)
        let mode: AutoCorrectMode = switch KeyboardSettings.autoCorrectStrength {
        case "modest": .modest
        case "aggressive", "veryAggressive": .aggressive
        default: .normal
        }
        let threshold = (KeyboardSettings.defaults.object(forKey: K.autoCorrectThreshold.rawValue) as? Double).map(Float.init)
        let lmStrength = Float(KeyboardSettings.defaults.object(forKey: K.lmStrength.rawValue) as? Double ?? 1)
        let localBlocked = UserDefaults.standard.stringArray(forKey: "localBlacklist") ?? []
        let blacklist = Set((KeyboardSettings.blacklist + localBlocked).map { $0.lowercased() })
        let gestureMultilingual = KeyboardSettings.bool(.gestureMultilingual, default: true)
        engine.async { [suggester] in
            suggester.mode = mode
            suggester.customThreshold = threshold
            suggester.lmStrength = lmStrength
            suggester.blacklist = blacklist
            suggester.gestureMultilingual = gestureMultilingual
            suggester.blockOffensive = false
        }
        logic.autoCapitalizeEnabled = KeyboardSettings.bool(.autoCapitalize)
        logic.doubleSpacePeriodEnabled = KeyboardSettings.bool(.doubleSpacePeriod)
        logic.predictionsEnabled = KeyboardSettings.bool(.predictions)
        logic.learningEnabled = KeyboardSettings.bool(.learnWords)
        keyboardView.showsKeyPreview = KeyboardSettings.bool(.keyPreview)
        keyboardView.longPressDelay = KeyboardSettings.longPressDelay
        strip.holdDelay = 2 * keyboardView.longPressDelay
        emojiBarIfLoaded?.holdDelay = keyboardView.longPressDelay
        keyboardView.deleteSwipeStep = switch KeyboardSettings.deleteSwipe {
        case "off": nil
        case "words": 32
        default: 16
        }
        Feedback.hapticsEnabled = KeyboardSettings.bool(.haptics, default: false) && hasFullAccess
        Feedback.hapticIntensity = CGFloat(KeyboardSettings.hapticIntensity)
        Feedback.hasFullAccess = hasFullAccess
        Feedback.soundEnabled = KeyboardSettings.bool(.keySound)
        keyboardView.showsKeyHints = KeyboardSettings.bool(.keyHints, default: false)
        keyboardView.keyBorders = KeyboardSettings.bool(.keyBorders)
        keyboardView.returnAlwaysColored = KeyboardSettings.bool(.returnAlwaysColored, default: false)
        keyboardView.hiddenKeys = KeyboardSettings.bool(.hiddenKeys, default: false)
        keyboardView.spaceSwipe = switch KeyboardSettings.spaceSwipe {
        case "language": .language
        case "off": .off
        default: .cursor
        }
        keyboardView.spaceHold = KeyboardSettings.spaceHold == "cursor" ? .cursor : .language
        keyboardView.deleteHoldWords = KeyboardSettings.bool(.deleteHoldWords, default: true)
        gestureTypingSetting = KeyboardSettings.bool(.gestureTyping)
        keyboardView.showsGestureTrail = KeyboardSettings.bool(.gestureTrail)
        keyboardView.gestureTrailMaxLength = KeyboardSettings.gestureTrailLength.map { CGFloat($0) }
        strip.gestureShowsAlternatives = KeyboardSettings.gestureSuggestMode == "top4"
        updateGestureTyping()
        logic.revertCorrectionOnBackspace = true
        logic.autoSpaceMode = InputLogic.AutoSpaceMode(rawValue: KeyboardSettings.autoSpaceMode) ?? .suggestions
        logic.deleteInsertedTextOnBackspace = true
        applySize()
        let oh = OneHanded(rawValue: KeyboardSettings.defaults.string(forKey: KeyboardSettings.Key.oneHanded.rawValue) ?? "off") ?? .off
        if oh != oneHanded { setOneHanded(oh, save: false) }
        if (KeyboardSettings.defaults.string(forKey: KeyboardSettings.Key.theme.rawValue) ?? ThemeInfo.defaultId) != Theme.preset
            || customThemesJSON() != appliedCustomThemes {
            applyTheme()
            rebuildPanelsForTheme()
        }
        emojiSuggestionsEnabled = KeyboardSettings.bool(.emojiSuggestions)
        updateEmojiShortcuts()
        let numberRow = KeyboardSettings.bool(.numberRow, default: false)
        let compact = KeyboardSettings.defaults.string(forKey: K.numberRowStyle.rawValue) != "keys"
        let period = KeyboardSettings.bool(.quickPeriod, default: false)
        let key = SuggestionStripView.Action(rawValue: KeyboardSettings.defaults.string(forKey: K.actionKey.rawValue) ?? "") ?? .emoji
        let holdRaw = KeyboardSettings.defaults.string(forKey: K.actionKeyHold.rawValue) ?? "voice"
        actionKeyHold = SuggestionStripView.Action(rawValue: holdRaw)
        keyboardView.quickActionHoldSymbol = actionKeyHold?.symbol
        let layoutSig = "\(KeyboardSettings.defaults.dictionary(forKey: K.letterLayouts.rawValue) ?? [:])|\(KeyboardSettings.moreKeySources)|\(enabledLanguages)"
        if numberRow != showsNumberRow || compact != compactNumberRow
            || period != quickPeriod || key != actionKey || layoutSig != layoutSignature {
            layoutSignature = layoutSig
            showsNumberRow = numberRow
            compactNumberRow = compact
            quickPeriod = period
            actionKey = key
            keyboardView.quickPeriod = period
            keyboardView.quickActionSymbol = key.symbol
            keyboardView.quickActionTitle = key.title
            rebuildLayout()
        }
        showsSuggestionRow = KeyboardSettings.bool(.showSuggestionRow)
        transformerEnabled = KeyboardSettings.bool(.transformerLM)
        strip.actions = KeyboardActionInfo.bar.compactMap(SuggestionStripView.Action.init)
        strip.showsActionToggle = KeyboardSettings.bool(.actionToggle)
        let enabled = enabledLanguages
        if ImportedFiles.version != importsVersion {
            // Imported or removed in the app: reload dictionaries and the language model.
            if importsVersion != nil {
                dictionaries.removeAll()
                supplementDictionaries.removeAll()
                extraDictionaries.removeAll()
                languageModel = nil
                withEngine {
                    suggester.supplement = nil
                    suggester.languageModel = nil
                }
            }
            importsVersion = ImportedFiles.version
        }
        if enabled.contains(where: { dictionaries[$0] == nil }) { loadDictionaries() }
        var languageChanged = false
        if !enabled.contains(language) {
            language = enabled[0]
            languageChanged = true
        }
        if let shared = Language(rawValue: KeyboardSettings.language), shared != language, enabled.contains(shared),
           KeyboardSettings.defaults.string(forKey: K.language.rawValue) != nil {
            language = shared
            languageChanged = true
        }
        applyLanguage()
        if languageChanged { rebuildLayout() }
        // Forget and restore requests from the app, in the order they were made.
        if KeyboardSettings.forgetLearnedWordsAt > LearnedWords.restoreRequestedAt {
            restoreLearnedWordsIfRequested()
            forgetLearnedWordsIfRequested()
        } else {
            forgetLearnedWordsIfRequested()
            restoreLearnedWordsIfRequested()
        }
        forgetPendingLearnedWordsIfRequested()
    }

    /// Size settings of the current orientation (height factor, paddings, one-handed width).
    private func applySize() {
        apply(size: KeyboardSettings.size(landscape: isLandscape))
    }

    private func apply(size s: KeyboardSettings.Size) {
        guard s != size else { return }
        size = s
        heightScale = CGFloat(min(max(s.height, 0.6), 1.5))
        keysBottom?.constant = -CGFloat(s.bottom)
        setOneHanded(oneHanded, save: false)
        rebuildLayout()
        setPanel(panel)
    }

    /// The app doesn't delete our files itself (they may be open here, or in our own container
    /// without Full Access): it leaves a timestamp in the App Group and we do it the next time we appear.
    private func forgetLearnedWordsIfRequested() {
        let requested = KeyboardSettings.forgetLearnedWordsAt
        let handledKey = "handledForgetLearnedWordsAt"
        guard requested > UserDefaults.standard.double(forKey: handledKey) else { return }
        UserDefaults.standard.set(requested, forKey: handledKey)
        LearnedWords.clearPendingForgets()
        closeUserHistories()
        for base in [localUserHistoryBase, hasFullAccess ? LearnedWords.directory : nil].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: base)
        }
        openUserHistories()
        touchCalibrator.reset()
        KeyboardSettings.defaults.removeObject(forKey: KeyboardSettings.Key.touchOffsets.rawValue)
        withEngine {
            suggester.userHistory = userHistories[language]
            suggester.clearRecentWords()
        }
        log.info("learned words forgotten")
    }

    /// A backup restored in the app: complete copies wait in `LearnedWords.restoreDirectory`.
    /// Each one that the native engine can open replaces that language's learned words.
    private func restoreLearnedWordsIfRequested() {
        let requested = LearnedWords.restoreRequestedAt
        let handledKey = "handledLearnedWordsRestoreAt"
        guard requested > UserDefaults.standard.double(forKey: handledKey),
              let base = userHistoryBase, base == LearnedWords.directory,  // needs Full Access
              let staging = LearnedWords.restoreDirectory else { return }
        UserDefaults.standard.set(requested, forKey: handledKey)
        LearnedWords.clearPendingForgets()
        closeUserHistories()
        let fm = FileManager.default
        for lang in Language.allCases {
            let source = staging.appendingPathComponent(lang.rawValue, isDirectory: true)
            guard fm.fileExists(atPath: source.path) else { continue }
            guard LatinDictionary.canOpenUserHistory(directory: source) else {
                log.error("restored learned words unreadable \(lang.rawValue, privacy: .public)")
                continue
            }
            let dest = base.appendingPathComponent(lang.rawValue, isDirectory: true)
            try? fm.removeItem(at: dest)
            do { try fm.moveItem(at: source, to: dest) } catch {
                log.error("restore learned words failed \(lang.rawValue, privacy: .public)")
            }
        }
        try? fm.removeItem(at: staging)
        openUserHistories()
        withEngine { suggester.userHistory = userHistories[language] }
        log.info("learned words restored")
    }

    /// Single learned words deleted in the app: forgotten from the keyboard's live history and saved.
    private func forgetPendingLearnedWordsIfRequested() {
        let pending = LearnedWords.consumePendingForgets()
        guard !pending.isEmpty else { return }
        var total = 0
        for (langId, words) in pending {
            guard let lang = Language(rawValue: langId), !words.isEmpty else { continue }
            if userHistories[lang] == nil, let base = userHistoryBase {
                let dir = base.appendingPathComponent(lang.rawValue)
                if FileManager.default.fileExists(atPath: dir.path),
                   let d = LatinDictionary.openUserHistory(directory: dir, locale: lang.locale) {
                    userHistories[lang] = d
                }
            }
            guard let dict = userHistories[lang] else { continue }
            withEngine {
                for w in words { dict.forget(w) }
                dict.save()
            }
            total += words.count
        }
        if total > 0 { log.info("forgot \(total, privacy: .public) learned word(s)") }
    }

    private var learnedWordsSaveTimer: Timer?
    private var firstUnsavedLearn: Date?

    /// Saves learned words after a 3 s pause in typing (at most ~30 s after the first unsaved
    /// word), on the engine queue like every other use of the dictionary, not in a keystroke.
    private func scheduleLearnedWordsSave() {
        let now = Date()
        if firstUnsavedLearn == nil { firstUnsavedLearn = now }
        if let first = firstUnsavedLearn, now.timeIntervalSince(first) > 30, learnedWordsSaveTimer != nil { return }
        learnedWordsSaveTimer?.invalidate()
        learnedWordsSaveTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            self?.saveLearnedWords()
        }
    }

    private func saveLearnedWords(wait: Bool = false) {
        learnedWordsSaveTimer?.invalidate()
        learnedWordsSaveTimer = nil
        firstUnsavedLearn = nil
        if let data = touchCalibrator.encode() {
            KeyboardSettings.defaults.set(data, forKey: KeyboardSettings.Key.touchOffsets.rawValue)
        }
        logic.saveLearnedWords(wait: wait)
    }

    /// Saves and closes the native dictionaries (deinit) before their files are replaced.
    private func closeUserHistories() {
        saveLearnedWords()
        withEngine {
            suggester.userHistory = nil
            userHistories = [:]
        }
    }

    private static var localUserHistoryBaseStatic: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("UserHistory")
    }
    private var localUserHistoryBase: URL? { Self.localUserHistoryBaseStatic }

    /// Where learned words live: the App Group (so the app can back them up) when we have Full
    /// Access and our own container's copies were moved there; otherwise our own container.
    private lazy var userHistoryBase: URL? = Self.resolveUserHistoryBaseOffMain(hasFullAccess: hasFullAccess)

    private static let userHistoryBaseLock = NSLock()
    private static var cachedUserHistoryBase: (fullAccess: Bool, url: URL?)?

    private static func resolveUserHistoryBaseOffMain(hasFullAccess: Bool) -> URL? {
        userHistoryBaseLock.lock()
        if let cached = cachedUserHistoryBase, cached.fullAccess == hasFullAccess {
            userHistoryBaseLock.unlock()
            return cached.url
        }
        userHistoryBaseLock.unlock()
        let fm = FileManager.default
        let resolved: URL?
        if hasFullAccess, let group = LearnedWords.directory,
           (try? fm.createDirectory(at: group, withIntermediateDirectories: true)) != nil {
            if let local = localUserHistoryBaseStatic, fm.fileExists(atPath: local.path) {
                resolved = migrateUserHistoriesStatic(from: local, to: group) ? group : local
            } else {
                resolved = group
            }
        } else {
            resolved = localUserHistoryBaseStatic
        }
        userHistoryBaseLock.lock()
        cachedUserHistoryBase = (hasFullAccess, resolved)
        userHistoryBaseLock.unlock()
        return resolved
    }

    /// One-time move of the learned words from our own container into the App Group (D-018):
    /// copy each language into a staging folder, check the copy matches and opens, move it into
    /// place, and only then delete the old one. Any failure keeps using the old location.
    private static func migrateUserHistoriesStatic(from local: URL, to group: URL) -> Bool {
        let fm = FileManager.default
        let staging = group.deletingLastPathComponent().appendingPathComponent("UserHistoryMigration", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        for lang in LearnedWords.languages(in: local) {
            let source = local.appendingPathComponent(lang, isDirectory: true)
            let dest = group.appendingPathComponent(lang, isDirectory: true)
            if !LatinDictionary.canOpenUserHistory(directory: dest) {
                let copy = staging.appendingPathComponent(lang, isDirectory: true)
                guard LearnedWords.copyConsistently(from: source, to: copy, attempts: 1),
                      LatinDictionary.canOpenUserHistory(directory: copy) else {
                    log.error("learned words migration failed \(lang, privacy: .public)")
                    return false
                }
                try? fm.removeItem(at: dest)
                do { try fm.moveItem(at: copy, to: dest) } catch {
                    log.error("learned words migration move failed \(lang, privacy: .public)")
                    return false
                }
            }
            // The App Group copy is in place (or was already there): drop ours.
            try? fm.removeItem(at: source)
        }
        try? fm.removeItem(at: local)
        log.info("learned words moved to the App Group")
        return true
    }

    /// Only the current language learns, so only its learned words are opened (off the main thread,
    /// so cold launch never stalls on disk I/O or AOSP mmap).
    private func openUserHistories() {
        let lang = language
        guard userHistories[lang] == nil, !loadingUserHistories.contains(lang) else { return }
        loadingUserHistories.insert(lang)
        let fullAccess = hasFullAccess
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let opened: LatinDictionary?
            if let base = Self.resolveUserHistoryBaseOffMain(hasFullAccess: fullAccess) {
                let dir = base.appendingPathComponent(lang.rawValue)
                opened = LatinDictionary.openUserHistory(directory: dir, locale: lang.locale)
            } else {
                opened = nil
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.loadingUserHistories.remove(lang)
                if let opened, self.userHistories[lang] == nil {
                    self.userHistories[lang] = opened
                    if self.language == lang {
                        self.engine.async { [suggester = self.suggester] in suggester.userHistory = opened }
                    }
                } else if opened == nil {
                    log.error("failed to open user history \(lang.rawValue, privacy: .public)")
                }
            }
        }
    }

    private func makeEmojiBar() -> EmojiSearchBar {
        let bar = EmojiSearchBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.theme = keyboardView.theme
        bar.holdDelay = keyboardView.longPressDelay
        bar.isHidden = true
        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: strip.topAnchor),
            bar.bottomAnchor.constraint(equalTo: strip.bottomAnchor),
            bar.leadingAnchor.constraint(equalTo: strip.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: strip.trailingAnchor),
        ])
        bar.onStartSearch = { [weak self] in self?.setPanel(.emojiSearch) }
        bar.onEmoji = { [weak self] e in
            guard let self else { return }
            self.logic.onText(e, in: self.document)
        }
        return bar
    }

    private func makeEmojiView() -> EmojiView {
        if let v = emojiView { return v }
        let v = EmojiView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.isHidden = true
        view.insertSubview(v, aboveSubview: keyboardView)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: keyboardView.topAnchor),
            v.bottomAnchor.constraint(equalTo: keyboardView.bottomAnchor),
            v.leadingAnchor.constraint(equalTo: keyboardView.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: keyboardView.trailingAnchor),
        ])
        v.onEmoji = { [weak self] e in
            guard let self else { return }
            self.handledPasteboardChange = UIPasteboard.general.changeCount
            self.cachedPasteEligible = false
            self.beginEdit(.other)
            self.logic.onText(e, in: self.document)
        }
        v.onDelete = { [weak self] in
            guard let self else { return }
            self.logic.onDelete(in: self.document)
        }
        v.onAlphabet = { [weak self] in self?.setPanel(.keys) }
        emojiView = v
        return v
    }

    private func setPanel(_ p: Panel) {
        let previous = panel
        panel = p
        updateGestureTyping()
        if p == .emoji { let v = makeEmojiView(); v.theme = keyboardView.theme; v.reload() }
        defer { if p != .keys || previous == .emoji { recordMemory("panel \(p)") } }
        emojiView?.isHidden = p != .emoji
        if p != .emoji && p != .emojiSearch, let v = emojiView {
            v.removeFromSuperview()
            emojiView = nil
            EmojiCatalog.release()
        }
        if p != .keys { strip.setCursorBarVisible(false) }
        if p == .textEdit { _ = textEditPanel }
        if p == .allActions { allActionsPanel.show(excluding: strip.actions); allActionsPanel.isHidden = false }
        else { allActionsPanelIfLoaded?.isHidden = true }
        if p == .wordStyles { wordStylePanel.show(active: logic.wordStyle); wordStylePanel.isHidden = false }
        else { wordStylePanelIfLoaded?.isHidden = true }
        if p == .themes { themePanel.show(active: Theme.preset); themePanel.isHidden = false }
        else { themePanelIfLoaded?.isHidden = true }
        if p == .keyboardModes { keyboardModePanel.show(active: keyboardMode); keyboardModePanel.isHidden = false }
        else { keyboardModePanelIfLoaded?.isHidden = true }
        if p == .voice { voicePanel.isHidden = false }
        else { voicePanelIfLoaded?.isHidden = true }
        if p != .textEdit { textEditPanelIfLoaded?.isHidden = true }
        if p == .textEdit { textEditPanel.isHidden = false }
        keyboardView.isHidden = p != .keys && p != .emojiSearch
        let active: SuggestionStripView.Action?
        switch p {
        case .textEdit: active = .textEdit
        case .allActions: active = .allActions
        case .wordStyles: active = .wordStyles
        case .themes: active = .themeSwitch
        case .keyboardModes: active = .keyboardMode
        case .voice: active = .voice
        default: active = nil
        }
        strip.setActiveAction(active)
        let usesStrip = p == .keys || p == .textEdit || p == .allActions || p == .wordStyles || p == .themes
            || p == .keyboardModes || p == .voice
        strip.isHidden = !usesStrip || !showsSuggestionRow
        emojiBarIfLoaded?.isHidden = usesStrip
        if p == .emoji || p == .emojiSearch {
            emojiBar.isHidden = false
            emojiBar.setSearching(p == .emojiSearch)
        }
        if p == .emojiSearch, page != .letters { page = .letters; rebuildLayout() }
        updateReturnKey()
        updatePanelConstraints(for: p)
        render()
    }

    private func updateKeysPanelConstraints() {
        strip.isHidden = !showsSuggestionRow
        emojiBarIfLoaded?.isHidden = true
        updatePanelConstraints(for: .keys)
    }

    private func updatePanelConstraints(for p: Panel) {
        // Like iOS: the emoji keyboard is taller than the letters (search field on top); search
        // shows a row of results between the field and the letter keys, which keep their position.
        let top: CGFloat
        switch p {
        case .keys, .textEdit, .allActions, .wordStyles, .themes, .keyboardModes, .voice: top = stripHeight
        case .emoji: top = EmojiMetrics.fieldAreaHeight
        case .emojiSearch: top = EmojiMetrics.searchAreaHeight
        }
        let total = (p == .emoji || p == .emojiSearch ? EmojiMetrics.searchAreaHeight : stripHeight) + keysHeight
            + CGFloat(size.bottom)
        if keysHeightConstraint?.constant != total - top { keysHeightConstraint?.constant = total - top }
        if stripHeightConstraint?.constant != top || heightConstraint?.constant != total {
            stripHeightConstraint?.constant = top
            heightConstraint?.constant = total
        }
    }

    // MARK: Actions

    private func perform(_ action: SuggestionStripView.Action) {
        switch action {
        case .textEdit:
            if panel == .textEdit {
                setPanel(.keys)
            } else if strip.isShowingCursorBar {
                strip.setCursorBarVisible(false)
            } else if showsSuggestionRow {
                strip.setCursorBarVisible(true)
            } else {
                setPanel(.textEdit)
            }
        case .emoji: setPanel(.emoji)
        case .voice: panel == .voice ? cancelDictation() : startDictation()
        case .dismiss:
            strip.setActionsVisible(false)
            dismissKeyboard()
            return
        case .oneHanded: setKeyboardMode(keyboardMode == .oneHanded ? .normal : .oneHanded)
        case .keyboardMode: setPanel(panel == .keyboardModes ? .keys : .keyboardModes)
        case .resize: startResize()
        case .language:
            let enabled = enabledLanguages
            // Only one language: the globe switches to the next keyboard instead (did nothing before).
            guard enabled.count > 1 else { showToast(String(localized: "Only one language enabled")); return }
            let i = enabled.firstIndex(of: language) ?? -1
            keyboardView(keyboardView, didSelectLanguage: (i + 1) % enabled.count)
            UserDefaults.standard.set(language.rawValue, forKey: "language")
        case .undo, .redo:
            lastEditKind = .other
            if action == .undo { document.undo() } else { document.redo() }
            logic.onExternalChange(in: document)
        case .allActions: setPanel(panel == .allActions ? .keys : .allActions)
        case .wordStyles: setPanel(panel == .wordStyles ? .keys : .wordStyles)
        case .themeSwitch: setPanel(panel == .themes ? .keys : .themes)
        case .settings:
            openContainerApp()
        case .arrowLeft: textEdit(.left); return
        case .arrowRight: textEdit(.right); return
        case .arrowUp: textEdit(.up); return
        case .arrowDown: textEdit(.down); return
        }
        render()
    }

    // MARK: Voice input (see KeyboardDictation)

    private func makeVoicePanel() -> VoicePanel {
        let p = VoicePanel(theme: keyboardView.theme)
        installPanel(p)
        p.onCancel = { [weak self] in self?.cancelDictation() }
        p.onDone = { [weak self] in self?.localDictation.stop() }
        p.onRetry = { [weak self] in self?.localDictation.retry() }
        p.onOpenApp = { [weak self] in
            self?.cancelDictation()
            self?.openContainerApp(Dictation.settingsURL)
        }
        return p
    }

    /// Records and transcribes in the keyboard itself (iOS 26+), see KeyboardDictation.
    private lazy var localDictation: KeyboardDictation = {
        let d = KeyboardDictation()
        d.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .recording: self.voicePanel.show(.recording)
            case .level(let level): self.voicePanel.setLevel(level)
            case .silenceProgress(let progress): self.voicePanel.setSilenceProgress(progress)
            case .transcribing(let load): self.voicePanel.show(.transcribing(loading: load))
            case .done(let text):
                self.insertDictation(text)
                self.strip.setActionsVisible(false)
                self.setPanel(.keys)
                self.updateLanguageModel()
                if text.isEmpty {
                    let message = String(localized: "Nothing heard")
                    self.showToast(message)
                    UIAccessibility.post(notification: .announcement, argument: message)
                } else {
                    Feedback.success()
                }
            case .failed(let message, let recovery):
                self.voicePanel.show(.failed(message, recovery))
            }
        }
        return d
    }()

    /// Frees non-essential caches (~25–40 MB) before loading Parakeet so dictation stays safely
    /// below the 176 MB iOS keyboard Jetsam limit. The German LM is mmapped and reloads in ~80 ms
    /// once dictation returns to `.keys`.
    private func shedMemoryForDictation() {
        EmojiCatalog.release()
        emojiShortcuts.removeAll()
        if languageModel != nil {
            languageModel = nil
            withEngine {
                suggester.languageModel = nil
                suggester.neuralSwipe?.clearCache()
            }
        } else {
            withEngine { suggester.neuralSwipe?.clearCache() }
        }
    }

    private func startDictation() {
        guard Dictation.isSupported else { showToast(String(localized: "Voice input needs iOS 26")); return }
        guard hasFullAccess else { showToast(String(localized: "Voice input needs Full Access")); return }
        guard Dictation.modelReady else {
            showToast(String(localized: "Download the speech model in Tippwerk"))
            openContainerApp(Dictation.settingsURL)
            return
        }
        guard Dictation.microphoneAllowed else {
            showToast(String(localized: "Allow the microphone in Tippwerk"))
            openContainerApp(Dictation.settingsURL)
            return
        }
        shedMemoryForDictation()
        Dictation.defaults.set(language.rawValue, forKey: Dictation.Key.language.rawValue)
        setPanel(.voice)
        voicePanel.show(.starting)
        localDictation.start(in: view)
    }

    /// Starts loading the speech model when voice input is likely next (the action bar with the
    /// microphone just opened), only when memory headroom is comfortable.
    private func prepareDictation(_ reason: String) {
        let voiceReachable = strip.actions.contains(.voice) || actionKey == .voice || actionKeyHold == .voice
        guard voiceReachable, Dictation.isSupported, hasFullAccess,
              Dictation.modelReady, Dictation.microphoneAllowed else { return }
        // Only preload opportunistically when Jetsam headroom is comfortable; otherwise wait until
        // the user actually taps the mic (where `shedMemoryForDictation()` frees ~30 MB first).
        guard Dictation.memoryHeadroomMB() >= 85 else { return }
        // A load that ended the keyboard isn't started again by itself (it would end the keyboard
        // every time it appears); only tapping the microphone tries again.
        guard Dictation.interruptedLoads == 0, !Dictation.loadInProgress else {
            Dictation.log("keyboard preload skipped (\(reason)): an earlier load was interrupted")
            return
        }
        Dictation.log("keyboard preload (\(reason))")
        Task { _ = try? await SpeechModel.shared.manager() }
    }

    /// Also while transcribing (no longer recording): cancel() drops the pending result.
    private func cancelDictation() {
        localDictation.cancel()
        setPanel(.keys)
        updateLanguageModel()
    }

    /// Inserts dictated text like pasted text, with a space before it after a word and smart
    /// mid-sentence casing (never lowercasing German nouns, acronyms, or English "I").
    private func insertDictation(_ text: String) {
        guard !text.isEmpty else { return }
        var t = text
        if Dictation.preferPersonalWords {
            let personal = KeyboardSettings.personalWords(for: language.rawValue)
            if !personal.isEmpty {
                let primary = dictionaries[language]
                t = VoiceVocabularyCorrector.apply(
                    to: t,
                    personalWords: personal,
                    language: language.rawValue,
                    isCommonWord: { word in
                        guard let primary else { return false }
                        return primary.probability(of: word) >= 120
                    }
                )
            }
        }
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        if !before.isEmpty, !InputLogic.isSentenceStart(before) {
            t = adjustMidSentenceCasing(t)
        }
        if let last = before.last, !last.isWhitespace, !"([{\"„“‘'/".contains(last) { t = " " + t }
        beginEdit(.other)
        logic.onText(t, in: document)
    }

    /// Parakeet capitalizes the first word of every utterance. When inserting in the middle of a
    /// sentence, lowercase the first word only if its lowercase form is a known non-noun word in
    /// the primary dictionary (so German nouns, names, acronyms, and English "I" stay capitalized).
    private func adjustMidSentenceCasing(_ text: String) -> String {
        guard let firstChar = text.first, firstChar.isUppercase else { return text }
        let firstWordEnd = text.firstIndex(where: { !$0.isLetter && $0 != "'" && $0 != "’" }) ?? text.endIndex
        let firstWord = String(text[..<firstWordEnd])
        guard firstWord.count >= 2 else { return text }
        if firstWord == firstWord.uppercased() { return text }
        let lower = firstWord.lowercased()
        if lower == "i'm" || lower == "i've" || lower == "i'll" || lower == "i'd" { return text }
        guard let primary = dictionaries[language] else { return text }
        let isLowercaseOnlyWord = primary.isValidWord(lower) && !primary.isValidWord(firstWord)
            && (supplementDictionaries[language]?.isValidWord(firstWord) != true)
        guard isLowercaseOnlyWord else { return text }
        return lower + text[firstWordEnd...]
    }

    private func installPanel(_ v: UIView) {
        v.translatesAutoresizingMaskIntoConstraints = false
        v.isHidden = true
        view.addSubview(v)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: keyboardView.topAnchor),
            v.bottomAnchor.constraint(equalTo: keyboardView.bottomAnchor),
            v.leadingAnchor.constraint(equalTo: keyboardView.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: keyboardView.trailingAnchor),
        ])
    }

    private func makeTextEditPanel() -> TextEditPanel {
        let p = TextEditPanel(theme: keyboardView.theme)
        installPanel(p)
        p.onClose = { [weak self] in self?.setPanel(.keys) }
        p.onPaste = { [weak self] text in self?.insertPasted(text) }
        p.onCommand = { [weak self] in self?.textEdit($0) }
        p.hasFullAccess = hasFullAccess
        return p
    }

    private func makeWordStylePanel() -> WordStylePanel {
        let p = WordStylePanel(theme: keyboardView.theme)
        installPanel(p)
        p.onClose = { [weak self] in self?.setPanel(.keys) }
        p.onPick = { [weak self] style in
            guard let self else { return }
            self.logic.wordStyle = style
            self.updateSpaceLabel()
            self.setPanel(.keys)
            self.render()
        }
        return p
    }

    private func makeThemePanel() -> ThemePanel {
        let p = ThemePanel(theme: keyboardView.theme)
        installPanel(p)
        p.onClose = { [weak self] in self?.setPanel(.keys) }
        p.onPick = { [weak self] id in
            guard let self else { return }
            KeyboardSettings.defaults.set(id, forKey: KeyboardSettings.Key.theme.rawValue)
            self.setPanel(.keys)
            self.applyTheme()
            self.rebuildPanelsForTheme()
            self.render()
        }
        return p
    }

    private func makeKeyboardModePanel() -> KeyboardModePanel {
        let p = KeyboardModePanel(theme: keyboardView.theme)
        installPanel(p)
        p.onPick = { [weak self] mode in
            guard let self else { return }
            self.setKeyboardMode(mode)
            self.setPanel(.keys)
        }
        p.onResize = { [weak self] in self?.startResize() }
        return p
    }

    /// Space bar: the language, or the active word style (so it's obvious why text looks odd).
    private func updateSpaceLabel() {
        if let style = logic.wordStyle {
            keyboardView.spaceLabel = style.apply(style.localizedTitle)
        } else {
            keyboardView.spaceLabel = language.displayName
        }
    }

    private func makeAllActionsPanel() -> AllActionsPanel {
        let p = AllActionsPanel(theme: keyboardView.theme)
        installPanel(p)
        p.onClose = { [weak self] in self?.setPanel(.keys) }
        p.onAction = { [weak self] action in
            guard let self else { return }
            // Panels replace the grid; plain actions return to the keys (arrows stay, they repeat).
            if ![.textEdit, .emoji, .voice, .wordStyles, .themeSwitch, .keyboardMode, .resize].contains(action) && !action.repeats { self.setPanel(.keys) }
            self.perform(action)
        }
        return p
    }

    /// Panels take the theme's colours when created; after a theme switch they are rebuilt lazily.
    /// `includingOpen` also replaces the panel on screen (light/dark switch while it is open).
    private func rebuildPanelsForTheme(includingOpen: Bool = false) {
        var replacedOpen = false
        /// Removes a built panel so the next use creates it again with the new theme.
        func drop(_ v: UIView?) -> Bool {
            guard let v, v.isHidden || includingOpen else { return false }
            if !v.isHidden { replacedOpen = true }
            v.removeFromSuperview()
            return true
        }
        if drop(textEditPanelIfLoaded) { textEditPanelIfLoaded = nil }
        if drop(allActionsPanelIfLoaded) { allActionsPanelIfLoaded = nil }
        if drop(wordStylePanelIfLoaded) { wordStylePanelIfLoaded = nil }
        if drop(themePanelIfLoaded) { themePanelIfLoaded = nil }
        if drop(keyboardModePanelIfLoaded) { keyboardModePanelIfLoaded = nil }
        if drop(voicePanelIfLoaded) { voicePanelIfLoaded = nil }
        if replacedOpen { setPanel(panel) }
    }

    private var toast: UILabel?

    /// Short message pill over the top of the keys; fades out after ~1.6 s.
    private func showToast(_ text: String) {
        toast?.removeFromSuperview()
        let t = PaddedLabel()
        t.text = text
        t.font = .systemFont(ofSize: 15, weight: .medium)
        t.textColor = keyboardView.theme.label
        t.backgroundColor = keyboardView.theme.specialKey
        t.layer.cornerRadius = 16
        t.layer.cornerCurve = .continuous
        t.clipsToBounds = true
        t.isUserInteractionEnabled = false
        t.sizeToFit()
        t.center = CGPoint(x: view.bounds.midX, y: keyboardView.frame.minY + 30)
        t.alpha = 0
        view.addSubview(t)
        toast = t
        UIView.animate(withDuration: 0.15) { t.alpha = 1 }
        UIView.animate(withDuration: 0.3, delay: 1.6, options: []) { t.alpha = 0 } completion: { _ in t.removeFromSuperview() }
    }

    /// Opens the Tippwerk app via its URL scheme. Walks the responder chain first (App-Store-safe),
    /// then falls back to `extensionContext?.open(_:)`.
    private func openContainerApp(_ url: URL = URL(string: "tippwerk://settings")!) {
        let selector = sel_registerName("openURL:options:completionHandler:")
        typealias Open = @convention(c) (AnyObject, Selector, URL, NSDictionary, ((Bool) -> Void)?) -> Void
        var responder: UIResponder? = self
        while let r = responder {
            if r is UIApplication, r.responds(to: selector), let imp = r.method(for: selector) {
                unsafeBitCast(imp, to: Open.self)(r, selector, url, NSDictionary(), { ok in
                    log.info("open settings: \(ok, privacy: .public)")
                })
                return
            }
            responder = r.next
        }
        extensionContext?.open(url) { ok in log.info("open settings via context: \(ok, privacy: .public)") }
    }

    private func textEdit(_ c: TextEditPanel.Command) {
        let proxy = textDocumentProxy
        let before = proxy.documentContextBeforeInput ?? ""
        let after = proxy.documentContextAfterInput ?? ""
        func move(_ n: Int) { if n != 0 { proxy.adjustTextPosition(byCharacterOffset: n) } }
        switch c {
        case .left: move(-1)
        case .right: move(after.isEmpty ? 0 : 1)
        case .wordLeft: move(-InputLogic.wordChunk(endOf: before).utf16.count)
        case .wordRight: move(InputLogic.wordChunk(startOf: after).utf16.count)
        case .lineStart: move(-(before.split(separator: "\n", omittingEmptySubsequences: false).last.map { String($0).utf16.count } ?? 0))
        case .lineEnd: move(after.split(separator: "\n", omittingEmptySubsequences: false).first.map { String($0).utf16.count } ?? 0)
        case .up, .down:
            // Same column in the previous / next line. Apps often only report the text up to the
            // current paragraph's end, so the move crosses the line break first and then reads
            // the next line from the refreshed context.
            let current = before.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            let column = current.count
            if c == .up {
                let linesBefore = before.split(separator: "\n", omittingEmptySubsequences: false)
                if linesBefore.count >= 2 {
                    let prev = String(linesBefore[linesBefore.count - 2])
                    let keep = String(prev.prefix(column))
                    move(-(current.utf16.count + 1 + prev.utf16.count - keep.utf16.count))
                } else {
                    move(-(current.utf16.count + 1))
                    afterContextUpdate { [weak self] in
                        guard let self else { return }
                        let b = self.textDocumentProxy.documentContextBeforeInput ?? ""
                        let prev = b.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
                        let keep = String(prev.prefix(column))
                        move(-(prev.utf16.count - keep.utf16.count))
                        self.render()
                    }
                }
            } else {
                let linesAfter = after.split(separator: "\n", omittingEmptySubsequences: false)
                if linesAfter.count >= 2 {
                    let rest = String(linesAfter[0]), next = String(linesAfter[1])
                    move(rest.utf16.count + 1 + String(next.prefix(column)).utf16.count)
                } else {
                    move(after.utf16.count + 1)
                    afterContextUpdate { [weak self] in
                        guard let self else { return }
                        let a = self.textDocumentProxy.documentContextAfterInput ?? ""
                        let next = a.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
                        move(String(next.prefix(column)).utf16.count)
                        self.render()
                    }
                }
            }
        case .textStart: moveToDocumentEdge(forward: false)
        case .textEnd: moveToDocumentEdge(forward: true)
        case .copy, .cut:
            guard hasFullAccess, let sel = proxy.selectedText, !sel.isEmpty else { return }
            UIPasteboard.general.string = sel
            handledPasteboardChange = UIPasteboard.general.changeCount
            cachedPasteEligible = false
            if c == .cut { beginEdit(.other); proxy.deleteBackward(); logic.onExternalChange(in: document) }
        case .delete:
            beginEdit(.deleting)
            logic.onDelete(in: document)
        }
        render()
    }

    /// The proxy's context is refreshed asynchronously after `adjustTextPosition`.
    private func afterContextUpdate(_ work: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: work)
    }

    /// Jumps to the start / end of the whole text. The context only reaches the current
    /// paragraph in many apps, so this hops paragraph by paragraph until the cursor stops moving.
    private func moveToDocumentEdge(forward: Bool, hops: Int = 0) {
        let proxy = textDocumentProxy
        let before = proxy.documentContextBeforeInput ?? "", after = proxy.documentContextAfterInput ?? ""
        let n = forward ? after.utf16.count : before.utf16.count
        // At a paragraph edge: step over the line break (a no-op at the real end).
        proxy.adjustTextPosition(byCharacterOffset: forward ? max(n, 1) : -max(n, 1))
        guard hops < 500 else { render(); return }
        afterContextUpdate { [weak self] in
            guard let self else { return }
            let b = proxy.documentContextBeforeInput ?? "", a = proxy.documentContextAfterInput ?? ""
            if b == before && a == after { self.render(); return }   // didn't move: done
            self.moveToDocumentEdge(forward: forward, hops: hops + 1)
        }
    }

    // MARK: Swipe typing

    private var gestureTypingSetting = true

    /// Off in literal fields (email, URL, passwords) and on the emoji search.
    private func updateGestureTyping() {
        keyboardView.gestureTypingEnabled = gestureTypingSetting && !logic.traits.isLiteralField && panel != .emojiSearch
    }

    // MARK: Emoji suggestions

    private var emojiSuggestionsEnabled = true
    /// Per language, built in the background on first use (gemoji / emoji_i18n names).
    private var emojiShortcuts: [Language: [String: String]] = [:]
    private var loadingEmojiShortcuts = Set<Language>()

    private func updateEmojiShortcuts() {
        guard emojiSuggestionsEnabled else {
            logic.emojiShortcut = nil
            logic.emojiMatch = nil
            return
        }
        let lang = language
        let langCode = lang.rawValue
        if let map = emojiShortcuts[lang] {
            logic.emojiShortcut = { map[$0] }
            logic.emojiMatch = { words, allowSingle in
                EmojiShortcuts.match(trailingWords: words, language: langCode, wordMap: map, allowSingleWord: allowSingle)
            }
            return
        }
        // Phrases & mood words work immediately with 0 ms latency even while the CLDR/gemoji map loads.
        logic.emojiShortcut = nil
        logic.emojiMatch = { words, allowSingle in
            EmojiShortcuts.match(trailingWords: words, language: langCode, wordMap: [:], allowSingleWord: allowSingle)
        }
        // Wait until the first frame is on screen so opening animation never competes with disk I/O.
        guard hasAppeared, !loadingEmojiShortcuts.contains(lang) else { return }
        loadingEmojiShortcuts.insert(lang)
        let resourceURL: URL? = lang == .en
            ? Bundle.main.url(forResource: "gemoji", withExtension: "json")
            : Bundle.main.url(forResource: "emoji_keywords_\(lang.rawValue)", withExtension: "json")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let map: [String: String]
            if let resourceURL {
                map = EmojiShortcuts.loadCached(language: lang.rawValue, resourceURL: resourceURL)
            } else {
                map = [:]
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.emojiShortcuts[lang] = map
                self.loadingEmojiShortcuts.remove(lang)
                if self.language == lang { self.updateEmojiShortcuts() }
            }
        }
    }

    private func applyLanguage() {
        saveLearnedWords()
        let personalWords = KeyboardSettings.personalWords(for: language.rawValue)
        let shortcuts = KeyboardSettings.personalShortcuts(for: language.rawValue)
        openUserHistories()
        strip.quotes = switch language.rawValue {
        case "de": ("„", "“")
        case "fr": ("« ", " »")
        case "ru", "es", "it": ("«", "»")
        default: ("“", "”")
        }
        logic.smartQuotes = strip.quotes
        // The language's spelling help (rules that don't apply to it are off).
        let rule = { (r: SpellingRule) in KeyboardSettings.spellingRule(r, for: self.language.rawValue) }
        let spellingRules = SpellingRules(umlautDigraphs: rule(.umlautDigraphs), eszett: rule(.eszett),
                                          keepTypedAccents: rule(.keepTypedAccents),
                                          accentFixBeatsSecondary: rule(.accentFixBeatsSecondary))
        let enabled = enabledLanguages
        // Multilingual bucket: only languages in it suggest each other's words.
        let bucket = KeyboardSettings.multilingualBucket
        let secondary = bucket.contains(language.rawValue)
            ? dictionaries.filter { $0.key != language && enabled.contains($0.key) && bucket.contains($0.key.rawValue) }
                .flatMap { [$0.value] + (extraDictionaries[$0.key] ?? []) } : []
        let checkerLocale = language.checkerLocale
        let swipeExtraURL: URL? = (language == .de)
            ? Bundle.main.url(forResource: "de_modern_swipe", withExtension: "txt")
            : nil
        let curUserHistory = userHistories[language]
        let curPrimary = dictionaries[language]
        let curSupplement = supplementDictionaries[language]
        let curExtras = extraDictionaries[language] ?? []
        let spellChecker = engineSpellChecker
        engine.async { [suggester] in
            suggester.personalWords = personalWords
            suggester.shortcuts = shortcuts
            suggester.userHistory = curUserHistory
            suggester.clearRecentWords()
            suggester.primary = curPrimary
            suggester.supplement = curSupplement
            suggester.supplementSwipeURL = swipeExtraURL
            suggester.extras = curExtras
            suggester.spellingRules = spellingRules
            suggester.secondary = secondary
            suggester.systemValidWord = { word in spellChecker.isValid(word, locale: checkerLocale) }
            suggester.systemGuesses = { word in spellChecker.guesses(for: word, locale: checkerLocale) }
        }
        keyboardView.languageNames = enabled.map(\.displayName)
        keyboardView.currentLanguage = enabled.firstIndex(of: language) ?? 0
        // The language on the space bar.
        updateSpaceLabel()
        updateEmojiShortcuts()
        if hasAppeared {
            updateLanguageModel()
            if neuralSwipeDecoder != nil {
                scheduleGesturePrewarm()
            }
        }
    }

    /// Reference to the loaded neural swipe decoder for lock-free off-engine trie prewarming.
    private var neuralSwipeDecoder: NeuralSwipeDecoder?

    /// Loads the bundled CoreML neural swipe encoder once on a P-core (.userInitiated) and
    /// immediately pre-maps the active `.ktrie` disk caches on the same background thread so
    /// the very first swipe has zero cold-start stall.
    private func loadNeuralSwipeIfNeeded() {
        guard gestureTypingSetting, !neuralSwipeLoaded,
              let url = Bundle.main.url(forResource: "TippwerkSwipe", withExtension: "mlmodelc")
                ?? Bundle.main.url(forResource: "TippwerkSwipe", withExtension: "mlpackage") else { return }
        neuralSwipeLoaded = true
        let kb = logic.keyboard
        let lang = language
        let primaryPath = dictionaries[lang]?.filePath
            ?? ImportedFiles.existing(.dictionary, language: lang.rawValue)?.path
            ?? Bundle.main.path(forResource: "main_\(lang.rawValue)", ofType: "dict")
        let extraURL: URL? = (lang == .de)
            ? Bundle.main.url(forResource: "de_modern_swipe", withExtension: "txt")
            : nil
        let bilingual = KeyboardSettings.bool(.gestureMultilingual, default: true)
        let bucket = KeyboardSettings.multilingualBucket
        let secondarySpecs: [(path: String, locale: String)] = (bilingual && bucket.contains(lang.rawValue))
            ? enabledLanguages.filter { $0 != lang && bucket.contains($0.rawValue) }.compactMap { sec in
                guard let p = dictionaries[sec]?.filePath
                    ?? ImportedFiles.existing(.dictionary, language: sec.rawValue)?.path
                    ?? Bundle.main.path(forResource: "main_\(sec.rawValue)", ofType: "dict") else { return nil }
                return (p, sec.locale)
            }
            : []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let start = Date()
            guard let decoder = NeuralSwipeDecoder(modelURL: url, computeUnits: .cpuOnly) else { return }
            // Map/build the primary & secondary `.ktrie` right here before handing off to `engine`,
            // eliminating the extra main-thread hop and making swipe #1 instant.
            if let kb {
                if let primaryPath {
                    decoder.prewarmFile(path: primaryPath, locale: lang.locale, keyboard: kb,
                                        extraWordsURL: extraURL)
                }
                for sec in secondarySpecs {
                    decoder.prewarmFile(path: sec.path, locale: sec.locale, keyboard: kb,
                                        minProb: 45, maxWords: 35_000)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.neuralSwipeDecoder = decoder
                self.engine.async { [suggester = self.suggester] in suggester.neuralSwipe = decoder }
                let ms = Int(Date().timeIntervalSince(start) * 1000), mb = Self.footprintMB()
                log.info("Neural swipe loaded & prewarmed in \(ms) ms, footprint \(mb) MB")
                self.recordMemory("Neural swipe loaded")
                if kb == nil || self.logic.keyboard !== kb {
                    self.scheduleGesturePrewarm()
                }
            }
        }
    }

    /// Pre-builds the static dictionary swipe tries on a dedicated background thread (0 ms
    /// contention on `engine`!), sharing clean OS mmap pages and caching by file path.
    private var pendingPrewarm: DispatchWorkItem?
    private func scheduleGesturePrewarm() {
        pendingPrewarm?.cancel()
        guard hasAppeared, gestureTypingSetting, let kb = logic.keyboard,
              let decoder = neuralSwipeDecoder else { return }
        let lang = language
        let primaryPath = dictionaries[lang]?.filePath
            ?? ImportedFiles.existing(.dictionary, language: lang.rawValue)?.path
            ?? Bundle.main.path(forResource: "main_\(lang.rawValue)", ofType: "dict")
        let extraURL: URL? = (lang == .de)
            ? Bundle.main.url(forResource: "de_modern_swipe", withExtension: "txt")
            : nil
        let bilingual = KeyboardSettings.bool(.gestureMultilingual, default: true)
        let bucket = KeyboardSettings.multilingualBucket
        let secondarySpecs: [(path: String, locale: String)] = (bilingual && bucket.contains(lang.rawValue))
            ? enabledLanguages.filter { $0 != lang && bucket.contains($0.rawValue) }.compactMap { sec in
                guard let p = dictionaries[sec]?.filePath
                    ?? ImportedFiles.existing(.dictionary, language: sec.rawValue)?.path
                    ?? Bundle.main.path(forResource: "main_\(sec.rawValue)", ofType: "dict") else { return nil }
                return (p, sec.locale)
            }
            : []
        let item = DispatchWorkItem {
            DispatchQueue.global(qos: .userInitiated).async {
                if let primaryPath {
                    decoder.prewarmFile(path: primaryPath, locale: lang.locale, keyboard: kb,
                                        extraWordsURL: extraURL)
                }
                for sec in secondarySpecs {
                    decoder.prewarmFile(path: sec.path, locale: sec.locale, keyboard: kb,
                                        minProb: 45, maxWords: 35_000)
                }
            }
        }
        pendingPrewarm = item
        DispatchQueue.main.async(execute: item)
    }

    /// Loads the current language's transformer LM in the background and drops any other one.
    private func updateLanguageModel() {
        let lang = language
        guard transformerEnabled,
              let path = ImportedFiles.existing(.model, language: lang.rawValue)?.path
                ?? lang.modelFile.flatMap({ Bundle.main.path(forResource: $0, ofType: "gguf") }) else {
            languageModel = nil
            engine.async { [suggester] in suggester.languageModel = nil }
            return
        }
        if let current = languageModel, current.language == lang {
            let lm = timedLM(current.model)
            engine.async { [suggester] in suggester.languageModel = lm }
            return
        }
        languageModel = nil
        engine.async { [suggester] in suggester.languageModel = nil }
        guard loadingModelFor != lang else { return }
        loadingModelFor = lang
        lmWaitExpired = false
        DispatchQueue.main.asyncAfter(deadline: .now() + lmWaitLimit) { [weak self] in
            guard let self, self.loadingModelFor == lang else { return }
            self.lmWaitExpired = true
            self.render()
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let start = Date()
            let model = TransformerLM(path: path)
            DispatchQueue.main.async {
                guard let self else { return }
                self.loadingModelFor = nil
                guard let model, self.language == lang, self.transformerEnabled else {
                    if self.language != lang { self.updateLanguageModel() } else { self.render() }
                    return
                }
                self.languageModel = (lang, model)
                let timed = self.timedLM(model)
                self.engine.async { [suggester = self.suggester] in suggester.languageModel = timed }
                let ms = Int(Date().timeIntervalSince(start) * 1000), mb = Self.footprintMB()
                self.lmLoad = (lang.rawValue, ms)
                log.info("LM \(lang.rawValue, privacy: .public) loaded in \(ms) ms, footprint \(mb) MB")
                KeyboardSettings.defaults.set("LM \(lang.rawValue) \(ms) ms, footprint \(mb) MB, \(Date())", forKey: "diagnostics")
                self.recordMemory("LM \(lang.rawValue) loaded")
                self.logic.refreshSuggestions(in: self.document)
            }
        }
    }

    static func footprintMB() -> Int { memory().footprint }

    /// Last language model load (language, ms), for the performance page.
    private var lmLoad: (lang: String, ms: Int)?

    /// Suggestion timing (PerfStats) lives in the App Group, so it adds up across keyboard
    /// processes; re-read off the main thread on appearance (unpacking up to 16k NSNumbers).
    private var perfStatsEpoch = 0
    private func loadPerfStats() {
        perfStatsEpoch += 1
        let epoch = perfStatsEpoch
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let d = KeyboardSettings.defaults.dictionary(forKey: KeyboardSettings.perfStatsKey) ?? [:]
            let perf = PerfStats(dictionary: d)
            DispatchQueue.main.async {
                guard let self, self.perfStatsEpoch == epoch else { return }
                self.logic.perf = perf
                if let current = self.languageModel {
                    let lm = self.timedLM(current.model)
                    self.engine.async { [suggester = self.suggester] in suggester.languageModel = lm }
                }
            }
        }
    }

    /// The model as the suggester gets it: timed for the performance page.
    private func timedLM(_ model: TransformerLM) -> ContextLanguageModel {
        logic.perf.map { TimedLanguageModel(model, perf: $0) } ?? model
    }

    private func savePerfStats() {
        guard hasFullAccess, let perf = logic.perf else { return }
        let lmLoaded = languageModel != nil
        let lmLoad = self.lmLoad
        DispatchQueue.global(qos: .utility).async {
            var d = perf.dictionary
            let m = Self.memory()
            d["footprint"] = m.footprint
            d["peak"] = m.peak
            d["available"] = m.available
            d["lmLoaded"] = lmLoaded
            if let lmLoad { d["lmLoadMs"] = lmLoad.ms; d["lmLang"] = lmLoad.lang }
            var sys = utsname()
            uname(&sys)
            d["device"] = withUnsafeBytes(of: &sys.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            d["updated"] = Date().timeIntervalSince1970
            KeyboardSettings.defaults.set(d, forKey: KeyboardSettings.perfStatsKey)
        }
    }

    /// Current and peak footprint (what jetsam counts) and the headroom left before iOS kills
    /// the extension (footprint + available = the extension's limit), in MB.
    static func memory() -> (footprint: Int, peak: Int, available: Int) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (-1, -1, -1) }
        return (Int(info.phys_footprint / 1_048_576), Int(info.ledger_phys_footprint_peak / 1_048_576),
                Int(os_proc_available_memory() / 1_048_576))
    }

    /// The debug logs below write to the shared defaults (and keep swiped words on disk), so
    /// only in debug builds or with developer mode on in the app. Read when the keyboard appears.
    private static var debugLogging: Bool = {
        #if DEBUG
        true
        #else
        KeyboardSettings.defaults.bool(forKey: KeyboardSettings.debugLoggingKey)
        #endif
    }()
    private static func updateDebugLogging() {
        #if !DEBUG
        let defaults = KeyboardSettings.defaults
        debugLogging = defaults.bool(forKey: KeyboardSettings.debugLoggingKey)
        // Logs from before (swiped words) don't stay on disk once developer mode is off.
        if !debugLogging {
            for key in ["debugHeight", "debugGestures", "memoryLog"] where defaults.object(forKey: key) != nil {
                defaults.removeObject(forKey: key)
            }
        }
        #endif
    }

    /// Debugging aid: memory at notable moments (App Group key "memoryLog", last 60 entries).
    func recordMemory(_ label: @autoclosure () -> String) {
        guard Self.debugLogging else { return }
        let label = label()
        let m = Self.memory()
        let key = "memoryLog"
        var list = KeyboardSettings.defaults.stringArray(forKey: key) ?? []
        let ms = Int(Date().timeIntervalSince(Self.processStart) * 1000)
        list.append("\(ms) ms \(label): \(m.footprint) MB (peak \(m.peak)), free \(m.available) MB")
        KeyboardSettings.defaults.set(Array(list.suffix(60)), forKey: key)
    }

    private var lastDictationMemWarnLog = Date.distantPast

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        recordMemory("MEMORY WARNING")
        if panel == .voice || SpeechModel.shared.isLoaded {
            let now = Date()
            if now.timeIntervalSince(lastDictationMemWarnLog) >= 5 {
                lastDictationMemWarnLog = now
                Dictation.log("keyboard memory warning")
            }
        }
        if panel != .voice {
            localDictation.tearDownCapture()
            SpeechModel.shared.unload()
        }
        if panel != .emoji && panel != .emojiSearch { EmojiCatalog.release() }
        emojiShortcuts.removeAll()
        withEngine {
            suggester.neuralSwipe?.clearCache()
        }
        if Self.footprintMB() > 100 {
            languageModel = nil
            withEngine { suggester.languageModel = nil }
        }
    }

    /// Starts/stops the opt-in typing log (needs Full Access: it writes into the App Group).
    private func configureTypingRecorder() {
        guard hasFullAccess, KeyboardSettings.bool(.typingLog, default: false),
              let dir = KeyboardSettings.typingLogDirectory else {
            if typingRecorder != nil { typingRecorder?.flush(wait: true); typingRecorder = nil; logic.recorder = nil }
            return
        }
        let recorder = typingRecorder ?? TypingRecorder(directory: dir)
        typingRecorder = recorder
        recorder.language = language.rawValue
        let p = textDocumentProxy
        recorder.beginSession(info: ["kbType": (p.keyboardType ?? .default).rawValue,
                                     "autocorrect": logic.traits.autocorrect,
                                     "autocap": (p.autocapitalizationType ?? .sentences).rawValue,
                                     "scale": Double(UIScreen.main.scale)])
        logic.recorder = recorder
        applyTraits()
    }

    private func applyTraits() {
        let p = textDocumentProxy
        var traits = FieldTraits()
        switch p.autocapitalizationType ?? .sentences {
        case .none: traits.autocapitalization = .none
        case .words: traits.autocapitalization = .words
        case .allCharacters: traits.autocapitalization = .allCharacters
        default: traits.autocapitalization = .sentences
        }
        traits.autocorrect = p.autocorrectionType != .no
        switch p.keyboardType ?? .default {
        case .emailAddress, .URL, .webSearch, .twitter, .asciiCapable:
            traits.isLiteralField = p.keyboardType == .emailAddress || p.keyboardType == .URL
            traits.isSearchField = p.keyboardType == .webSearch
        default: break
        }
        if p.isSecureTextEntry == true || p.textContentType == .password || p.textContentType == .newPassword
            || p.textContentType == .username || p.textContentType == .emailAddress || p.textContentType == .URL
            || p.textContentType == .oneTimeCode {
            traits.isLiteralField = true
        }
        if traits != logic.traits {
            logic.traits = traits
            logic.refreshShift(in: document)
        }
        let kt = p.keyboardType ?? .default
        typingRecorder?.paused = traits.isLiteralField
            || [.numberPad, .asciiCapableNumberPad, .decimalPad, .phonePad, .namePhonePad].contains(kt)
        if kt != lastKeyboardType {
            lastKeyboardType = kt
            let pad: Layouts.NumberPad?
            switch kt {
            case .numberPad, .asciiCapableNumberPad: pad = .number
            case .decimalPad: pad = .decimal
            case .phonePad: pad = .phone
            default: pad = nil
            }
            numberPad = pad
            page = kt == .numbersAndPunctuation ? .symbols : .letters
            rebuildLayout()
        }
        updateReturnKey()
        updateGestureTyping()
    }

    /// Glyph on the return key, as in iOS 26's UIKBRenderFactory.returnKeyImageNameForKey:.
    private func returnKeySymbol(_ t: UIReturnKeyType) -> String {
        switch t {
        case .go, .join, .route: return "arrow.forward"
        case .next, .continue: return "chevron.forward"
        case .google, .yahoo, .search: return "magnifyingglass"
        case .send: return "arrow.up"
        case .done: return "checkmark"
        case .emergencyCall: return "phone"
        default: return "return"
        }
    }

    /// The return key's name for VoiceOver.
    private func returnKeyTitle(_ t: UIReturnKeyType) -> String {
        switch t {
        case .go: return String(localized: "Go")
        case .join: return String(localized: "Join")
        case .route: return String(localized: "Route")
        case .next: return String(localized: "Next")
        case .continue: return String(localized: "Continue")
        case .google, .yahoo, .search: return String(localized: "Search")
        case .send: return String(localized: "Send")
        case .done: return String(localized: "Done")
        case .emergencyCall: return String(localized: "Emergency call")
        default: return String(localized: "Return")
        }
    }

    /// Return key types the system keyboard draws blue (UIKBRenderFactory.useBlueThemingForKey:).
    private static let blueReturnKeyTypes: Set<UIReturnKeyType> = [.go, .google, .join, .route, .search, .send, .yahoo, .done, .emergencyCall]

    private struct BuiltLayoutKey: Equatable {
        let width: Int
        let page: LayoutPage
        let numberPad: Layouts.NumberPad?
        let language: Language
        let letterLayoutId: String?
        let moreKeySources: [String]
        let otherLanguages: [String]
        let showsNumberRow: Bool
        let compactNumberRow: Bool
        let quickPeriod: Bool
        let actionKey: SuggestionStripView.Action
        let splitGap: Int
        let rowHeight: Int
        let globe: Bool
        let isDraggingSize: Bool
    }
    private var lastBuiltLayoutKey: BuiltLayoutKey?

    private func rebuildLayout() {
        if isApplyingSettings {
            needsLayoutRebuild = true
            return
        }
        let width = keyboardView.bounds.width > 0 ? keyboardView.bounds.width : view.bounds.width
        guard width > 0 else { return }
        let globe = needsInputModeSwitchKey
        let others = enabledLanguages.filter { $0 != language }.map(\.rawValue)
        let letterLayoutId = KeyboardSettings.letterLayout(language.rawValue)
        let moreSources = KeyboardSettings.moreKeySources
        let splitGap = size.split && !(page == .letters && numberPad != nil) ? Double(width) * size.splitGap : 0
        let builtKey = BuiltLayoutKey(
            width: Int((width * 10).rounded()),
            page: page,
            numberPad: numberPad,
            language: language,
            letterLayoutId: letterLayoutId,
            moreKeySources: moreSources,
            otherLanguages: others,
            showsNumberRow: showsNumberRow,
            compactNumberRow: compactNumberRow,
            quickPeriod: quickPeriod,
            actionKey: actionKey,
            splitGap: Int((splitGap * 10).rounded()),
            rowHeight: Int((rowHeight * 10).rounded()),
            globe: globe,
            isDraggingSize: isDraggingSize
        )
        guard builtKey != lastBuiltLayoutKey else { return }
        lastBuiltLayoutKey = builtKey
        var layout: KeyboardLayout
        switch page {
        case .letters:
            if let pad = numberPad {
                layout = Layouts.numberPad(pad, decimalSeparator: Locale.current.decimalSeparator ?? ",")
                break
            }
            let letters = Layouts.letters(language: language.rawValue, layoutId: letterLayoutId, showGlobe: globe)
                .withMoreKeys(moreSources.compactMap(Layouts.MoreKeySource.init), otherLanguages: others,
                              hasNumberRow: showsNumberRow)
            layout = showsNumberRow ? letters.withNumberRow(compact: compactNumberRow) : letters
            if quickPeriod { layout = layout.withQuickPeriod() }
        case .symbols: layout = Layouts.symbols(showGlobe: globe)
        case .symbolsShift: layout = Layouts.symbolsShift(showGlobe: globe)
        }
        if actionKey != .emoji { layout = layout.replacing(.emoji, with: .quickAction) }
        // Pages with fewer row units get taller rows, so the keyboard keeps its height.
        let rh = Double(rowHeight) * keysRowUnits / layout.rowUnits
        let placed = PlacedLayout.place(layout, width: Double(width), rowHeight: rh,
                                        topPadding: Double(keysTopPadding), bottomPadding: Double(keysBottomPadding),
                                        splitGap: splitGap)
        keyboardView.placed = placed
        keyboardView.isLettersPage = page == .letters && numberPad == nil
        // While a resize handle is dragged, the native geometry is built once at the end.
        if page == .letters && numberPad == nil && !isDraggingSize {
            logic.keyboard = placed.makeGeometry(scale: Double(UIScreen.main.scale))
            logic.touchOrientation = width > keysHeight * 2.2 ? "landscape" : "portrait"
            scheduleGesturePrewarm()
        }
    }

    /// Custom themes as last applied: edits in the app (same id) or a changed list re-theme the keyboard.
    private var appliedCustomThemes: String?
    private func customThemesJSON() -> String? {
        KeyboardSettings.defaults.string(forKey: KeyboardSettings.Key.customThemes.rawValue)
    }

    private func applyTheme() {
        Theme.preset = KeyboardSettings.defaults.string(forKey: KeyboardSettings.Key.theme.rawValue) ?? ThemeInfo.defaultId
        appliedCustomThemes = customThemesJSON()
        if view.overrideUserInterfaceStyle != .unspecified { view.overrideUserInterfaceStyle = .unspecified }
        let theme = Theme.current(for: traitCollection)
        keyboardView.theme = theme
        strip.theme = theme
        emojiView?.theme = theme
        emojiBarIfLoaded?.theme = theme
        // Transparent: the system keyboard backdrop (also behind the globe/mic bar) shows through,
        // so there are no differently coloured bands above/below our keys.
        view.backgroundColor = .clear
        (view as? UIInputView)?.backgroundColor = .clear
    }

    private var lastBoostSuggestions: SuggestedWords?
    private var lastBoostEnabled = false
    private var cachedKeyBoost: [String: Double] = [:]

    private func render(contextBefore providedContext: String? = nil) {
        keyboardView.shift = panel == .emojiSearch ? .off : logic.shift
        let holdPredictions = loadingModelFor != nil && !lmWaitExpired && logic.suggestions.isPrediction
        var shown = holdPredictions ? .empty : logic.suggestions
        shown.restorable = logic.suggestions.restorable
        strip.update(shown)
        let boostOn = panel == .keys && page == .letters && numberPad == nil && logic.wordStyle == nil
        if boostOn != lastBoostEnabled || (boostOn && logic.suggestions != lastBoostSuggestions) {
            lastBoostEnabled = boostOn
            lastBoostSuggestions = boostOn ? logic.suggestions : nil
            cachedKeyBoost = boostOn ? logic.suggestions.nextLetterWeights() : [:]
            keyboardView.keyBoost = cachedKeyBoost
        }
        // Reuse InputLogic's already-fetched contextBefore when available (saves 1 synchronous XPC
        // roundtrip per keystroke!).
        let ctxBefore = providedContext ?? document.contextBefore
        if !deferPasteboardCheck {
            strip.setPasteVisible(shouldOfferPaste())
        }
        strip.setAutoFill(shouldOfferAutoFill(contextBefore: ctxBefore))
        strip.setActionEnabled(.undo, document.canUndo)
        strip.setActionEnabled(.redo, document.canRedo)
        expectedContextBefore = ctxBefore
    }

    /// Third-party keyboards can't show iOS's AutoFill bar (passwords, 2FA codes, cards): while
    /// an AutoFill field is still empty, offer a chip that switches to the next keyboard (Apple's).
    private func shouldOfferAutoFill(contextBefore: String?) -> SuggestionStripView.AutoFillKind? {
        guard panel == .keys,
              logic.suggestions.typedWord.isEmpty, logic.suggestions.restorable == nil,
              contextBefore?.contains(where: { !$0.isWhitespace && !$0.isNewline }) != true,
              document.contextAfter?.contains(where: { !$0.isWhitespace && !$0.isNewline }) != true else { return nil }
        let p = textDocumentProxy
        let ct: UITextContentType? = p.textContentType ?? nil
        switch ct {
        case .username, .password, .newPassword: return .passwords
        case .oneTimeCode, .emailAddress: return .autoFill
        case .creditCardNumber: return .creditCard
        case nil:
            // Web login fields (e.g. Safari without autocomplete="username") often leave
            // textContentType nil while turning off both autocorrect and auto-caps.
            let kt = p.keyboardType ?? .default
            let ret = p.returnKeyType ?? .default
            let cap = p.autocapitalizationType ?? .sentences
            let ac = p.autocorrectionType ?? .default
            let isLoginLikeKeyboard = kt == .default || kt == .emailAddress || kt == .asciiCapable
            let isSearchReturn = ret == .search || ret == .google || ret == .yahoo
            if cap == .none, ac == .no, isLoginLikeKeyboard, !isSearchReturn {
                return .autoFill
            }
            return nil
        default: return nil
        }
    }

    // MARK: - Clipboard

    /// Pasteboard changeCount that was already pasted or typed over; no chip for it any more.
    /// Kept in memory; written to the defaults only when it changes (it is set on every key).
    private var handledPasteboardChange: Int {
        get { handledPasteboardChangeCache }
        set {
            guard newValue != handledPasteboardChangeCache else { return }
            handledPasteboardChangeCache = newValue
            UserDefaults.standard.set(newValue, forKey: "handledPasteboardChange")
        }
    }
    private lazy var handledPasteboardChangeCache = UserDefaults.standard.integer(forKey: "handledPasteboardChange")
    /// The changeCount the last render saw (nil without Full Access).
    private var lastPasteboardChange: Int?

    /// Typing over the clipboard: no chip for it any more. Uses the count the last render read
    /// instead of asking the pasteboard again on every key.
    private func markPasteboardTypedOver() {
        if let change = lastPasteboardChange { handledPasteboardChange = change }
        cachedPasteEligible = false
    }
    /// Cached per keyboard appearance so space/punctuation never blocks on `pasteboardd` XPC.
    private var cachedPasteEligible: Bool?
    /// When we first saw the current clipboard content; the chip disappears after a while like the system one.
    private var pasteboardSeen: (change: Int, at: Date)?
    private let pasteChipLifetime: TimeInterval = 5 * 60

    /// Uses only `changeCount`/`hasStrings`, which don't read the content (no "pasted from" banner).
    /// Reading the pasteboard at all requires "Allow Full Access".
    private func shouldOfferPaste(refresh: Bool = false) -> Bool {
        // Check cheap local state before crossing XPC to pasteboardd on every letter typed.
        guard hasFullAccess, logic.suggestions.typedWord.isEmpty, logic.suggestions.restorable == nil else { return false }
        if !refresh, let cached = cachedPasteEligible {
            if !cached { return false }
            if let seen = pasteboardSeen, Date().timeIntervalSince(seen.at) >= pasteChipLifetime {
                cachedPasteEligible = false
                return false
            }
            return true
        }
        let pb = UIPasteboard.general
        let change = pb.changeCount
        lastPasteboardChange = change
        guard change != handledPasteboardChange, pb.hasStrings || pb.hasURLs else {
            cachedPasteEligible = false
            return false
        }
        if pasteboardSeen?.change != change { pasteboardSeen = (change, Date()) }
        let eligible = pasteboardSeen.map { Date().timeIntervalSince($0.at) < pasteChipLifetime } ?? false
        cachedPasteEligible = eligible
        return eligible
    }

    private func insertPasted(_ text: String) {
        handledPasteboardChange = UIPasteboard.general.changeCount
        cachedPasteEligible = false
        guard !text.isEmpty else { render(); return }
        beginEdit(.other)
        logic.onText(text, in: document)
        render(contextBefore: logic.lastContextBefore)
    }


    // MARK: - KeyboardViewDelegate

    /// Keys while searching emoji edit the query, not the document.
    private func handleSearchKey(_ key: KeySpec) {
        switch key.action {
        case .character(let s): emojiBar.type(s)
        case .space: emojiBar.type(" ")
        case .delete: emojiBar.deleteBackward()
        case .enter: setPanel(.keys)      // like iOS: return ends the search, back to the letters
        case .emoji: setPanel(.emoji)
        case .symbols: page = .symbols; rebuildLayout()
        case .symbolsShift: page = .symbolsShift; rebuildLayout()
        case .alphabet: numberPad = nil; page = .letters; rebuildLayout()
        case .shift: break
        case .nextKeyboard: advanceToNextInputMode()
        case .quickAction: break
        }
    }

    func keyboardView(_ view: KeyboardView, didTap key: KeySpec, at point: CGPoint) {
        if panel == .emojiSearch { handleSearchKey(key); return }
        strip.dismissBlockBanner()
        let scale = UIScreen.main.scale
        switch key.action {
        case .character(let s) where s.first.map(InputLogic.isWordCharacter) == true: beginEdit(.typing)
        case .delete: beginEdit(.deleting)
        case .shift, .symbols, .symbolsShift, .alphabet, .emoji, .nextKeyboard, .quickAction: break
        default: beginEdit(.other)
        }
        switch key.action {
        case .character(let s):
            markPasteboardTypedOver()
            logic.onCharacter(s, x: Int32(point.x * scale), y: Int32(point.y * scale), in: document)
        case .shift: logic.onShift()
        case .delete: logic.onDelete(in: document)
        case .space:
            logic.onSpace(x: Int32(point.x * scale), y: Int32(point.y * scale), in: document)
            if page != .letters { page = .letters; rebuildLayout(); render() }
        case .enter:
            logic.onEnter(in: document)
            if page != .letters { page = .letters; rebuildLayout(); render() }  // like space: back to the letters
        case .symbols: page = .symbols; rebuildLayout(); render()
        case .symbolsShift: page = .symbolsShift; rebuildLayout(); render()
        case .alphabet: numberPad = nil; page = .letters; rebuildLayout(); render()
        case .emoji: setPanel(.emoji)
        case .nextKeyboard: advanceToNextInputMode()
        case .quickAction:
            perform(actionKey)
        }
    }

    func keyboardView(_ view: KeyboardView, didSelectMoreKey text: String) {
        if let id = Layouts.quickActionId(text) { performQuickAction(id); return }
        if panel == .emojiSearch { emojiBar.type(text); return }
        strip.dismissBlockBanner()
        logic.onCharacter(text, in: document)
    }

    /// Long-press quick actions ("Copy" on c).
    private func performQuickAction(_ id: String) {
        strip.dismissBlockBanner()
        switch id {
        case "undo": perform(.undo)
        case "redo": perform(.redo)
        case "copy", "cut":
            guard hasFullAccess else { showToast(String(localized: "Needs Full Access")); return }
            guard textDocumentProxy.selectedText?.isEmpty == false else { showToast(String(localized: "Select text first")); return }
            textEdit(id == "cut" ? .cut : .copy)
            if id == "copy" { showToast(String(localized: "Copied")) }
        case "paste":
            guard hasFullAccess else { showToast(String(localized: "Needs Full Access")); return }
            guard let text = UIPasteboard.general.string, !text.isEmpty else { showToast(String(localized: "Clipboard is empty")); return }
            insertPasted(text)
        default: break
        }
    }

    private func blockWord(_ word: String) {
        KeyboardSettings.addToBlacklist(word)
        if !hasFullAccess {
            var local = UserDefaults.standard.stringArray(forKey: "localBlacklist") ?? []
            if !local.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) {
                local.append(word)
                UserDefaults.standard.set(local, forKey: "localBlacklist")
            }
        }
        withEngine {
            let lower = word.lowercased()
            let cap = lower.prefix(1).uppercased() + lower.dropFirst()
            suggester.blacklist.insert(lower)
            suggester.userHistory?.forget(word)
            suggester.userHistory?.forget(lower)
            suggester.userHistory?.forget(cap)
        }
        scheduleLearnedWordsSave()
        logic.removeBlockedSuggestion(word, in: document)
    }

    private func unblockWord(_ word: String) {
        KeyboardSettings.removeFromBlacklist(word)
        if var local = UserDefaults.standard.stringArray(forKey: "localBlacklist") {
            local.removeAll { $0.caseInsensitiveCompare(word) == .orderedSame }
            UserDefaults.standard.set(local, forKey: "localBlacklist")
        }
        withEngine {
            suggester.blacklist.remove(word.lowercased())
        }
        logic.refreshSuggestions(in: document)
    }

    /// Holding the emoji key toggles the actions: open them, or close them (and any panel
    /// opened from them) again.
    func keyboardViewDidLongPressActionKey(_ view: KeyboardView) {
        if let action = actionKeyHold {
            perform(action)
        } else if strip.isShowingActions || strip.isShowingCursorBar || panel != .keys {
            strip.setActionsVisible(false)
            strip.setCursorBarVisible(false)
            setPanel(.keys)
        } else if showsSuggestionRow {
            strip.setActionsVisible(true)
        } else {
            setPanel(.allActions)
        }
    }

    func keyboardViewDidFinishModifierDrag(_ view: KeyboardView, action: KeyAction) {
        if action == .symbols && page != .letters {
            page = .letters
            rebuildLayout()
            render()
        }
    }

    func keyboardView(_ view: KeyboardView, didSelectLanguage index: Int) {
        let enabled = enabledLanguages
        guard enabled.indices.contains(index) else { return }
        let picked = enabled[index]
        guard picked != language else { return }
        language = picked
        applyLanguage()
        rebuildLayout()
        logic.onExternalChange(in: document)
        updateReturnKey()
    }

    /// The field's return key; in the emoji search the blue ✓ that ends the search, like iOS.
    private func updateReturnKey() {
        let type = textDocumentProxy.returnKeyType ?? .default
        let searching = panel == .emojiSearch
        keyboardView.returnSymbol = searching ? "checkmark" : returnKeySymbol(type)
        keyboardView.returnKeyTitle = searching ? String(localized: "Done") : returnKeyTitle(type)
        keyboardView.returnKeyHighlighted = searching || Self.blueReturnKeyTypes.contains(type)
    }

    func keyboardViewDidDeleteRepeat(_ view: KeyboardView) {
        if panel == .emojiSearch { emojiBar.deleteBackward(); return }
        beginEdit(.deleting)
        logic.deferringSuggestions {
            if view.deleteHoldWords { logic.onDeleteWord(in: document) } else { logic.onDelete(in: document) }
        }
    }

    func keyboardView(_ view: KeyboardView, deleteSwipeBy steps: Int) {
        if panel == .emojiSearch {
            if steps < 0 { for _ in 0..<(-steps) { emojiBar.deleteBackward() } }
            return
        }
        let unit: InputLogic.DeleteSwipeUnit = KeyboardSettings.deleteSwipe == "words" ? .words : .characters
        // Suggestions follow once in endDeleteSwipe.
        logic.deferringSuggestions { logic.onDeleteSwipe(steps: steps, unit: unit, in: document) }
    }

    func keyboardViewMayStartGesture(_ view: KeyboardView) {
        loadNeuralSwipeIfNeeded()
    }

    func keyboardView(_ view: KeyboardView, didGesture xs: [Int32], ys: [Int32], times: [Int32]) {
        guard panel == .keys, page == .letters, numberPad == nil, logic.wordStyle == nil else { return }
        loadNeuralSwipeIfNeeded()
        strip.dismissBlockBanner()
        markPasteboardTypedOver()
        beginEdit(.other)
        // Decoded on the engine queue; the word is inserted (and drawn) when it is back.
        let swipeStart = CFAbsoluteTimeGetCurrent()
        logic.onGesture(xs: xs, ys: ys, times: times, in: document) { [weak self] engineName in
            let ms = Int(((CFAbsoluteTimeGetCurrent() - swipeStart) * 1000.0).rounded())
            KeyboardSettings.defaults.set("\(engineName) \(ms) ms", forKey: "lastSwipeTiming")
            self?.recordGesture(xs: xs, ys: ys, times: times, engine: engineName)
        }
        render()
    }

    /// Debugging aid: actual vs requested view height (App Group key "debugHeight").
    private var lastRecordedHeight: CGFloat = -1
    private func recordHeight() {
        guard Self.debugLogging else { return }
        let actual = view.bounds.height
        guard abs(actual - lastRecordedHeight) > 0.5 else { return }
        lastRecordedHeight = actual
        recordEvent("height \(actual) wanted \(heightConstraint?.constant ?? -1)")
    }

    /// Debugging aid: lifecycle timeline in ms since process start ("debugHeight").
    private static let processStart = Date()
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "dd.MM. HH:mm:ss"; return f
    }()
    /// Visibility state for the timeline: is anything in the window and drawn?
    private func visibilityInfo() -> String {
        let w = view.window
        return "window \(w != nil) hidden \(view.isHidden) alpha \(view.alpha) bounds \(Int(view.bounds.width))x\(Int(view.bounds.height))"
            + " keys \(keyboardView.isHidden ? "hidden" : "shown") \(Int(keyboardView.bounds.width))x\(Int(keyboardView.bounds.height))"
            + " panel \(panel) winHidden \(w?.isHidden ?? true) winAlpha \(w?.alpha ?? -1)"
    }
    private func recordEvent(_ text: @autoclosure () -> String) {
        guard Self.debugLogging else { return }
        let text = text()
        let key = "debugHeight"
        var list = KeyboardSettings.defaults.stringArray(forKey: key) ?? []
        let ms = Int(Date().timeIntervalSince(Self.processStart) * 1000)
        let clock = Self.clockFormatter.string(from: Date())
        let id = String(UInt(bitPattern: ObjectIdentifier(self).hashValue) % 1000)
        list.append("\(clock) \(ms) ms #\(id): \(text)")
        KeyboardSettings.defaults.set(Array(list.suffix(80)), forKey: key)
    }

    /// Debugging aid: the last few swipes (path in keyboard pixels + what came out) in the App
    /// Group, so they can be pulled from the device and replayed in tests.
    private func recordGesture(xs: [Int32], ys: [Int32], times: [Int32], engine engineName: String) {
        guard Self.debugLogging else { return }
        let entry: [String: Any] = [
            "width": Double(keyboardView.bounds.width), "height": Double(keyboardView.bounds.height),
            "scale": Double(UIScreen.main.scale), "rowHeight": Double(rowHeight),
            "numberRow": showsNumberRow, "language": language.rawValue,
            "xs": xs, "ys": ys, "ts": times,
            "result": [logic.suggestions.typedWord] + logic.suggestions.candidates,
            "engine": engineName,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: entry),
              let json = String(data: data, encoding: .utf8) else { return }
        let key = "debugGestures"
        var list = KeyboardSettings.defaults.stringArray(forKey: key) ?? []
        list.append(json)
        KeyboardSettings.defaults.set(Array(list.suffix(50)), forKey: key)
    }

    func keyboardViewDidEndDeleteSwipe(_ view: KeyboardView) {
        guard panel != .emojiSearch else { return }
        logic.endDeleteSwipe(in: document)
    }

    private func syncCursorLoupeFromProxy(animated: Bool = false) {
        loupeBefore = textDocumentProxy.documentContextBeforeInput ?? ""
        loupeAfter = textDocumentProxy.documentContextAfterInput ?? ""
        strip.updateCursorPreview(before: loupeBefore, after: loupeAfter, fraction: 0, animated: animated)
    }

    /// Reconciles the local loupe buffer with the host app only after gliding pauses briefly
    /// (e.g., if the user scrolled past the initial paragraph slice or across a vertical line).
    private func scheduleCursorLoupeResync(delay: TimeInterval = 0.16, animated: Bool = false) {
        loupeResyncWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isDraggingCursor else { return }
            self.syncCursorLoupeFromProxy(animated: animated)
        }
        loupeResyncWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func keyboardView(_ view: KeyboardView, didChangeCursorMode active: Bool) {
        guard panel != .emojiSearch else { return }
        isDraggingCursor = active
        loupeResyncWork?.cancel()
        loupeResyncWork = nil
        if active { syncCursorLoupeFromProxy(animated: false) }
        strip.setCursorMode(active, animated: true)
    }

    func keyboardView(_ view: KeyboardView, moveCursorBy offset: Int) {
        guard panel != .emojiSearch, offset != 0 else { return }
        isDraggingCursor = true
        // Shift characters optimistically in the local mirror (0 XPC calls, exact UTF-16 step for emojis).
        var utf16Step = 0
        var crossedWordBoundary = false
        if offset < 0 {
            var remaining = -offset
            while remaining > 0, let ch = loupeBefore.popLast() {
                if ch.isWhitespace { crossedWordBoundary = true }
                loupeAfter.insert(ch, at: loupeAfter.startIndex)
                utf16Step -= ch.utf16.count
                remaining -= 1
            }
            if remaining > 0 { utf16Step -= remaining }
        } else {
            var remaining = offset
            while remaining > 0, !loupeAfter.isEmpty {
                let ch = loupeAfter.removeFirst()
                if ch.isWhitespace { crossedWordBoundary = true }
                loupeBefore.append(ch)
                utf16Step += ch.utf16.count
                remaining -= 1
            }
            if remaining > 0 { utf16Step += remaining }
        }
        textDocumentProxy.adjustTextPosition(byCharacterOffset: utf16Step)
        if crossedWordBoundary { Feedback.haptic(intensity: 0.42) }
        strip.updateCursorPreview(before: loupeBefore, after: loupeAfter, fraction: 0, animated: false)
        // Only resync from proxy once movement settles (or quickly if we ran out of local buffer).
        let nearEdge = (offset < 0 && loupeBefore.count < 8) || (offset > 0 && loupeAfter.count < 8)
        scheduleCursorLoupeResync(delay: nearEdge ? 0.06 : 0.18, animated: false)
    }

    func keyboardView(_ view: KeyboardView, didUpdateCursorGlide fraction: CGFloat) {
        guard panel != .emojiSearch, isDraggingCursor else { return }
        strip.updateCursorGlideFraction(fraction)
    }

    func keyboardView(_ view: KeyboardView, moveCursorVertical up: Bool) {
        guard panel != .emojiSearch else { return }
        isDraggingCursor = true
        textEdit(up ? .up : .down)
        scheduleCursorLoupeResync(delay: 0.055, animated: true)
    }

    func keyboardViewDidEndRepeatOrDrag(_ view: KeyboardView) {
        isDraggingCursor = false
        loupeResyncWork?.cancel()
        loupeResyncWork = nil
        applyTraits()
        logic.flushSuggestions(in: document)
    }
}

/// Label with horizontal padding (toast pill).
private final class PaddedLabel: UILabel {
    private let inset = UIEdgeInsets(top: 7, left: 14, bottom: 7, right: 14)
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: inset)) }
    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let s = super.sizeThatFits(size)
        return CGSize(width: s.width + inset.left + inset.right, height: s.height + inset.top + inset.bottom)
    }
}

/// Engine-queue-only lazy wrapper around `UITextChecker`.
/// Keeps `UITextChecker.availableLanguages` and `UITextChecker()` ProofReader XPC completely off
/// the main thread during cold keyboard launch (saves ~20–50 ms on launch!).
private final class EngineSpellChecker {
    private lazy var availableLanguages = Set(UITextChecker.availableLanguages)
    private lazy var checker = UITextChecker()

    func isValid(_ word: String, locale: String) -> Bool {
        guard availableLanguages.contains(locale) else { return false }
        let range = NSRange(location: 0, length: word.utf16.count)
        return checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0,
                                             wrap: false, language: locale).location == NSNotFound
    }

    func guesses(for word: String, locale: String) -> [String] {
        guard availableLanguages.contains(locale) else { return [] }
        let range = NSRange(location: 0, length: word.utf16.count)
        return checker.guesses(forWordRange: range, in: word, language: locale) ?? []
    }
}
