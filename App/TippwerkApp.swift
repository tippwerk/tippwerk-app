import SwiftUI

@main
struct TippwerkApp: App {
    init() {
        KeyboardSettings.migrateAutoCorrectStrengthIfNeeded()
        _ = DictationService.shared   // notes the microphone permission
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @State private var text = ""
    /// Hidden until unlocked by tapping the version in Help & Info.
    @AppStorage("isDeveloperMode") private var isDeveloper = false
    @FocusState private var tryItFocused: Bool
    @State private var query = ""
    @State private var path: [SettingsPage] = []
    @AppStorage("setupCompleted") private var setupCompleted = false
    @State private var showSetup = false
    /// Set while the setup runs, so it comes back if iOS ends the app on the way (see SetupWizard).
    @AppStorage("setupInProgress") private var setupInProgress = false
    @AppStorage("setupStep") private var setupStep = 0
    /// `SetupWizard.version` the user last finished; older versions see the setup again.
    @AppStorage("setupVersion") private var setupVersion = 0
    @State private var status = SetupStatus.current()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if query.isEmpty {
                    // Only shown while something is missing.
                    if !status.keyboardEnabled || !status.fullAccessSeen {
                        Section { SetupHint(status: status) }
                    }
                    Section("Try It Out") {
                        TextField("Type here …", text: $text, axis: .vertical).lineLimit(1...5)
                            .focused($tryItFocused)
                    }
                    Section {
                        ForEach([SettingsPage.languages, .keyboard, .typing, .swipe, .voice], id: \.self) { SettingsRow(page: $0) }
                    }
                    Section {
                        ForEach([SettingsPage.theme, .backup, .help], id: \.self) { SettingsRow(page: $0) }
                        if isDeveloper {
                            NavigationLink {
                                DeveloperPage()
                            } label: {
                                Label { Text("Developer") } icon: { SettingsIcon(symbol: "hammer", color: .gray) }
                            }
                        }
                        Button("Run Setup Again") { setupStep = 0; setupInProgress = true; showSetup = true }
                    }
                } else {
                    let results = SettingsSearchIndex.search(query)
                    if results.isEmpty {
                        ContentUnavailableView.search(text: query)
                    }
                    ForEach(Array(results.enumerated()), id: \.offset) { _, r in
                        // Opens subpages with their parent pages underneath, so Back works as usual.
                        Button { path = r.page.path } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.title).foregroundStyle(.primary)
                                    Text(r.page.path.map(\.title).joined(separator: " › "))
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle(Text(verbatim: "Tippwerk"))
            // Ways to put the keyboard away again: "Done" at the top, or scroll the list down.
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                if tryItFocused {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { tryItFocused = false }
                    }
                }
            }
            .searchable(text: $query, prompt: "Search settings")
            .navigationDestination(for: SettingsPage.self) { $0.destination }
        }
        .environment(\.fullAccessDetected, status.fullAccessSeen)
        .fullScreenCover(isPresented: $showSetup) {
            SetupWizard {
                setupCompleted = true; setupVersion = SetupWizard.version; setupInProgress = false; setupStep = 0
                showSetup = false; status = SetupStatus.current()
            }
        }
        .onOpenURL { url in
            if url.host == "voice" { path = [.voice] }
        }
        .onAppear {
            if !setupCompleted || setupInProgress || setupVersion < SetupWizard.version { showSetup = true }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active { status = SetupStatus.current() } }
        // The keyboard keeps its debug logs (see KeyboardSettings.debugLoggingKey) only for developers.
        .onChange(of: isDeveloper, initial: true) { _, on in
            KeyboardSettings.defaults.set(on, forKey: KeyboardSettings.debugLoggingKey)
        }
        // The keyboard notes Full Access as soon as it loads/appears, e.g. in the field above.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { withAnimation { status = SetupStatus.current() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { withAnimation { status = SetupStatus.current() } }
        }
    }
}

/// Tools for testing, custom models and fine-tuning, kept out of the way in developer settings.
private struct DeveloperPage: View {
    private static let store = KeyboardSettings.defaults
    private typealias K = KeyboardSettings.Key
    private let strengths = [0.25, 0.5, 1, 2, 4]

    @AppStorage("isDeveloperMode") private var isDeveloper = false
    @AppStorage(K.hiddenKeys.rawValue, store: KeyboardSettings.defaults) private var hiddenKeys = false
    @State private var customThreshold = KeyboardSettings.defaults.object(forKey: K.autoCorrectThreshold.rawValue) != nil
    @State private var threshold = KeyboardSettings.defaults.object(forKey: K.autoCorrectThreshold.rawValue) as? Double ?? 0.185
    @State private var strength = Double([0.25, 0.5, 1, 2, 4].firstIndex(of: KeyboardSettings.defaults.object(forKey: K.lmStrength.rawValue) as? Double ?? 1) ?? 2)

    var body: some View {
        List {
            Section {
                Toggle("Developer mode", isOn: $isDeveloper)
            } footer: {
                Text("Turn off to hide this page again. Tap the version in Help & Info eight times to bring it back.")
            }
            Section {
                VStack(alignment: .leading) {
                    LabeledContent("Language model weight", value: "× \(strengths[Int(strength)].formatted())")
                    Slider(value: $strength, in: 0...4, step: 1) {
                        Text("Language model weight")
                    } minimumValueLabel: {
                        Text("Dictionary").font(.caption)
                    } maximumValueLabel: {
                        Text("Context").font(.caption)
                    }
                }
                Toggle("Custom threshold", isOn: $customThreshold)
                if customThreshold {
                    VStack(alignment: .leading) {
                        LabeledContent("Threshold", value: threshold.formatted(.number.precision(.fractionLength(2))))
                        Slider(value: $threshold, in: -0.1...0.5, step: 0.01) {
                            Text("Threshold")
                        } minimumValueLabel: {
                            Text("bold").font(.caption)
                        } maximumValueLabel: {
                            Text("cautious").font(.caption)
                        }
                    }
                }
                Button("Reset to default") {
                    customThreshold = false
                    threshold = 0.185
                    strength = 2
                }
            } header: {
                Text("Auto-correction & AI Tuning")
            } footer: {
                Text("How confident the keyboard must be before it corrects. Modest equals 0.19, aggressive 0.07.")
            }
            Section {
                NavigationLink("Custom Dictionaries & Models") { ModelsView() }
            } footer: {
                Text("Optional: import extra .dict dictionaries or custom .gguf language models per language.")
            }
            Section {
                NavigationLink("Typing data") { TypingLogPage() }
                NavigationLink("Performance") { PerformancePage() }
            } footer: {
                Text("Optional: record your typing on this iPhone to measure and improve typo correction. Performance shows how fast suggestions are on this iPhone and how much memory the keyboard uses.")
            }
            Section {
                Toggle("Touch typing mode", isOn: $hiddenKeys)
            } footer: {
                Text("Hides all keys. Touch typists only! Recommended to turn on key borders.")
            }
            Section {
                NavigationLink("Test fields") { TestFieldsView() }
            } footer: {
                Text("A text field for each keyboard type, autocorrect mode and return key, to check how the keyboard adapts.")
            }
        }
        .navigationTitle("Developer")
        .onChange(of: customThreshold) { _, _ in saveTuning() }
        .onChange(of: threshold) { _, _ in saveTuning() }
        .onChange(of: strength) { _, _ in saveTuning() }
    }

    private func saveTuning() {
        if customThreshold { Self.store.set(threshold, forKey: K.autoCorrectThreshold.rawValue) }
        else { Self.store.removeObject(forKey: K.autoCorrectThreshold.rawValue) }
        Self.store.set(strengths[Int(strength)], forKey: K.lmStrength.rawValue)
    }
}

extension EnvironmentValues {
    /// Whether the keyboard has reported Full Access; options that need it are greyed out otherwise.
    @Entry var fullAccessDetected = true
}

/// The one explanation for options that need Full Access, as a section at the top of their page.
/// Shown until the keyboard has reported Full Access (it can only do that once it has been opened).
struct FullAccessSection: View {
    /// What doesn't work without it, e.g. "Voice input only works with Full Access."
    let reason: LocalizedStringKey
    @Environment(\.fullAccessDetected) private var fullAccess

    var body: some View {
        if !fullAccess {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Requires Full Access", systemImage: "lock.fill")
                        .font(.headline).foregroundStyle(.orange)
                    Text(reason)
                    Text("Not detected yet. Turn on **Allow Full Access** in Settings › Tippwerk › Keyboards, then open the keyboard once.")
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
        }
    }
}

/// What's still missing in the setup, at the top of the settings.
private struct SetupHint: View {
    var status: SetupStatus
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !status.keyboardEnabled {
                Label("Tippwerk isn’t turned on as a keyboard", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(.orange)
                Text("In Settings › Tippwerk › Keyboards, turn on **Tippwerk** and **Allow Full Access**.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                Label("Full Access not detected", systemImage: "lock.fill")
                    .font(.headline).foregroundStyle(.orange)
                Text("Without it, the keyboard can’t read the settings from this app, paste or vibrate. Turn on **Allow Full Access** in Settings › Tippwerk › Keyboards, then open the keyboard once.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.vertical, 4)
    }
}
