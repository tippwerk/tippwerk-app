import Foundation
import os

/// Voice input. The keyboard records through WebKit (iOS 26+) and transcribes with Parakeet TDT v3
/// (FluidAudio, on the device). The app downloads the model into the App Group and asks for the
/// microphone permission, which the keyboard can't ask for itself.
enum Dictation {
    enum Key: String {
        case modelReady = "dictationModelReady"
        case language = "dictationLanguage"
        case microphoneAllowed = "dictationMicrophoneAllowed"
        case selectedModel = "dictationModel"
        case palette = "dictationPalette"
        case preparedBuild = "dictationPreparedBuild"
        case loadInProgress = "dictationLoadInProgress"
        case interruptedLoads = "dictationInterruptedLoads"
        case autoStopSilence = "dictationAutoStopSilence"
        case preferPersonalWords = "dictationPreferPersonalWords"
        case soundFeedback = "dictationSoundFeedback"
    }

    /// Automatic stop after a pause in speech during dictation.
    enum AutoStopSilence: String, CaseIterable, Identifiable {
        case off, short, normal, long

        var id: String { rawValue }

        /// Seconds of silence after speech before stopping automatically (nil when off).
        var seconds: Double? {
            switch self {
            case .off: nil
            case .short: 1.2
            case .normal: 1.8
            case .long: 2.8
            }
        }

        var title: String {
            switch self {
            case .off: String(localized: "Off")
            case .short: String(localized: "Short (1.2 s)")
            case .normal: String(localized: "Normal (1.8 s)")
            case .long: String(localized: "Long (2.8 s)")
            }
        }
    }

    static var autoStopSilence: AutoStopSilence {
        get { AutoStopSilence(rawValue: defaults.string(forKey: Key.autoStopSilence.rawValue) ?? "") ?? .normal }
        set { defaults.set(newValue.rawValue, forKey: Key.autoStopSilence.rawValue) }
    }

    /// Prefer words and names from the user's personal dictionary when transcribing.
    static var preferPersonalWords: Bool {
        get { defaults.object(forKey: Key.preferPersonalWords.rawValue) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.preferPersonalWords.rawValue) }
    }

    /// Play subtle start/stop sounds for voice input (in addition to haptics).
    static var soundFeedback: Bool {
        get { defaults.bool(forKey: Key.soundFeedback.rawValue) }
        set { defaults.set(newValue, forKey: Key.soundFeedback.rawValue) }
    }

    /// Set while the keyboard loads the speech model. Still set when the next load starts means
    /// iOS ended the keyboard during the load (on iPhones with less memory it may run out).
    static var loadInProgress: Bool {
        get { defaults.bool(forKey: Key.loadInProgress.rawValue) }
        set { defaults.set(newValue, forKey: Key.loadInProgress.rawValue) }
    }

    /// Loads that ended with the keyboard (counted for this build). While above zero the keyboard
    /// doesn't load the model on its own any more: it would end again every time it appears.
    static var interruptedLoads: Int {
        get { defaults.integer(forKey: Key.interruptedLoads.rawValue) }
        set { defaults.set(newValue, forKey: Key.interruptedLoads.rawValue) }
    }

    /// The keyboard build that last loaded the speech model. iOS prepares the model for the
    /// Neural Engine once per installed build (around 20 s on recent iPhones, longer on older ones)
    /// and caches it; after that loading is quick.
    static var preparedBuild: String? {
        get { defaults.string(forKey: Key.preparedBuild.rawValue) }
        set { defaults.set(newValue, forKey: Key.preparedBuild.rawValue) }
    }

    /// Identifies the installed keyboard build (changes with every install, like iOS's cache).
    static let currentBuild: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let date = Bundle.main.executableURL
            .flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        return "\(version)-\(Int(date?.timeIntervalSince1970 ?? 0))"
    }()

    /// The colours of the voice panel's wave, chosen in Settings › Voice Input.
    enum Palette: String, CaseIterable, Identifiable {
        case rainbow, prism, twilight, sunset, ocean, aurora, neon, ember, pastel, blue

        var id: String { rawValue }

        var title: String {
            switch self {
            case .rainbow: String(localized: "Rainbow")
            case .prism: String(localized: "Prism")
            case .twilight: String(localized: "Twilight")
            case .sunset: String(localized: "Sunset")
            case .ocean: String(localized: "Ocean")
            case .aurora: String(localized: "Aurora")
            case .neon: String(localized: "Neon")
            case .ember: String(localized: "Ember")
            case .pastel: String(localized: "Pastel")
            case .blue: String(localized: "Blue")
            }
        }

        /// Colour stops as 0xRRGGBB, spread across the wave and drifting slowly.
        var hexColors: [UInt32] {
            switch self {
            case .rainbow: [0xFF4D4D, 0xFFB84D, 0xE6FF4D, 0x4DFF88, 0x4DD2FF, 0x6B4DFF, 0xFF4DE1]
            case .prism: [0x3FD0FF, 0x3A6BFF, 0xA24DFF, 0xFF4D9A, 0xFF9F40]
            case .twilight: [0x4D9EFF, 0x9E6BFF, 0xFF66B3]
            case .sunset: [0xFFC94D, 0xFF8A3D, 0xFF5A6E, 0xD94DFF]
            case .ocean: [0x2EE6C8, 0x2FBFFF, 0x3D6BFF]
            case .aurora: [0x4DFF9A, 0x2FD6E6, 0x8A5CFF]
            case .neon: [0x00E5FF, 0xFF2BD6, 0xFFE14D]
            case .ember: [0xFFE066, 0xFF8C1A, 0xFF3B30]
            case .pastel: [0x9FF5D0, 0x9FD2FF, 0xC9B0FF, 0xFFB3D9]
            case .blue: [0x5AC8FA, 0x0A84FF, 0x5E5CE6]
            }
        }

        /// The stops as red, green, blue in 0…1.
        var rgb: [(Double, Double, Double)] {
            hexColors.map { (Double($0 >> 16 & 0xFF) / 255, Double($0 >> 8 & 0xFF) / 255, Double($0 & 0xFF) / 255) }
        }
    }

    static var palette: Palette {
        get { Palette(rawValue: defaults.string(forKey: Key.palette.rawValue) ?? "") ?? .rainbow }
        set { defaults.set(newValue.rawValue, forKey: Key.palette.rawValue) }
    }

    /// The speech models the app offers.
    enum Model: String, CaseIterable, Identifiable {
        /// NVIDIA Parakeet TDT 0.6B v3 (CC BY 4.0), converted by FluidAudio (Apache 2.0).
        case parakeet

        var id: String { rawValue }

        var title: String { "Parakeet TDT v3" }

        var directory: URL? {
            modelsDirectory?.appendingPathComponent("parakeet-tdt-0.6b-v3-coreml", isDirectory: true)
        }

        /// Written by the app once the model is downloaded and compiled.
        var isReady: Bool { defaults.bool(forKey: readyKey) }
        var readyKey: String { Key.modelReady.rawValue }
    }

    /// The model chosen in the app, or another downloaded one; nil when none is downloaded.
    static var activeModel: Model? {
        let chosen = Model(rawValue: defaults.string(forKey: Key.selectedModel.rawValue) ?? "") ?? .parakeet
        if chosen.isReady { return chosen }
        return Model.allCases.first { $0.isReady }
    }

    static var defaults: UserDefaults { KeyboardSettings.defaults }

    /// Keyboards can record through WebKit only from iOS 26 on.
    static var isSupported: Bool {
        if #available(iOS 26, *) { return true }
        return false
    }

    /// The speech model lives in the App Group so the keyboard can run it.
    static let modelsDirectory: URL? = KeyboardSettings.groupContainerURL?.appendingPathComponent("SpeechModels", isDirectory: true)

    /// Set by the app once it may use the microphone. The keyboard records through WebKit,
    /// which uses the app's permission, but can't ask for it itself.
    static var microphoneAllowed: Bool {
        get { defaults.bool(forKey: Key.microphoneAllowed.rawValue) }
        set { defaults.set(newValue, forKey: Key.microphoneAllowed.rawValue) }
    }

    /// Whether a speech model is downloaded.
    static var modelReady: Bool { activeModel != nil }

    /// Opened by the keyboard when the model or the microphone permission is missing.
    static let settingsURL = URL(string: "tippwerk://voice")!

    /// Appends a line to `Library/dictation.log` in the App Group (memory and timings on the
    /// device; Library so `devicectl device copy from` may read it). The time and memory are
    /// taken right away; the file is written on a background queue, in order.
    static func log(_ message: String) {
        let line = "\(logDateFormatter.string(from: Date())) \(message) \(memoryInfo())\n"
        logQueue.async {
            guard let url = logURL else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let h = try? FileHandle(forWritingTo: url) {
                let size = h.seekToEndOfFile()
                h.write(Data(line.utf8))
                try? h.close()
                if size > 256 * 1024 { try? FileManager.default.removeItem(at: url) }
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    /// The log (timings, memory, the iPhone model; never what was said), shared from the app
    /// when voice input fails on an iPhone.
    static let logURL: URL? = KeyboardSettings.groupContainerURL?.appendingPathComponent("Library/dictation.log")

    /// The iPhone model and iOS version, e.g. "iPhone14,4 iOS 26.1".
    static var deviceInfo: String {
        var u = utsname()
        uname(&u)
        let machine = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return "\(machine) iOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
    }

    private static let logDateFormatter = ISO8601DateFormatter()
    private static let logQueue = DispatchQueue(label: "dictation.log", qos: .utility)

    /// Remaining memory before iOS Jetsam terminates the process, in MB.
    static func memoryHeadroomMB() -> Int {
        Int(os_proc_available_memory() / 1_048_576)
    }

    static func memoryInfo() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard r == KERN_SUCCESS else { return "" }
        return String(format: "[footprint %.0f MB, peak %.0f MB, headroom %.0f MB]",
                      Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576,
                      Double(os_proc_available_memory()) / 1_048_576)
    }
}
