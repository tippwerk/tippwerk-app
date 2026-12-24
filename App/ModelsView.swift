import SwiftUI
import UniformTypeIdentifiers

/// Model manager: per language the dictionary and the transformer language model in use
/// (bundled or imported), with import and removal.
struct ModelsView: View {
    private struct Target: Identifiable {
        let kind: ImportedFiles.Kind
        let language: String
        /// An additional dictionary instead of the main one.
        var extra = false
        var id: String { "\(kind.rawValue).\(language).\(extra)" }
    }

    /// Bundled transformer models (KeyboardViewController.Language.modelFile).
    private static let bundledModels: Set<String> = ["de", "en"]

    @State private var target: Target?
    @State private var importing = false
    @State private var error: String?
    @State private var refresh = 0
    /// While a file is being copied in.
    @State private var working = false
    @State private var showAllLanguages = false
    /// A file waiting for "Remove" to be confirmed.
    @State private var removing: (title: String, remove: () -> Void)?

    private var enabledLanguages: Set<String> {
        Set(KeyboardSettings.defaults.stringArray(forKey: KeyboardSettings.Key.enabledLanguages.rawValue) ?? ["en"])
    }

    var body: some View {
        List {
            FullAccessSection(reason: "The keyboard can only read imported dictionaries and models with Full Access.")
            Section {
                Text("Everything essential is already built in: dictionaries for all languages and local Contextual AI for German and English. Here you can optionally import your own .dict dictionaries (e.g. technical terms) or .gguf language models.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            let enabled = settingsLanguages.filter { enabledLanguages.contains($0.0) }
            let others = settingsLanguages.filter { !enabledLanguages.contains($0.0) }
            ForEach(enabled, id: \.0) { id, name in languageSection(id, name) }
            if !others.isEmpty {
                Section {
                    Button(showAllLanguages ? "Hide other languages" : "Show other languages") {
                        withAnimation { showAllLanguages.toggle() }
                    }
                } footer: {
                    if !showAllLanguages {
                        Text(others.map(\.1).joined(separator: ", "))
                    }
                }
                if showAllLanguages {
                    ForEach(others, id: \.0) { id, name in languageSection(id, name) }
                }
            }
            Section {
                Link(destination: URL(string: "https://codeberg.org/Helium314/aosp-dictionaries")!) {
                    HStack {
                        Label("AOSP Dictionaries (Helium314)", systemImage: "book")
                        Spacer()
                        Image(systemName: "arrow.up.right.square").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Link(destination: URL(string: "https://huggingface.co/models?library=gguf")!) {
                    HStack {
                        Label("GGUF Language Models (Hugging Face)", systemImage: "cpu")
                        Spacer()
                        Image(systemName: "arrow.up.right.square").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("External sources")
            } footer: {
                Text("Optional external websites if you want to download custom .dict or small .gguf (e.g. Q4_0) files and import them above.")
            }
        }
        .id(refresh)
        .navigationTitle("Custom Dictionaries & Models")
        .disabled(working)
        .overlay {
            if working {
                ProgressView("Importing …")
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            guard let t = target, case .success(let url) = result else { return }
            working = true
            // Models are tens of megabytes; copy them off the main thread.
            Task.detached(priority: .userInitiated) {
                let outcome = Result {
                    if t.extra {
                        _ = try ExtraDictionary.add(from: url, language: t.language)
                    } else {
                        try ImportedFiles.importFile(from: url, kind: t.kind, language: t.language)
                    }
                }
                await MainActor.run {
                    working = false
                    if case .failure(let error) = outcome { self.error = error.localizedDescription }
                    refresh += 1
                }
            }
        }
        .confirmationDialog(Text(removing?.title ?? ""), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) { removing?.remove(); refresh += 1 }
        } message: {
            Text("The file is deleted from this iPhone.")
        }
        .alert("Import failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func languageSection(_ id: String, _ name: String) -> some View {
        Section(name) {
            row(.dictionary, language: id, bundled: String(localized: "Built-in"))
            row(.model, language: id, bundled: Self.bundledModels.contains(id) ? String(localized: "Built-in") : String(localized: "None"))
            extraRows(language: id)
        }
    }

    /// Additional dictionaries of a language: on/off, swipe to delete, and an add button.
    @ViewBuilder
    private func extraRows(language: String) -> some View {
        ForEach(ExtraDictionary.list(language: language)) { e in
            Toggle(isOn: Binding(get: { e.enabled }, set: { ExtraDictionary.setEnabled(e.id, $0); refresh += 1 })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Additional dictionary")
                    Text(verbatim: e.url.map { "\(e.name) · \(ImportedFiles.size($0))" } ?? e.name)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .swipeActions {
                Button("Remove") { confirmRemove(e.name) { ExtraDictionary.remove(e.id) } }.tint(.red)
            }
            .contextMenu {
                Button("Remove", systemImage: "trash", role: .destructive) { confirmRemove(e.name) { ExtraDictionary.remove(e.id) } }
            }
        }
        Button {
            target = Target(kind: .dictionary, language: language, extra: true)
            importing = true
        } label: {
            Label("Add dictionary", systemImage: "plus.circle")
        }
    }

    private func confirmRemove(_ name: String, _ remove: @escaping () -> Void) {
        removing = (String(localized: "Remove “\(name)”?"), remove)
    }

    /// The dictionary or language model in use, with a menu to import (or replace) and remove.
    @ViewBuilder
    private func row(_ kind: ImportedFiles.Kind, language: String, bundled: String) -> some View {
        let title = kind == .dictionary ? String(localized: "Dictionary") : String(localized: "Language model")
        let url = ImportedFiles.existing(kind, language: language)
        let name = url.map { ImportedFiles.name(kind, language: language) ?? $0.lastPathComponent }
        let remove = { confirmRemove(name ?? title) { ImportedFiles.remove(kind, language: language) } }
        Menu {
            Button(url == nil ? "Import …" : "Replace …", systemImage: "square.and.arrow.down") {
                target = Target(kind: kind, language: language)
                importing = true
            }
            if url != nil {
                Button("Remove", systemImage: "trash", role: .destructive, action: remove)
            }
        } label: {
            LabeledContent {
                HStack(spacing: 4) {
                    Text(url == nil ? bundled : String(localized: "Imported"))
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    if let url, let name {
                        Text(verbatim: "\(name) · \(ImportedFiles.size(url))").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .tint(.primary)
        .swipeActions {
            if url != nil { Button("Remove", action: remove).tint(.red) }
        }
    }
}
