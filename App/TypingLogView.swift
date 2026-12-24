import SwiftUI

/// Opt-in on-device typing log (see TypingRecorder): toggle, stats, export, delete.
struct TypingLogPage: View {
    @AppStorage(KeyboardSettings.Key.typingLog.rawValue, store: KeyboardSettings.defaults) private var enabled = false
    @State private var files: [URL] = []
    @State private var bytes = 0
    @State private var keystrokes = 0
    @State private var corrections = 0
    @State private var confirmDelete = false

    private var dir: URL? { KeyboardSettings.typingLogDirectory }

    var body: some View {
        Form {
            FullAccessSection(reason: "Recording typing data only works with Full Access.")
            Section {
                Toggle("Record typing data", isOn: $enabled)
            } footer: {
                Text("Stores your taps (position on each key), the words you type, auto-corrections, undone corrections and swipes on this iPhone only, to measure and tune Tippwerk’s typo correction on real typing. Nothing is sent anywhere; you decide what to export. Paused in password, e-mail, URL, number and phone fields.")
            }
            Section {
                LabeledContent("Days", value: "\(files.count)")
                LabeledContent("Keystrokes", value: keystrokes.formatted())
                LabeledContent("Auto-corrections", value: corrections.formatted())
                LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                if !files.isEmpty {
                    ShareLink(items: files) { Label("Export", systemImage: "square.and.arrow.up") }
                    Button("Delete all typing data", role: .destructive) { confirmDelete = true }
                }
            } header: {
                Text("Recorded data")
            } footer: {
                Text("Contains what you typed. Only share the export with people you trust.")
            }
        }
        .navigationTitle("Typing data")
        .task { await refresh() }
        .refreshable { await refresh() }
        .confirmationDialog("Delete all typing data?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let dir { for f in Self.files(in: dir) { try? FileManager.default.removeItem(at: f) } }
                Task { await refresh() }
            }
        }
    }

    private func refresh() async {
        guard let dir else { return }
        let result = await Task.detached(priority: .utility) { () -> ([URL], Int, Int, Int) in
            let files = Self.files(in: dir)
            var keys = 0, acs = 0
            for f in files {
                guard let text = try? String(contentsOf: f, encoding: .utf8) else { continue }
                for line in text.split(separator: "\n") {
                    if line.contains("\"e\":\"k\"") { keys += 1 }
                    else if line.contains("\"e\":\"commit\""), line.contains("\"ac\":true") { acs += 1 }
                }
            }
            let size = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            return (files, size, keys, acs)
        }.value
        (files, bytes, keystrokes, corrections) = result
    }

    /// Day files written by the keyboard's TypingRecorder (KeyboardEngine is not linked into the app).
    static func files(in dir: URL) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return urls.filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

/// Suggestion speed and memory as measured by the keyboard while typing (PerfStats in the
/// keyboard, saved to the App Group each time it closes). Numbers only, no text.
struct PerformancePage: View {
    @State private var d: [String: Any] = [:]
    @State private var confirmReset = false

    var body: some View {
        Form {
            FullAccessSection(reason: "The keyboard can only save its measurements with Full Access.")
            if d.isEmpty {
                Section {
                    Text("No measurements yet. Type a few sentences with Tippwerk, close the keyboard, then come back here.")
                        .foregroundStyle(.secondary)
                }
            } else {
                timing("While typing a word", key: "typing",
                       footer: "Time to compute the suggestions after each letter (runs in the background).")
                timing("On space", key: "space",
                       footer: "How long the keyboard waited for the suggestions when you typed a space or punctuation. This is the delay you can feel.")
                timing("Next-word predictions", key: "pred", footer: nil)
                partsSection
                Section {
                    LabeledContent("Skipped (typing was faster)", value: "\(d["superseded"] as? Int ?? 0)")
                }
                Section {
                    LabeledContent("Memory when closed", value: mb("footprint"))
                    LabeledContent("Peak", value: mb("peak"))
                    LabeledContent("Headroom left", value: mb("available"))
                    if let ms = d["lmLoadMs"] as? Int {
                        LabeledContent("Language model load (\(d["lmLang"] as? String ?? ""))", value: "\(ms) ms")
                    }
                    LabeledContent("Language model active", value: (d["lmLoaded"] as? Bool ?? false) ? "yes" : "no")
                    if let dev = d["device"] as? String { LabeledContent("Device", value: dev) }
                    if let t = d["updated"] as? Double {
                        LabeledContent("Updated", value: Date(timeIntervalSince1970: t).formatted(date: .abbreviated, time: .shortened))
                    }
                } header: {
                    Text("Keyboard")
                } footer: {
                    Text("iOS ends keyboards that use too much memory; headroom is what was left before that limit.")
                }
                Section {
                    Button("Reset measurements", role: .destructive) { confirmReset = true }
                }
            }
        }
        .navigationTitle("Performance")
        .onAppear(perform: refresh)
        .refreshable { refresh() }
        .confirmationDialog("Reset measurements?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset", role: .destructive) {
                KeyboardSettings.defaults.removeObject(forKey: KeyboardSettings.perfStatsKey)
                refresh()
            }
        }
    }

    private func refresh() {
        d = KeyboardSettings.defaults.dictionary(forKey: KeyboardSettings.perfStatsKey) ?? [:]
    }

    private func mb(_ key: String) -> String {
        (d[key] as? Int).map { "\($0) MB" } ?? "–"
    }

    @ViewBuilder
    private func timing(_ title: LocalizedStringKey, key: String, footer: LocalizedStringKey?) -> some View {
        let v = ((d[key] as? [Any]) ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }.sorted()
        Section {
            if v.isEmpty {
                Text("No data").foregroundStyle(.secondary)
            } else {
                LabeledContent("Measured", value: "\(v.count)×")
                LabeledContent("Median", value: Self.ms(v[v.count / 2]))
                LabeledContent("Slowest 5%", value: "≥ " + Self.ms(v[min(v.count - 1, v.count * 95 / 100)]))
                LabeledContent("Slowest", value: Self.ms(v.last!))
                if key == "space" {
                    let felt = v.filter { $0 >= 16 }.count
                    LabeledContent("Noticeable (≥ 16 ms)", value: "\(felt)× (\(Int((Double(felt) / Double(v.count) * 100).rounded())) %)")
                }
            }
        } header: {
            Text(title)
        } footer: {
            if let footer { Text(footer) }
        }
    }

    private static func ms(_ v: Double) -> String { String(format: "%.1f ms", v) }

    /// Where the time per letter goes (mean per part).
    @ViewBuilder private var partsSection: some View {
        let parts = ((d["parts"] as? [String: Any]) ?? [:]).mapValues { (($0 as? [Any]) ?? []).compactMap { ($0 as? NSNumber)?.doubleValue } }
        let means = parts.compactMapValues { $0.isEmpty ? nil : $0.reduce(0, +) / Double($0.count) }
        if !means.isEmpty {
            let names = ["lm.correct": "Model: correction", "lm.complete": "Model: completion",
                         "lm.score": "Model: word scores", "lm.predict": "Model: next word", "rest": "Dictionary and rest"]
            Section {
                ForEach(means.sorted { $0.value > $1.value }, id: \.key) { k, v in
                    LabeledContent(names[k] ?? k, value: Self.ms(v))
                }
            } header: {
                Text("Per letter, on average")
            }
        }
    }
}
