import Foundation

/// What a key does on the keyboard.
public enum KeyAction: Equatable, Hashable {
    case character(String)  // inserts text (letters, digits, punctuation)
    case shift
    case delete
    case space
    case enter
    case symbols            // ?123 -> symbols page
    case symbolsShift       // =\< -> second symbols page
    case alphabet           // ABC -> letters
    case emoji              // emoji panel (long-press space switches the language)
    case nextKeyboard       // system globe (only when the host requires it)
    case quickAction        // Configurable action key left of the space bar
}

public struct KeySpec: Equatable {
    public var action: KeyAction
    /// Long-press alternatives.
    public var moreKeys: [String]
    /// Relative width in units; a normal letter key is 1.0.
    public var width: Double
    /// Label-only keys without a keycap background (compact number row): label only.
    public var noBackground = false

    public init(_ action: KeyAction, moreKeys: [String] = [], width: Double = 1.0, noBackground: Bool = false) {
        self.action = action; self.moreKeys = moreKeys; self.width = width; self.noBackground = noBackground
    }

    public static func char(_ s: String, _ more: [String] = []) -> KeySpec { KeySpec(.character(s), moreKeys: more) }

    public var isLetter: Bool {
        if case .character(let s) = action, let f = s.unicodeScalars.first { return CharacterSet.letters.contains(f) }
        return false
    }
}

public struct LayoutRow: Equatable {
    public var keys: [KeySpec]
    /// Relative row height (compact number row is 0.8).
    public var heightFactor: Double
    public init(_ keys: [KeySpec], heightFactor: Double = 1) { self.keys = keys; self.heightFactor = heightFactor }
}

public enum LayoutPage: Equatable { case letters, symbols, symbolsShift }

public struct KeyboardLayout: Equatable {
    public var name: String
    public var rows: [LayoutRow]
    public var shiftable: Bool

    /// Sum of the rows' height factors (for the keyboard height).
    public var rowUnits: Double { rows.reduce(0) { $0 + $1.heightFactor } }

    /// Optional number row on top of the letters (moreKeys from AOSP morekeys_symbols_*).
    /// Compact (default): 0.8 high, digits without key backgrounds; otherwise full keys.
    public func withNumberRow(compact: Bool = true) -> KeyboardLayout {
        var l = self
        var row = Layouts.numberRow
        if compact {
            row.keys = row.keys.map { var k = $0; k.noBackground = true; return k }
        } else {
            row.heightFactor = 1
        }
        l.rows.insert(row, at: 0)
        return l
    }

    /// Replaces every key with `action` (e.g. the emoji key by the configured action key).
    public func replacing(_ action: KeyAction, with new: KeyAction) -> KeyboardLayout {
        var l = self
        for r in l.rows.indices {
            for k in l.rows[r].keys.indices where l.rows[r].keys[k].action == action {
                l.rows[r].keys[k].action = new
            }
        }
        return l
    }

    /// Quick period key: the period's long-press becomes the flick set `! , . ?`.
    public func withQuickPeriod() -> KeyboardLayout {
        var l = self
        for r in l.rows.indices {
            for k in l.rows[r].keys.indices where l.rows[r].keys[k].action == .character(".")
                && l.rows[r].keys.contains(where: { $0.action == .enter }) {
                l.rows[r].keys[k].moreKeys = Layouts.quickPeriodKeys
            }
        }
        return l
    }
}

/// Built-in keyboard layouts
/// (LatinScript/german.yaml, Default/qwerty.yaml, Special/symbols*.yaml).
/// TODO: parse the YAML files directly (see docs/DECISIONS.md, D-005).
public enum Layouts {
    // Locale moreKeys roughly following AOSP's per-language "morekeys_*" text tables.
    static let moreDE: [String: [String]] = [
        "a": ["ä", "à", "á", "â", "ã", "å", "æ"],
        "e": ["é", "è", "ê", "ë", "ė"],
        "i": ["í", "ì", "î", "ï"],
        "o": ["ö", "ó", "ò", "ô", "õ", "ø", "œ"],
        "u": ["ü", "ú", "ù", "û"],
        "s": ["ß", "ś", "š"],
        "c": ["ç", "ć", "č"],
        "n": ["ñ", "ń"],
        "y": ["ÿ"],
        "z": ["ž", "ź", "ż"],
    ]
    static let moreEN: [String: [String]] = [
        "a": ["à", "á", "â", "ä", "æ", "ã", "å"],
        "e": ["è", "é", "ê", "ë"],
        "i": ["î", "ï", "í", "ì"],
        "o": ["ô", "ö", "ò", "ó", "œ", "ø", "õ"],
        "u": ["û", "ü", "ù", "ú"],
        "s": ["ß"],
        "c": ["ç"],
        "n": ["ñ"],
    ]

    static let numberRow = LayoutRow([
        .char("1", ["¹", "½", "⅓", "¼", "⅛"]), .char("2", ["²", "⅔"]), .char("3", ["³", "¾", "⅜"]),
        .char("4", ["⁴"]), .char("5", ["⅝"]), .char("6"), .char("7", ["⅞"]), .char("8"), .char("9"),
        .char("0", ["ⁿ", "∅"]),
    ], heightFactor: 0.8)

    /// Quick period key, in flick order: slide left for `,` then `!`, right for `?`.
    public static let quickPeriodKeys = ["!", ",", ".", "?"]

    static func letters(_ s: String, _ more: [String: [String]]) -> [KeySpec] {
        s.split(separator: " ").map { .char(String($0), more[String($0)] ?? []) }
    }

    static func bottomRow(page: LayoutPage, showGlobe: Bool) -> LayoutRow {
        var keys: [KeySpec] = []
        keys.append(KeySpec(page == .letters ? .symbols : .alphabet, width: 1.5))
        if showGlobe { keys.append(KeySpec(.nextKeyboard, width: 1.1)) }
        keys.append(KeySpec(.emoji, width: 1.1))
        // Letters: ", ." around the space bar. Symbol pages: like iOS, only the space bar
        // (both marks sit in the punctuation row above).
        let letters = page == .letters
        if letters { keys.append(.char(",", [";", ":", "!", "?"])) }
        // Width is a fallback only: the space bar fills whatever the other rows leave (see place()).
        keys.append(KeySpec(.space, width: showGlobe ? 3.6 : 4.7))
        if letters { keys.append(.char(".", ["…", "!", "?", "'", "\"", "-", "/", "@"])) }
        keys.append(KeySpec(.enter, width: 1.6))
        return LayoutRow(keys)
    }

    public static func german(showGlobe: Bool) -> KeyboardLayout {
        KeyboardLayout(name: "Deutsch", rows: [
            LayoutRow(letters("q w e r t z u i o p ü", moreDE)),
            LayoutRow(letters("a s d f g h j k l ö ä", moreDE)),
            LayoutRow([KeySpec(.shift, width: 1.5)] + letters("y x c v b n m", moreDE) + [KeySpec(.delete, width: 1.5)]),
            bottomRow(page: .letters, showGlobe: showGlobe),
        ], shiftable: true)
    }

    public static func qwerty(showGlobe: Bool) -> KeyboardLayout {
        KeyboardLayout(name: "English", rows: [
            LayoutRow(letters("q w e r t y u i o p", moreEN)),
            LayoutRow(letters("a s d f g h j k l", moreEN)),
            LayoutRow([KeySpec(.shift, width: 1.5)] + letters("z x c v b n m", moreEN) + [KeySpec(.delete, width: 1.5)]),
            bottomRow(page: .letters, showGlobe: showGlobe),
        ], shiftable: true)
    }

    // AOSP-style accents for the other bundled languages.
    static let moreES: [String: [String]] = [
        "a": ["á", "à", "ä", "â", "ã", "å", "ª"], "e": ["é", "è", "ë", "ê"], "i": ["í", "ì", "ï", "î"],
        "o": ["ó", "ò", "ö", "ô", "õ", "º"], "u": ["ú", "ü", "ù", "û"], "n": ["ñ"], "c": ["ç"],
    ]
    static let moreFR: [String: [String]] = [
        "a": ["à", "â", "æ", "á", "ä"], "e": ["é", "è", "ê", "ë"], "i": ["î", "ï", "ì", "í"],
        "o": ["ô", "œ", "ö", "ò", "ó"], "u": ["ù", "û", "ü", "ú"], "c": ["ç"], "y": ["ÿ"],
    ]
    static let moreIT: [String: [String]] = [
        "a": ["à", "á", "â", "ä"], "e": ["è", "é", "ê", "ë"], "i": ["ì", "í", "î", "ï"],
        "o": ["ò", "ó", "ô", "ö"], "u": ["ù", "ú", "û", "ü"],
    ]
    static let morePT: [String: [String]] = [
        "a": ["á", "ã", "à", "â", "ª"], "e": ["é", "ê", "è"], "i": ["í", "ì", "î"],
        "o": ["ó", "õ", "ô", "ò", "º"], "u": ["ú", "ü", "ù"], "c": ["ç"],
    ]
    static let moreRU: [String: [String]] = ["е": ["ё"], "ь": ["ъ"]]

    /// Letters page for a language code (default layout per language).
    public static func letters(language: String, showGlobe: Bool) -> KeyboardLayout {
        func make(_ name: String, _ r1: String, _ r2: String, _ r3: String, _ more: [String: [String]]) -> KeyboardLayout {
            KeyboardLayout(name: name, rows: [
                LayoutRow(letters(r1, more)),
                LayoutRow(letters(r2, more)),
                LayoutRow([KeySpec(.shift, width: 1.5)] + letters(r3, more) + [KeySpec(.delete, width: 1.5)]),
                bottomRow(page: .letters, showGlobe: showGlobe),
            ], shiftable: true)
        }
        switch language {
        case "de": return german(showGlobe: showGlobe)
        case "es": return make("Español", "q w e r t y u i o p", "a s d f g h j k l ñ", "z x c v b n m", moreES)
        case "pt_br": return make("Português", "q w e r t y u i o p", "a s d f g h j k l ç", "z x c v b n m", morePT)
        case "fr": return make("Français", "a z e r t y u i o p", "q s d f g h j k l m", "w x c v b n '", moreFR)
        case "it": return make("Italiano", "q w e r t y u i o p", "a s d f g h j k l", "z x c v b n m", moreIT)
        case "ru": return make("Русский", "й ц у к е н г ш щ з х", "ф ы в а п р о л д ж э", "я ч с м и т ь б ю", moreRU)
        default: return qwerty(showGlobe: showGlobe)
        }
    }

    /// iOS's middle row on both symbol pages: five wider punctuation keys between the page switch
    /// and delete (1.5 + 5 × 1.4 + 1.5 = 10 units).
    static func symbolPunctuationRow(switchTo page: KeyAction) -> LayoutRow {
        LayoutRow([KeySpec(page, width: 1.5),
                   KeySpec(.character("."), moreKeys: ["…"], width: 1.4),
                   KeySpec(.character(","), width: 1.4),
                   KeySpec(.character("?"), moreKeys: ["¿"], width: 1.4),
                   KeySpec(.character("!"), moreKeys: ["¡"], width: 1.4),
                   KeySpec(.character("'"), moreKeys: ["‘", "’", "‚", "`", "‹", "›"], width: 1.4),
                   KeySpec(.delete, width: 1.5)])
    }

    static let currencies = ["€", "$", "£", "¥", "¢", "₩", "₽", "₹", "₺", "₿"]

    /// Same positions as the German iOS keyboard ("123" page); long-press alternates like iOS,
    /// plus additional common symbols.
    public static func symbols(showGlobe: Bool) -> KeyboardLayout {
        let digits: [KeySpec] = [
            .char("1", ["¹", "½", "⅓", "¼", "⅛"]), .char("2", ["²", "⅔"]), .char("3", ["³", "¾", "⅜"]),
            .char("4", ["⁴"]), .char("5", ["⅝"]), .char("6"), .char("7", ["⅞"]), .char("8"), .char("9"),
            .char("0", ["°", "ⁿ", "∅"]),
        ]
        let r2: [KeySpec] = [
            .char("-", ["–", "—", "•", "·"]), .char("/", ["\\"]), .char(":"), .char(";"), .char("("), .char(")"),
            .char("€", currencies.filter { $0 != "€" }), .char("&", ["§", "¶"]), .char("@"),
            .char("\"", ["„", "“", "”", "«", "»"]),
        ]
        return KeyboardLayout(name: "Symbols", rows: [
            LayoutRow(digits), LayoutRow(r2),
            symbolPunctuationRow(switchTo: .symbolsShift),
            bottomRow(page: .symbols, showGlobe: showGlobe),
        ], shiftable: false)
    }

    public enum NumberPad: Equatable, Sendable { case number, decimal, phone }

    /// Number and phone layouts for numeric fields: a 3×3 digit block with a function column.
    public static func numberPad(_ kind: NumberPad, decimalSeparator: String = ",") -> KeyboardLayout {
        let w = 2.5
        func d(_ s: String, _ more: [String] = []) -> KeySpec { KeySpec(.character(s), moreKeys: more, width: w) }
        let other = decimalSeparator == "," ? "." : ","
        let topRight: KeySpec, bottomLeft: KeySpec, bottomRight: KeySpec
        switch kind {
        case .number:
            topRight = d("-", ["+", "/", "*"])
            bottomLeft = KeySpec(.alphabet, width: w)
            bottomRight = d(".", [","])
        case .decimal:
            topRight = d("-", ["+", "/", "*"])
            bottomLeft = KeySpec(.alphabet, width: w)
            bottomRight = d(decimalSeparator, [other])
        case .phone:
            topRight = KeySpec(.alphabet, width: w)
            bottomLeft = d("+", ["*", "#", "(", ")", "-", "/", ",", ";"])
            bottomRight = d("#", ["*", "-", "(", ")"])
        }
        return KeyboardLayout(name: "Ziffern", rows: [
            LayoutRow([d("1"), d("2"), d("3"), topRight]),
            LayoutRow([d("4"), d("5"), d("6"), KeySpec(.space, width: w)]),
            LayoutRow([d("7"), d("8"), d("9"), KeySpec(.delete, width: w)]),
            LayoutRow([bottomLeft, d("0"), bottomRight, KeySpec(.enter, width: w)]),
        ], shiftable: false)
    }

    /// Same positions as the German iOS keyboard ("#+=" page).
    public static func symbolsShift(showGlobe: Bool) -> KeyboardLayout {
        let r1: [KeySpec] = [
            .char("["), .char("]"), .char("{"), .char("}"), .char("#", ["№"]), .char("%", ["‰"]),
            .char("^", ["√", "π", "∆", "↑", "↓", "←", "→"]), .char("*", ["×", "÷"]), .char("+", ["±"]),
            .char("=", ["≠", "≈", "÷", "×"]),
        ]
        let r2: [KeySpec] = [
            .char("_"), .char("\\"), .char("|"), .char("~", ["≈"]), .char("<", ["≤", "«", "‹"]),
            .char(">", ["≥", "»", "›"]), .char("$", currencies.filter { $0 != "$" }), .char("£"), .char("¥"),
            .char("•", ["◦", "·", "©", "®", "™", "✓", "℅"]),
        ]
        return KeyboardLayout(name: "Symbols 2", rows: [
            LayoutRow(r1), LayoutRow(r2),
            symbolPunctuationRow(switchTo: .symbols),
            bottomRow(page: .symbolsShift, showGlobe: showGlobe),
        ], shiftable: false)
    }
}

// MARK: - Geometry

public struct PlacedKey: Equatable {
    public var spec: KeySpec
    /// Visual frame (with gaps), in points.
    public var frame: Rect
    /// Touch hit box (no gaps; tiles the whole row), in points.
    public var hitBox: Rect
}

/// Platform-neutral rect so the engine stays UIKit-free (unit-testable on macOS).
public struct Rect: Equatable {
    public var x: Double, y: Double, width: Double, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public func contains(_ px: Double, _ py: Double) -> Bool { px >= x && px < maxX && py >= y && py < maxY }
}

public struct PlacedLayout {
    public var keys: [PlacedKey]
    public var width: Double
    public var height: Double
    public var rowHeight: Double
    public var unitWidth: Double

    /// Lays out rows centred: every row is centred; letter rows narrower than the widest row
    /// get the remaining space split between both sides (hit boxes extend into that margin).
    /// The space bar is elastic: it takes the width the widest other row leaves, so the bottom row
    /// never makes the 10-key rows (symbols, English) narrower than the screen.
    /// `topPadding`/`bottomPadding` replace the half gap above the first / below the last row.
    ///
    /// `splitGap` > 0: split keyboard mode. Every
    /// row is cut in the middle by key count; the left half sits at the left edge, the right half
    /// at the right edge, with `splitGap` points of empty space between them. Duplicates the
    /// middle key of odd rows; here it goes to the left half instead, so every letter exists once
    /// in the proximity geometry. The space bar row gets a space bar in each half (the keys left of
    /// the space bar on the left, the rest on the right). The arrow row stays whole.
    public static func place(_ layout: KeyboardLayout, width: Double, rowHeight: Double,
                             hGap: Double = 6, vGap: Double = 10, sidePadding: Double = 3,
                             topPadding: Double? = nil, bottomPadding: Double? = nil,
                             splitGap: Double = 0) -> PlacedLayout {
        let top = topPadding ?? vGap / 2
        let bottom = bottomPadding ?? vGap / 2
        let usable = width - 2 * sidePadding
        let isSpace: (KeySpec) -> Bool = { $0.action == .space }
        let units: ([KeySpec]) -> Double = { $0.reduce(0) { $0 + $1.width } }

        /// Keys laid out side by side, centred in `area`; the outer hit boxes reach `hit`.
        struct Segment { var keys: [KeySpec]; var area: (x: Double, width: Double); var hit: (left: Double, right: Double); var unit: Double }
        var segments: [[Segment]]
        var unit: Double

        let halfWidth = (usable - splitGap) / 2
        if splitGap > 0, halfWidth > 0, let split = splitHalves(layout.rows, units: units) {
            // Both halves share one key width: the widest half fills its side.
            unit = halfWidth / max(split.maxUnits, 1)
            let wholeUnit = usable / max(layout.rows.map { units($0.keys) }.max() ?? 1, 1)
            let leftArea = (x: sidePadding, width: halfWidth)
            let rightArea = (x: width - sidePadding - halfWidth, width: halfWidth)
            segments = layout.rows.indices.map { r in
                guard let (l, rt) = split.halves[r] else {
                    return [Segment(keys: layout.rows[r].keys, area: (sidePadding, usable), hit: (0, width), unit: wholeUnit)]
                }
                return [Segment(keys: l, area: leftArea, hit: (0, leftArea.x + leftArea.width), unit: unit),
                        Segment(keys: rt, area: rightArea, hit: (rightArea.x, width), unit: unit)]
            }
        } else {
            let rigidRows = layout.rows.filter { !$0.keys.contains(where: isSpace) }
            let maxRigid = rigidRows.map { units($0.keys) }.max()
            var rows = layout.rows
            if let maxRigid {
                for r in rows.indices {
                    guard let si = rows[r].keys.firstIndex(where: isSpace) else { continue }
                    let others = rows[r].keys.enumerated().filter { $0.offset != si }.reduce(0) { $0 + $1.element.width }
                    rows[r].keys[si].width = max(maxRigid - others, 2)
                }
            }
            let maxUnits = rows.map { units($0.keys) }.max() ?? 10
            unit = usable / maxUnits
            segments = rows.map { [Segment(keys: $0.keys, area: (sidePadding, usable), hit: (0, width), unit: unit)] }
        }

        let heights = layout.rows.map { rowHeight * $0.heightFactor }
        let totalHeight = heights.reduce(0, +) - vGap + top + bottom
        var keys: [PlacedKey] = []
        var y = top
        for (r, row) in segments.enumerated() {
            let keyHeight = heights[r] - vGap
            let hitTop = r == 0 ? 0 : y - vGap / 2
            let hitBottom = r == segments.count - 1 ? totalHeight : y + keyHeight + vGap / 2
            for seg in row {
                var x = seg.area.x + (seg.area.width - units(seg.keys) * seg.unit) / 2
                for (i, k) in seg.keys.enumerated() {
                    let w = k.width * seg.unit
                    var frame = Rect(x: x + hGap / 2, y: y, width: w - hGap, height: keyHeight)
                    // Like the iOS keyboard: in a narrower row (German y-m row) shift and delete sit at
                    // the edges with a gap to the letters (hit boxes already reach the edges).
                    if i == 0, k.action == .shift { frame.x = seg.area.x + hGap / 2 }
                    if i == seg.keys.count - 1, k.action == .delete {
                        frame.x = seg.area.x + seg.area.width - hGap / 2 - frame.width
                    }
                    let hitLeft = i == 0 ? seg.hit.left : x
                    let hitRight = i == seg.keys.count - 1 ? seg.hit.right : x + w
                    let hit = Rect(x: hitLeft, y: hitTop, width: hitRight - hitLeft, height: hitBottom - hitTop)
                    keys.append(PlacedKey(spec: k, frame: frame, hitBox: hit))
                    x += w
                }
            }
            y += heights[r]
        }
        return PlacedLayout(keys: keys, width: width, height: totalHeight,
                            rowHeight: rowHeight, unitWidth: unit)
    }

    /// Left and right half of every splittable row (nil: kept whole), with the space bars sized
    /// so the bottom row's halves are as wide as the widest letter half; nil if nothing splits.
    static func splitHalves(_ rows: [LayoutRow], units: ([KeySpec]) -> Double)
        -> (halves: [([KeySpec], [KeySpec])?], maxUnits: Double)? {
        var halves: [([KeySpec], [KeySpec])?] = rows.map { row in
            guard row.keys.count >= 2, !row.keys.contains(where: { $0.action == .space }) else { return nil }
            let mid = (row.keys.count + 1) / 2
            return (Array(row.keys[..<mid]), Array(row.keys[mid...]))
        }
        let maxRigid = halves.compactMap { $0.map { max(units($0.0), units($0.1)) } }.max()
        guard let maxRigid else { return nil }
        for (r, row) in rows.enumerated() {
            guard let si = row.keys.firstIndex(where: { $0.action == .space }) else { continue }
            var left = Array(row.keys[..<si]), right = Array(row.keys[(si + 1)...])
            var leftSpace = row.keys[si], rightSpace = row.keys[si]
            leftSpace.width = max(maxRigid - units(left), 2)
            rightSpace.width = max(maxRigid - units(right), 2)
            left.append(leftSpace)
            right.insert(rightSpace, at: 0)
            halves[r] = (left, right)
        }
        let maxUnits = halves.compactMap { $0.map { max(units($0.0), units($0.1)) } }.max() ?? maxRigid
        return (halves, maxUnits)
    }

    /// Total height `place` produces for `rows` rows.
    public static func height(rows: Int, rowHeight: Double, vGap: Double = 10,
                              topPadding: Double, bottomPadding: Double) -> Double {
        height(rowUnits: Double(rows), rowHeight: rowHeight, vGap: vGap, topPadding: topPadding, bottomPadding: bottomPadding)
    }

    /// Height for rows whose height factors add up to `rowUnits`.
    public static func height(rowUnits: Double, rowHeight: Double, vGap: Double = 10,
                              topPadding: Double, bottomPadding: Double) -> Double {
        rowUnits * rowHeight - vGap + topPadding + bottomPadding
    }

    public func key(at x: Double, _ y: Double) -> PlacedKey? {
        if let k = keys.first(where: { $0.hitBox.contains(x, y) }) { return k }
        // Outside every hit box (e.g. below the last row): nearest centre.
        return keys.min { hypot($0.frame.midX - x, $0.frame.midY - y) < hypot($1.frame.midX - x, $1.frame.midY - y) }
    }

    /// Native geometry for the spatial model. Coordinates scaled to integer "pixels".
    public func makeGeometry(scale: Double) -> KeyboardGeometry? {
        KeyboardGeometry(width: Int32(width * scale), height: Int32(height * scale),
                         mostCommonKeyWidth: Int32(unitWidth * scale), mostCommonKeyHeight: Int32(rowHeight * scale),
                         keys: geometryKeys(scale: scale))
    }

    /// The character keys' hit boxes as handed to the native spatial model.
    func geometryKeys(scale: Double) -> [GeometryKey] {
        keys.compactMap { k in
            guard case .character(let s) = k.spec.action, let u = s.unicodeScalars.first, s.unicodeScalars.count == 1 else { return nil }
            return GeometryKey(code: Int32(u.value),
                               x: Int32(k.hitBox.x * scale), y: Int32(k.hitBox.y * scale),
                               width: Int32(k.hitBox.width * scale), height: Int32(k.hitBox.height * scale))
        }
    }
}
