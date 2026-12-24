import UIKit

/// Takes the suggestion strip's place while the emoji panel is open (no word suggestions there,
/// like the iOS emoji keyboard).
/// Idle: a full-width "Describe an emoji" field. Searching: the field shows the query (typed on our own
/// letter keys) and a row of large results appears below it (`resultsHeight` extra height).
final class EmojiSearchBar: UIView, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {

    var onStartSearch: (() -> Void)?
    var onEmoji: ((String) -> Void)?
    var theme = Theme.current(for: UITraitCollection.current) { didSet { applyTheme() } }
    private var colors: EmojiMetrics.Colors { EmojiMetrics.colors(for: theme) }
    private let hold = UILongPressGestureRecognizer()
    /// Hold for skin tones: the long-press setting, like the keys.
    var holdDelay: TimeInterval {
        get { hold.minimumPressDuration }
        set { hold.minimumPressDuration = newValue }
    }

    private(set) var isSearching = false
    private(set) var query = ""
    private var results: [String] = []

    private let field = UIView()
    private let icon = UIImageView()
    private let queryLabel = UILabel()
    private let clearButton = UIButton(type: .system)
    /// Text cursor as its own view: as a "|" character in the label it pushed the placeholder aside.
    private let caret = UIView()
    private let resultsView: UICollectionView
    private let emptyLabel = UILabel()

    override init(frame: CGRect) {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 0
        layout.itemSize = CGSize(width: EmojiMetrics.resultWidth, height: 50)
        resultsView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        resultsView.disableSystemEdgeEffects()
        super.init(frame: frame)

        // Concentric with the keyboard's rounded top corners (~30 pt radius, field inset 9.3 pt).
        field.layer.cornerRadius = EmojiMetrics.fieldHeight / 2
        field.layer.cornerCurve = .continuous
        field.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(fieldTapped)))
        field.isAccessibilityElement = true
        field.accessibilityTraits = .searchField
        addSubview(field)
        icon.image = UIImage(systemName: "magnifyingglass", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular))
        icon.contentMode = .center
        icon.isAccessibilityElement = false
        field.addSubview(icon)
        queryLabel.font = .systemFont(ofSize: 17)
        queryLabel.lineBreakMode = .byTruncatingHead
        field.addSubview(queryLabel)
        clearButton.setImage(UIImage(systemName: "xmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17)), for: .normal)
        clearButton.addTarget(self, action: #selector(clearTapped), for: .touchUpInside)
        clearButton.accessibilityLabel = String(localized: "Clear text")
        clearButton.alpha = 0
        field.addSubview(clearButton)
        caret.layer.cornerRadius = 1
        caret.isHidden = true
        field.addSubview(caret)

        resultsView.backgroundColor = .clear
        resultsView.showsHorizontalScrollIndicator = false
        resultsView.delaysContentTouches = false
        let inset = EmojiMetrics.resultFirstCenterX - EmojiMetrics.resultWidth / 2
        resultsView.contentInset = UIEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
        resultsView.dataSource = self
        resultsView.delegate = self
        resultsView.register(EmojiCell.self, forCellWithReuseIdentifier: "e")
        hold.addTarget(self, action: #selector(held(_:)))
        resultsView.addGestureRecognizer(hold)
        addSubview(resultsView)

        emptyLabel.font = .systemFont(ofSize: 15)
        emptyLabel.text = String(localized: "No emoji found")
        emptyLabel.textAlignment = .center
        addSubview(emptyLabel)

        applyTheme()
        setSearching(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setSearching(_ on: Bool) {
        isSearching = on
        query = ""
        if on {
            EmojiSkinTone.reloadSaved()
            EmojiCatalog.shared.prepareSearch()
        }
        resultsView.isHidden = !on
        caret.isHidden = !on
        if on { startBlinking() } else { caret.layer.removeAllAnimations() }
        updateResults()
        setNeedsLayout()
    }

    func type(_ text: String) {
        if text == " " && (query.isEmpty || query.hasSuffix(" ")) { return }
        query += text
        updateResults()
    }

    func deleteBackward() {
        guard !query.isEmpty else { return }
        query.removeLast()
        updateResults()
    }

    private func updateResults() {
        if isSearching && !query.isEmpty {
            // The font must be in the attributes: the caret position is measured from this string,
            // and without it size() measured 12 pt Helvetica, so the caret drifted into the text.
            queryLabel.attributedText = NSAttributedString(string: query, attributes: [.foregroundColor: theme.label, .font: queryLabel.font!])
        } else {
            queryLabel.attributedText = NSAttributedString(string: String(localized: "Describe an emoji"), attributes: [.foregroundColor: colors.placeholder, .font: queryLabel.font!])
        }
        field.accessibilityLabel = String(localized: "Describe an emoji")
        field.accessibilityValue = isSearching ? query : nil
        setClearVisible(isSearching && !query.isEmpty)
        if isSearching { startBlinking() }   // solid while typing, like a text field
        setNeedsLayout()
        let newResults = !isSearching ? [] : query.isEmpty ? EmojiRecents.list : EmojiCatalog.shared.search(query)
        let animate = isSearching && !resultsView.isHidden && window != nil && newResults != results
        let old = animate ? shrinkOutVisibleCells(keeping: newResults) : []
        results = newResults
        resultsView.reloadData()
        resultsView.setContentOffset(CGPoint(x: -resultsView.contentInset.left, y: 0), animated: false)
        if animate { growInVisibleCells(unchanged: old) }
        emptyLabel.isHidden = !isSearching || query.isEmpty || !results.isEmpty
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        typealias M = EmojiMetrics
        let h = M.fieldHeight
        field.frame = CGRect(x: M.fieldInset, y: M.fieldInset, width: bounds.width - 2 * M.fieldInset, height: h)
        // Magnifier centred at x≈37, text from x≈52.7, clear button centred at W−24 (screen coords).
        icon.frame = CGRect(x: 37 - M.fieldInset - 13, y: 0, width: 26, height: h)
        queryLabel.frame = CGRect(x: 52.7 - M.fieldInset, y: 0, width: field.bounds.width - (52.7 - M.fieldInset) - h, height: h)
        // Clear button centred h/2 from the right end: same distance to the edge on all sides.
        clearButton.frame = CGRect(x: field.bounds.width - h / 2 - 18, y: 0, width: 36, height: h)
        // Caret after the query (at the placeholder's start while empty); the placeholder stays put.
        let typedWidth = query.isEmpty ? 0 : ceil(queryLabel.attributedText?.size().width ?? 0)
        caret.frame = CGRect(x: queryLabel.frame.minX + min(typedWidth, queryLabel.frame.width) + (query.isEmpty ? -1 : 1),
                             y: (h - 22) / 2, width: 2, height: 22)
        resultsView.frame = CGRect(x: 0, y: M.resultsCenterY - 25, width: bounds.width, height: 50)
        emptyLabel.frame = resultsView.frame
    }

    /// The field is one element (its clear button is listed separately), then the results.
    override var accessibilityElements: [Any]? {
        get {
            var out: [Any] = [field]
            if clearButton.alpha > 0 { out.append(clearButton) }
            if !emptyLabel.isHidden { out.append(emptyLabel) }
            if !resultsView.isHidden { out.append(resultsView) }
            return out
        }
        set {}
    }

    /// The clear button only shows while there is a query; it fades in and out quickly.
    private func setClearVisible(_ visible: Bool) {
        let target: CGFloat = visible ? 1 : 0
        guard clearButton.alpha != target else { return }
        clearButton.isUserInteractionEnabled = visible
        UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.clearButton.alpha = target
        }
    }

    private func startBlinking() {
        caret.layer.removeAllAnimations()
        let a = CAKeyframeAnimation(keyPath: "opacity")
        a.values = [1, 1, 0, 0]
        a.keyTimes = [0, 0.5, 0.55, 1]
        a.duration = 1.0
        a.repeatCount = .infinity
        caret.layer.add(a, forKey: "blink")
    }

    private func applyTheme() {
        backgroundColor = Theme.touchableClear
        caret.backgroundColor = theme.accent
        field.backgroundColor = colors.field
        icon.tintColor = colors.placeholder
        clearButton.tintColor = colors.placeholder
        emptyLabel.textColor = colors.placeholder
        updateResults()
    }

    // MARK: Results animation (like iOS: per cell, the old emoji shrinks away and the new one
    // grows in, staggered from left to right; cells whose emoji stays the same don't move)

    private static let stagger: TimeInterval = 0.022

    /// Overlays shrinking snapshots of the visible cells; returns the indexes that keep their emoji.
    private func shrinkOutVisibleCells(keeping newResults: [String]) -> Set<Int> {
        var unchanged = Set<Int>()
        let firstVisible = resultsView.indexPathsForVisibleItems.map(\.item).min() ?? 0
        for cell in resultsView.visibleCells {
            guard let ip = resultsView.indexPath(for: cell), let cell = cell as? EmojiCell else { continue }
            if resultsView.contentOffset.x <= -resultsView.contentInset.left + 1,
               newResults.indices.contains(ip.item), newResults[ip.item] == results[ip.item] {
                unchanged.insert(ip.item); continue
            }
            guard let snap = cell.label.snapshotView(afterScreenUpdates: false) else { continue }
            snap.frame = cell.label.convert(cell.label.bounds, to: self)
            snap.isUserInteractionEnabled = false
            addSubview(snap)
            let order = Double(ip.item - firstVisible)
            UIView.animate(withDuration: 0.16, delay: order * Self.stagger, options: [.curveEaseIn]) {
                snap.transform = CGAffineTransform(scaleX: 0.2, y: 0.2)
                snap.alpha = 0
            } completion: { _ in snap.removeFromSuperview() }
        }
        return unchanged
    }

    private func growInVisibleCells(unchanged: Set<Int>) {
        resultsView.layoutIfNeeded()
        for cell in resultsView.visibleCells {
            guard let ip = resultsView.indexPath(for: cell), let cell = cell as? EmojiCell else { continue }
            cell.label.layer.removeAllAnimations()
            guard !unchanged.contains(ip.item) else {
                cell.label.transform = .identity; cell.label.alpha = 1; continue
            }
            cell.label.transform = CGAffineTransform(scaleX: 0.2, y: 0.2)
            cell.label.alpha = 0
            UIView.animate(withDuration: 0.38, delay: 0.08 + Double(ip.item) * Self.stagger,
                           usingSpringWithDamping: 0.68, initialSpringVelocity: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                cell.label.transform = .identity
                cell.label.alpha = 1
            }
        }
    }

    // MARK: Results

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { results.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "e", for: indexPath) as! EmojiCell
        cell.label.text = EmojiSkinTone.preferred(results[indexPath.item])
        cell.label.font = .systemFont(ofSize: EmojiMetrics.resultFont)
        cell.setSkinTones(results[indexPath.item]) { [weak self] choice in
            EmojiRecents.use(choice)
            self?.onEmoji?(choice)
            collectionView.reloadData()
        }
        cell.label.transform = .identity
        cell.label.alpha = 1
        cell.pressedColor = theme.keyPressed
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        let e = EmojiSkinTone.preferred(results[indexPath.item])
        Feedback.click()
        EmojiRecents.use(e)
        onEmoji?(e)
    }

    // MARK: Skin tones (long press, like in the emoji grid)

    private var tonePopup: MoreKeysPopup?

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        let host: UIView = superview ?? self
        switch g.state {
        case .began:
            guard let ip = resultsView.indexPathForItem(at: g.location(in: resultsView)),
                  let cell = resultsView.cellForItem(at: ip) else { return }
            let e = results[ip.item]
            guard EmojiSkinTone.supports(e) else { return }
            cell.isHighlighted = false
            let options = EmojiSkinTone.variants(e)
            let popup = MoreKeysPopup(options: options, theme: theme, fontSize: 30)
            let cellFrame = cell.convert(cell.bounds, to: host)
            let size = popup.preferredSize(keyWidth: 44)
            let x = min(max(4, cellFrame.midX - size.width / 2), host.bounds.width - size.width - 4)
            popup.frame = CGRect(x: x, y: max(0, cellFrame.minY - size.height - 2), width: size.width, height: size.height)
            host.addSubview(popup)
            popup.select(index: options.firstIndex(of: EmojiSkinTone.preferred(e)) ?? 0)
            tonePopup = popup
            Feedback.click()
        case .changed:
            tonePopup.map { $0.updateSelection(at: g.location(in: $0)) }
        case .ended:
            if let choice = tonePopup?.selected {
                EmojiSkinTone.remember(choice)
                EmojiRecents.use(choice)
                onEmoji?(choice)
                resultsView.reloadData()
            }
            tonePopup?.removeFromSuperview()
            tonePopup = nil
        default:
            tonePopup?.removeFromSuperview()
            tonePopup = nil
        }
    }

    // MARK: Actions

    @objc private func fieldTapped() {
        guard !isSearching else { return }
        Feedback.click()
        onStartSearch?()
    }

    /// Like iOS: ✕ clears the query; the emoji key / return leaves the search.
    @objc private func clearTapped() {
        Feedback.click()
        query = ""
        updateResults()
    }
}
