import Foundation

/// Dictionaries (.dict) and transformer language models (.gguf) imported in the app, one of each
/// per language, in the App Group container ("Imports"). They replace the bundled ones; the
/// keyboard reloads when `importsVersion` changes. Reading the container needs "Full Access".
enum ImportedFiles {
    enum Kind: String { case dictionary = "dict", model = "gguf" }

    static let directory: URL? = KeyboardSettings.groupContainerURL?.appendingPathComponent("Imports", isDirectory: true)

    static func url(_ kind: Kind, language: String) -> URL? {
        directory?.appendingPathComponent("\(kind == .dictionary ? "main" : "lm")_\(language).\(kind.rawValue)")
    }

    /// The imported file for a language, if there is one.
    static func existing(_ kind: Kind, language: String) -> URL? {
        guard let u = url(kind, language: language), FileManager.default.fileExists(atPath: u.path) else { return nil }
        return u
    }

    private static let namesKey = "importedFileNames"
    private static let versionKey = "importsVersion"
    static var version: Double { KeyboardSettings.defaults.double(forKey: versionKey) }

    /// Original file name of an import (shown in the app).
    static func name(_ kind: Kind, language: String) -> String? {
        (KeyboardSettings.defaults.dictionary(forKey: namesKey) as? [String: String])?["\(kind.rawValue).\(language)"]
    }

    /// AOSP binary dictionary magic and GGUF magic.
    static func looksValid(_ data: Data, kind: Kind) -> Bool {
        let magic: [UInt8] = kind == .dictionary ? [0x9B, 0xC1, 0x3A, 0xFE] : Array("GGUF".utf8)
        return data.count >= 4 && Array(data.prefix(4)) == magic
    }

    enum ImportError: LocalizedError {
        case noContainer, invalid(Kind)
        var errorDescription: String? {
            switch self {
            case .noContainer: return String(localized: "No access to shared storage.")
            case .invalid(.dictionary): return String(localized: "This is not a valid dictionary (.dict).")
            case .invalid(.model): return String(localized: "This is not a valid language model (.gguf).")
            }
        }
    }

    static func importFile(from source: URL, kind: Kind, language: String) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard let dir = directory, let dest = url(kind, language: language) else { throw ImportError.noContainer }
        let handle = try FileHandle(forReadingFrom: source)
        let head = try handle.read(upToCount: 4) ?? Data()
        try handle.close()
        guard looksValid(head, kind: kind) else { throw ImportError.invalid(kind) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
        try FileManager.default.copyItem(at: source, to: dest)
        setName(source.lastPathComponent, kind: kind, language: language)
    }

    /// Takes over a file from a backup (already in our sandbox) under its original name.
    static func restore(_ file: URL, name: String, kind: Kind, language: String) throws {
        guard let dir = directory, let dest = url(kind, language: language) else { throw ImportError.noContainer }
        guard let head = try? FileHandle(forReadingFrom: file).read(upToCount: 4), looksValid(head, kind: kind) else {
            throw ImportError.invalid(kind)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
        try FileManager.default.copyItem(at: file, to: dest)
        setName(name, kind: kind, language: language)
    }

    static func remove(_ kind: Kind, language: String) {
        if let u = url(kind, language: language) { try? FileManager.default.removeItem(at: u) }
        setName(nil, kind: kind, language: language)
    }

    private static func setName(_ name: String?, kind: Kind, language: String) {
        var names = KeyboardSettings.defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
        names["\(kind.rawValue).\(language)"] = name
        KeyboardSettings.defaults.set(names, forKey: namesKey)
        touch()
    }

    /// Tells the keyboard to reload dictionaries and models.
    static func touch() {
        KeyboardSettings.defaults.set(Date().timeIntervalSince1970, forKey: versionKey)
    }

    static func size(_ url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// Additional dictionaries per language (user-imported extra dictionaries): .dict files used *in
/// addition to* the main dictionary, in "Imports/Extra" of the App Group. The list (id, language,
/// original name, enabled) is stored in the shared defaults; every change bumps
/// `ImportedFiles.version` so the keyboard reloads.
struct ExtraDictionary: Codable, Identifiable, Equatable {
    var id: String
    var language: String
    var name: String
    var enabled: Bool = true

    var url: URL? { ExtraDictionary.directory?.appendingPathComponent("\(id).dict") }

    static var directory: URL? { ImportedFiles.directory?.appendingPathComponent("Extra", isDirectory: true) }

    private static let listKey = "extraDictionaries"

    static var all: [ExtraDictionary] {
        get {
            guard let data = KeyboardSettings.defaults.data(forKey: listKey) else { return [] }
            return (try? JSONDecoder().decode([ExtraDictionary].self, from: data)) ?? []
        }
        set {
            KeyboardSettings.defaults.set(try? JSONEncoder().encode(newValue), forKey: listKey)
            ImportedFiles.touch()
        }
    }

    static func list(language: String) -> [ExtraDictionary] { all.filter { $0.language == language } }

    /// Enabled ones of a language whose file exists (what the keyboard loads).
    static func active(language: String) -> [URL] {
        list(language: language).filter(\.enabled).compactMap(\.url)
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    @discardableResult
    static func add(from source: URL, language: String) throws -> ExtraDictionary {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: source)
        let head = try handle.read(upToCount: 4) ?? Data()
        try handle.close()
        guard ImportedFiles.looksValid(head, kind: .dictionary) else { throw ImportedFiles.ImportError.invalid(.dictionary) }
        return try add(copying: source, name: source.lastPathComponent, language: language, enabled: true)
    }

    /// Copies a (validated) file in and registers it.
    @discardableResult
    static func add(copying source: URL, name: String, language: String, enabled: Bool) throws -> ExtraDictionary {
        guard let dir = directory else { throw ImportedFiles.ImportError.noContainer }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let entry = ExtraDictionary(id: UUID().uuidString, language: language, name: name, enabled: enabled)
        try FileManager.default.copyItem(at: source, to: entry.url!)
        all.append(entry)
        return entry
    }

    /// Takes over an additional dictionary from a backup, replacing one with the same id.
    static func restore(_ entry: ExtraDictionary, file: URL) throws {
        guard let dir = directory, let dest = entry.url else { throw ImportedFiles.ImportError.noContainer }
        guard let head = try? FileHandle(forReadingFrom: file).read(upToCount: 4),
              ImportedFiles.looksValid(head, kind: .dictionary) else { throw ImportedFiles.ImportError.invalid(.dictionary) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
        try FileManager.default.copyItem(at: file, to: dest)
        all = all.filter { $0.id != entry.id } + [entry]
    }

    static func setEnabled(_ id: String, _ enabled: Bool) {
        var list = all
        guard let i = list.firstIndex(where: { $0.id == id }) else { return }
        list[i].enabled = enabled
        all = list
    }

    static func remove(_ id: String) {
        if let u = all.first(where: { $0.id == id })?.url { try? FileManager.default.removeItem(at: u) }
        all.removeAll { $0.id == id }
    }
}
