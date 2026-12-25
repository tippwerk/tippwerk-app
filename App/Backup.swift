import AppleArchive
import Foundation
import System
import UniformTypeIdentifiers

/// Full backup as one Apple Archive (.aar, LZFSE, Apple's built-in AppleArchive framework):
///
///     manifest.json          format, version, imported file names, additional dictionaries
///     settings.json          the settings export (same format as the old settings-only backup)
///     LearnedWords/<lang>/   the keyboard's user-history dictionaries (D-018)
///     Imports/…              imported main dictionaries, additional dictionaries, models (optional)
///
/// Settings-only JSON backups of earlier versions are still accepted.
enum Backup {
    static let format = "tippwerk-backup"
    static let settingsFormat = "tippwerk-settings"
    static let archiveType = UTType(filenameExtension: "aar", conformingTo: .data) ?? .data

    enum BackupError: LocalizedError {
        case unreadable, archive
        var errorDescription: String? {
            switch self {
            case .unreadable: return String(localized: "File not recognized.")
            case .archive: return String(localized: "The backup could not be created.")
            }
        }
    }

    struct Manifest: Codable {
        var format = Backup.format
        var version = 1
        var created: Date
        /// "dict.de" / "gguf.de" -> original file name of an imported main dictionary or model.
        var imports: [String: String]
        var extraDictionaries: [ExtraDictionary]
        var includesModels: Bool
        var learnedWordLanguages: [String]
    }

    /// What an opened backup contains (for the confirmation).
    struct Contents {
        var folder: URL?
        var settings: [String: Any]
        var manifest: Manifest?
    }

    private static var workDirectory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Backup", isDirectory: true) }

    // MARK: Settings (JSON, also the old backup format)

    /// Every setting except the one-off "forget learned words" request and binary touch calibration.
    static var settingsKeys: [String] {
        KeyboardSettings.Key.allCases.filter { $0 != .forgetLearnedWordsAt && $0 != .touchOffsets }.map(\.rawValue)
    }

    static func settingsData() -> Data {
        let d = KeyboardSettings.defaults
        var dict: [String: Any] = ["format": settingsFormat, "version": 1]
        for k in settingsKeys {
            if let v = d.object(forKey: k), JSONSerialization.isValidJSONObject([v]) { dict[k] = v }
        }
        return (try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    static func parseSettings(_ data: Data) -> [String: Any]? {
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              dict["format"] as? String == settingsFormat else { return nil }
        return dict
    }

    /// Returns the number of settings taken over.
    @discardableResult
    static func applySettings(_ dict: [String: Any]) -> Int {
        var count = 0
        for k in settingsKeys {
            guard let v = dict[k] else { continue }
            // Custom themes (a JSON string): only take a list that decodes.
            if k == KeyboardSettings.Key.customThemes.rawValue,
               (v as? String).map({ !CustomThemeStore.decode($0).isEmpty || $0 == "[]" }) != true { continue }
            KeyboardSettings.defaults.set(v, forKey: k)
            count += 1
        }
        return count
    }

    // MARK: Export

    /// Builds the archive in the temporary directory and returns its URL. Slow with models: call
    /// off the main thread.
    static func export(includeModels: Bool) throws -> URL {
        let fm = FileManager.default
        try? fm.removeItem(at: workDirectory)
        let content = workDirectory.appendingPathComponent("content", isDirectory: true)
        try fm.createDirectory(at: content, withIntermediateDirectories: true)
        try settingsData().write(to: content.appendingPathComponent("settings.json"))

        var imports: [String: String] = [:]
        let importsDir = content.appendingPathComponent("Imports", isDirectory: true)
        try fm.createDirectory(at: importsDir, withIntermediateDirectories: true)
        for (lang, _) in settingsLanguages {
            for kind in [ImportedFiles.Kind.dictionary, .model] where kind == .dictionary || includeModels {
                guard let url = ImportedFiles.existing(kind, language: lang) else { continue }
                try fm.copyItem(at: url, to: importsDir.appendingPathComponent(url.lastPathComponent))
                imports["\(kind.rawValue).\(lang)"] = ImportedFiles.name(kind, language: lang) ?? url.lastPathComponent
            }
        }
        var extras: [ExtraDictionary] = []
        let extraDir = importsDir.appendingPathComponent("Extra", isDirectory: true)
        try fm.createDirectory(at: extraDir, withIntermediateDirectories: true)
        for e in ExtraDictionary.all {
            guard let url = e.url, fm.fileExists(atPath: url.path) else { continue }
            try fm.copyItem(at: url, to: extraDir.appendingPathComponent(url.lastPathComponent))
            extras.append(e)
        }

        var learned: [String] = []
        let learnedDir = content.appendingPathComponent("LearnedWords", isDirectory: true)
        try fm.createDirectory(at: learnedDir, withIntermediateDirectories: true)
        if let base = LearnedWords.directory {
            for lang in LearnedWords.languages(in: base)
            where LearnedWords.copyConsistently(from: base.appendingPathComponent(lang, isDirectory: true),
                                                to: learnedDir.appendingPathComponent(lang, isDirectory: true)) {
                learned.append(lang)
            }
        }

        let manifest = Manifest(created: Date(), imports: imports, extraDictionaries: extras,
                                includesModels: includeModels, learnedWordLanguages: learned)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: content.appendingPathComponent("manifest.json"))

        let archive = workDirectory.appendingPathComponent(fileName).appendingPathExtension("aar")
        try compress(content, to: archive)
        try? fm.removeItem(at: content)
        return archive
    }

    /// "Tippwerk Backup 2026-11-20".
    static var fileName: String {
        String(localized: "Tippwerk Backup \(Date().formatted(.iso8601.year().month().day()))")
    }

    private static func compress(_ folder: URL, to archive: URL) throws {
        guard let file = ArchiveByteStream.fileStream(path: FilePath(archive.path), mode: .writeOnly,
                                                      options: [.create, .truncate],
                                                      permissions: FilePermissions(rawValue: 0o644)) else { throw BackupError.archive }
        defer { try? file.close() }
        guard let compressed = ArchiveByteStream.compressionStream(using: .lzfse, writingTo: file) else { throw BackupError.archive }
        defer { try? compressed.close() }
        guard let encoder = ArchiveStream.encodeStream(writingTo: compressed) else { throw BackupError.archive }
        defer { try? encoder.close() }
        guard let keys = ArchiveHeader.FieldKeySet("TYP,PAT,DAT,MOD,MTM") else { throw BackupError.archive }
        try encoder.writeDirectoryContents(archiveFrom: FilePath(folder.path), keySet: keys)
    }

    // MARK: Import

    /// Reads a backup (archive or old settings JSON) without changing anything yet.
    static func open(_ source: URL) throws -> Contents {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        // Old settings-only backup.
        if let attrs = try? fm.attributesOfItem(atPath: source.path), (attrs[.size] as? Int ?? .max) < 10_000_000,
           let data = try? Data(contentsOf: source), let settings = parseSettings(data) {
            return Contents(folder: nil, settings: settings, manifest: nil)
        }
        try? fm.removeItem(at: workDirectory)
        let folder = workDirectory.appendingPathComponent("restore", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try extract(source, to: folder)
        } catch {
            throw BackupError.unreadable
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifestData = try? Data(contentsOf: folder.appendingPathComponent("manifest.json")),
              let manifest = try? decoder.decode(Manifest.self, from: manifestData), manifest.format == format,
              let settingsData = try? Data(contentsOf: folder.appendingPathComponent("settings.json")),
              let settings = parseSettings(settingsData) else { throw BackupError.unreadable }
        return Contents(folder: folder, settings: settings, manifest: manifest)
    }

    private static func extract(_ archive: URL, to folder: URL) throws {
        guard let file = ArchiveByteStream.fileStream(path: FilePath(archive.path), mode: .readOnly, options: [],
                                                      permissions: FilePermissions(rawValue: 0o644)) else { throw BackupError.unreadable }
        defer { try? file.close() }
        guard let decompressed = ArchiveByteStream.decompressionStream(readingFrom: file) else { throw BackupError.unreadable }
        defer { try? decompressed.close() }
        guard let decoder = ArchiveStream.decodeStream(readingFrom: decompressed) else { throw BackupError.unreadable }
        defer { try? decoder.close() }
        guard let extractor = ArchiveStream.extractStream(extractingTo: FilePath(folder.path),
                                                          flags: [.ignoreOperationNotPermitted]) else { throw BackupError.unreadable }
        defer { try? extractor.close() }
        _ = try ArchiveStream.process(readingFrom: decoder, writingTo: extractor)
    }

    /// Restores everything in `contents`. Imported files and learned words replace the ones of the
    /// same language; files that aren't in the backup (e.g. models when they were left out) stay.
    static func restore(_ contents: Contents) throws -> Int {
        let count = applySettings(contents.settings)
        guard let folder = contents.folder, let manifest = contents.manifest else { return count }
        let fm = FileManager.default
        let importsDir = folder.appendingPathComponent("Imports", isDirectory: true)

        for (key, name) in manifest.imports {
            let parts = key.split(separator: ".", maxSplits: 1).map(String.init)
            guard parts.count == 2, let kind = ImportedFiles.Kind(rawValue: parts[0]),
                  settingsLanguages.contains(where: { $0.0 == parts[1] }),
                  let dest = ImportedFiles.url(kind, language: parts[1]) else { continue }
            let file = importsDir.appendingPathComponent(dest.lastPathComponent)
            guard isRegularFile(file) else { continue }
            try ImportedFiles.restore(file, name: name, kind: kind, language: parts[1])
        }

        for e in manifest.extraDictionaries where settingsLanguages.contains(where: { $0.0 == e.language }) {
            guard UUID(uuidString: e.id) != nil else { continue }
            let file = importsDir.appendingPathComponent("Extra", isDirectory: true).appendingPathComponent("\(e.id).dict")
            guard isRegularFile(file) else { continue }
            try ExtraDictionary.restore(e, file: file)
        }

        var learned: [String: URL] = [:]
        let learnedDir = folder.appendingPathComponent("LearnedWords", isDirectory: true)
        for lang in LearnedWords.languages(in: learnedDir) where settingsLanguages.contains(where: { $0.0 == lang }) {
            learned[lang] = learnedDir.appendingPathComponent(lang, isDirectory: true)
        }
        if !learned.isEmpty { try LearnedWords.requestRestore(learned) }
        ImportedFiles.touch()
        try? fm.removeItem(at: workDirectory)
        return count
    }

    /// Removes the extracted copy of a backup the user didn't restore.
    static func discard() { try? FileManager.default.removeItem(at: workDirectory) }

    private static func isRegularFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }
}
