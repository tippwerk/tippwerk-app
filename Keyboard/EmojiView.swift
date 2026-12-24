import UIKit

/// Emoji list from GitHub gemoji.json (MIT),
/// search keywords from res-large/raw/emoji_i18n.jsondlgz (extracted per language at build time).
final class EmojiCatalog {
    struct Category {
        let name: String
        let symbol: String
        var emoji: [String]
    }

    private struct Entry: Decodable {
        let emoji: String
        let category: String
        let description: String
        let aliases: [String]
        let tags: [String]
    }

    /// iOS emoji keyboard order and German section titles; gemoji categories merged as on iOS.
    static let categoryOrder: [([String], String, String)] = [
        (["Smileys & Emotion", "People & Body"], String(localized: "Smileys & People"), "face.smiling.inverse"),
        (["Animals & Nature"], String(localized: "Animals & Nature"), "teddybear.fill"),
        (["Food & Drink"], String(localized: "Food & Drink"), "takeoutbag.and.cup.and.straw.fill"),
        (["Activities"], String(localized: "Activity"), "soccerball.inverse"),
        (["Travel & Places"], String(localized: "Travel & Places"), "car.fill"),
        (["Objects"], String(localized: "Objects"), "lightbulb.fill"),
        (["Symbols"], String(localized: "Symbols"), "music.note"),
        (["Flags"], String(localized: "Flags"), "flag.fill"),
    ]

    /// Parsed on first use, dropped again when the emoji panel closes or memory runs low (the
    /// search keywords of all enabled languages are several MB). Main thread only.
    private static var loaded: EmojiCatalog?
    static var shared: EmojiCatalog {
        if let c = loaded { return c }
        let c = EmojiCatalog()
        loaded = c
        return c
    }
    static func release() { loaded = nil }

    let categories: [Category]
    /// All emoji in catalog order (search results keep this order within a rank).
    private let all: [String]
    /// English names from gemoji (description, aliases, tags).
    private let englishNames: [String: [String]]
    /// Search keywords and official names (CLDR name per language + gemoji description),
    /// lower-cased; parsed on `keywordQueue`.
    private var keywords: (words: [String: [String]], names: [String: [String]])?
    private let keywordQueue = DispatchQueue(label: "emoji-keywords", qos: .userInitiated)

    private init() {
        guard let url = Bundle.main.url(forResource: "gemoji", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            log.error("gemoji.json missing")
            categories = []; all = []; englishNames = [:]
            return
        }
        let byCategory = Dictionary(grouping: entries, by: \.category)
        categories = Self.categoryOrder.compactMap { keys, name, symbol in
            let list = keys.flatMap { byCategory[$0] ?? [] }
            guard !list.isEmpty else { return nil }
            return Category(name: name, symbol: symbol, emoji: list.map(\.emoji))
        }
        all = categories.flatMap(\.emoji)
        var names: [String: [String]] = [:]
        for e in entries {
            names[e.emoji] = [e.description] + e.aliases.map { $0.replacingOccurrences(of: "_", with: " ") } + e.tags
        }
        englishNames = names
    }

    /// Starts parsing the search keywords in the background (call when the search opens).
    func prepareSearch() {
        keywordQueue.async { _ = self.loadKeywords() }
    }

    /// Keywords of all languages we type in (lower-cased), loaded on first search. On `keywordQueue`.
    private func loadKeywords() -> (words: [String: [String]], names: [String: [String]]) {
        if let keywords { return keywords }
        var merged = englishNames.mapValues { $0.map { $0.lowercased() } }
        var names = englishNames.compactMapValues { $0.first.map { [$0.lowercased()] } }
        let enabled = KeyboardSettings.defaults.stringArray(forKey: KeyboardSettings.Key.enabledLanguages.rawValue) ?? ["en"]
        for lang in Set(enabled + ["en"]) {
            guard let url = Bundle.main.url(forResource: "emoji_keywords_\(lang)", withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let map = try? JSONDecoder().decode([String: [String]].self, from: data) else { continue }
            for (emoji, words) in map {
                merged[emoji, default: []] += words.map { $0.lowercased() }
                // The last entry of each list is the emoji's CLDR name.
                if let name = words.last { names[emoji, default: []].append(name.lowercased()) }
            }
        }
        keywords = (merged, names)
        return (merged, names)
    }

    /// Emoji whose keywords match `query`. Rank: a word of the name starts with it > whole keyword >
    /// keyword prefix > word prefix inside a keyword; catalog order within a rank.
    func search(_ query: String, limit: Int = 60) -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        let (keywords, names) = keywordQueue.sync { loadKeywords() }
        let spaceQ = " " + q, dashQ = "-" + q
        var ranked: [(Int, Int, String)] = []
        for (i, e) in all.enumerated() {
            guard let words = keywords[e] else { continue }
            var best = Int.max
            if names[e]?.contains(where: { $0.hasPrefix(q) || $0.contains(spaceQ) }) == true { best = 0 }
            for w in words where best > 1 {
                if w == q { best = 1 }
                else if w.hasPrefix(q) { best = min(best, 2) }
                else if w.contains(spaceQ) || w.contains(dashQ) { best = min(best, 3) }
            }
            if best != .max { ranked.append((best, i, e)) }
        }
        return ranked.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.prefix(limit).map(\.2)
    }
}

/// Recently used emoji (most recent first), shared by the panel and the search.
enum EmojiRecents {
    private static let key = "emojiRecents"
    private static let max = 30  // iOS shows 6 columns x 5 rows
    /// Skin-tone variants of one emoji count as one entry (shown in the remembered tone anyway);
    /// lists saved before that may still have several, so they are folded here too.
    static var list: [String] {
        var seen = Set<String>()
        return (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { seen.insert(identity($0)).inserted }
    }
    static func use(_ e: String) {
        var recents = list
        recents.removeAll { identity($0) == identity(e) }
        recents.insert(e, at: 0)
        UserDefaults.standard.set(Array(recents.prefix(max)), forKey: key)
    }
    /// Without skin tone and variation selector ("☝️" and "☝🏻" are the same emoji).
    private static func identity(_ e: String) -> String {
        EmojiSkinTone.base(e).replacingOccurrences(of: "\u{FE0F}", with: "")
    }
}

/// Skin tones like iOS: long-press shows the five Fitzpatrick variants; the last choice per emoji
/// is remembered and used for taps and in the grid.
enum EmojiSkinTone {
    static let modifiers: [Unicode.Scalar] = (0x1F3FB...0x1F3FF).compactMap(Unicode.Scalar.init)
    private static let key = "emojiSkinTones"

    /// The emoji without any skin tone.
    static func base(_ e: String) -> String {
        var u = String.UnicodeScalarView()
        u.append(contentsOf: e.unicodeScalars.filter { !modifiers.contains($0) })
        return String(u)
    }

    /// Emoji whose first character takes a tone (person, hand, …) and that is not a multi-person
    /// sequence (those need a tone per person).
    static func supports(_ e: String) -> Bool {
        let scalars = base(e).unicodeScalars
        guard let first = scalars.first, first.properties.isEmojiModifierBase else { return false }
        return scalars.filter { $0.properties.isEmojiModifierBase }.count == 1
    }

    /// `e` with tone `m` after its first character (a following variation selector is dropped).
    static func apply(_ m: Unicode.Scalar, to e: String) -> String {
        var scalars = Array(base(e).unicodeScalars)
        guard !scalars.isEmpty else { return e }
        if scalars.count > 1, scalars[1].value == 0xFE0F { scalars.remove(at: 1) }
        scalars.insert(m, at: 1)
        var u = String.UnicodeScalarView()
        u.append(contentsOf: scalars)
        return String(u)
    }

    static func variants(_ e: String) -> [String] { [base(e)] + modifiers.map { apply($0, to: e) } }

    /// The saved choices, read once per panel (`reloadSaved`) instead of once per cell.
    private static var cache: [String: String]?
    private static var saved: [String: String] {
        if let cache { return cache }
        let s = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        cache = s
        return s
    }
    /// Re-read the saved choices on the next use (call when a panel opens).
    static func reloadSaved() { cache = nil }

    /// The remembered variant (or the emoji itself).
    static func preferred(_ e: String) -> String {
        guard supports(e) else { return e }
        return saved[base(e)] ?? e
    }

    static func remember(_ variant: String) {
        var s = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        s[base(variant)] = variant
        UserDefaults.standard.set(s, forKey: key)
        cache = s
    }
}

/// Measurements of the iOS 26 emoji keyboard (points, taken from simulator screenshots).
enum EmojiMetrics {
    // Grid: column-major, 4 rows (less dense than iOS's 5, same total height), sections side by
    // side with a title above each.
    static let rows = 4
    // No section titles (the category bar shows where you are); the title's height goes to the rows.
    static let rowHeight: CGFloat = 54.15
    static let columnWidth: CGFloat = 53
    static let titleHeight: CGFloat = 0
    static let firstColumnX: CGFloat = 3
    static let sectionGap: CGFloat = 14
    static let titleInset: CGFloat = 9.3      // title x relative to its first column
    static let emojiFont: CGFloat = 39
    static var gridHeight: CGFloat { titleHeight + CGFloat(rows) * rowHeight }
    // Category bar.
    static let barCenterFromBottom: CGFloat = 20.7
    static let abcCenterX: CGFloat = 27.2
    static let firstIconCenterX: CGFloat = 66
    static let lastIconCenterInsetFromRight: CGFloat = 65.3
    static let deleteCenterInsetFromRight: CGFloat = 24
    static let selectionDiameter: CGFloat = 29
    // Search field (also used by EmojiSearchBar).
    static let fieldInset: CGFloat = 9.33
    static let fieldHeight: CGFloat = 40
    static let fieldAreaHeight: CGFloat = 54      // field + gap to the first section title
    static let searchAreaHeight: CGFloat = 103    // field + results row, keys start below
    static let resultsCenterY: CGFloat = 76
    static let resultWidth: CGFloat = 53.33
    static let resultFirstCenterX: CGFloat = 28.3
    static let resultFont: CGFloat = 36
    // Colours: dark values sampled from iOS 26 screenshots; light ones approximated.
    private static func dyn(_ dark: UIColor, _ light: UIColor) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? dark : light }
    }
    static let fieldColor = dyn(UIColor(red: 67 / 255, green: 67 / 255, blue: 69 / 255, alpha: 1), UIColor(white: 0, alpha: 0.08))
    static let titleColor = dyn(UIColor(white: 0.70, alpha: 1), UIColor(white: 0.45, alpha: 1))
    static let iconColor = dyn(UIColor(white: 0.43, alpha: 1), UIColor(white: 0.55, alpha: 1))
    static let selectedIconColor = dyn(UIColor(white: 0.65, alpha: 1), UIColor(white: 0.30, alpha: 1))
    static let selectionColor = dyn(UIColor(white: 0.23, alpha: 1), UIColor(white: 0, alpha: 0.10))
    static let barLabelColor = dyn(UIColor(white: 0.80, alpha: 1), UIColor(white: 0.15, alpha: 1))
    static let placeholderColor = dyn(UIColor(white: 0.56, alpha: 1), UIColor(white: 0.50, alpha: 1))

    struct Colors {
        var field, title, icon, selectedIcon, selection, barLabel, placeholder: UIColor
    }

    /// The iOS greys above for the system theme; other themes take theirs from the theme.
    static func colors(for theme: Theme) -> Colors {
        if theme.isSystem {
            return Colors(field: fieldColor, title: titleColor, icon: iconColor, selectedIcon: selectedIconColor,
                          selection: selectionColor, barLabel: barLabelColor, placeholder: placeholderColor)
        }
        return Colors(field: theme.key, title: theme.secondaryLabel, icon: theme.secondaryLabel.withAlphaComponent(0.6),
                      selectedIcon: theme.label, selection: theme.keyPressed, barLabel: theme.label,
                      placeholder: theme.secondaryLabel)
    }
}

/// Column-major grid like the iOS emoji keyboard: each section starts a new column block with
/// its title above it; sections follow each other horizontally.
final class EmojiGridLayout: UICollectionViewLayout {
    static let titleKind = "title"
    private var items: [[UICollectionViewLayoutAttributes]] = []
    private var titles: [UICollectionViewLayoutAttributes] = []
    private(set) var sectionX: [CGFloat] = []
    private var width: CGFloat = 0
    private(set) var rowHeight = EmojiMetrics.rowHeight
    /// Section titles; a section is at least as wide as its title (a "Frequently Used" with a
    /// single emoji must not run into the next title).
    var titleForSection: ((Int) -> String)?
    static let titleFont = UIFont.systemFont(ofSize: 13, weight: .semibold)

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        typealias M = EmojiMetrics
        // Rows shrink with the grid (landscape, a low height factor).
        if cv.bounds.height > 0 { rowHeight = min(M.rowHeight, (cv.bounds.height - M.titleHeight) / CGFloat(M.rows)) }
        items = []; titles = []; sectionX = []
        var x = M.firstColumnX
        for section in 0..<cv.numberOfSections {
            let n = cv.numberOfItems(inSection: section)
            sectionX.append(x)
            var list: [UICollectionViewLayoutAttributes] = []
            for i in 0..<n {
                let a = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: i, section: section))
                a.frame = CGRect(x: x + CGFloat(i / M.rows) * M.columnWidth,
                                 y: M.titleHeight + CGFloat(i % M.rows) * rowHeight,
                                 width: M.columnWidth, height: rowHeight)
                list.append(a)
            }
            items.append(list)
            let columns = (n + M.rows - 1) / M.rows
            guard columns > 0 else { continue }   // empty recents: no gap
            x += CGFloat(columns) * M.columnWidth + M.sectionGap
        }
        width = x - M.sectionGap + M.firstColumnX
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: width, height: collectionView?.bounds.height ?? 0)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        var out = titles.filter { $0.frame.intersects(rect) }
        for list in items {
            guard let first = list.first, let last = list.last,
                  first.frame.minX <= rect.maxX, last.frame.maxX >= rect.minX else { continue }
            out += list.filter { $0.frame.intersects(rect) }
        }
        return out
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        items[indexPath.section][indexPath.item]
    }

    override func layoutAttributesForSupplementaryView(ofKind elementKind: String,
                                                       at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        titles.indices.contains(indexPath.section) ? titles[indexPath.section] : nil
    }

    /// Section shown at the left edge for a scroll offset.
    func section(atOffset x: CGFloat) -> Int {
        var s = 0
        for (i, sx) in sectionX.enumerated() where sx <= x + 60 { s = i }
        return s
    }
}

/// The emoji grid plus the category bar (ABC, categories, delete), laid out like the iOS emoji
/// keyboard. The search field above it is EmojiSearchBar (in the suggestion strip's place).
final class EmojiView: UIView, UICollectionViewDataSource, UICollectionViewDelegate {
    var onEmoji: ((String) -> Void)?
    var onDelete: (() -> Void)?
    var onAlphabet: (() -> Void)?
    var theme = Theme.current(for: UITraitCollection.current) {
        didSet { if theme != oldValue { applyTheme() } }
    }
    private var colors: EmojiMetrics.Colors { EmojiMetrics.colors(for: theme) }

    private var catalog: EmojiCatalog { .shared }
    private var sections: [EmojiCatalog.Category] = []

    private let layout = EmojiGridLayout()
    private let collection: UICollectionView
    private let abcButton = UIButton(type: .custom)
    private let deleteButton = UIButton(type: .custom)
    private let selection = UIView()
    private var categoryButtons: [UIButton] = []
    private var selectedCategory = 0
    private var deleteTimer: Timer?
    private let hold = UILongPressGestureRecognizer()
    private let emptyHint = UILabel()

    override init(frame: CGRect) {
        collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collection.disableSystemEdgeEffects()
        super.init(frame: frame)
        collection.backgroundColor = .clear
        collection.showsHorizontalScrollIndicator = false
        collection.delaysContentTouches = false  // instant press highlight
        collection.alwaysBounceHorizontal = true
        collection.dataSource = self
        collection.delegate = self
        collection.register(EmojiCell.self, forCellWithReuseIdentifier: "e")
        hold.addTarget(self, action: #selector(held(_:)))
        collection.addGestureRecognizer(hold)
        collection.register(EmojiTitle.self, forSupplementaryViewOfKind: EmojiGridLayout.titleKind, withReuseIdentifier: "t")
        layout.titleForSection = { [weak self] in self?.sectionTitle($0) ?? "" }
        addSubview(collection)

        selection.isUserInteractionEnabled = false
        addSubview(selection)
        abcButton.setTitle("ABC", for: .normal)
        abcButton.titleLabel?.font = .systemFont(ofSize: 17)
        abcButton.addTarget(self, action: #selector(alphabetTapped), for: .touchUpInside)
        abcButton.accessibilityLabel = String(localized: "Letters")
        addSubview(abcButton)
        deleteButton.setImage(UIImage(systemName: "delete.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18)), for: .normal)
        deleteButton.addTarget(self, action: #selector(deleteDown), for: .touchDown)
        deleteButton.accessibilityLabel = String(localized: "Delete")
        deleteButton.addTarget(self, action: #selector(deleteUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        addSubview(deleteButton)
        emptyHint.text = String(localized: "No recently used emoji yet")
        emptyHint.font = .systemFont(ofSize: 15)
        emptyHint.textAlignment = .center
        emptyHint.alpha = 0
        emptyHint.isUserInteractionEnabled = false
        addSubview(emptyHint)
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Builds the sections (re-reads recents). Call before showing.
    func reload() {
        // Skin tones: the long-press setting, like the keys.
        hold.minimumPressDuration = KeyboardSettings.longPressDelay
        EmojiSkinTone.reloadSaved()
        var s = catalog.categories
        let recents = EmojiRecents.list
        // Like iOS, the clock tab always exists; the section is just empty until something is used.
        s.insert(.init(name: String(localized: "Frequently Used"), symbol: "clock", emoji: recents), at: 0)
        sections = s
        rebuildBar()
        collection.reloadData()
        collection.layoutIfNeeded()
        collection.setContentOffset(.zero, animated: false)
        selectedCategory = recents.isEmpty ? 1 : 0
        if recents.isEmpty { scroll(to: 1) }
        updateSelection()
    }

    private func rebuildBar() {
        categoryButtons.forEach { $0.removeFromSuperview() }
        categoryButtons = sections.enumerated().map { i, c in
            let b = UIButton(type: .custom)
            let image = UIImage(systemName: c.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .regular))
                ?? UIImage(systemName: "circle.fill")
            b.setImage(image?.withRenderingMode(.alwaysTemplate), for: .normal)
            b.tag = i
            b.accessibilityLabel = c.name
            b.addTarget(self, action: #selector(categoryTapped(_:)), for: .touchUpInside)
            addSubview(b)
            return b
        }
        setNeedsLayout()
    }

    private func applyTheme() {
        backgroundColor = Theme.touchableClear
        abcButton.setTitleColor(colors.barLabel, for: .normal)
        abcButton.setTitleColor(colors.icon, for: .highlighted)
        deleteButton.tintColor = colors.barLabel
        selection.backgroundColor = colors.selection
        emptyHint.textColor = colors.placeholder
        updateSelection()
        if !sections.isEmpty { collection.reloadData() }
    }

    private func updateSelection() {
        for (i, b) in categoryButtons.enumerated() {
            b.tintColor = i == selectedCategory ? colors.selectedIcon : colors.icon
            b.accessibilityTraits = i == selectedCategory ? [.button, .selected] : .button
        }
        if categoryButtons.indices.contains(selectedCategory) {
            selection.center = categoryButtons[selectedCategory].center
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        typealias M = EmojiMetrics
        let old = collection.frame.size
        // The full grid where it fits; lower when the keyboard is (landscape), above the bar.
        let gridHeight = max(0, min(M.gridHeight, bounds.height - 2 * M.barCenterFromBottom - 6))
        collection.frame = CGRect(x: 0, y: 0, width: bounds.width, height: gridHeight)
        emptyHint.frame = collection.frame.insetBy(dx: 16, dy: 0)
        if old != collection.frame.size {
            layout.invalidateLayout()
            // The emoji font follows the row height (set in the layout's prepare()).
            if min(M.rowHeight, gridHeight / CGFloat(M.rows)) != layout.rowHeight { collection.reloadData() }
        }

        let barY = bounds.height - M.barCenterFromBottom
        abcButton.frame = CGRect(x: M.abcCenterX - 26, y: barY - 20, width: 52, height: 40)
        deleteButton.frame = CGRect(x: bounds.width - M.deleteCenterInsetFromRight - 24, y: barY - 20, width: 48, height: 40)
        let first = M.firstIconCenterX, last = bounds.width - M.lastIconCenterInsetFromRight
        let step = categoryButtons.count > 1 ? (last - first) / CGFloat(categoryButtons.count - 1) : 0
        for (i, b) in categoryButtons.enumerated() {
            b.frame = CGRect(x: 0, y: 0, width: step, height: 40)
            b.center = CGPoint(x: first + CGFloat(i) * step, y: barY)
        }
        let d = M.selectionDiameter
        selection.bounds = CGRect(x: 0, y: 0, width: d, height: d)
        selection.layer.cornerRadius = d / 2
        updateSelection()
    }

    // MARK: Data source

    func numberOfSections(in collectionView: UICollectionView) -> Int { sections.count }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        sections[section].emoji.count
    }

    private var cachedEmojiFont: UIFont = .systemFont(ofSize: EmojiMetrics.emojiFont)
    private var cachedEmojiFontRowHeight: CGFloat = EmojiMetrics.rowHeight

    private func emojiFontForCurrentRowHeight() -> UIFont {
        let rh = layout.rowHeight
        if rh != cachedEmojiFontRowHeight {
            cachedEmojiFontRowHeight = rh
            cachedEmojiFont = .systemFont(ofSize: EmojiMetrics.emojiFont * min(1, rh / EmojiMetrics.rowHeight))
        }
        return cachedEmojiFont
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "e", for: indexPath) as! EmojiCell
        let raw = sections[indexPath.section].emoji[indexPath.item]
        cell.label.text = EmojiSkinTone.preferred(raw)
        cell.label.font = emojiFontForCurrentRowHeight()
        cell.setSkinTones(raw) { [weak self] choice in
            self?.onEmoji?(choice)
            EmojiRecents.use(choice)
            collectionView.reloadData()
        }
        cell.pressedColor = colors.selection
        return cell
    }

    private func sectionTitle(_ section: Int) -> String {
        sections.indices.contains(section) ? sections[section].name.uppercased() : ""
    }

    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String,
                        at indexPath: IndexPath) -> UICollectionReusableView {
        let t = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "t", for: indexPath) as! EmojiTitle
        t.label.text = sectionTitle(indexPath.section)
        t.label.textColor = colors.title
        return t
    }

    func collectionView(_ collectionView: UICollectionView, didHighlightItemAt indexPath: IndexPath) {
        Feedback.prepare()   // the tap's feedback comes on lift
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        let e = EmojiSkinTone.preferred(sections[indexPath.section].emoji[indexPath.item])
        Feedback.click()
        onEmoji?(e)
        EmojiRecents.use(e)
        // The visible recents section updates the next time the panel opens (no jumping while picking).
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView.isDragging || scrollView.isDecelerating else { return }
        let s = layout.section(atOffset: scrollView.contentOffset.x)
        if s != selectedCategory { selectedCategory = s; updateSelection() }
    }

    // MARK: Skin tones

    private var tonePopup: MoreKeysPopup?

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        let host: UIView = superview ?? self
        switch g.state {
        case .began:
            guard let ip = collection.indexPathForItem(at: g.location(in: collection)),
                  let cell = collection.cellForItem(at: ip) else { return }
            let e = sections[ip.section].emoji[ip.item]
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
                onEmoji?(choice)
                EmojiRecents.use(choice)
                collection.reloadData()
            }
            tonePopup?.removeFromSuperview()
            tonePopup = nil
        default:
            tonePopup?.removeFromSuperview()
            tonePopup = nil
        }
    }

    // MARK: Actions

    private func scroll(to section: Int) {
        guard layout.sectionX.indices.contains(section) else { return }
        let maxX = max(0, collection.contentSize.width - collection.bounds.width)
        let x = min(max(0, layout.sectionX[section] - EmojiMetrics.firstColumnX), maxX)
        collection.setContentOffset(CGPoint(x: x, y: 0), animated: false)
    }

    @objc private func categoryTapped(_ b: UIButton) {
        Feedback.click()
        if b.tag == 0, sections.first?.emoji.isEmpty == true {
            // The recents section is empty (no columns): say so instead of doing nothing.
            showEmptyHint()
            return
        }
        scroll(to: b.tag)
        selectedCategory = b.tag
        updateSelection()
    }

    private func showEmptyHint() {
        emptyHint.layer.removeAllAnimations()
        collection.alpha = 0.15
        emptyHint.alpha = 1
        UIView.animate(withDuration: 0.3, delay: 1.6, options: [.allowUserInteraction]) {
            self.emptyHint.alpha = 0
            self.collection.alpha = 1
        }
    }

    @objc private func alphabetTapped() {
        Feedback.click()
        onAlphabet?()
    }

    @objc private func deleteDown() {
        Feedback.click(.delete)
        onDelete?()
        deleteTimer?.invalidate()
        deleteTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            self?.deleteTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { _ in self?.onDelete?() }
        }
    }

    @objc private func deleteUp() {
        deleteTimer?.invalidate()
        deleteTimer = nil
    }
}

/// One emoji (grid and search results). A label, not a button: renders crisply at any size.
final class EmojiCell: UICollectionViewCell {
    let label = UILabel()
    var pressedColor: UIColor = .gray

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .button
        label.textAlignment = .center
        label.frame = contentView.bounds
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(label)
        contentView.layer.cornerRadius = 8
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet { contentView.backgroundColor = isHighlighted ? pressedColor : .clear }
    }

    /// VoiceOver speaks the emoji's name in the user's language (from the character itself).
    override var accessibilityLabel: String? {
        get { label.text }
        set {}
    }

    private var skinToneEmoji: String?
    private var skinTonePick: ((String) -> Void)?

    /// Stores metadata without allocating 6 `UIAccessibilityCustomAction` closures per cell dequeue;
    /// VoiceOver builds the actions lazily only when queried.
    func setSkinTones(_ emoji: String, pick: @escaping (String) -> Void) {
        skinToneEmoji = emoji
        skinTonePick = pick
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard let emoji = skinToneEmoji, let pick = skinTonePick, EmojiSkinTone.supports(emoji) else { return nil }
            return EmojiSkinTone.variants(emoji).map { variant in
                UIAccessibilityCustomAction(name: variant) { _ in
                    EmojiSkinTone.remember(variant)
                    pick(variant)
                    return true
                }
            }
        }
        set { super.accessibilityCustomActions = newValue }
    }
}

final class EmojiTitle: UICollectionReusableView {
    let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = EmojiGridLayout.titleFont
        label.frame = bounds
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }
}
