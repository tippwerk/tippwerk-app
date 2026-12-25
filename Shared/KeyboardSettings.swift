import Foundation

/// Settings shared between the app (writes) and the keyboard extension (reads) through the
/// App Group. The extension can only read the group container with "Allow Full Access";
/// without it every setting falls back to its default.
struct KeyboardSettings {
    /// From Info.plist ("AppGroup" = group.$(APP_BUNDLE_ID), see Config/).
    /// Sideloaded with AltStore/SideStore, the group is renamed on re-signing and listed in
    /// "ALTAppGroups" instead.
    static let appGroup: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let declared = info["AppGroup"] as? String ?? "group.app.tippwerk"
        if let alt = info["ALTAppGroups"] as? [String], !alt.isEmpty {
            return alt.first { $0.hasPrefix(declared) } ?? alt[0]
        }
        return declared
    }()
    /// Set by the keyboard when it runs with Full Access (it can only write here then); read by
    /// the setup wizard.
    static let fullAccessSeenKey = "status.fullAccessSeen"
    /// Mirrors the app's developer mode: the keyboard writes its debug logs (lifecycle, swipes,
    /// memory; App Group keys "debugHeight", "debugGestures", "memoryLog") only while it is on.
    static let debugLoggingKey = "status.debugLogging"
    /// Suggestion timing and memory measured by the keyboard while typing (PerfStats; numbers only).
    static let perfStatsKey = "status.perfStats"
    /// Created once: UserDefaults(suiteName:) on every access was measurable per keystroke.
    /// (The instance still sees changes the app makes.)
    static let defaults: UserDefaults = UserDefaults(suiteName: appGroup) ?? .standard
    /// Cached once per process: avoids repeated `containermanagerd` XPC calls on launch.
    static let groupContainerURL: URL? = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    /// JSON-lines typing log (see TypingRecorder), written by the keyboard, exported by the app.
    /// Under Library/, where `devicectl device copy from --domain-type appGroupDataContainer` reaches
    /// it on a development device (the container root isn't); moved there from the root once.
    static let typingLogDirectory: URL? = {
        guard let root = groupContainerURL else { return nil }
        let dir = root.appendingPathComponent("Library/TypingLog", isDirectory: true)
        let old = root.appendingPathComponent("TypingLog", isDirectory: true)
        let fm = FileManager.default
        if fm.fileExists(atPath: old.path) {
            if !fm.fileExists(atPath: dir.path) {
                try? fm.moveItem(at: old, to: dir)
            } else if let files = try? fm.contentsOfDirectory(at: old, includingPropertiesForKeys: nil) {
                for f in files where !fm.fileExists(atPath: dir.appendingPathComponent(f.lastPathComponent).path) {
                    try? fm.moveItem(at: f, to: dir.appendingPathComponent(f.lastPathComponent))
                }
                if (try? fm.contentsOfDirectory(atPath: old.path))?.isEmpty == true { try? fm.removeItem(at: old) }
            }
        }
        return dir
    }()

    enum Key: String, CaseIterable {
        case autoCorrect, autoCorrectStrength, autoCapitalize, doubleSpacePeriod, predictions
        case learnWords, keyPreview, haptics, language, deleteSwipe
        case numberRow, keyHints, spaceSwipe, deleteHoldWords, emojiSuggestions
        /// hapticIntensity: Double 0.1–1 (UIImpactFeedbackGenerator intensity).
        case keySound, hapticIntensity, gestureTyping
        /// Long-press duration in ms (100–700, default 300); space bar hold: "language" / "cursor".
        case longPressDelay, spaceHold
        /// Swipe: show the trail, max trail length in points (0 = unlimited),
        /// suggestion bar after a swipe ("top3" / "top4"), swipes in all enabled languages.
        case gestureTrail, gestureTrailLength, gestureSuggestMode, gestureMultilingual
        /// Automatic spaces mode: "all" / "suggestions" / "none".
        case autoSpaceMode
        /// Personal dictionary: [String] words, [String: String] shortcut -> phrase; blacklist: [String].
        case personalWords, personalShortcuts, blacklist
        /// Spelling help per language ([language id: [SpellingRule id: Bool]]; absent = on where it applies).
        case spellingRules
        /// Personal dictionary entry -> language id (absent = all languages).
        case personalWordLanguages
        /// Multilingual bucket ([String] language ids): while typing a language in the bucket,
        /// the other enabled languages in the bucket also suggest.
        case multilingualBucket
        /// Keyboard: number row style ("compact" / "keys"), quick period key, show the
        /// suggestion bar, action on the key left of the space bar (an action id, default "emoji")
        /// and when it is held (an action id, default "voice"; "actionBar" shows the action bar).
        case numberRowStyle, quickPeriod, showSuggestionRow, actionKey, actionKeyHold
        /// Free resizing per orientation: ["height": 1.0, "side": 0, "bottom": 0,
        /// "oneHandedWidth": 0.82, "split": false, "splitGap": 0.3] (height factor, paddings in
        /// points, one-handed width fraction, split keyboard mode and its gap as a fraction
        /// of the width).
        case sizePortrait, sizeLandscape
        case keyBorders
        /// Return key filled with the theme's colour in every field, not only Search/Go/Send/Done.
        case returnAlwaysColored
        /// Developer "touch typing mode": letters hidden, other key labels faded.
        case hiddenKeys
        /// Action ids pinned to the action bar, in order ([String]); the › that opens it at the
        /// left of the suggestion bar (default on).
        case actionBar, actionToggle
        /// Letter layout per language ([language: layout id], absent = the language's own) and
        /// Long-press key kinds in order (ids of `Layouts.MoreKeySource`).
        case letterLayouts, moreKeySources, moreKeySourceOrder
        /// Developer tuning: own auto-correction threshold (Double; absent = the strength preset's) and
        /// the language model's strength (Double multiplier, default 1).
        case autoCorrectThreshold, lmStrength
        /// Custom themes from the theme editor: JSON array of `CustomTheme` as a string.
        case customThemes
        case theme, oneHanded, enabledLanguages, transformerLM
        /// Timestamp of the last "forget learned words" request from the app.
        case forgetLearnedWordsAt
        /// Opt-in on-device typing log for model evaluation (Bool, default off).
        case typingLog
        /// Learned per-key thumb offset calibration (JSON Data of TouchOffsetCalibrator entries).
        case touchOffsets
    }

    static func bool(_ key: Key, default value: Bool = true) -> Bool {
        defaults.object(forKey: key.rawValue) as? Bool ?? value
    }

    private static let migratedAutoCorrectNormalKey = "migratedAutoCorrectNormalV1"

    /// One-time migration: existing installs that stored "modest" (or nothing) as the old default
    /// move to "normal" once, while preserving any choice the user makes afterwards.
    static func migrateAutoCorrectStrengthIfNeeded() {
        guard !defaults.bool(forKey: migratedAutoCorrectNormalKey) else { return }
        defaults.set("normal", forKey: Key.autoCorrectStrength.rawValue)
        defaults.set(true, forKey: migratedAutoCorrectNormalKey)
    }

    /// "modest" / "normal" / "aggressive" (legacy "veryAggressive" maps to "aggressive")
    static var autoCorrectStrength: String {
        migrateAutoCorrectStrengthIfNeeded()
        switch defaults.string(forKey: Key.autoCorrectStrength.rawValue) {
        case "modest": return "modest"
        case "aggressive", "veryAggressive": return "aggressive"
        default: return "normal"
        }
    }
    /// Swipe left on backspace: "off" / "characters" / "words" (default: characters).
    static var deleteSwipe: String { defaults.string(forKey: Key.deleteSwipe.rawValue) ?? "characters" }
    /// Horizontal swipe on the space bar: "cursor" / "language" / "off".
    static var spaceSwipe: String { defaults.string(forKey: Key.spaceSwipe.rawValue) ?? "cursor" }
    /// Key press haptic intensity (0.1–1, default 0.6).
    static var hapticIntensity: Double {
        if let v = defaults.object(forKey: Key.hapticIntensity.rawValue) as? Double { return min(max(v, 0.1), 1) }
        return 0.6
    }
    static var personalWords: [String] { defaults.stringArray(forKey: Key.personalWords.rawValue) ?? [] }
    static var personalWordLanguages: [String: String] {
        defaults.dictionary(forKey: Key.personalWordLanguages.rawValue) as? [String: String] ?? [:]
    }
    /// Personal words for a language: its own plus those for all languages.
    static func personalWords(for language: String) -> [String] {
        let langs = personalWordLanguages
        return personalWords.filter { langs[$0] == nil || langs[$0] == language }
    }
    static func personalShortcuts(for language: String) -> [String: String] {
        let langs = personalWordLanguages
        return personalShortcuts.filter { langs[$0.value] == nil || langs[$0.value] == language }
    }
    static var personalShortcuts: [String: String] {
        defaults.dictionary(forKey: Key.personalShortcuts.rawValue) as? [String: String] ?? [:]
    }
    static var blacklist: [String] { defaults.stringArray(forKey: Key.blacklist.rawValue) ?? [] }
    static func addToBlacklist(_ word: String) {
        var list = blacklist
        guard !list.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) else { return }
        list.append(word)
        defaults.set(list, forKey: Key.blacklist.rawValue)
    }
    static func removeFromBlacklist(_ word: String) {
        var list = blacklist
        let before = list.count
        list.removeAll { $0.caseInsensitiveCompare(word) == .orderedSame }
        if list.count != before {
            defaults.set(list, forKey: Key.blacklist.rawValue)
        }
    }
    /// Long-press duration in seconds.
    static var longPressDelay: TimeInterval {
        let ms = defaults.object(forKey: Key.longPressDelay.rawValue) as? Int ?? 300
        return TimeInterval(min(max(ms, 25), 1200)) / 1000
    }
    static var spaceHold: String { defaults.string(forKey: Key.spaceHold.rawValue) ?? "language" }
    static var gestureSuggestMode: String { defaults.string(forKey: Key.gestureSuggestMode.rawValue) ?? "top3" }
    /// Maximum visible swipe trail length in points; `nil` means unlimited (stored as <= 0).
    static var gestureTrailLength: Double? {
        guard let n = defaults.object(forKey: Key.gestureTrailLength.rawValue) as? NSNumber else {
            return SwipeTrail.defaultMaxLength
        }
        let v = n.doubleValue
        if v <= 0 { return nil }
        return min(max(v, SwipeTrail.minLength), SwipeTrail.maxLength)
    }
    static func letterLayout(_ language: String) -> String? {
        (defaults.dictionary(forKey: Key.letterLayouts.rawValue) as? [String: String])?[language]
    }
    static func setLetterLayout(_ id: String?, for language: String) {
        var d = defaults.dictionary(forKey: Key.letterLayouts.rawValue) as? [String: String] ?? [:]
        d[language] = id
        defaults.set(d, forKey: Key.letterLayouts.rawValue)
    }
    static func defaultLayoutId(for language: String) -> String? {
        switch language {
        case "de": "qwertz"
        case "fr": "azerty"
        case "ru": nil
        default: "qwerty"
        }
    }
    static func defaultLayoutName(for language: String) -> String {
        switch language {
        case "de": "QWERTZ"
        case "fr": "AZERTY"
        case "ru": "ЙЦУКЕН"
        default: "QWERTY"
        }
    }
    static func layoutAlternatives(for language: String) -> [(String, String)] {
        let defId = defaultLayoutId(for: language)
        return layoutAlternatives.filter { $0.0 != defId }
    }

    /// Mirrors KeyboardEngine's Layouts.alternatives / MoreKeySource (the app doesn't link the engine).
    static let layoutAlternatives = [("qwertz", "QWERTZ"), ("qwerty", "QWERTY"), ("azerty", "AZERTY"), ("dvorak", "Dvorak"),
                                     ("colemak", "Colemak"), ("colemak_dh", "Colemak-DH"), ("workman", "Workman")]
    static let moreKeySourceInfo = [("language", String(localized: "Language keys")), ("otherLanguages", String(localized: "Characters from other enabled languages")),
                                    ("numbers", String(localized: "Numbers (top row)")), ("symbols", String(localized: "Special characters")),
                                    ("actions", String(localized: "Quick actions (e.g. copy on c)"))]
    static let defaultMoreKeySources = ["language", "numbers", "symbols", "actions"]
    static var moreKeySources: [String] {
        var seen = Set<String>()
        return (defaults.stringArray(forKey: Key.moreKeySources.rawValue) ?? defaultMoreKeySources)
            .filter { id in moreKeySourceInfo.contains { $0.0 == id } && seen.insert(id).inserted }
    }
    /// All kinds in the user's order (enabled or not), for the settings list.
    static var moreKeySourceOrder: [String] {
        let all = moreKeySourceInfo.map(\.0)
        var order = (defaults.stringArray(forKey: Key.moreKeySourceOrder.rawValue) ?? moreKeySources).filter(all.contains)
        var seen = Set<String>()
        order = order.filter { seen.insert($0).inserted }
        return order + all.filter { !order.contains($0) }
    }

    static var autoSpaceMode: String { defaults.string(forKey: Key.autoSpaceMode.rawValue) ?? "suggestions" }
    struct Size: Equatable {
        var height: Double = 1
        var side: Double = 0
        var bottom: Double = 0
        var oneHandedWidth: Double = 0.82
        var split = false
        var splitGap: Double = 0.3

        /// Limits of the app's sliders, also used by the keyboard's resize mode.
        static let heightRange = 0.7...1.3
        static let sideRange = 0.0...48
        static let bottomRange = 0.0...40
        static let oneHandedWidthRange = 0.6...0.95
        static let splitGapRange = 0.15...0.5
    }
    static func size(landscape: Bool) -> Size {
        let key = landscape ? Key.sizeLandscape : Key.sizePortrait
        var s = Size()
        if let d = defaults.dictionary(forKey: key.rawValue) {
            s.height = d["height"] as? Double ?? s.height
            s.side = d["side"] as? Double ?? s.side
            s.bottom = d["bottom"] as? Double ?? s.bottom
            s.oneHandedWidth = d["oneHandedWidth"] as? Double ?? s.oneHandedWidth
            s.split = d["split"] as? Bool ?? s.split
            s.splitGap = d["splitGap"] as? Double ?? s.splitGap
        }
        return s
    }
    static func setSize(_ s: Size, landscape: Bool) {
        defaults.set(["height": s.height, "side": s.side, "bottom": s.bottom, "oneHandedWidth": s.oneHandedWidth,
                      "split": s.split, "splitGap": s.splitGap] as [String: Any],
                     forKey: (landscape ? Key.sizeLandscape : Key.sizePortrait).rawValue)
    }
    /// Language ids with a bundled dictionary (same list as the keyboard's `Language`).
    static let languageIds = ["de", "en", "es", "fr", "it", "pt_br", "ru"]
    /// Enabled multilingual languages (default: all bundled languages).
    static var multilingualBucket: Set<String> {
        if let ids = defaults.stringArray(forKey: Key.multilingualBucket.rawValue) { return Set(ids) }
        return Set(languageIds)
    }
    static func setMultilingual(_ on: Bool, for language: String) {
        var bucket = multilingualBucket
        if on { bucket.insert(language) } else { bucket.remove(language) }
        defaults.set(languageIds.filter(bucket.contains), forKey: Key.multilingualBucket.rawValue)
    }
    static var language: String { defaults.string(forKey: Key.language.rawValue) ?? "en" }
    /// Whether a spelling rule is in effect for a language: only where it applies, on by default.
    static func spellingRule(_ rule: SpellingRule, for language: String) -> Bool {
        guard SpellingRule.applicable(to: language).contains(rule) else { return false }
        let all = defaults.dictionary(forKey: Key.spellingRules.rawValue) as? [String: [String: Bool]]
        return all?[language]?[rule.rawValue] ?? true
    }
    static func setSpellingRule(_ rule: SpellingRule, _ on: Bool, for language: String) {
        var all = defaults.dictionary(forKey: Key.spellingRules.rawValue) as? [String: [String: Bool]] ?? [:]
        all[language, default: [:]][rule.rawValue] = on
        defaults.set(all, forKey: Key.spellingRules.rawValue)
    }
    static var forgetLearnedWordsAt: Double { defaults.double(forKey: Key.forgetLearnedWordsAt.rawValue) }
}

/// Spelling help on top of base dictionary suggestions (KeyboardEngine's `SpellingRules`), switchable per
/// language in the app. Offered only for languages whose alphabet has the characters involved.
enum SpellingRule: String, CaseIterable {
    /// ae/oe/ue -> ä/ö/ü for unknown words.
    case umlautDigraphs
    /// ss -> ß for Swiss / rare spellings.
    case eszett
    /// Never auto-correct typed accents away.
    case keepTypedAccents
    /// Accent-only fixes in the language beat words valid only in another language ("fur" -> "für").
    case accentFixBeatsSecondary

    var title: String {
        switch self {
        case .umlautDigraphs: String(localized: "ae/oe/ue → ä/ö/ü")
        case .eszett: String(localized: "ss → ß (correct Swiss spellings)")
        case .keepTypedAccents: String(localized: "Don’t auto-correct typed accents away")
        case .accentFixBeatsSecondary: String(localized: "Add missing accents even to words of other languages")
        }
    }

    /// The rules each language's alphabet supports, by language id (`KeyboardSettings.languageIds`).
    /// Umlauts and ß: German only; accent rules: languages with accented letters. To support a new
    /// language, add it here; languages not listed get no rules.
    private static let accents: [SpellingRule] = [.keepTypedAccents, .accentFixBeatsSecondary]
    static let byLanguage: [String: [SpellingRule]] = [
        "de": [.umlautDigraphs, .eszett] + accents,
        "es": accents,
        "fr": accents,
        "it": accents,
        "pt_br": accents,
    ]

    static func applicable(to language: String) -> [SpellingRule] { byLanguage[language] ?? [] }
}
