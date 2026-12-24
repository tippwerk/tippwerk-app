import Foundation

/// Learned words (the keyboard's user-history dictionaries, one native v4 directory per language)
/// in the App Group, so the app can back them up (D-018).
///
/// Only the keyboard writes `directory`. The app reads it (copy + compare, retried when a save of
/// the keyboard got in between) and restores by writing complete copies to `restoreDirectory` and
/// then setting `restoreRequestedAt`; the keyboard swaps them in the next time it appears.
enum LearnedWords {
    static let directory: URL? = KeyboardSettings.groupContainerURL?.appendingPathComponent("UserHistory", isDirectory: true)
    static let restoreDirectory: URL? = KeyboardSettings.groupContainerURL?.appendingPathComponent("UserHistoryRestore", isDirectory: true)

    private static let restoreKey = "learnedWordsRestoreAt"
    static var restoreRequestedAt: Double { KeyboardSettings.defaults.double(forKey: restoreKey) }

    /// Single-word forget requests queued by the app (language id -> words); applied and cleared
    /// by the keyboard next time it opens so the app never writes to live mmap'd files (D-018).
    private static let pendingForgetKey = "learnedWordsPendingForget"
    static var pendingForgets: [String: [String]] {
        KeyboardSettings.defaults.dictionary(forKey: pendingForgetKey) as? [String: [String]] ?? [:]
    }
    static func requestForget(_ word: String, language: String) {
        var map = pendingForgets
        var list = map[language] ?? []
        if !list.contains(word) {
            list.append(word)
            map[language] = list
            KeyboardSettings.defaults.set(map, forKey: pendingForgetKey)
        }
    }
    static func consumePendingForgets() -> [String: [String]] {
        let map = pendingForgets
        if !map.isEmpty { KeyboardSettings.defaults.removeObject(forKey: pendingForgetKey) }
        return map
    }
    static func clearPendingForgets() {
        KeyboardSettings.defaults.removeObject(forKey: pendingForgetKey)
    }

    /// Language ids that have learned words in `base` (the directory names; the native files
    /// inside are named after them, so a copy must keep the name).
    static func languages(in base: URL?) -> [String] {
        guard let base, let items = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { return [] }
        return items.filter { !$0.hasPrefix(".") && !$0.contains(".") }.sorted()
    }

    /// Copies a directory and checks that it equals the source afterwards (a save in the keyboard
    /// replaces the directory). Retries a few times; false if no consistent copy was made.
    static func copyConsistently(from source: URL, to dest: URL, attempts: Int = 5) -> Bool {
        let fm = FileManager.default
        for attempt in 0..<attempts {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.2) }
            try? fm.removeItem(at: dest)
            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: dest)
            } catch { continue }
            if fm.contentsEqual(atPath: source.path, andPath: dest.path) { return true }
        }
        try? fm.removeItem(at: dest)
        return false
    }

    /// App side of a restore: `copies` maps a language id to a learned-words directory (named like
    /// the language). They are staged complete, then the keyboard is told to take them over.
    static func requestRestore(_ copies: [String: URL]) throws {
        guard let staging = restoreDirectory else { throw ImportedFiles.ImportError.noContainer }
        let fm = FileManager.default
        let tmp = staging.deletingLastPathComponent().appendingPathComponent("UserHistoryRestore.tmp", isDirectory: true)
        try? fm.removeItem(at: tmp)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        for (lang, url) in copies {
            try fm.copyItem(at: url, to: tmp.appendingPathComponent(lang, isDirectory: true))
        }
        try? fm.removeItem(at: staging)
        try fm.moveItem(at: tmp, to: staging)
        KeyboardSettings.defaults.set(Date().timeIntervalSince1970, forKey: restoreKey)
    }
}
