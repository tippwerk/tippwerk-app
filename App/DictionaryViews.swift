import SwiftUI
import UniformTypeIdentifiers

/// Personal dictionary (Android's user dictionary): words that are always valid and offered as
/// completions, optionally with a shortcut that suggests the whole word/phrase.
struct PersonalDictionaryView: View {
    private static let store = KeyboardSettings.defaults
    @State private var words: [String] = KeyboardSettings.personalWords
    @State private var shortcuts: [String: String] = KeyboardSettings.personalShortcuts
    @State private var newWord = ""
    @State private var newShortcut = ""
    @State private var languages: [String: String] = KeyboardSettings.personalWordLanguages
    @State private var newLanguage = ""
    @State private var filter = ""

    var body: some View {
        Form {
            Section {
                TextField("Word or phrase", text: $newWord)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Shortcut (optional, e.g. brb)", text: $newShortcut)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("Language", selection: $newLanguage) {
                    Text("All languages").tag("")
                    ForEach(settingsLanguages, id: \.0) { Text($0.1).tag($0.0) }
                }
                Button("Add", action: add)
                    .disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty || phraseWithoutShortcut)
            } footer: {
                if phraseWithoutShortcut {
                    Text("Text with spaces needs a shortcut: type the shortcut and the keyboard suggests the full text.")
                } else {
                    Text("Words are never corrected away and are completed as you type. A shortcut suggests the full text.")
                }
            }
            Section {
                Picker("Show", selection: $filter) {
                    Text("All").tag("")
                    ForEach(settingsLanguages, id: \.0) { Text($0.1).tag($0.0) }
                }
            }
            Section("Entries") {
                if words.isEmpty && shortcuts.isEmpty {
                    Text("No entries yet").foregroundStyle(.secondary)
                }
                ForEach(entries, id: \.self) { e in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(e)
                            Text(languageName(languages[e])).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let s = shortcut(for: e) { Text(s).foregroundStyle(.secondary) }
                    }
                }
                .onDelete { idx in idx.map { entries[$0] }.forEach(remove) }
            }
        }
        .navigationTitle("Personal dictionary")
    }

    /// Text with spaces is only stored behind a shortcut (the dictionaries hold single words).
    private var phraseWithoutShortcut: Bool {
        newWord.trimmingCharacters(in: .whitespaces).contains(" ") && newShortcut.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var entries: [String] {
        Array(Set(words).union(shortcuts.values))
            .filter { filter.isEmpty || languages[$0] == nil || languages[$0] == filter }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func languageName(_ id: String?) -> String {
        id.flatMap { id in settingsLanguages.first { $0.0 == id }?.1 } ?? String(localized: "All languages")
    }

    private func shortcut(for entry: String) -> String? { shortcuts.first { $0.value == entry }?.key }

    private func add() {
        let w = newWord.trimmingCharacters(in: .whitespaces)
        let s = newShortcut.trimmingCharacters(in: .whitespaces).lowercased()
        if !w.contains(" "), !words.contains(w) { words.append(w) }
        if !s.isEmpty { shortcuts[s] = w }
        languages[w] = newLanguage.isEmpty ? nil : newLanguage
        newWord = ""; newShortcut = ""
        save()
    }

    private func remove(_ entry: String) {
        words.removeAll { $0 == entry }
        shortcuts = shortcuts.filter { $0.value != entry }
        languages[entry] = nil
        save()
    }

    private func save() {
        Self.store.set(words, forKey: KeyboardSettings.Key.personalWords.rawValue)
        Self.store.set(shortcuts, forKey: KeyboardSettings.Key.personalShortcuts.rawValue)
        Self.store.set(languages, forKey: KeyboardSettings.Key.personalWordLanguages.rawValue)
    }
}

/// Word blacklist: words the keyboard never suggests or corrects to.
struct BlacklistView: View {
    private static let store = KeyboardSettings.defaults
    @State private var words: [String] = KeyboardSettings.blacklist
    @State private var newWord = ""

    var body: some View {
        Form {
            Section {
                TextField("Word", text: $newWord)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Block") {
                    let w = newWord.trimmingCharacters(in: .whitespaces)
                    if !w.isEmpty, !words.contains(w) { words.append(w); save() }
                    newWord = ""
                }
            } footer: {
                Text("In the keyboard, touch and hold a suggestion to block it.")
            }
            Section("Blocked") {
                if words.isEmpty { Text("No blocked words").foregroundStyle(.secondary) }
                ForEach(words, id: \.self) { Text($0) }
                    .onDelete { words.remove(atOffsets: $0); save() }
            }
        }
        .navigationTitle("Blocked words")
        .onAppear { words = KeyboardSettings.blacklist }
    }

    private func save() { Self.store.set(words, forKey: KeyboardSettings.Key.blacklist.rawValue) }
}

/// Full backup (`Backup`): settings, personal dictionary, blacklist, custom themes, learned words,
/// imported dictionaries and optionally imported models in one archive.
struct BackupSection: View {
    @State private var includeModels = false
    @State private var importing = false
    @State private var exporting = false
    @State private var working = false
    @State private var exportDoc: BackupDocument?
    @State private var pending: Backup.Contents?
    @State private var confirming = false
    /// The outcome of the last export or import.
    @State private var message: (text: String, failed: Bool)?

    var body: some View {
        Form {
            Section {
                Toggle("Include models", isOn: $includeModels)
                Button {
                    export()
                } label: {
                    Label("Export backup", systemImage: "square.and.arrow.up")
                }
                .disabled(working)
                Button {
                    importing = true
                } label: {
                    Label("Import backup", systemImage: "square.and.arrow.down")
                }
                .disabled(working)
            } footer: {
                Text("Includes all settings, personal dictionary, shortcuts, blocked words, custom themes, learned words and imported dictionaries. Imported language models are large and only included with “Include models”. The app can only read learned words if the keyboard has “Full Access” and has been opened once since.")
            }
            if working {
                Section { HStack { ProgressView(); Text("Please wait …").foregroundStyle(.secondary) } }
            } else if let message {
                Section {
                    if message.failed {
                        Label {
                            Text(message.text)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        }
                    } else {
                        Label(message.text, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    }
                }
            }
        }
        // Presenters on the Form, not on rows: rows inside a List don't present reliably.
        .fileExporter(isPresented: $exporting, document: exportDoc, contentType: Backup.archiveType,
                      defaultFilename: Backup.fileName) { result in
            switch result {
            case .success: message = (String(localized: "Backup saved."), false)
            case .failure(let error): message = (error.localizedDescription, true)
            }
            exportDoc = nil
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json, Backup.archiveType, .data]) { result in
            open(result)
        }
        .confirmationDialog("Restore backup?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Restore", role: .destructive) { restore() }
            Button("Cancel", role: .cancel) { Backup.discard(); pending = nil }
        } message: {
            Text(pending.map(summary) ?? "")
        }
    }

    private func export() {
        working = true
        message = nil
        let models = includeModels
        Task.detached(priority: .userInitiated) {
            let result = Result { try Backup.export(includeModels: models) }
            await MainActor.run {
                working = false
                switch result {
                case .success(let url):
                    exportDoc = BackupDocument(url: url)
                    exporting = true
                case .failure(let error):
                    message = (error.localizedDescription, true)
                }
            }
        }
    }

    private func open(_ result: Result<URL, Error>) {
        let url: URL
        switch result {
        case .success(let u): url = u
        case .failure(let error): message = (error.localizedDescription, true); return
        }
        working = true
        message = nil
        Task.detached(priority: .userInitiated) {
            let opened = Result { try Backup.open(url) }
            await MainActor.run {
                working = false
                switch opened {
                case .success(let contents): pending = contents; confirming = true
                case .failure(let error): message = (error.localizedDescription, true)
                }
            }
        }
    }

    private func restore() {
        guard let contents = pending else { return }
        working = true
        Task.detached(priority: .userInitiated) {
            let result = Result { try Backup.restore(contents) }
            await MainActor.run {
                working = false
                pending = nil
                switch result {
                case .success(let count):
                    message = (contents.manifest == nil
                        ? String(localized: "Imported \(count) settings. The keyboard will apply them the next time it opens.")
                        : String(localized: "Backup restored. The keyboard will apply it the next time it opens."), false)
                case .failure(let error):
                    message = (error.localizedDescription, true)
                }
            }
        }
    }

    /// What will be replaced, for the confirmation.
    private func summary(_ c: Backup.Contents) -> String {
        guard let m = c.manifest else {
            return String(localized: "Older backup with settings only. The current settings will be replaced.")
        }
        var parts = [String(localized: "Settings, personal dictionary and themes")]
        if !m.learnedWordLanguages.isEmpty {
            parts.append(String(localized: "Learned words (\(m.learnedWordLanguages.map { id in settingsLanguages.first { $0.0 == id }?.1 ?? id }.joined(separator: ", ")))"))
        }
        let files = m.imports.count + m.extraDictionaries.count
        if files > 0 { parts.append(String(localized: "\(files) imported files")) }
        return ([String(localized: "Will be replaced:")] + parts.map { "• \($0)" }).joined(separator: "\n")
    }
}

/// A backup archive on disk, for `fileExporter`.
struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [Backup.archiveType] }
    var url: URL
    init(url: URL) { self.url = url }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.featureUnsupported) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { try FileWrapper(url: url) }
}
