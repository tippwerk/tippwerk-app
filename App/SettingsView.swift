import SwiftUI
import UniformTypeIdentifiers

/// Streamlined settings pages laid out as an iOS Settings-style list. Everything is stored in the
/// App Group so the keyboard extension can read it.
enum SettingsPage: String, Hashable, CaseIterable, Identifiable {
    case languages, keyboard, typing, swipe, voice, theme, backup, help
    /// Subpages reachable directly from search.
    case size, actions, longPress, keyMapping, personalDictionary, blockedWords
    var id: String { rawValue }

    /// The page a subpage is opened from.
    var parent: SettingsPage? {
        switch self {
        case .size, .actions, .longPress: .keyboard
        case .keyMapping: .longPress
        case .personalDictionary, .blockedWords: .typing
        default: nil
        }
    }

    /// The pages to open, from the top: [.keyboard, .longPress, .keyMapping].
    var path: [SettingsPage] { (parent?.path ?? []) + [self] }

    var title: String {
        switch self {
        case .languages: String(localized: "Languages & Layouts")
        case .keyboard: String(localized: "Keyboard & Layout")
        case .typing: String(localized: "Typing & Correction")
        case .swipe: String(localized: "Swipe Typing")
        case .voice: String(localized: "Voice Input")
        case .theme: String(localized: "Theme")
        case .backup: String(localized: "Backup & Restore")
        case .help: String(localized: "Help & Info")
        case .size: String(localized: "Size")
        case .actions: String(localized: "Action bar")
        case .longPress: String(localized: "Long Press")
        case .keyMapping: String(localized: "Key mapping")
        case .personalDictionary: String(localized: "Personal dictionary")
        case .blockedWords: String(localized: "Blocked words")
        }
    }

    var icon: (symbol: String, color: Color) {
        switch self {
        case .languages: ("globe", .blue)
        case .keyboard: ("keyboard", .gray)
        case .typing: ("text.badge.checkmark", .green)
        case .swipe: ("scribble.variable", .orange)
        case .voice: ("mic", .red)
        case .theme: ("paintpalette", .purple)
        case .backup: ("arrow.up.arrow.down", .teal)
        case .help: ("questionmark", .cyan)
        default: parent?.icon ?? ("gear", .gray)
        }
    }

    @ViewBuilder var destination: some View {
        switch self {
        case .languages: LanguagesPage()
        case .keyboard: KeyboardPage()
        case .typing: TypingPage()
        case .swipe: SwipePage()
        case .voice: VoicePage()
        case .theme: ThemePage()
        case .backup: BackupSection().navigationTitle(title)
        case .help: HelpPage()
        case .size: SizePage()
        case .actions: ActionsPage()
        case .longPress: LongPressPage()
        case .keyMapping: MoreKeySourcesPage()
        case .personalDictionary: PersonalDictionaryView()
        case .blockedWords: BlacklistView()
        }
    }
}

/// Coloured rounded icon like the rows in the iOS Settings app.
struct SettingsIcon: View {
    let symbol: String
    let color: Color
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 29, height: 29)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

struct SettingsRow: View {
    let page: SettingsPage
    var body: some View {
        NavigationLink(value: page) {
            Label { Text(page.title) } icon: { SettingsIcon(symbol: page.icon.symbol, color: page.icon.color) }
        }
    }
}

/// Settings search: every option by the label it has on its page (same localization keys), and
/// the page it lives on. Keep in step with the pages below.
struct SettingsSearchIndex {
    typealias Entry = (title: String, page: SettingsPage)

    private static let labels: [SettingsPage: [String.LocalizationValue]] = [
        .languages: ["Languages", "Default language", "Layout", "Enable multilingual typing for this language", "Spelling help"],
        .keyboard: ["Size and one-handed mode", "Number row", "Number row style", "Show suggestion bar",
                    "Key left of space bar", "When held"],
        .size: ["Height", "Side padding", "Bottom padding", "Split keyboard", "Gap in the middle", "One-handed mode",
                "One-handed width", "Reset size settings"],
        .actions: ["Show › in the suggestion bar", "Action bar"],
        .longPress: ["Long-press hints on keys", "Long-press duration", "Hold space bar", "Hold delete key to delete words"],
        .typing: ["Auto-correction", "Strength", "Contextual AI", "Next-word prediction", "Auto-capitalization",
                  "Double-space inserts period", "Automatic spaces", "Suggest emoji", "Key preview", "Key sound",
                  "Haptic feedback", "Vibration strength", "Learn new words", "Clear learned words"],
        .swipe: ["Swipe Typing", "Show swipe trail", "Swipe trail length", "Swipe in all languages", "Suggestion bar after swiping",
                 "Swipe space bar", "Swipe delete key", "Quick period key"],
        .voice: ["Speech model", "Colors", "Microphone"],
        .theme: ["Custom themes", "New theme", "Import theme", "Key borders"],
        .backup: ["Include models", "Export backup", "Import backup"],
        .help: ["How to Use", "Why does the Apple keyboard sometimes appear?", "Version"],
    ]

    static let entries: [Entry] = {
        var list: [Entry] = []
        for page in SettingsPage.allCases {
            list.append((page.title, page))
            list += (labels[page] ?? []).map { (String(localized: $0), page) }
        }
        list += KeyboardSettings.layoutAlternatives.map { ($0.1, .languages) }
        // The same label on the same page once.
        var seen = Set<String>()
        return list.filter { seen.insert("\($0.page.rawValue)|\($0.title)").inserted }
    }()

    static func search(_ query: String) -> [Entry] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        return entries.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }
}

// MARK: - Pages

private let store = KeyboardSettings.defaults
private typealias K = KeyboardSettings.Key

/// Languages with a bundled dictionary (same list as the keyboard's `Language`).
let settingsLanguages = [("de", "Deutsch"), ("en", "English"), ("es", "Español"), ("fr", "Français"),
                         ("it", "Italiano"), ("pt_br", "Português (BR)"), ("ru", "Русский")]

struct LanguagesPage: View {
    @AppStorage(K.language.rawValue, store: store) private var language = "en"
    @State private var enabledLanguages = Set(store.stringArray(forKey: K.enabledLanguages.rawValue) ?? ["en"])
    @State private var layouts = store.dictionary(forKey: K.letterLayouts.rawValue) as? [String: String] ?? [:]

    private func binding(for id: String) -> Binding<Bool> {
        Binding(get: { enabledLanguages.contains(id) }, set: { on in
            if on { enabledLanguages.insert(id) } else if enabledLanguages.count > 1 { enabledLanguages.remove(id) }
            store.set(settingsLanguages.map(\.0).filter(enabledLanguages.contains), forKey: K.enabledLanguages.rawValue)
            if !enabledLanguages.contains(language), let first = settingsLanguages.first(where: { enabledLanguages.contains($0.0) }) {
                language = first.0
            }
        })
    }

    var body: some View {
        Form {
            Section {
                ForEach(settingsLanguages, id: \.0) { id, name in
                    Toggle(name, isOn: binding(for: id))
                        .disabled(enabledLanguages == [id])
                }
                Picker("Default language", selection: $language) {
                    ForEach(settingsLanguages.filter { enabledLanguages.contains($0.0) }, id: \.0) { id, name in
                        Text(name).tag(id)
                    }
                }
            } header: {
                Text("Languages")
            } footer: {
                Text("Enabled languages get a layout, dictionary and emoji suggestions. In the keyboard, touch and hold the space bar to switch. At least one language stays on.")
            }
            Section {
                ForEach(settingsLanguages.filter { enabledLanguages.contains($0.0) }, id: \.0) { id, name in
                    NavigationLink {
                        LanguageDetailPage(id: id, name: name, layouts: $layouts)
                    } label: {
                        let def = id == "ru" ? "ЙЦУКЕН" : "\(KeyboardSettings.defaultLayoutName(for: id)) (\(String(localized: "Default")))"
                        LabeledContent(name, value: id == "ru" ? "ЙЦУКЕН"
                                       : KeyboardSettings.layoutAlternatives(for: id).first { $0.0 == layouts[id] }?.1 ?? def)
                    }
                }
            } header: {
                Text("Layout")
            } footer: {
                Text("Per language: layout, multilingual typing and spelling help.")
            }
        }
        .navigationTitle(SettingsPage.languages.title)
    }
}

/// One language's settings (per-language settings): layout, the multilingual bucket and spelling help.
struct LanguageDetailPage: View {
    let id: String
    let name: String
    @Binding var layouts: [String: String]
    @State private var multilingual = false
    @State private var rules: [SpellingRule: Bool] = [:]

    var body: some View {
        Form {
            Section {
                if id == "ru" {
                    LabeledContent("Layout", value: "ЙЦУКЕН")
                } else {
                    let alts = KeyboardSettings.layoutAlternatives(for: id)
                    Picker("Layout", selection: Binding(
                        get: {
                            let current = layouts[id] ?? ""
                            return alts.contains { $0.0 == current } ? current : ""
                        },
                        set: { layouts[id] = $0.isEmpty ? nil : $0; KeyboardSettings.setLetterLayout(layouts[id], for: id) })) {
                        Text("\(KeyboardSettings.defaultLayoutName(for: id)) (\(String(localized: "Default")))").tag("")
                        ForEach(alts, id: \.0) { Text($0.1).tag($0.0) }
                    }
                }
            } footer: {
                Text("Default is Tippwerk’s standard layout for the language (German: QWERTZ with umlauts, French: AZERTY). The language’s accents stay on long press with every layout.")
            }
            Section {
                Toggle("Enable multilingual typing for this language", isOn: Binding(get: { multilingual }, set: {
                    multilingual = $0
                    KeyboardSettings.setMultilingual($0, for: id)
                }))
            } footer: {
                Text("While typing in this language, words of the other enabled languages are also suggested and not corrected away, if multilingual typing is on for them as well.")
            }
            let applicable = SpellingRule.applicable(to: id)
            if !applicable.isEmpty {
                Section {
                    ForEach(applicable, id: \.self) { rule in
                        Toggle(rule.title, isOn: Binding(get: { rules[rule] ?? true }, set: {
                            rules[rule] = $0
                            KeyboardSettings.setSpellingRule(rule, $0, for: id)
                        }))
                    }
                } header: {
                    Text("Spelling help")
                } footer: {
                    Text("Adds rules for this language’s letters to autocorrect. Typed accents count as intended and stay. Missing accents are added even if the word without them exists in another enabled language (German with English: “fur” → “für”).")
                }
            }
        }
        .navigationTitle(name)
        .onAppear {
            multilingual = KeyboardSettings.multilingualBucket.contains(id)
            rules = Dictionary(uniqueKeysWithValues: SpellingRule.applicable(to: id).map { ($0, KeyboardSettings.spellingRule($0, for: id)) })
        }
    }
}

struct KeyboardPage: View {
    @AppStorage(K.numberRow.rawValue, store: store) private var numberRow = false
    @AppStorage(K.numberRowStyle.rawValue, store: store) private var numberRowStyle = "compact"
    @AppStorage(K.showSuggestionRow.rawValue, store: store) private var showSuggestionRow = true
    @AppStorage(K.actionKey.rawValue, store: store) private var actionKey = "emoji"
    @AppStorage(K.actionKeyHold.rawValue, store: store) private var actionKeyHold = "voice"

    var body: some View {
        Form {
            Section {
                NavigationLink("Size and one-handed mode") { SizePage() }
            }
            Section {
                Toggle("Number row", isOn: $numberRow)
                if numberRow {
                    Picker("Number row style", selection: $numberRowStyle) {
                        Text("Compact").tag("compact")
                        Text("Keys").tag("keys")
                    }
                }
                Toggle("Show suggestion bar", isOn: $showSuggestionRow)
                Picker("Key left of space bar", selection: $actionKey) {
                    ForEach(KeyboardActionInfo.all, id: \.id) { a in
                        Label(a.title, systemImage: a.symbol).tag(a.id)
                    }
                }
                Picker("When held", selection: $actionKeyHold) {
                    Label("Show action bar", systemImage: "ellipsis").tag("actionBar")
                    ForEach(KeyboardActionInfo.all, id: \.id) { a in
                        Label(a.title, systemImage: a.symbol).tag(a.id)
                    }
                }
            } header: {
                Text("Keys")
            } footer: {
                Text("Actions: hold the emoji key (or the key left of the space bar), unless set otherwise.")
            }
            Section {
                NavigationLink("Action bar") { ActionsPage() }
                NavigationLink("Long Press") { LongPressPage() }
            }
        }
        .navigationTitle(SettingsPage.keyboard.title)
    }
}

/// Resize screen: height, side and bottom padding and the one-handed width, stored
/// separately for portrait and landscape.
struct SizePage: View {
    @AppStorage(K.oneHanded.rawValue, store: store) private var oneHanded = "off"
    @State private var landscape = false
    @State private var size = KeyboardSettings.size(landscape: false)
    @State private var confirmReset = false

    private func slider(_ title: LocalizedStringKey, _ value: Binding<Double>, _ range: ClosedRange<Double>, step: Double,
                        format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: format(value.wrappedValue))
            Slider(value: value, in: range, step: step) { Text(title) }
        }
    }

    private func bind(_ path: WritableKeyPath<KeyboardSettings.Size, Double>) -> Binding<Double> {
        Binding(get: { size[keyPath: path] }, set: {
            size[keyPath: path] = $0
            KeyboardSettings.setSize(size, landscape: landscape)
        })
    }

    var body: some View {
        Form {
            Section {
                Picker("Orientation", selection: $landscape) {
                    Text("Portrait").tag(false)
                    Text("Landscape").tag(true)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            Section {
                slider("Height", bind(\.height), KeyboardSettings.Size.heightRange, step: 0.05) { "\(Int(($0 * 100).rounded())) %" }
                slider("Side padding", bind(\.side), KeyboardSettings.Size.sideRange, step: 2) { "\(Int($0)) pt" }
                slider("Bottom padding", bind(\.bottom), KeyboardSettings.Size.bottomRange, step: 2) { "\(Int($0)) pt" }
            } header: {
                Text(landscape ? "Landscape" : "Portrait")
            } footer: {
                Text("You can also resize directly in the keyboard: \"Resize Keyboard\" action (applies to the current orientation).")
            }
            Section {
                Toggle("Split keyboard", isOn: Binding(get: { size.split }, set: {
                    size.split = $0
                    KeyboardSettings.setSize(size, landscape: landscape)
                }))
                if size.split {
                    slider("Gap in the middle", bind(\.splitGap), KeyboardSettings.Size.splitGapRange, step: 0.01) {
                        "\(Int(($0 * 100).rounded())) %"
                    }
                }
            } footer: {
                Text("Splits the keys into a left and a right half, only in this orientation. Takes precedence over one-handed mode.")
            }
            Section {
                Picker("One-handed mode", selection: $oneHanded) {
                    Text("Off").tag("off")
                    Text("Left").tag("left")
                    Text("Right").tag("right")
                }
                slider("One-handed width", bind(\.oneHandedWidth), KeyboardSettings.Size.oneHandedWidthRange, step: 0.01) { "\(Int(($0 * 100).rounded())) %" }
            } footer: {
                Text("In the keyboard you can also switch one-handed mode from the action bar (\"Keyboard Modes\" or \"One-handed mode\" action).")
            }
            Section {
                Button("Reset size settings", role: .destructive) { confirmReset = true }
            }
        }
        .navigationTitle("Size")
        .confirmationDialog("Reset size settings?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset", role: .destructive) {
                KeyboardSettings.setSize(.init(), landscape: false)
                KeyboardSettings.setSize(.init(), landscape: true)
                size = KeyboardSettings.size(landscape: landscape)
            }
        } message: {
            Text("All size settings for portrait and landscape go back to the defaults.")
        }
        .onChange(of: landscape) { _, l in size = KeyboardSettings.size(landscape: l) }
        // The keyboard's resize mode writes the same settings.
        .onAppear { size = KeyboardSettings.size(landscape: landscape) }
    }
}

struct LongPressPage: View {
    @AppStorage(K.keyHints.rawValue, store: store) private var keyHints = false
    @AppStorage(K.longPressDelay.rawValue, store: store) private var longPressDelay = 300
    @AppStorage(K.spaceHold.rawValue, store: store) private var spaceHold = "language"
    @AppStorage(K.deleteHoldWords.rawValue, store: store) private var deleteHoldWords = true

    var body: some View {
        Form {
            Section {
                NavigationLink("Key mapping") { MoreKeySourcesPage() }
            } footer: {
                Text("Which characters a long press on a letter offers, and in which order.")
            }
            Section {
                Toggle("Long-press hints on keys", isOn: $keyHints)
                VStack(alignment: .leading) {
                    LabeledContent("Long-press duration", value: "\(longPressDelay) ms")
                    Slider(value: Binding(get: { Double(longPressDelay) }, set: { longPressDelay = Int($0) }),
                           in: 100...700, step: 25)
                }
            }
            Section {
                Picker("Hold space bar", selection: $spaceHold) {
                    Text("Switch language").tag("language")
                    Text("Move cursor").tag("cursor")
                }
                Toggle("Hold delete key to delete words", isOn: $deleteHoldWords)
            } header: {
                Text("Space Bar and Delete Key")
            }
        }
        .navigationTitle("Long Press")
    }
}

/// Long-press key configuration: every kind once, switch on/off, drag to reorder.
struct MoreKeySourcesPage: View {
    @State private var order = KeyboardSettings.moreKeySourceOrder
    @State private var enabled = Set(KeyboardSettings.moreKeySources)
    @State private var confirmRestore = false

    private func title(_ id: String) -> String { KeyboardSettings.moreKeySourceInfo.first { $0.0 == id }?.1 ?? id }

    private func save() {
        store.set(order, forKey: K.moreKeySourceOrder.rawValue)
        store.set(order.filter(enabled.contains), forKey: K.moreKeySources.rawValue)
    }

    var body: some View {
        List {
            Section {
                ForEach(order, id: \.self) { id in
                    Toggle(title(id), isOn: Binding(get: { enabled.contains(id) }, set: { on in
                        if on { enabled.insert(id) } else { enabled.remove(id) }
                        save()
                    }))
                }
                .onMove { order.move(fromOffsets: $0, toOffset: $1); save() }
            } footer: {
                Text("Drag the handle on the right to reorder. The first character is the long-press hint shown on the key.")
            }
            Section {
                Button("Restore default") { confirmRestore = true }
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Key mapping")
        .confirmationDialog("Restore the default key mapping?", isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("Restore", role: .destructive) {
                store.removeObject(forKey: K.moreKeySourceOrder.rawValue)
                store.removeObject(forKey: K.moreKeySources.rawValue)
                order = KeyboardSettings.moreKeySourceOrder
                enabled = Set(KeyboardSettings.moreKeySources)
            }
        }
    }
}

struct TypingPage: View {
    @AppStorage(K.autoCorrect.rawValue, store: store) private var autoCorrect = true
    @AppStorage(K.autoCorrectStrength.rawValue, store: store) private var strength = "normal"
    @AppStorage(K.transformerLM.rawValue, store: store) private var transformerLM = true
    @AppStorage(K.predictions.rawValue, store: store) private var predictions = true
    @AppStorage(K.autoCapitalize.rawValue, store: store) private var autoCapitalize = true
    @AppStorage(K.doubleSpacePeriod.rawValue, store: store) private var doubleSpacePeriod = true
    @AppStorage(K.autoSpaceMode.rawValue, store: store) private var autoSpaceMode = "suggestions"
    @AppStorage(K.emojiSuggestions.rawValue, store: store) private var emojiSuggestions = true
    @AppStorage(K.keyPreview.rawValue, store: store) private var keyPreview = true
    @AppStorage(K.keySound.rawValue, store: store) private var keySound = true
    @AppStorage(K.haptics.rawValue, store: store) private var haptics = false
    @State private var hapticIntensity = KeyboardSettings.hapticIntensity
    @AppStorage(K.learnWords.rawValue, store: store) private var learnWords = true
    @State private var confirmForget = false
    @State private var forgotten = false

    var body: some View {
        Form {
            Section {
                Toggle("Auto-correction", isOn: $autoCorrect)
                if autoCorrect {
                    Picker("Strength", selection: $strength) {
                        Text("Modest").tag("modest")
                        Text("Normal").tag("normal")
                        Text("Aggressive").tag("aggressive")
                    }
                    .onAppear {
                        if strength == "veryAggressive" { strength = "aggressive" }
                    }
                }
                Toggle("Next-word prediction", isOn: $predictions)
                Toggle("Auto-capitalization", isOn: $autoCapitalize)
                Toggle("Double-space inserts period", isOn: $doubleSpacePeriod)
                Picker("Automatic spaces", selection: $autoSpaceMode) {
                    Text("After suggestions").tag("suggestions")
                    Text("After suggestions and punctuation").tag("all")
                    Text("Off").tag("none")
                }
                Toggle("Suggest emoji", isOn: $emojiSuggestions)
            } header: {
                Text("Correction & Suggestions")
            }
            Section {
                Toggle("Contextual AI", isOn: $transformerLM)
            } header: {
                Text("Contextual AI")
            } footer: {
                Text("Tippwerk’s local on-device AI (German and English) uses sentence context for better typo corrections, capitalization and next-word predictions.")
            }
            Section {
                Toggle("Key preview", isOn: $keyPreview)
                Toggle("Key sound", isOn: $keySound)
                Toggle("Haptic feedback", isOn: $haptics)
                if haptics {
                    VStack(alignment: .leading) {
                        LabeledContent("Vibration strength", value: "\(Int((hapticIntensity * 100).rounded())) %")
                        Slider(value: Binding(get: { hapticIntensity }, set: {
                            hapticIntensity = $0
                            store.set($0, forKey: K.hapticIntensity.rawValue)
                        }), in: 0.1...1, step: 0.05) {
                            Text("Vibration strength")
                        } minimumValueLabel: {
                            Text("Mild").font(.caption)
                        } maximumValueLabel: {
                            Text("Strong").font(.caption)
                        } onEditingChanged: { editing in
                            // Feel the new strength when letting go.
                            if !editing { UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: hapticIntensity) }
                        }
                    }
                }
            } header: {
                Text("Feedback")
            } footer: {
                Text("Key sound also follows the iOS “Keyboard Clicks” setting. Haptics require “Full Access”.")
            }
            if haptics {
                FullAccessSection(reason: "Haptic feedback only works with Full Access.")
            }
            Section {
                NavigationLink("Personal dictionary") { PersonalDictionaryView() }
                NavigationLink("Blocked words") { BlacklistView() }
                Toggle("Learn new words", isOn: $learnWords)
                Button("Clear learned words", role: .destructive) { confirmForget = true }
                    .confirmationDialog("Delete all learned words and word sequences?",
                                        isPresented: $confirmForget, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) {
                            store.set(Date().timeIntervalSince1970, forKey: K.forgetLearnedWordsAt.rawValue)
                            store.removeObject(forKey: K.touchOffsets.rawValue)
                            LearnedWords.clearPendingForgets()
                            forgotten = true
                        }
                    }
            } header: {
                Text("Dictionaries & Learning")
            } footer: {
                Text(forgotten ? "Will be cleared the next time the keyboard opens."
                               : "Learned words stay on your iPhone. Long-press any suggestion in the keyboard to block it.")
            }
        }
        .navigationTitle(SettingsPage.typing.title)
    }
}

struct SwipePage: View {
    @AppStorage(K.gestureTyping.rawValue, store: store) private var gestureTyping = true
    @AppStorage(K.gestureTrail.rawValue, store: store) private var gestureTrail = true
    @State private var trailLength = KeyboardSettings.gestureTrailLength ?? SwipeTrail.unlimitedSliderValue
    @AppStorage(K.gestureMultilingual.rawValue, store: store) private var gestureMultilingual = true
    @AppStorage(K.gestureSuggestMode.rawValue, store: store) private var gestureSuggestMode = "top3"
    @AppStorage(K.spaceSwipe.rawValue, store: store) private var spaceSwipe = "cursor"
    @AppStorage(K.deleteSwipe.rawValue, store: store) private var deleteSwipe = "characters"
    @AppStorage(K.quickPeriod.rawValue, store: store) private var quickPeriod = false

    private var trailLengthLabel: String {
        trailLength > SwipeTrail.maxLength
            ? String(localized: "Unlimited")
            : "\(Int(trailLength.rounded())) pt"
    }

    var body: some View {
        Form {
            Section {
                Toggle("Swipe Typing", isOn: $gestureTyping)
                if gestureTyping {
                    Toggle("Show swipe trail", isOn: $gestureTrail)
                    if gestureTrail {
                        VStack(alignment: .leading) {
                            LabeledContent("Swipe trail length", value: trailLengthLabel)
                            Slider(value: Binding(get: { trailLength }, set: {
                                trailLength = $0
                                store.set($0 > SwipeTrail.maxLength ? 0.0 : $0, forKey: K.gestureTrailLength.rawValue)
                            }), in: SwipeTrail.minLength...SwipeTrail.unlimitedSliderValue, step: SwipeTrail.step) {
                                Text("Swipe trail length")
                            } minimumValueLabel: {
                                Text("Short").font(.caption)
                            } maximumValueLabel: {
                                Text("Unlimited").font(.caption)
                            }
                        }
                    }
                    Toggle("Swipe in all languages", isOn: $gestureMultilingual)
                    Picker("Suggestion bar after swiping", selection: $gestureSuggestMode) {
                        Text("Word + 2 alternatives").tag("top3")
                        Text("3 alternatives").tag("top4")
                    }
                }
            } header: {
                Text("Swipe Typing")
            } footer: {
                Text("Slide across the letters to write a word completely offline on your iPhone.")
            }
            Section {
                Picker("Swipe space bar", selection: $spaceSwipe) {
                    Text("Move cursor").tag("cursor")
                    Text("Switch language").tag("language")
                    Text("Off").tag("off")
                }
                Picker("Swipe delete key", selection: $deleteSwipe) {
                    Text("Off").tag("off")
                    Text("Characters").tag("characters")
                    Text("Words").tag("words")
                }
            } header: {
                Text("Space Bar and Delete Key")
            } footer: {
                Text("Swiping left on the delete key deletes; swiping back restores. After lifting the finger, tap ↺ in the suggestions to restore.")
            }
            Section {
                Toggle("Quick period key", isOn: $quickPeriod)
            } footer: {
                Text("Swipe on the period key for “,”, “!” and “?”.")
            }
        }
        .navigationTitle(SettingsPage.swipe.title)
        .onAppear {
            trailLength = KeyboardSettings.gestureTrailLength ?? SwipeTrail.unlimitedSliderValue
        }
    }
}

struct ActionsPage: View {
    @State private var bar = KeyboardActionInfo.bar
    @AppStorage(K.actionToggle.rawValue, store: store) private var showToggle = true
    @State private var confirmRestore = false

    private var available: [String] {
        KeyboardActionInfo.all.map(\.id).filter { !bar.contains($0) }
    }

    private func save() {
        store.set(bar, forKey: K.actionBar.rawValue)
    }

    var body: some View {
        List {
            Section {
                Toggle("Show › in the suggestion bar", isOn: $showToggle)
            } footer: {
                Text("Opens the action bar. It only steps aside while the left suggestion needs its room; the suggestions never move for it.")
            }
            Section {
                // Separate ids per section: an added action is a new row here, not the "Add" row
                // moved over (which kept it without delete and move controls).
                ForEach(bar.map { "bar." + $0 }, id: \.self) { key in
                    let id = String(key.dropFirst(4))
                    Label(KeyboardActionInfo.title(id), systemImage: KeyboardActionInfo.symbol(id))
                        .deleteDisabled(id == "allActions")
                }
                .onMove { bar.move(fromOffsets: $0, toOffset: $1); save() }
                .onDelete { bar.remove(atOffsets: $0); save() }
            } header: {
                Text("Action bar")
            } footer: {
                Text("Appears when you tap › or hold the emoji key. Up to \(KeyboardActionInfo.maxBar) actions. “All Actions” is always available.")
            }
            if !available.isEmpty {
                Section("Add") {
                    ForEach(available.map { "add." + $0 }, id: \.self) { key in
                        let id = String(key.dropFirst(4))
                        Button {
                            bar.insert(id, at: max(bar.count - (bar.last == "allActions" ? 1 : 0), 0))
                            save()
                        } label: {
                            HStack {
                                Label(KeyboardActionInfo.title(id), systemImage: KeyboardActionInfo.symbol(id))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "plus.circle.fill").foregroundStyle(.green)
                            }
                        }
                        .disabled(bar.count >= KeyboardActionInfo.maxBar)
                    }
                }
            }
            Section {
                Button("Restore default") { confirmRestore = true }
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle(SettingsPage.actions.title)
        .confirmationDialog("Restore the default action bar?", isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("Restore", role: .destructive) {
                bar = KeyboardActionInfo.defaultBar
                store.removeObject(forKey: K.actionBar.rawValue)
            }
        }
    }
}

struct ThemePage: View {
    @AppStorage(K.theme.rawValue, store: store) private var theme = ThemeInfo.defaultId
    @AppStorage(K.keyBorders.rawValue, store: store) private var keyBorders = true
    @AppStorage(K.returnAlwaysColored.rawValue, store: store) private var returnAlwaysColored = false
    /// Reloaded on appear (the editor saves through its own defaults instance) and after changes.
    @State private var customThemes = CustomThemeStore.all
    @State private var editingId: String?
    @State private var deleting: CustomTheme?
    @State private var importing = false
    @State private var importError: String?

    private func duplicate(_ t: CustomTheme) {
        CustomThemeStore.put(t.duplicate())
        customThemes = CustomThemeStore.all
    }

    private func delete(_ t: CustomTheme) {
        CustomThemeStore.delete(t.id)
        if theme == t.id { theme = ThemeInfo.defaultId }
        customThemes = CustomThemeStore.all
    }

    private func row(id: String, title: String, preview: [UInt32]) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 3) {
                ForEach(Array(preview.enumerated()), id: \.offset) { _, c in
                    RoundedRectangle(cornerRadius: 4).fill(Color(rgb: c)).frame(width: 14, height: 22)
                }
            }
            .padding(4)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
            Text(title).foregroundStyle(.primary)
            Spacer()
            if theme == id { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
        }
        .accessibilityElement(children: .combine)
    }

    /// A new custom theme with the colours of `base`, opened in the editor.
    private func create(from base: String) {
        let names = Set(customThemes.map(\.name))
        let stem = String(localized: "Custom theme")
        let name = names.contains(stem) ? (2...).lazy.map { "\(stem) \($0)" }.first { !names.contains($0) }! : stem
        let t = CustomTheme.from(themeId: base, name: name)
        CustomThemeStore.put(t)
        customThemes = CustomThemeStore.all
        editingId = t.id
    }

    var body: some View {
        Form {
            Section {
                ForEach(ThemeInfo.all, id: \.id) { t in
                    Button { theme = t.id } label: { row(id: t.id, title: t.title, preview: t.preview) }
                        .accessibilityAddTraits(theme == t.id ? .isSelected : [])
                }
            } footer: {
                Text("Themes follow iOS light or dark mode because iOS draws the keyboard’s frame itself. The preview shows the dark variant.")
            }
            Section {
                ForEach(customThemes) { t in
                    HStack {
                        Button { theme = t.id } label: {
                            row(id: t.id, title: t.name, preview: [t.dark.key, t.dark.specialKey, t.dark.accent])
                        }
                        .accessibilityAddTraits(theme == t.id ? .isSelected : [])
                        Button { editingId = t.id } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .accessibilityLabel(Text("Edit"))
                    }
                    .buttonStyle(.borderless)
                    .swipeActions {
                        Button("Delete", role: .destructive) { deleting = t }
                        Button("Duplicate") { duplicate(t) }.tint(.indigo)
                    }
                    .contextMenu {
                        Button { editingId = t.id } label: { Label("Edit", systemImage: "slider.horizontal.3") }
                        Button { duplicate(t) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                        ShareLink(item: ThemeFileItem(theme: t), preview: SharePreview(t.name)) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        Button(role: .destructive) { deleting = t } label: { Label("Delete", systemImage: "trash") }
                    }
                }
                Menu {
                    Section("Start from") {
                        ForEach(ThemeInfo.available, id: \.id) { t in
                            Button(t.title) { create(from: t.id) }
                        }
                    }
                } label: {
                    Label("New theme", systemImage: "plus")
                }
                Button { importing = true } label: {
                    Label("Import theme", systemImage: "square.and.arrow.down")
                }
            } header: {
                Text("Custom themes")
            } footer: {
                Text("A new theme starts with the colors of an existing one. Touch and hold or swipe to edit, duplicate, share or delete. Shared themes are small JSON files.")
            }
            Section {
                Toggle("Key borders", isOn: $keyBorders)
            } footer: {
                Text("Off: labels only, without key borders. The space bar stays visible.")
            }
            Section {
                Toggle("Return key always in color", isOn: $returnAlwaysColored)
            } footer: {
                Text("The return key takes the theme’s accent color (blue in System; set your own in a custom theme). Off: only in fields with Search, Go, Send or Done.")
            }
        }
        .navigationTitle(SettingsPage.theme.title)
        .navigationDestination(item: $editingId) { id in ThemeEditorView(id: id) }
        .onAppear { customThemes = CustomThemeStore.all }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let t = try CustomTheme.fromFile(try Data(contentsOf: url))
                CustomThemeStore.put(t)
                customThemes = CustomThemeStore.all
            } catch {
                importError = (error as? LocalizedError)?.errorDescription ?? String(localized: "This file is not a Tippwerk theme.")
            }
        }
        .alert("Import failed", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK") {}
        } message: {
            Text(importError ?? "")
        }
        .confirmationDialog("Delete theme?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { t in
            Button("Delete", role: .destructive) { delete(t) }
        } message: { t in
            Text(t.name)
        }
    }
}

struct HelpPage: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
    /// Tapping the version eight times unlocks the developer page.
    @AppStorage("isDeveloperMode") private var isDeveloper = false
    @State private var versionTaps = 0
    @State private var toast: String?
    @State private var toastID = 0

    var body: some View {
        Form {
            Section("How to Use") {
                Text("Swipe across the letters: Swipe Typing")
                Text("Hold the space bar: switch language or move cursor")
                Text("😊 key: emoji (with search; long press for skin tone)")
                Text("Swipe the space bar: move cursor")
                Text("Swipe left on delete: delete; swipe back: restore")
                Text("Hold the emoji key: actions")
                Text("Hold a suggestion: block the word")
                Text("Touch and hold: umlauts and accents (ß on s)")
                Text("Delete right after auto-correction: undo")
            }
            Section {
                Text("In password and phone number fields, iOS always shows its own keyboard.")
                Text("In login forms, iOS often shows its keyboard for the email or user name too, so you can fill in saved passwords. You can usually switch to Tippwerk with 🌐.")
                Text("Password managers fill in logins through the bar above the Apple keyboard; custom keyboards can’t show it.")
                Text("Some apps, such as banking apps, don’t allow other keyboards at all.")
            } header: {
                Text("Why does the Apple keyboard sometimes appear?")
            }
            Section("About") {
                Button(action: versionTapped) {
                    LabeledContent("Version", value: version).foregroundStyle(.primary)
                }
                NavigationLink("Open-Source Licenses & Sources") { LicensesView() }
            }
            Section {
                Text("Tippwerk läuft zu 100 % lokal auf deinem iPhone. Die Tastatur enthält keinen Netzwerkcode – nichts, was du tippst, verlässt dein Gerät.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(SettingsPage.help.title)
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.subheadline)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 24)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
    }

    private func versionTapped() {
        if isDeveloper {
            show(String(localized: "You’re already a developer"))
            return
        }
        versionTaps += 1
        guard versionTaps > 3 else { return }
        let left = 8 - versionTaps
        if left <= 0 {
            isDeveloper = true
            show(String(localized: "You’re now a developer"))
        } else {
            show(String(localized: "You are \(left) steps away from being a developer"))
        }
    }

    private func show(_ text: String) {
        toastID += 1
        let id = toastID
        withAnimation(.snappy) { toast = text }
        UIAccessibility.post(notification: .announcement, argument: text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if toastID == id { withAnimation { toast = nil } }
        }
    }
}
