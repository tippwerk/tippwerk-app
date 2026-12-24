import Foundation

/// Alternative letter layouts and long-press key configuration (which kinds of alternatives a
/// letter offers, and in which order).
extension Layouts {
    public struct Alternative: Sendable {
        public let id: String
        public let name: String
        let rows: [String]
    }

    /// Standard alternative layouts; `;`-keys carry `:` as their first alternative.
    public static let alternatives: [Alternative] = [
        Alternative(id: "qwertz", name: "QWERTZ", rows: ["q w e r t z u i o p", "a s d f g h j k l", "y x c v b n m"]),
        Alternative(id: "qwerty", name: "QWERTY", rows: ["q w e r t y u i o p", "a s d f g h j k l", "z x c v b n m"]),
        Alternative(id: "azerty", name: "AZERTY", rows: ["a z e r t y u i o p", "q s d f g h j k l m", "w x c v b n '"]),
        Alternative(id: "dvorak", name: "Dvorak", rows: ["' , . p y f g c r l", "a o e u i d h t n s", "q j k x b m w v z"]),
        Alternative(id: "colemak", name: "Colemak", rows: ["q w f p g j l u y ;", "a r s t d h n e i o", "z x c v b k m"]),
        Alternative(id: "colemak_dh", name: "Colemak-DH", rows: ["q w f p b j l u y ;", "a r s t g m n e i o", "z x c d v k h"]),
        Alternative(id: "workman", name: "Workman", rows: ["q d r w b j f u p ;", "a s h t g y n e o i", "z x m c v k l"]),
    ]

    /// The layouts offered for a language: its own default first, then alternatives
    /// excluding duplicates of the language's default (Russian has no Latin alternatives).
    public static func layoutChoices(language: String) -> [(id: String, name: String)] {
        let own = (id: "", name: "Standard (\(letters(language: language, showGlobe: false).name))")
        if language == "ru" { return [own] }
        let defaultId: String = switch language {
        case "de": "qwertz"
        case "fr": "azerty"
        default: "qwerty"
        }
        return [own] + alternatives.filter { $0.id != defaultId }.map { ($0.id, $0.name) }
    }

    static func accentMap(_ language: String) -> [String: [String]] {
        switch language {
        case "de": return moreDE
        case "es": return moreES
        case "fr": return moreFR
        case "it": return moreIT
        case "pt_br": return morePT
        case "ru": return moreRU
        default: return moreEN
        }
    }

    /// Letters page in an alternative layout (`layoutId` from `alternatives`), with the language's
    /// accents; unknown ids give the language's default layout.
    public static func letters(language: String, layoutId: String?, showGlobe: Bool) -> KeyboardLayout {
        guard let id = layoutId, let alt = alternatives.first(where: { $0.id == id }) else {
            return letters(language: language, showGlobe: showGlobe)
        }
        let more = accentMap(language)
        func row(_ s: String) -> [KeySpec] {
            s.split(separator: " ").map { k in
                let c = String(k)
                if c == ";" { return .char(";", [":"]) }
                return .char(c, more[c] ?? [])
            }
        }
        return KeyboardLayout(name: alt.name, rows: [
            LayoutRow(row(alt.rows[0])),
            LayoutRow(row(alt.rows[1])),
            LayoutRow([KeySpec(.shift, width: 1.5)] + row(alt.rows[2]) + [KeySpec(.delete, width: 1.5)]),
            bottomRow(page: .letters, showGlobe: showGlobe),
        ], shiftable: true)
    }

    /// Configurable long-press key kinds.
    public enum MoreKeySource: String, CaseIterable, Sendable {
        case language, otherLanguages, numbers, symbols, actions

        public var title: String {
            switch self {
            case .language: return "Sprachspezifische Zeichen"
            case .otherLanguages: return "Zeichen anderer aktiver Sprachen"
            case .numbers: return "Ziffern (obere Reihe)"
            case .symbols: return "Sonderzeichen"
            case .actions: return "Schnellaktionen"
            }
        }
    }

    public static let defaultMoreKeySources: [MoreKeySource] = [.language, .numbers, .symbols, .actions]

    /// Quick actions among a key's long-press alternatives ("Copy" on c): the action id behind a
    /// marker no one types. By position like the symbols, so they sit where the QWERTY shortcuts
    /// are (Ctrl+Z/X/C/V) in every layout.
    static let quickActionMarker = "\u{1}"
    public static func quickActionId(_ moreKey: String) -> String? {
        moreKey.hasPrefix(quickActionMarker) ? String(moreKey.dropFirst(quickActionMarker.count)) : nil
    }
    static let quickActions: [Int: [Int: String]] = [
        0: [5: "redo"],                                           // y (QWERTY), z (QWERTZ)
        2: [0: "undo", 1: "cut", 2: "copy", 3: "paste"],          // z x c v (QWERTY)
    ]

    /// Symbols by position on the second and third letter rows.
    static let symbolHints: [[String]] = [
        [],
        ["@", "#", "€", "_", "&", "-", "+", "(", ")", "/", "\""],
        ["*", "\"", "'", ":", ";", "!", "?", "%", "="],
    ]
}

extension KeyboardLayout {
    /// Rebuilds the letters' long-press alternatives from `sources` in order (duplicates dropped).
    /// The letters' current alternatives count as the language's own.
    public func withMoreKeys(_ sources: [Layouts.MoreKeySource], otherLanguages: [String] = [], hasNumberRow: Bool = false) -> KeyboardLayout {
        var l = self
        let others = otherLanguages.map(Layouts.accentMap)
        var letterRow = 0
        for r in l.rows.indices {
            let row = l.rows[r]
            // The bottom row (with return) keeps its keys.
            guard row.keys.contains(where: { $0.isLetter }), !row.keys.contains(where: { $0.action == .enter }) else { continue }
            // A number row above has digits only (no letters), so it is skipped here.
            var col = 0
            for k in row.keys.indices {
                guard case .character(let c) = row.keys[k].action, row.keys[k].isLetter || c == "'" || c == ";" || c == "," || c == "." else { continue }
                let own = row.keys[k].moreKeys
                var out: [String] = []
                for s in sources {
                    switch s {
                    case .language: out += own
                    case .otherLanguages: out += others.flatMap { $0[c] ?? [] }
                    case .numbers:
                        if letterRow == 0, col < 10, !hasNumberRow { out.append(String((col + 1) % 10)) }
                    case .symbols:
                        let hints = Layouts.symbolHints[min(letterRow, 2)]
                        if col < hints.count { out.append(hints[col]) }
                    case .actions:
                        if let id = Layouts.quickActions[letterRow]?[col] { out.append(Layouts.quickActionMarker + id) }
                    }
                }
                var seen = Set<String>([c])
                l.rows[r].keys[k].moreKeys = out.filter { seen.insert($0).inserted }
                col += 1
            }
            letterRow += 1
        }
        return l
    }
}
