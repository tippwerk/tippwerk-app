import Foundation

/// Word -> emoji shortcuts for emoji suggestions: English from GitHub `gemoji.json` (MIT),
/// other languages from Unicode CLDR annotations (words that uniquely map to an emoji).
public enum EmojiShortcuts {
    private struct Gemoji: Decodable {
        let emoji: String
        let description: String
        let category: String
        let aliases: [String]?
        let tags: [String]?
    }

    /// Builds English word -> emoji shortcuts from `gemoji.json`.
    /// Priority: single-word description > single-word alias > single-word tag.
    public static func english(gemoji data: Data) -> [String: String] {
        guard let entries = try? JSONDecoder().decode([Gemoji].self, from: data) else { return [:] }
        var byDesc: [String: String] = [:]
        var byAlias: [String: String] = [:]
        var byTag: [String: String] = [:]

        for entry in entries {
            let desc = entry.description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !desc.isEmpty && !desc.contains(" ") && !desc.hasPrefix("flag:") && byDesc[desc] == nil {
                byDesc[desc] = entry.emoji
            }
            guard entry.category != "Flags" && entry.category != "ASCII" else { continue }
            for raw in entry.aliases ?? [] {
                let word = raw.lowercased()
                if word.count >= 2 && !word.contains("_") && byAlias[word] == nil {
                    byAlias[word] = entry.emoji
                }
            }
            for raw in entry.tags ?? [] {
                let word = raw.lowercased()
                if word.count >= 2 && !word.contains("_") && byTag[word] == nil {
                    byTag[word] = entry.emoji
                }
            }
        }

        var out = byTag
        for (k, v) in byAlias { out[k] = v }
        for (k, v) in byDesc { out[k] = v }
        return out
    }

    /// Loads cached shortcuts from `Library/Caches/TippwerkEmojiShortcuts/` (~0.4 ms, ~0.2 MB RAM)
    /// or builds & caches them once from `resourceURL` (avoids 50 ms + 5 MB JSON decode on every
    /// cold keyboard launch).
    public static func loadCached(language: String, resourceURL: URL) -> [String: String] {
        let attrs = try? FileManager.default.attributesOfItem(atPath: resourceURL.path)
        let size = (attrs?[.size] as? Int64) ?? 0
        let mtime = Int64(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0).rounded())
        let cacheURL = cacheFileURL(language: language, size: size, mtime: mtime)
        if let cacheURL, let data = try? Data(contentsOf: cacheURL, options: .mappedIfSafe),
           let parsed = parseTSV(data) {
            return parsed
        }
        guard let data = try? Data(contentsOf: resourceURL) else { return [:] }
        let map: [String: String]
        if language == "en" {
            map = english(gemoji: data)
        } else if let names = try? JSONDecoder().decode([String: [String]].self, from: data) {
            map = translated(names: names)
        } else {
            return [:]
        }
        if let cacheURL { writeTSV(map, to: cacheURL) }
        return map
    }

    private static func cacheFileURL(language: String, size: Int64, mtime: Int64) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("TippwerkEmojiShortcuts", isDirectory: true)
        return dir.appendingPathComponent("v1_\(language)_\(size)_\(mtime).tsv")
    }

    private static func parseTSV(_ data: Data) -> [String: String]? {
        guard !data.isEmpty else { return nil }
        var map: [String: String] = [:]
        map.reserveCapacity(2048)
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let n = raw.count
            var i = 0
            while i < n {
                let lineStart = i
                var tab = -1
                while i < n && base[i] != 0x0A {
                    if base[i] == 0x09 && tab < 0 { tab = i }
                    i += 1
                }
                let lineEnd = i
                if i < n { i += 1 }
                if tab > lineStart && tab + 1 < lineEnd {
                    let key = String(decoding: UnsafeBufferPointer(start: base + lineStart, count: tab - lineStart), as: UTF8.self)
                    let val = String(decoding: UnsafeBufferPointer(start: base + tab + 1, count: lineEnd - tab - 1), as: UTF8.self)
                    map[key] = val
                }
            }
        }
        return map.isEmpty ? nil : map
    }

    private static func writeTSV(_ map: [String: String], to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(map.count * 20)
        for (k, v) in map {
            bytes.append(contentsOf: k.utf8)
            bytes.append(0x09)
            bytes.append(contentsOf: v.utf8)
            bytes.append(0x0A)
        }
        try? Data(bytes).write(to: url, options: .atomic)
    }

    /// emoji_i18n language map (emoji -> names, last = TTS name) -> shortcuts.
    public static func translated(names map: [String: [String]]) -> [String: String] {
        var counts: [Substring: Int] = [:]
        counts.reserveCapacity(map.count * 4)
        var seenPerEmoji = Set<Substring>()
        seenPerEmoji.reserveCapacity(16)
        for names in map.values {
            seenPerEmoji.removeAll(keepingCapacity: true)
            for s in names {
                for w in s.split(separator: " ") {
                    if seenPerEmoji.insert(w).inserted { counts[w, default: 0] += 1 }
                }
            }
        }
        var out: [String: String] = [:]
        out.reserveCapacity(map.count * 2)
        // Kotlin builds a list and calls reversed().toMap(): the earliest entry wins. Iterate in a
        // fixed order so results don't depend on dictionary ordering.
        for (emoji, names) in map.sorted(by: { $0.key < $1.key }) {
            for s in names {
                for w in s.split(separator: " ") where w.count > 1 && counts[w] == 1 {
                    let low = w.lowercased()
                    if out[low] == nil { out[low] = emoji }
                }
            }
            if let tts = names.last, !tts.contains(" ") {
                let low = tts.lowercased()
                if out[low] == nil { out[low] = emoji }
            }
        }
        return out
    }
}
