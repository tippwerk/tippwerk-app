import AVFoundation
import SwiftUI

/// Settings › Voice Input: the speech models and the microphone permission.
struct VoicePage: View {
    @ObservedObject private var service = DictationService.shared
    @State private var confirmDelete: Dictation.Model?
    @State private var mic = AVAudioApplication.shared.recordPermission
    @State private var testText = ""
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(Dictation.Key.palette.rawValue, store: KeyboardSettings.defaults) private var palette = Dictation.Palette.rainbow
    @AppStorage(Dictation.Key.autoStopSilence.rawValue, store: KeyboardSettings.defaults) private var autoStopSilence = Dictation.AutoStopSilence.normal
    @AppStorage(Dictation.Key.preferPersonalWords.rawValue, store: KeyboardSettings.defaults) private var preferPersonalWords = true
    @AppStorage(Dictation.Key.soundFeedback.rawValue, store: KeyboardSettings.defaults) private var soundFeedback = false

    private var anyReady: Bool { Dictation.Model.allCases.contains { service.status(of: $0) == .ready } }

    var body: some View {
        Form {
            if !Dictation.isSupported {
                Section {
                    Label("Voice input needs iOS 26 or later. Keyboards can’t use the microphone on earlier versions.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            }
            if Dictation.isSupported {
                FullAccessSection(reason: "Voice input only works with Full Access.")
            }
            Section {
                ForEach(Dictation.Model.allCases) { model in
                    row(model)
                }
            } header: {
                Text("Speech model")
            } footer: {
                Text("Tap the microphone in the keyboard’s action bar (or hold the emoji key) to dictate. Speech is recognized offline on this iPhone across German, English and 23 more European languages. Swipe left on the model to delete it.")
            }
            Section {
                if mic == .granted {
                    HStack {
                        Label("Microphone", systemImage: "mic.fill")
                        Spacer()
                        Label("Allowed", systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.green)
                    }
                } else if mic == .denied {
                    LabeledContent("Microphone", value: String(localized: "Not allowed"))
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                } else {
                    Button("Allow Microphone") {
                        Task {
                            _ = await service.requestMicrophoneAccess()
                            mic = AVAudioApplication.shared.recordPermission
                        }
                    }
                    .disabled(!Dictation.isSupported)
                }
            } header: {
                Text("Microphone")
            } footer: {
                if mic == .denied {
                    Text("Voice input needs the microphone. Tap “Open Settings” and turn on Microphone for Tippwerk.")
                } else if mic != .granted {
                    Text("The keyboard records with Tippwerk’s microphone permission, so iOS asks here, once. Speech never leaves this iPhone.")
                }
            }
            if anyReady && mic == .granted && Dictation.isSupported {
                Section {
                    TextField("Tap here and hold the emoji key to test …", text: $testText, axis: .vertical)
                        .lineLimit(1...4)
                } header: {
                    Text("Try It Out")
                }
            }
            Section {
                Picker("Stop on silence", selection: $autoStopSilence) {
                    ForEach(Dictation.AutoStopSilence.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                Toggle("Prefer personal words", isOn: $preferPersonalWords)
                Toggle("Start & stop sounds", isOn: $soundFeedback)
            } header: {
                Text("Behavior")
            } footer: {
                Text("Automatically stops recording after a pause in speech, and restores names and custom terms from your personal dictionary.")
            }
            Section("Colors") {
                ForEach(Dictation.Palette.allCases) { p in
                    Button { palette = p } label: {
                        HStack(spacing: 12) {
                            WavePreview(palette: p).accessibilityHidden(true)  // decorative: the title names it
                            Text(p.title).foregroundStyle(.primary)
                            Spacer()
                            if palette == p {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor).fontWeight(.semibold)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .combine)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(palette == p ? .isSelected : [])
                }
            }
            if let log = Dictation.logURL, FileManager.default.fileExists(atPath: log.path) {
                Section {
                    ShareLink(item: log) { Label("Share Voice Input Log", systemImage: "doc.text") }
                } footer: {
                    Text("If voice input fails or the keyboard closes, this log helps find out why. It contains timings and memory use, never what was said.")
                }
            }
            Section {
                Text("Parakeet TDT 0.6B v3 by NVIDIA (CC BY 4.0), converted and run with FluidAudio (Apache 2.0).")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(SettingsPage.voice.title)
        .onAppear {
            service.refreshModelStatus()
            refreshMicrophone()
        }
        .onChange(of: anyReady) { _, ready in
            // Automatically ask for microphone access right after the model finishes downloading.
            if ready && mic == .undetermined && Dictation.isSupported {
                Task {
                    _ = await service.requestMicrophoneAccess()
                    mic = AVAudioApplication.shared.recordPermission
                }
            }
        }
        // Back from the Settings app, where the permission may have changed.
        .onChange(of: scenePhase) { _, phase in if phase == .active { refreshMicrophone() } }
        .confirmationDialog("Delete the speech model?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible, presenting: confirmDelete) { model in
            Button("Delete \(model.title)", role: .destructive) { service.delete(model) }
        }
    }

    private func refreshMicrophone() {
        mic = AVAudioApplication.shared.recordPermission
        Dictation.microphoneAllowed = mic == .granted
    }

    @ViewBuilder
    private func row(_ model: Dictation.Model) -> some View {
        let status = service.status(of: model)
        let failed = if case .failed = status { true } else { false }
        let label = VStack(alignment: .leading, spacing: 2) {
            Text(model.title).foregroundStyle(.primary)
            Text(detail(model, status)).font(.footnote).foregroundStyle(failed ? .red : .secondary)
        }
        switch status {
        case .ready:
            Button { service.selected = model } label: {
                HStack {
                    label
                    Spacer()
                    if service.selected == model {
                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor).fontWeight(.semibold)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(service.selected == model ? .isSelected : [])
            .swipeActions { Button("Delete", role: .destructive) { confirmDelete = model } }
            .contextMenu { Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = model } }
        case .downloading(let transfer):
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    label
                    Spacer()
                    Button("Cancel") { service.cancelDownload(model) }
                        .buttonStyle(.borderless)
                }
                ProgressView(value: transfer.fraction)
            }
        case .preparing:
            HStack {
                label
                Spacer()
                ProgressView()
            }
        case .missing, .failed:
            HStack {
                label
                Spacer()
                Button(status == .missing ? "Download" : "Try Again") { service.download(model) }
                    .buttonStyle(.bordered)
                    .disabled(!Dictation.isSupported)
            }
        }
    }

    private func detail(_ model: Dictation.Model, _ status: DictationService.ModelStatus) -> String {
        switch status {
        case .ready:
            guard let bytes = service.sizes[model] else {
                return model == .parakeet ? String(localized: "Standard") : String(localized: "Experimental")
            }
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            return model == .parakeet ? String(localized: "Standard · \(size)") : String(localized: "Experimental · \(size)")
        case .downloading(let transfer):
            if let received = transfer.received, let total = transfer.total {
                let format = ByteCountFormatter.string(fromByteCount:countStyle:)
                return String(localized: "Downloading … \(format(received, .file)) of \(format(total, .file))")
            }
            let pct = Int((transfer.fraction * 100).rounded())
            return pct > 0 ? String(localized: "Downloading … \(pct) %") : String(localized: "Downloading …")
        case .preparing:
            return String(localized: "Preparing for this iPhone …")
        case .failed(let message):
            return message
        case .missing:
            return model == .parakeet
                ? String(localized: "Standard · about 470 MB")
                : String(localized: "Experimental · about 470 MB")
        }
    }
}

/// The voice panel's wave in a palette as a still frame: drawn at the keyboard's size
/// and scaled down so it looks the same.
private struct WavePreview: UIViewRepresentable {
    let palette: Dictation.Palette
    private static let size = CGSize(width: 205, height: 52)
    private static let scale: CGFloat = 0.5

    func makeUIView(context: Context) -> UIView {
        let box = UIView()
        let pill = UIView(frame: CGRect(origin: .zero, size: Self.size))
        pill.backgroundColor = UIColor.label.withAlphaComponent(0.06)
        pill.layer.cornerRadius = Self.size.height / 2
        pill.layer.cornerCurve = .continuous
        pill.clipsToBounds = true
        let wave = VoiceVisualizer(frame: pill.bounds)
        wave.ink = .label
        wave.showStill()
        pill.addSubview(wave)
        pill.layer.anchorPoint = .zero
        pill.layer.position = .zero
        pill.transform = CGAffineTransform(scaleX: Self.scale, y: Self.scale)
        box.addSubview(pill)
        box.isUserInteractionEnabled = false
        return box
    }

    func updateUIView(_ box: UIView, context: Context) {
        (box.subviews.first?.subviews.first as? VoiceVisualizer)?.palette = palette
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
        CGSize(width: Self.size.width * Self.scale, height: Self.size.height * Self.scale)
    }
}
