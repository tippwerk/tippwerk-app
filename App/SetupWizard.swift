import SwiftUI
import UIKit

/// First-launch setup, step by step like Gboard and SwiftKey: welcome, add the keyboard (detected
/// automatically when you come back from Settings) together with Full Access, since both switches
/// are on the same page in Settings, then languages, the design and a try-it-out page.
struct SetupWizard: View {
    var onFinish: () -> Void

    /// Raised when the setup gains a step everyone should see once: the app shows the setup again
    /// to users who finished an older version.
    static let version = 2

    enum Step: Int, CaseIterable { case welcome, enable, languages, theme, tryIt }
    /// Saved, because iOS ends the app when the keyboard or Full Access is switched in Settings;
    /// the setup then continues where it was.
    @AppStorage("setupStep") private var savedStep = 0
    @State private var step = Step(rawValue: UserDefaults.standard.integer(forKey: "setupStep")) ?? .welcome
    @State private var forward = true
    @Environment(\.scenePhase) private var scenePhase
    @State private var status = SetupStatus.current()

    var body: some View {
        VStack(spacing: 0) {
            if step != .welcome {
                ProgressView(value: Double(step.rawValue), total: Double(Step.allCases.count - 1))
                    .padding(.horizontal, 24).padding(.top, 12)
                    .animation(.easeInOut, value: step)
            }
            Group {
                switch step {
                case .welcome: WelcomeStep { go(.enable) }
                case .enable: EnableStep(status: status) { go(.languages) }
                case .languages: LanguagesStep { go(.theme) }
                case .theme: ThemeStep { go(.tryIt) }
                case .tryIt: TryItStep(onFinish: onFinish)
                }
            }
            .transition(.asymmetric(insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                                    removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)))
            .id(step)
        }
        .overlay(alignment: .topLeading) {
            if step != .welcome {
                Button { go(Step(rawValue: step.rawValue - 1) ?? .welcome) } label: {
                    Image(systemName: "chevron.backward").font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Back")
                .padding(.top, 20).padding(.leading, 8)
            }
        }
        // Swipe back from the left edge, like a navigation stack.
        .simultaneousGesture(
            DragGesture(minimumDistance: 20, coordinateSpace: .global)
                .onEnded { g in
                    guard step != .welcome, g.startLocation.x < 40,
                          g.translation.width > 80, abs(g.translation.height) < g.translation.width else { return }
                    go(Step(rawValue: step.rawValue - 1) ?? .welcome)
                }
        )
        // Back from Settings (often a fresh launch, iOS ends the app on the switch): tick off what's
        // done and move on once the keyboard is there.
        .onAppear(perform: advanceIfEnabled)
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            withAnimation { status = SetupStatus.current() }
            advanceIfEnabled()
        }
    }

    /// Full Access can't be seen before the keyboard has been used, so the keyboard alone counts.
    /// Not when the step was reached with Back: then the user wants to look at it.
    private func advanceIfEnabled() {
        guard step == .enable, forward, status.keyboardEnabled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if step == .enable, forward { go(.languages) }
        }
    }

    private func go(_ s: Step) {
        forward = s.rawValue > step.rawValue
        savedStep = s.rawValue
        withAnimation(.snappy) { step = s }
    }
}

/// What the app can find out about the keyboard's setup.
struct SetupStatus {
    var keyboardEnabled: Bool
    var fullAccessSeen: Bool

    /// The keyboard extension's bundle ID, from the embedded appex.
    static var extensionID: String? {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("TippwerkExtension.appex") else { return nil }
        return Bundle(url: url)?.bundleIdentifier
    }

    static func current() -> SetupStatus {
        let enabled = keyboardIsEnabled()
        // Only the keyboard knows whether it has Full Access, and it can only write that down while
        // it has it. Only clear the flag if the app is active and `AppleKeyboards` is readable and
        // genuinely lacks our extension — never during cold init or right after a reinstall while
        // `UITextInputMode.activeInputModes` hasn't refreshed yet.
        if !enabled && isDefinitivelyDisabled() {
            KeyboardSettings.defaults.removeObject(forKey: KeyboardSettings.fullAccessSeenKey)
        }
        let seen = KeyboardSettings.defaults.double(forKey: KeyboardSettings.fullAccessSeenKey) > 0
        return SetupStatus(keyboardEnabled: enabled, fullAccessSeen: enabled && seen)
    }

    /// Whether Tippwerk is in the keyboard list. Checks both UIKit's live `activeInputModes` and
    /// `AppleKeyboards` so a cold launch or fresh install never falsely looks disabled.
    private static func keyboardIsEnabled() -> Bool {
        guard let id = extensionID else { return false }
        let selector = NSSelectorFromString("identifier")
        let modes = UITextInputMode.activeInputModes.filter { $0.responds(to: selector) }
        if modes.contains(where: { ($0.value(forKey: "identifier") as? String)?.contains(id) == true }) {
            return true
        }
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        let keyboards = CFPreferencesCopyAppValue("AppleKeyboards" as CFString, kCFPreferencesAnyApplication) as? [String]
            ?? UserDefaults.standard.stringArray(forKey: "AppleKeyboards") ?? []
        return keyboards.contains { $0.hasPrefix(id) }
    }

    private static func isDefinitivelyDisabled() -> Bool {
        guard UIApplication.shared.applicationState == .active, let id = extensionID else { return false }
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        let keyboards = CFPreferencesCopyAppValue("AppleKeyboards" as CFString, kCFPreferencesAnyApplication) as? [String]
            ?? UserDefaults.standard.stringArray(forKey: "AppleKeyboards") ?? []
        return !keyboards.isEmpty && !keyboards.contains { $0.hasPrefix(id) }
    }
}

// MARK: Steps

private struct StepPage<Content: View, Buttons: View>: View {
    var symbol: String
    var title: LocalizedStringKey
    var subtitle: LocalizedStringKey
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 18) {
                    Image(systemName: symbol)
                        .font(.system(size: 52, weight: .regular))
                        .foregroundStyle(.tint)
                        .frame(height: 72)
                        .padding(.top, 56)
                    Text(title).font(.title.bold()).multilineTextAlignment(.center)
                    Text(subtitle).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    content.padding(.top, 8)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 28)  // room between the last item and the buttons
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            VStack(spacing: 10) { buttons }
                .padding(.horizontal, 24).padding(.bottom, 16).padding(.top, 8)
                .frame(maxWidth: 520)
        }
    }
}

private struct PrimaryButton: View {
    var title: LocalizedStringKey
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
    }
}

private struct SecondaryButton: View {
    var title: LocalizedStringKey
    var action: () -> Void
    var body: some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }
            .controlSize(.large)
    }
}

/// A numbered instruction row, like the step lists in Gboard's and SwiftKey's setup.
private struct Instruction: View {
    var number: Int
    var text: LocalizedStringKey
    var done = false
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            ZStack {
                Circle().fill(done ? Color.green : Color.accentColor.opacity(0.15)).frame(width: 28, height: 28)
                if done {
                    Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(.white)
                } else {
                    Text(verbatim: "\(number)").font(.subheadline.weight(.semibold)).foregroundStyle(.tint)
                }
            }
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
            Text(text).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private func openSettings() {
    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
}

private struct WelcomeStep: View {
    var next: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 20) {
                    Image("AppIconImage")
                        .resizable().frame(width: 112, height: 112)
                        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
                        .padding(.top, 64)
                    Text(verbatim: "Tippwerk").font(.largeTitle.bold())
                    Text("Offline-Tastatur mit lokaler KI für dein iPhone.")
                        .font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    VStack(alignment: .leading, spacing: 16) {
                        Feature(symbol: "lock.shield", title: "Private",
                                text: "Everything runs on your iPhone. The keyboard contains no network code.")
                        Feature(symbol: "text.badge.checkmark", title: "Smart typing",
                                text: "Autocorrect, suggestions and a language model that understands the sentence.")
                        Feature(symbol: "hand.draw", title: "Swipe typing",
                                text: "Slide over the letters instead of tapping them.")
                    }
                    .padding(.top, 16)
                }
                .padding(.horizontal, 28)
                .frame(maxWidth: 520).frame(maxWidth: .infinity)
            }
            VStack(spacing: 8) {
                PrimaryButton(title: "Set Up", action: next)
                Text("100 % offline · Kostenlos & werbefrei.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24).padding(.bottom, 16).padding(.top, 8)
            .frame(maxWidth: 520)
        }
    }

    private struct Feature: View {
        var symbol: String
        var title: LocalizedStringKey
        var text: LocalizedStringKey
        var body: some View {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: symbol).font(.title2).foregroundStyle(.tint).frame(width: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(text).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Adding the keyboard and Full Access in one go: both switches are on the same Settings page.
private struct EnableStep: View {
    var status: SetupStatus
    var next: () -> Void
    @State private var showWhy = false

    var body: some View {
        StepPage(symbol: status.keyboardEnabled ? "checkmark.circle.fill" : "keyboard",
                 title: status.keyboardEnabled ? "Keyboard added" : "Add the keyboard",
                 subtitle: "iOS only lets you do this in Settings. Both switches are on the same page.") {
            SettingsMockup()
            VStack(alignment: .leading, spacing: 14) {
                Instruction(number: 1, text: "Tap **Open Settings** below.")
                Instruction(number: 2, text: "Tap **Keyboards**.")
                Instruction(number: 3, text: "Turn on **Tippwerk**.", done: status.keyboardEnabled)
                Instruction(number: 4, text: "Turn on **Allow Full Access** and confirm with **Allow** (recommended).",
                            done: status.fullAccessSeen)
                Instruction(number: 5, text: "Come back to this app.")
            }
            .padding(16)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            if status.keyboardEnabled && !status.fullAccessSeen {
                Text("Full Access shows up here once you have used the keyboard.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button { showWhy = true } label: {
                Label("Why Full Access?", systemImage: "info.circle").font(.subheadline)
            }
        } buttons: {
            if status.keyboardEnabled {
                PrimaryButton(title: "Continue", action: next)
                SecondaryButton(title: "Open Settings", action: openSettings)
            } else {
                PrimaryButton(title: "Open Settings", action: openSettings)
                SecondaryButton(title: "I’ve done this", action: next)
            }
        }
        .sheet(isPresented: $showWhy) { FullAccessInfo() }
    }
}

/// Why Full Access, as a half-height sheet so the setup page stays as it is.
private struct FullAccessInfo: View {
    @Environment(\.dismiss) private var dismiss
    @State private var height: CGFloat = 440
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Why Full Access?").font(.title2.bold())
            Text("iOS asks for it for every keyboard that shares data with its app. With it, Tippwerk can:")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 12) {
                Label("Settings from this app reach the keyboard right away", systemImage: "gearshape")
                Label("Learned words can be backed up", systemImage: "externaldrive")
                Label("Paste, copy and cut in the keyboard", systemImage: "doc.on.clipboard")
                Label("Haptic feedback", systemImage: "iphone.radiowaves.left.and.right")
            }
            Label("The keyboard contains no network code, so nothing you type can leave the device.",
                  systemImage: "lock.shield")
                .font(.footnote).foregroundStyle(.secondary)
            PrimaryButton(title: "OK") { dismiss() }.padding(.top, 8)
        }
        .padding(24)
        // Exactly as tall as its content: text wraps instead of being cut off, and it can't be
        // pulled up to full screen.
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .presentationDetents([.height(height)])
    }
}

// MARK: Illustrations
// Redrawn cut-outs of the iOS screens (no Apple screenshots): they follow light/dark mode and the
// app's language. iOS's own labels ("Keyboards", "Allow Full Access", …) are translated like iOS does.

/// A small caption above a mock screen, like a breadcrumb.
private struct MockCaption: View {
    var text: LocalizedStringKey
    var body: some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 4)
    }
}

/// A switch drawn like the iOS one (always on, not interactive).
private struct MockSwitch: View {
    var body: some View {
        Capsule().fill(Color.green).frame(width: 46, height: 28)
            .overlay(alignment: .trailing) {
                Circle().fill(.white).padding(2).shadow(color: .black.opacity(0.15), radius: 1, y: 1)
            }
    }
}

/// Settings › Tippwerk › Keyboards, with the rows to tap outlined.
private struct SettingsMockup: View {
    private let card = Color(uiColor: .secondarySystemGroupedBackground)

    var body: some View {
        VStack(spacing: 8) {
            MockCaption(text: "Settings › Tippwerk")
            HStack(spacing: 12) {
                Image(systemName: "keyboard").font(.footnote.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Color.gray, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text("Keyboards")
                Spacer()
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(highlight)

            Image(systemName: "arrow.down").font(.footnote.weight(.bold)).foregroundStyle(.tint)

            MockCaption(text: "Keyboards")
            VStack(spacing: 0) {
                HStack { Text(verbatim: "Tippwerk"); Spacer(); MockSwitch() }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                Divider().padding(.leading, 14)
                HStack { Text("Allow Full Access"); Spacer(); MockSwitch() }
                    .padding(.horizontal, 14).padding(.vertical, 9)
            }
            .background(card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(highlight)
        }
        .padding(12)
        .background(Color(uiColor: .systemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.quaternary))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("In Settings, open Tippwerk, then Keyboards, and turn on Tippwerk and Allow Full Access.")
    }

    private var highlight: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 2)
    }
}

/// The keyboard menu behind 🌐 (bottom left, below the keys on iPhones with Face ID), Tippwerk selected.
private struct GlobeMenuMockup: View {
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            VStack(spacing: 0) {
                // A few rows of blank keys stand in for the current keyboard.
                VStack(spacing: 7) {
                    ForEach(0..<3, id: \.self) { row in
                        HStack(spacing: 5) {
                            ForEach(0..<(row == 0 ? 10 : row == 1 ? 9 : 7), id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(Color(uiColor: .tertiarySystemFill)).frame(height: 30)
                            }
                        }
                        .padding(.horizontal, row == 1 ? 14 : row == 2 ? 30 : 0)
                    }
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color(uiColor: .quaternarySystemFill))
                            .frame(width: 60, height: 30)
                        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color(uiColor: .tertiarySystemFill))
                            .frame(height: 30)
                        RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color(uiColor: .quaternarySystemFill))
                            .frame(width: 60, height: 30)
                    }
                }
                .padding(8)
                // The bar below the keys with 🌐 and the microphone.
                HStack {
                    Image(systemName: "globe").font(.title3).foregroundStyle(.tint)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.accentColor.opacity(0.18)))
                        .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2))
                    Spacer()
                    Image(systemName: "mic").font(.title3).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }

            // The menu that opens when you touch and hold 🌐.
            VStack(alignment: .leading, spacing: 0) {
                menuRow(Text("Keyboard Settings…"))
                Divider()
                menuRow(Text(verbatim: "English"))
                menuRow(Text("Emoji"))
                Text(verbatim: "Tippwerk").fontWeight(.semibold)
                    .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(4)
            }
            .font(.subheadline)
            .frame(width: 210)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 14, y: 4)
            .padding(.leading, 16).padding(.bottom, 54)
        }
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.quaternary))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Touch and hold the globe at the bottom left of the keyboard, then choose Tippwerk.")
    }

    private func menuRow(_ text: Text) -> some View {
        text.frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.vertical, 9)
    }
}

private struct LanguagesStep: View {
    var next: () -> Void
    @State private var enabled: Set<String> = Self.initial()
    private let store = KeyboardSettings.defaults

    /// Saved languages; English only by default.
    static func initial() -> Set<String> {
        Set(KeyboardSettings.defaults.stringArray(forKey: KeyboardSettings.Key.enabledLanguages.rawValue) ?? ["en"])
    }

    var body: some View {
        StepPage(symbol: "globe", title: "Your languages",
                 subtitle: "Pick the languages you type in. You can switch with the 🌐 key or by holding the space bar.") {
            VStack(spacing: 0) {
                ForEach(settingsLanguages, id: \.0) { id, name in
                    Button {
                        if enabled.contains(id) { if enabled.count > 1 { enabled.remove(id) } } else { enabled.insert(id) }
                    } label: {
                        HStack {
                            Text(verbatim: name).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: enabled.contains(id) ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(enabled.contains(id) ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 12).padding(.horizontal, 16)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(enabled.contains(id) ? .isSelected : [])
                    if id != settingsLanguages.last?.0 { Divider().padding(.leading, 16) }
                }
            }
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        } buttons: {
            PrimaryButton(title: "Continue") { save(); next() }
        }
    }

    private func save() {
        let ordered = settingsLanguages.map(\.0).filter(enabled.contains)
        store.set(ordered, forKey: KeyboardSettings.Key.enabledLanguages.rawValue)
        let key = KeyboardSettings.Key.language.rawValue
        if let current = store.string(forKey: key), ordered.contains(current) { return }
        store.set(ordered.first, forKey: key)
    }
}

private struct ThemeStep: View {
    var next: () -> Void
    @AppStorage(KeyboardSettings.Key.theme.rawValue, store: KeyboardSettings.defaults)
    private var theme = ThemeInfo.defaultId
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        StepPage(symbol: "paintpalette", title: "Pick a design",
                 subtitle: "You can change it later in the app or create your own.") {
            let dark = colorScheme == .dark
            ThemePreview(palette: CustomTheme.Palette(Theme.resolve(theme, dark: dark), dark: dark), dark: dark)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .animation(.easeInOut(duration: 0.2), value: theme)
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                ForEach(ThemeInfo.available, id: \.id) { t in
                    Button { theme = t.id } label: {
                        HStack(spacing: 12) {
                            HStack(spacing: 3) {
                                ForEach(Array(t.preview.enumerated()), id: \.offset) { _, c in
                                    RoundedRectangle(cornerRadius: 4).fill(Color(rgb: c)).frame(width: 14, height: 22)
                                }
                            }
                            .padding(4)
                            .background(Color.black, in: RoundedRectangle(cornerRadius: 7))
                            .accessibilityHidden(true)
                            Text(verbatim: t.title).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: theme == t.id ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(theme == t.id ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 8).padding(.horizontal, 16)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(theme == t.id ? .isSelected : [])
                    if t.id != ThemeInfo.available.last?.id { Divider().padding(.leading, 16) }
                }
            }
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        } buttons: {
            // Saves the default explicitly, so the keyboard uses what the preview showed.
            PrimaryButton(title: "Continue") {
                KeyboardSettings.defaults.set(theme, forKey: KeyboardSettings.Key.theme.rawValue); next()
            }
        }
    }
}

private struct TryItStep: View {
    var onFinish: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        // No autofocus: the keyboard would cover the picture of how to switch to Tippwerk.
        StepPage(symbol: "character.cursor.ibeam", title: "Try it out",
                 subtitle: "Tap the field below. If another keyboard shows up, touch and hold 🌐 at the bottom left and choose Tippwerk.") {
            GlobeMenuMockup()
            TextField("Type something …", text: $text, axis: .vertical)
                .lineLimit(3...6)
                .focused($focused)
                .padding(14)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(focused ? 0 : 0.6), lineWidth: 1.5))
            VStack(alignment: .leading, spacing: 10) {
                Label("Swipe over the letters to type a word", systemImage: "hand.draw")
                Label("Hold the emoji key for actions like text editing", systemImage: "square.grid.2x2")
                Label("Slide on the space bar to move the cursor", systemImage: "arrow.left.and.right")
            }
            .font(.subheadline).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        } buttons: {
            PrimaryButton(title: "Done") { focused = false; onFinish() }
        }
    }
}
