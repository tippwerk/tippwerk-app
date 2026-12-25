import Foundation

/// Word -> emoji shortcuts for emoji suggestions: English from GitHub `gemoji.json` (MIT),
/// other languages from Unicode CLDR annotations (words that uniquely map to an emoji),
/// plus curated 1-3 word everyday chat phrases & moods for German and English.
public enum EmojiShortcuts {
    public struct EmojiMatch: Equatable {
        public let emoji: String
        /// True for literal single-word noun shortcuts ("pizza" -> replaces "pizza" with 🍕 while composing).
        /// False for multi-word phrases ("gute nacht") and conversational reactions ("haha", "danke"),
        /// where tapping the emoji appends it after the word instead of erasing the word.
        public let replacesWord: Bool

        public init(emoji: String, replacesWord: Bool) {
            self.emoji = emoji
            self.replacesWord = replacesWord
        }
    }

    /// Curated 2- and 3-word everyday chat phrases (lowercased, single-space separated).
    public static func phrases(for language: String) -> [String: String] {
        switch language {
        case "de": return germanPhrases
        case "en": return englishPhrases
        default: return [:]
        }
    }

    /// Curated 1-word conversational moods/reactions (append instead of replacing the word).
    public static func moodWords(for language: String) -> [String: String] {
        switch language {
        case "de": return germanMoodWords
        case "en": return englishMoodWords
        default: return [:]
        }
    }

    /// Matches trailing lowercased words (oldest -> newest, up to 3) against:
    /// 1. 3-word phrases, 2. 2-word phrases, 3. 1-word conversational moods, 4. CLDR/gemoji wordMap.
    public static func match(
        trailingWords: [String],
        language: String,
        wordMap: [String: String],
        allowSingleWord: Bool = true
    ) -> EmojiMatch? {
        guard let last = trailingWords.last, !last.isEmpty else { return nil }
        let phraseTable = phrases(for: language)
        if !phraseTable.isEmpty {
            if trailingWords.count >= 3 {
                let n = trailingWords.count
                let p3 = "\(trailingWords[n - 3]) \(trailingWords[n - 2]) \(last)"
                if let e = phraseTable[p3] { return EmojiMatch(emoji: e, replacesWord: false) }
            }
            if trailingWords.count >= 2 {
                let p2 = "\(trailingWords[trailingWords.count - 2]) \(last)"
                if let e = phraseTable[p2] { return EmojiMatch(emoji: e, replacesWord: false) }
            }
        }
        if let e = moodWords(for: language)[last] {
            return EmojiMatch(emoji: e, replacesWord: false)
        }
        if allowSingleWord, let e = wordMap[last] {
            return EmojiMatch(emoji: e, replacesWord: true)
        }
        return nil
    }

    private static let germanPhrases: [String: String] = [
        // Begrüßungen & Abschiede
        "gute nacht": "🌙",
        "guten morgen": "☀️",
        "guten abend": "🌆",
        "guten tag": "👋",
        "bis gleich": "👋",
        "bis später": "👋",
        "bis morgen": "👋",
        "bis bald": "👋",
        "bis dann": "👋",
        "schönen tag": "☀️",
        "schönen abend": "🌆",
        "schönes wochenende": "🎉",
        "machs gut": "👋",
        "mach's gut": "👋",
        "gute fahrt": "🚗",
        "guten flug": "✈️",
        "gute reise": "✈️",
        "guten appetit": "🍽️",
        "gute besserung": "💐",
        // Glückwünsche & Anlässe
        "alles gute": "🎉",
        "zum geburtstag": "🎂",
        "herzlichen glückwunsch": "🎉",
        "alles liebe": "❤️",
        "viel glück": "🍀",
        "viel erfolg": "🍀",
        "viel spaß": "🎉",
        "frohe weihnachten": "🎄",
        "frohes neues": "🎆",
        "guten rutsch": "🎆",
        "frohe ostern": "🐰",
        "daumen gedrückt": "🤞",
        // Dank, Entschuldigung & Zustimmung
        "danke dir": "🙏",
        "danke sehr": "🙏",
        "vielen dank": "🙏",
        "tausend dank": "🙏",
        "kein problem": "👍",
        "alles klar": "👍",
        "alles gut": "👍",
        "na klar": "👍",
        "geht klar": "👍",
        "klingt gut": "👍",
        "hört sich gut": "👍",
        "auf jeden fall": "💯",
        "sehr gerne": "😊",
        "tut mir leid": "😔",
        "oh nein": "😱",
        "ach so": "💡",
        "keine ahnung": "🤷",
        "weiß nicht": "🤷",
        "bin gespannt": "👀",
        "freu mich": "😊",
        "freue mich": "😊",
        "wie schön": "🥰",
        // Alltag, Unterwegs & Gefühle
        "bin gleich da": "🏃",
        "gleich da": "🏃",
        "bin unterwegs": "🏃",
        "auf dem weg": "🏃",
        "bin zuhause": "🏠",
        "bin daheim": "🏠",
        "ich liebe dich": "❤️",
        "hab dich lieb": "❤️",
        "vermiss dich": "🥺",
        "vermisse dich": "🥺",
        "denk an dich": "💭",
        "kaffee trinken": "☕",
        "was essen": "🍽️",
        "mega gut": "🔥",
        "voll gut": "🔥",
        "echt jetzt": "😮",
        "kein bock": "😩",
        "so müde": "😴",
        "bin müde": "😴",
        "echt schade": "😕",
    ]

    private static let germanMoodWords: [String: String] = [
        "haha": "😂", "hahaha": "😂", "hahahaha": "😂",
        "lol": "😂", "lmao": "😂", "rofl": "🤣",
        "danke": "🙏", "thx": "🙏", "merci": "🙏",
        "sorry": "😅", "ups": "😅", "oops": "😅",
        "oha": "😮", "krass": "🤯", "mega": "🔥", "geil": "🔥",
        "nice": "👌", "top": "👍", "passt": "👍", "super": "👍", "perfekt": "👌",
        "yay": "🎉", "juhu": "🎉", "glückwunsch": "🎉", "gratuliere": "🎉",
        "prost": "🍻", "cheers": "🍻",
        "wow": "😮", "omg": "😱", "wtf": "😳",
        "schade": "😕", "mist": "😤", "gerne": "😊",
        "willkommen": "👋", "ciao": "👋", "tschüss": "👋", "tschau": "👋",
        "moin": "☀️", "servus": "👋", "hallo": "👋", "hey": "👋",
    ]

    private static let englishPhrases: [String: String] = [
        // Greetings & farewells
        "good night": "🌙",
        "good morning": "☀️",
        "good afternoon": "☀️",
        "good evening": "🌆",
        "see you": "👋",
        "see ya": "👋",
        "take care": "👋",
        "have fun": "🎉",
        "safe travels": "✈️",
        "drive safe": "🚗",
        "get well": "💐",
        "bon appetit": "🍽️",
        // Celebrations & wishes
        "happy birthday": "🎂",
        "happy new year": "🎆",
        "merry christmas": "🎄",
        "good luck": "🍀",
        "fingers crossed": "🤞",
        "well done": "👏",
        "good job": "👏",
        "great job": "👏",
        "way to go": "🎉",
        // Gratitude, apologies & agreement
        "thank you": "🙏",
        "thanks a lot": "🙏",
        "many thanks": "🙏",
        "no problem": "👍",
        "no worries": "👍",
        "sounds good": "👍",
        "all good": "👍",
        "of course": "👍",
        "for sure": "💯",
        "so sorry": "😔",
        "my bad": "😅",
        "i'm sorry": "😔",
        "im sorry": "😔",
        "oh no": "😱",
        "no way": "😮",
        "makes sense": "💡",
        "no idea": "🤷",
        "not sure": "🤷",
        "can't wait": "🤩",
        "cant wait": "🤩",
        "so excited": "🤩",
        "you're welcome": "😊",
        "youre welcome": "😊",
        // Status, affection & reactions
        "on my way": "🏃",
        "be right there": "🏃",
        "almost there": "🏃",
        "i love you": "❤️",
        "love you": "❤️",
        "miss you": "🥺",
        "let's go": "🔥",
        "lets go": "🔥",
        "so good": "🔥",
        "so tired": "😴",
        "too funny": "😂",
        "hold on": "✋",
        "just kidding": "😜",
    ]

    private static let englishMoodWords: [String: String] = [
        "haha": "😂", "hahaha": "😂", "hahahaha": "😂",
        "lol": "😂", "lmao": "😂", "rofl": "🤣",
        "thanks": "🙏", "thx": "🙏", "ty": "🙏",
        "sorry": "😅", "oops": "😅", "whoops": "😅",
        "yay": "🎉", "woohoo": "🎉", "congrats": "🎉", "congratulations": "🎉",
        "awesome": "🔥", "amazing": "🤩", "nice": "👌", "perfect": "👌", "cool": "😎",
        "cheers": "🍻", "wow": "😮", "omg": "😱", "wtf": "😳",
        "welcome": "👋", "bye": "👋", "goodbye": "👋", "hello": "👋", "hey": "👋",
        "brb": "🏃", "omw": "🏃", "nvm": "🤷", "idk": "🤷",
    ]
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
