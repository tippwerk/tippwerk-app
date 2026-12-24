import Foundation

/// Opt-in, on-device typing log for evaluating auto-correction on real typos and calibrating the
/// touch model (where the user's taps land per key). JSON lines, one file per day; nothing leaves
/// the device unless the user exports it from the app.
///
/// Events (`e`): `session`, `layout` (key rects in keyboard pixels), `k` (character tap with
/// x/y), `sp` (space tap with x/y), `del`, `commit` (typed -> committed word, auto-corrected or
/// not, with the text before the word), `pick` (suggestion tapped), `revert` (auto-correction
/// undone by backspace), `swipe` (path + decoded words), `text` (emoji/paste, length only),
/// `ext` (cursor moved / text changed by the host). `t` = ms since the session started.
public final class TypingRecorder {
    public let directory: URL
    /// Oldest day files are deleted beyond this total size.
    public var maxTotalBytes = 100 * 1024 * 1024
    /// Paused in password, e-mail, URL, number and phone fields.
    public var paused = false
    public var language = ""

    private var buffer: [String] = []
    private let queue = DispatchQueue(label: "app.tippwerk.TypingRecorder", qos: .utility)
    private var sessionStart = Date()
    private var lastLayout: [Int32] = []
    static let contextChars = 120

    public init(directory: URL) {
        self.directory = directory
    }

    // MARK: Events

    public func beginSession(info: [String: Any] = [:]) {
        sessionStart = Date()
        lastLayout = []
        var obj = info
        obj["e"] = "session"
        obj["wall"] = Int(sessionStart.timeIntervalSince1970)
        obj["lang"] = language
        emit(obj, force: true)
    }

    public func layout(_ g: KeyboardGeometry) {
        let flat = [g.width, g.height] + g.keys.flatMap { [$0.code, $0.x, $0.y, $0.width, $0.height] }
        guard flat != lastLayout else { return }
        lastLayout = flat
        emit(["e": "layout", "w": g.width, "h": g.height, "lang": language,
              "keys": g.keys.map { [$0.code, $0.x, $0.y, $0.width, $0.height] }])
    }

    func key(_ text: String, x: Int32, y: Int32) {
        emit(["e": "k", "c": text, "x": x, "y": y])
    }

    func space(x: Int32, y: Int32) { emit(["e": "sp", "x": x, "y": y]) }
    func delete() { emit(["e": "del"]) }
    func external() { emit(["e": "ext"]) }
    func text(length: Int) { emit(["e": "text", "n": length]) }

    func commit(typed: String, committed: String, separator: String, autocorrected: Bool,
                context: String, candidates: [String]) {
        emit(["e": "commit", "typed": typed, "word": committed, "sep": separator, "ac": autocorrected,
              "ctx": String(context.suffix(Self.contextChars)), "cands": Array(candidates.prefix(4))])
    }

    func pick(typed: String, word: String, context: String) {
        emit(["e": "pick", "typed": typed, "word": word, "ctx": String(context.suffix(Self.contextChars))])
    }

    func revert(typed: String, committed: String) {
        emit(["e": "revert", "typed": typed, "word": committed])
    }

    func swipe(xs: [Int32], ys: [Int32], times: [Int32], words: [String], context: String) {
        emit(["e": "swipe", "xs": xs, "ys": ys, "ts": times, "words": Array(words.prefix(4)),
              "ctx": String(context.suffix(Self.contextChars))])
    }

    // MARK: Storage

    private func emit(_ obj: [String: Any], force: Bool = false) {
        guard force || !paused else { return }
        var obj = obj
        obj["t"] = Int(Date().timeIntervalSince(sessionStart) * 1000)
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else { return }
        buffer.append(line)
        if buffer.count >= 64 { flush() }
    }

    /// Appends buffered events to today's file (call when the keyboard goes away).
    public func flush(wait: Bool = false) {
        guard !buffer.isEmpty else { return }
        let lines = buffer
        buffer.removeAll(keepingCapacity: true)
        let dir = directory, cap = maxTotalBytes
        let work = {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(Self.dayName(Date()) + ".jsonl")
            let data = Data((lines.joined(separator: "\n") + "\n").utf8)
            if let h = try? FileHandle(forWritingTo: file) {
                h.seekToEndOfFile(); h.write(data); try? h.close()
            } else {
                try? data.write(to: file, options: .atomic)
            }
            Self.prune(dir, maxBytes: cap)
        }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }

    static func dayName(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    public static func files(in dir: URL) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return urls.filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public static func totalBytes(in dir: URL) -> Int {
        files(in: dir).reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    public static func deleteAll(in dir: URL) {
        for f in files(in: dir) { try? FileManager.default.removeItem(at: f) }
    }

    static func prune(_ dir: URL, maxBytes: Int) {
        var list = files(in: dir)
        var total = totalBytes(in: dir)
        while total > maxBytes, list.count > 1 {
            let f = list.removeFirst()
            total -= (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            try? FileManager.default.removeItem(at: f)
        }
    }
}
