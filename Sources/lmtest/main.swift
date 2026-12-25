// Benchmark CLI for local GGUF language models on macOS:
//   swift run -c release lmtest <model.gguf> [--no-mmap] [--reps N] [--verbose]
import Darwin
import Foundation
import LatinLM
import KeyboardEngine

struct Memory {
    var footprintMB: Double
    var peakFootprintMB: Double
    var residentMB: Double
}

func memory() -> Memory {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return Memory(footprintMB: -1, peakFootprintMB: -1, residentMB: -1) }
    let mb = 1024.0 * 1024.0
    return Memory(footprintMB: Double(info.phys_footprint) / mb,
                  peakFootprintMB: Double(info.ledger_phys_footprint_peak) / mb,
                  residentMB: Double(info.resident_size) / mb)
}

func fmt(_ m: Memory) -> String {
    String(format: "footprint %.1f MB (peak %.1f MB), resident %.1f MB", m.footprintMB, m.peakFootprintMB, m.residentMB)
}

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--bench", let modelPath = args.first(where: { $0.hasSuffix(".gguf") }) {
    runBenchmark(modelPath: modelPath)
    exit(0)
}
if args.first == "--eval", args.count >= 3, let modelPath = args.first(where: { $0.hasSuffix(".gguf") }) {
    let limit = args.firstIndex(of: "--limit").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? Int.max
    runEval(modelPath: modelPath, evalPath: args[1], limit: limit)
    exit(0)
}
if args.first == "--context-eval", args.count >= 2 {
    func opt(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
    guard let lm = opt("--lm"), let dict = opt("--dict"), let en = opt("--en") else {
        fputs("--context-eval <dump.tsv> --lm m.gguf --dict main_de.dict --en main_en.dict [--supplement d] [--out f]\n", stderr); exit(1)
    }
    runContextEval(dumpPath: args[1], lmPath: lm, dictPath: dict, supplement: opt("--supplement"), enPath: en,
                   outPath: opt("--out") ?? "/tmp/context_eval.tsv")
    exit(0)
}
if args.first == "--typo-eval" || args.first == "--log-eval", args.count >= 2 {
    func opt(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let dict = opt("--dict") ?? root.appendingPathComponent("vendor/aosp-latinime/java/res/raw/main_de.dict").path
    if let m = opt("--mode") {
        let mapped = m == "veryAggressive" ? "aggressive" : m
        guard let mode = AutoCorrectMode(rawValue: mapped) else { fputs("unknown --mode \(m)\n", stderr); exit(1) }
        correctionMode = mode
    }
    supplementPath = opt("--supplement")
    secondaryDictionaries = args.indices.filter { args[$0] == "--secondary" && $0 + 1 < args.count }.map { args[$0 + 1] }
    if let v = opt("--fix-th").flatMap(Float.init) { Suggester.modelFixThreshold = v }
    if let v = opt("--keep-th").flatMap(Float.init) { Suggester.modelKeepThreshold = v }
    if let v = opt("--rw-th").flatMap(Float.init) { Suggester.realWordFixThreshold = v }
    if let v = opt("--mix-sigma").flatMap(Float.init) { Suggester.keyMixSigmaOverride = v }
    if let v = opt("--agree").flatMap(Float.init) { Suggester.agreementMinProbability = v }
    if let v = opt("--case-th").flatMap(Float.init) { Suggester.modelCaseFixThreshold = v }
    if let v = opt("--rw-typed").flatMap(Float.init) { Suggester.realWordTypedMax = v }
    if args.first == "--log-eval" {
        // Paths: every argument after the flag that isn't an option or an option's value.
        let valued: Set<String> = ["--lm", "--dict", "--lang", "--limit", "--dump", "--export", "--fix-th", "--keep-th",
                                   "--rw-th", "--mix-sigma", "--agree", "--case-th", "--rw-typed", "--secondary", "--mode",
                                   "--supplement"]
        var paths: [String] = [], i = 1
        while i < args.count {
            if valued.contains(args[i]) { i += 2; continue }
            if !args[i].hasPrefix("--") { paths.append(args[i]) }
            i += 1
        }
        runLogEval(paths: paths, lmPath: opt("--lm"), dictPath: dict, lang: opt("--lang") ?? "de",
                   limit: opt("--limit").flatMap(Int.init) ?? Int.max, dumpPath: opt("--dump"), exportPath: opt("--export"))
        exit(0)
    }
    runTypoEval(tsvPath: args[1], lmPath: opt("--lm"), dictPath: dict, limit: opt("--limit").flatMap(Int.init) ?? Int.max,
                raw: args.contains("--raw"), dumpPath: opt("--dump"))
    exit(0)
}
if args.first == "--extract-modern", args.count >= 4 {
    let mainPath = args[1], extPath = args[2], outPath = args[3]
    let limit = args.count >= 5 ? (Int(args[4]) ?? 25_000) : 25_000
    guard let mainDict = LatinDictionary(path: mainPath, locale: "de"),
          let extDict = LatinDictionary(path: extPath, locale: "de") else {
        fputs("Failed to open dictionaries\n", stderr); exit(1)
    }
    var modern: [(word: String, prob: Int)] = []
    modern.reserveCapacity(40_000)
    for w in extDict.allWords() {
        guard w.count >= 3, w.count <= 18,
              w.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) }) else { continue }
        let p = extDict.probability(of: w)
        guard p >= 38 else { continue }
        if mainDict.isValidWord(w) || mainDict.isValidWord(w.lowercased()) { continue }
        modern.append((w, p))
    }
    modern.sort { $0.prob > $1.prob }
    let top = modern.prefix(limit)
    let text = top.map { "\($0.word)\t\($0.prob)" }.joined(separator: "\n") + "\n"
    try text.write(toFile: outPath, atomically: true, encoding: .utf8)
    print("Extracted \(top.count) modern words (min prob \(top.last?.prob ?? 0), max \(top.first?.prob ?? 0)) -> \(outPath)")
    exit(0)
}
guard let path = args.first(where: { $0.hasSuffix(".gguf") }) else {
    print("usage: lmtest <model.gguf> [--no-mmap] [--reps N] [--verbose]")
    exit(2)
}
let useMmap = !args.contains("--no-mmap")
lm_set_verbose(args.contains("--verbose") ? 1 : 0)

print("== \((path as NSString).lastPathComponent) mmap=\(useMmap)")
print("before load: \(fmt(memory()))")

let t0 = now()
guard let model = lm_open(path, useMmap ? 1 : 0) else {
    print("FAILED to load \(path)")
    exit(1)
}
let loadMs = now() - t0
var desc = [CChar](repeating: 0, count: 512)
lm_describe(model, &desc, desc.count)
print(String(cString: desc))
print(String(format: "load: %.1f ms", loadMs))
print("after load: \(fmt(memory()))")

for ctx in ["", "Ich bin ", "Wie geht es ", "Danke für ", "How are ", "See you "] {
    var out = [LMResult](repeating: LMResult(), count: 5)
    let t = now()
    let n = lm_predict_next(model, ctx, &out, 5)
    let ms = now() - t
    let words = (0..<Int(n)).map { i -> String in
        var r = out[i]
        let w = withUnsafePointer(to: &r.word) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(LM_MAX_WORD_BYTES)) { String(cString: $0) }
        }
        return String(format: "%@(%.2f)", w, r.probability)
    }
    print(String(format: "next \"%@\" (%.1f ms): %@", ctx, ms, words.joined(separator: ", ")))
}

for (ctx, words) in [
    ("Ich ", ["bin", "beim"]),
    ("Ich habe ", ["Hunger", "Hunde", "Hundert"]),
    ("von meinem jetzigen ", ["stand", "Stand"]),
    ("Er ", ["stand", "Stand"]),
    ("Das ", ["essen", "Essen"]),
    ("Wir ", ["essen", "Essen"]),
    ("See you ", ["tomorrow", "tomorow", "later"]),
] {
    var out = [Float](repeating: 0, count: words.count)
    let cstrs = words.map { strdup($0) }
    let t = now()
    _ = cstrs.map { UnsafePointer($0) }.withUnsafeBufferPointer {
        lm_score_words(model, ctx, $0.baseAddress, Int32(words.count), &out)
    }
    let ms = now() - t
    cstrs.forEach { free($0) }
    let formatted = zip(words, out).sorted { $0.1 > $1.1 }.map { String(format: "%@ %.2f", $0.0, $0.1) }.joined(separator: " | ")
    print(String(format: "score \"%@\" (%.1f ms): %@", ctx, ms, formatted))
}

print("after run: \(fmt(memory()))")
lm_close(model)

// MARK: - German Keyboard LM Benchmark

func runBenchmark(modelPath: String) {
    print("==========================================")
    print("Tippwerk DE Keyboard LM Benchmark")
    print("Model: \((modelPath as NSString).lastPathComponent)")
    print("==========================================")
    let memBefore = memory()
    let tLoad0 = now()
    guard let model = lm_open(modelPath, 1) else {
        fputs("FAILED to open \(modelPath)\n", stderr)
        exit(1)
    }
    defer { lm_close(model) }
    let loadMs = now() - tLoad0
    var desc = [CChar](repeating: 0, count: 512)
    lm_describe(model, &desc, desc.count)
    print(String(cString: desc))
    print(String(format: "Load time: %.1f ms | Memory before: %@ | after load: %@", loadMs, fmt(memBefore), fmt(memory())))

    // 1. Next-word prediction (Top-1 and Top-3 hit rate on everyday German chat & Denglisch)
    let nextCases: [(ctx: String, accept: [String])] = [
        // Alltag / Chat
        ("Wie geht es ", ["dir", "euch", "ihnen"]),
        ("Ich bin gleich ", ["da", "fertig", "wieder", "zu", "bei", "zuhause"]),
        ("Hast du heute ", ["Zeit", "Abend", "noch", "schon", "Lust"]),
        ("Hast du Lust auf ", ["ein", "eine", "einen", "etwas", "was"]),
        ("Vielen Dank für ", ["deine", "die", "Ihre", "das", "den", "alles"]),
        ("Danke für die ", ["schnelle", "Hilfe", "Info", "Nachricht", "Antwort", "Rückmeldung"]),
        ("Wir sehen uns ", ["morgen", "später", "gleich", "dann", "bald", "heute"]),
        ("Ich melde mich ", ["später", "morgen", "gleich", "wieder", "noch", "bald"]),
        ("Kannst du mir ", ["bitte", "mal", "das", "sagen", "helfen", "kurz", "noch"]),
        ("Ich habe keine ", ["Ahnung", "Zeit", "Lust", "Idee", "mehr"]),
        ("Das macht keinen ", ["Sinn", "Unterschied", "Spaß"]),
        ("Ich komme gleich ", ["vorbei", "wieder", "nach", "zurück", "runter", "hoch", "mit"]),
        ("Wann bist du ", ["zu", "wieder", "da", "fertig", "zuhause", "morgen", "heute"]),
        ("Es tut mir ", ["leid", "Leid", "sehr", "wirklich"]),
        ("Kein Problem, ", ["ich", "das", "wir", "alles", "gerne", "kein"]),
        ("Lass uns morgen ", ["mal", "telefonieren", "treffen", "sehen", "nochmal", "kurz", "weiter"]),
        ("Ich weiß nicht, ", ["ob", "was", "wie", "wann", "warum", "wo"]),
        ("Sag mir einfach ", ["Bescheid", "wann", "was", "wie", "kurz"]),
        ("Freue mich schon ", ["auf", "sehr", "riesig", "darauf"]),
        ("Bis später, ", ["ich", "wir", "mach", "liebe", "bis", "LG"]),
        ("Ich muss noch ", ["kurz", "ein", "eine", "einen", "was", "etwas", "schnell", "arbeiten", "einkaufen"]),
        ("Können wir das ", ["morgen", "später", "mal", "kurz", "noch", "so", "bitte"]),
        ("Was machst du ", ["heute", "morgen", "gerade", "so", "am", "eigentlich"]),
        ("Wo treffen wir ", ["uns"]),
        ("Ich bin gerade ", ["auf", "im", "in", "bei", "noch", "unterwegs", "am"]),
        ("Auf dem Weg ", ["nach", "zur", "zum", "in", "ins"]),
        ("Das klingt sehr ", ["gut", "schön", "spannend", "interessant", "nett"]),
        ("Ich hoffe, es ", ["geht", "klappt", "ist", "wird", "war"]),
        ("Alles Gute zum ", ["Geburtstag", "neuen", "Start"]),
        ("Schönes Wochenende und ", ["bis", "viel", "erhol", "genieß", "wir"]),
        // Denglisch / Modern
        ("Ich bin gleich im ", ["Meeting", "Call", "Büro", "Zug", "Auto", "Gym"]),
        ("Kannst du mir den ", ["Link", "Termin", "Code", "Preis", "Namen", "Text", "Plan"]),
        ("Schick mir bitte ", ["mal", "den", "die", "das", "noch", "kurz", "eine", "einen"]),
        ("Ich schicke dir ", ["gleich", "später", "morgen", "noch", "den", "die", "das", "mal", "eine"]),
        ("Der Akku ist ", ["leer", "fast", "schon", "gleich", "voll", "kaputt", "wieder"]),
        ("Das WLAN funktioniert ", ["nicht", "wieder", "gut", "leider", "jetzt"]),
        ("Ich lade das ", ["gleich", "noch", "mal", "später", "gerade", "jetzt", "hoch", "runter"]),
        ("Gib mir fünf ", ["Minuten", "Sekunden"]),
        ("Wir müssen das ", ["noch", "mal", "erst", "heute", "morgen", "klären", "besprechen"]),
        ("Das war echt ", ["gut", "schön", "super", "cool", "nett", "toll", "krass", "ein", "eine"]),
    ]

    var nextTop1 = 0, nextTop3 = 0
    var nextTimes: [Double] = []
    var nextMisses: [String] = []
    for c in nextCases {
        var out = [LMResult](repeating: LMResult(), count: 5)
        let t0 = now()
        let n = lm_predict_next(model, c.ctx, &out, 5)
        nextTimes.append(now() - t0)
        let preds = (0..<Int(n)).map { i -> String in
            var r = out[i]
            return withUnsafePointer(to: &r.word) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(LM_MAX_WORD_BYTES)) { String(cString: $0) }
            }
        }
        let acceptLower = Set(c.accept.map { $0.lowercased() })
        let top3 = Array(preds.prefix(3))
        if let first = top3.first, acceptLower.contains(first.lowercased()) { nextTop1 += 1 }
        if top3.contains(where: { acceptLower.contains($0.lowercased()) }) {
            nextTop3 += 1
        } else {
            nextMisses.append("  \"\(c.ctx)\" -> got \(top3), expected any of \(c.accept.prefix(4))")
        }
    }

    // 2. Context disambiguation (German capitalization, confusables, typo/swipe reranking)
    let scoreCases: [(ctx: String, winner: String, loser: String)] = [
        // das / dass
        ("Ich hoffe, ", "dass", "das"),
        ("Ich glaube, ", "dass", "das"),
        ("Er sagte, ", "dass", "das"),
        ("Es ist gut, ", "dass", "das"),
        ("Wo ist ", "das", "dass"),
        ("Ich nehme ", "das", "dass"),
        ("Das ist ", "das", "dass"),
        // seit / seid
        ("Wann ", "seid", "seit"),
        ("Ihr ", "seid", "seit"),
        ("Ich warte ", "seit", "seid"),
        ("Das geht ", "seit", "seid"),
        // den / denn
        ("Was machst du ", "denn", "den"),
        ("Ich kenne ", "den", "denn"),
        ("Gib mir ", "den", "denn"),
        // wider / wieder
        ("Wir sehen uns ", "wieder", "wider"),
        ("Komm bald ", "wieder", "wider"),
        // Groß- / Kleinschreibung im Kontext
        ("von meinem jetzigen ", "Stand", "stand"),
        ("Er ", "stand", "Stand"),
        ("Das ", "Essen", "essen"),
        ("Wir ", "essen", "Essen"),
        ("Am ", "Abend", "abend"),
        ("Heute ", "morgen", "Morgen"),
        ("Guten ", "Morgen", "morgen"),
        ("Im ", "Leben", "leben"),
        ("Sie ", "leben", "Leben"),
        // Semantisches Typo/Swipe-Reranking
        ("Ich habe großen ", "Hunger", "Hunde"),
        ("Ich ", "bin", "beim"),
        ("Ich bin ", "beim", "bin"),
        ("Wir treffen uns am ", "Bahnhof", "Bauernhof"),
        ("Bitte schick mir die ", "Datei", "Partei"),
        ("Das Wetter ist heute ", "schön", "schon"),
        ("Ich bin ", "schon", "schön"),
        ("Ich trinke gerne ", "Kaffee", "Koffer"),
        ("Wir fahren mit dem ", "Zug", "Zeug"),
        ("Ich muss noch ", "arbeiten", "anbieten"),
    ]

    var scorePass = 0
    var scoreTimes: [Double] = []
    var scoreMisses: [String] = []
    for c in scoreCases {
        let words = [c.winner, c.loser]
        let cstrs = words.map { strdup($0) }
        var out = [Float](repeating: 0, count: 2)
        let t0 = now()
        _ = cstrs.map { UnsafePointer($0) }.withUnsafeBufferPointer {
            lm_score_words(model, c.ctx, $0.baseAddress, 2, &out)
        }
        scoreTimes.append(now() - t0)
        cstrs.forEach { free($0) }
        if out[0] > out[1] {
            scorePass += 1
        } else {
            scoreMisses.append(String(format: "  \"%@\": %@(%.2f) lost to %@(%.2f)", c.ctx, c.winner, out[0], c.loser, out[1]))
        }
    }

    func median(_ xs: [Double]) -> Double {
        let s = xs.sorted()
        return s.isEmpty ? 0 : s[s.count / 2]
    }
    print(String(format: "\nNext-Word Prediction (%d cases): Top-1 = %d/%d (%.1f%%) | Top-3 = %d/%d (%.1f%%) | median %.2f ms",
                 nextCases.count, nextTop1, nextCases.count, Double(nextTop1) * 100 / Double(nextCases.count),
                 nextTop3, nextCases.count, Double(nextTop3) * 100 / Double(nextCases.count), median(nextTimes)))
    if !nextMisses.isEmpty {
        print("Next-Word misses (first 10):")
        for m in nextMisses.prefix(10) { print(m) }
    }
    print(String(format: "\nContext Disambiguation (%d cases): %d/%d (%.1f%%) | median %.2f ms",
                 scoreCases.count, scorePass, scoreCases.count, Double(scorePass) * 100 / Double(scoreCases.count),
                 median(scoreTimes)))
    if !scoreMisses.isEmpty {
        print("Disambiguation misses:")
        for m in scoreMisses { print(m) }
    }
    print("\nFinal memory: \(fmt(memory()))")
}
