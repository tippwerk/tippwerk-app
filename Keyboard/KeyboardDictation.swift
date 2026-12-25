import AVFAudio
import CoreML
import FluidAudio
import UIKit
import WebKit

/// Voice input inside the keyboard, without opening the app (iOS 26+).
///
/// A keyboard extension may not record ("is an extension and doesn't have entitlements to record
/// audio"), but WebKit may: a hidden web view calls getUserMedia, which WebKit's media process
/// captures under the app's microphone permission, and posts the samples to Swift. The approach
/// follows Hex's iOS keyboard (github.com/anomalyco/hex, MIT). Parakeet then runs in this process
/// from the model in the App Group; CoreML maps the weights from the file, so they mostly don't
/// count against the keyboard's memory limit.
@MainActor
final class KeyboardDictation {
    enum Event {
        case recording
        /// Loudness of the latest chunk, 0…1 (for the panel's animation).
        case level(Float)
        /// Progress (0…1) of the automatic silence-stop countdown; 0 when speaking or waiting.
        case silenceProgress(Float)
        case transcribing(loading: ModelLoad?)
        case done(String)
        case failed(String, Recovery?)
    }

    /// What the panel offers after a failure.
    enum Recovery {
        /// Transcribe the kept recording again.
        case retry
        /// Open the app (microphone permission).
        case openApp
    }

    /// Why the speech model isn't ready yet when transcribing starts.
    enum ModelLoad {
        /// First load since this build was installed: iOS prepares it for the Neural Engine,
        /// which takes a while (how long depends on the iPhone).
        case firstTime
        /// Loading from iOS's cache: usually a moment.
        case cached
    }

    var onEvent: ((Event) -> Void)?
    private var capture: WebCapture?
    /// The recording so far, already at 16 kHz (converted chunk by chunk: a third of the memory
    /// of the 48 kHz input, and nothing left to resample when it stops).
    private var samples: [Float] = []
    private var resampler: Resampler?
    /// Longest recording; then it stops by itself and is transcribed (5 min = ~19 MB of samples).
    private static let maxSamples = 5 * 60 * 16_000
    /// The last recording (16 kHz) until it is transcribed, so a failed transcription can be retried.
    private var pending: [Float]?
    private var sampleRate: Double = 48_000
    private var recording = false
    private var job = 0
    private var minDB: Float = 0, maxDB: Float = -100
    /// Background noise estimate: follows quiet chunks at once, louder ones only slowly.
    private var noiseFloor: Float?
    /// Automatic silence detection (sample-accurate at 16 kHz).
    private var autoStopSilenceSeconds: Double?
    private var hasHeardSpeech = false
    private var speechSamples = 0
    private var silenceSamples = 0
    private var idleSamples = 0
    private var autoStoppedOnSilence = false
    private var lastSilenceProgress: Float = 0
    private weak var hostView: UIView?
    private var startWatchdog: Timer?
    private var retriedCaptureOnce = false

    var isActive: Bool { recording }

    func start(in host: UIView) {
        guard !recording else { return }
        job += 1
        let current = job
        hostView = host
        samples = []
        samples.reserveCapacity(16_000 * 15)
        resampler = nil
        pending = nil
        noiseFloor = nil
        autoStopSilenceSeconds = Dictation.autoStopSilence.seconds
        hasHeardSpeech = false
        speechSamples = 0
        silenceSamples = 0
        idleSamples = 0
        autoStoppedOnSilence = false
        lastSilenceProgress = 0
        minDB = 0
        maxDB = -100
        retriedCaptureOnce = false
        recording = true
        Dictation.log("keyboard start")
        beginCapture(in: host, job: current)
        // Load the model while the user speaks.
        Task { _ = try? await SpeechModel.shared.manager() }
    }

    private func beginCapture(in host: UIView, job current: Int) {
        startWatchdog?.invalidate()
        let c = capture ?? WebCapture(host: host)
        capture = c
        c.onEvent = { [weak self] e in self?.handle(e, job: current) }
        Self.preferBuiltInMicrophone()
        c.start()
        // If WebKit getUserMedia stalls (e.g. after audio route change or backgrounding),
        // tear down and recreate the capture web view once before failing cleanly.
        startWatchdog = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.recording, current == self.job else { return }
                if !self.retriedCaptureOnce, let host = self.hostView {
                    self.retriedCaptureOnce = true
                    Dictation.log("keyboard capture start timed out, recreating web view")
                    self.capture?.tearDown()
                    self.capture = nil
                    self.beginCapture(in: host, job: current)
                } else {
                    self.recording = false
                    self.capture?.tearDown()
                    self.capture = nil
                    Self.releaseAudioSession()
                    Dictation.log("keyboard capture start timed out twice")
                    self.onEvent?(.failed(String(localized: "The microphone could not be started."), .retry))
                }
            }
        }
    }

    func stop() {
        guard recording else { return }
        startWatchdog?.invalidate()
        startWatchdog = nil
        capture?.stop(immediate: false)
    }

    func cancel() {
        job += 1
        recording = false
        startWatchdog?.invalidate()
        startWatchdog = nil
        capture?.onEvent = nil
        capture?.stop(immediate: true)
        samples = []
        resampler = nil
        pending = nil
        Self.releaseAudioSession()
    }

    /// Releases the hidden WebKit capture view when idle (memory warning / keyboard hidden).
    func tearDownCapture() {
        guard !recording else { return }
        startWatchdog?.invalidate()
        startWatchdog = nil
        capture?.tearDown()
        capture = nil
    }

    /// Retries transcription after a transcription failure, or restarts capture after a mic failure.
    func retry() {
        guard !recording else { return }
        if let p = pending {
            job += 1
            transcribe(p, job: job)
        } else if let host = hostView {
            start(in: host)
        }
    }

    private func handle(_ e: WebCapture.Event, job current: Int) {
        guard current == job else { return }
        switch e {
        case .started(let rate):
            startWatchdog?.invalidate()
            startWatchdog = nil
            sampleRate = rate
            resampler = Resampler(from: rate)
            Dictation.log("keyboard capture started at \(Int(rate)) Hz")
            onEvent?(.recording)
        case .samples(let chunk):
            guard recording else { return }
            if resampler == nil { resampler = Resampler(from: sampleRate) }
            let addedCount: Int
            if samples.count < Self.maxSamples {
                let converted = resampler?.convert(chunk) ?? []
                addedCount = converted.count
                samples.append(contentsOf: converted)
                if samples.count >= Self.maxSamples {
                    Dictation.log("keyboard recording limit reached")
                    stop()
                }
            } else {
                addedCount = 0
            }
            SpeechModel.shared.noteUse()
            let db = Self.decibels(chunk)
            minDB = min(minDB, db); maxDB = max(maxDB, db)
            let floor = min(noiseFloor ?? db, db)
            noiseFloor = floor + min(db - floor, 0.3)
            // 0 near the background noise, 1 about 30 dB above it.
            onEvent?(.level(db < -65 ? 0 : min(max((db - floor - 4) / 26, 0), 1)))
            updateSilenceDetection(db: db, floor: floor, addedSamples: addedCount)
        case .stopped:
            startWatchdog?.invalidate()
            startWatchdog = nil
            finish(job: current)
        case .failed(let message):
            startWatchdog?.invalidate()
            startWatchdog = nil
            recording = false
            Self.releaseAudioSession()
            Dictation.log("keyboard capture failed: \(message)")
            if message.hasPrefix("NotAllowedError") {
                onEvent?(.failed(String(localized: "Allow the microphone in Tippwerk › Voice Input"), .openApp))
            } else {
                onEvent?(.failed(String(localized: "The microphone could not be started."), .retry))
            }
        case .processTerminated:
            startWatchdog?.invalidate()
            startWatchdog = nil
            recording = false
            capture?.tearDown()
            capture = nil
            onEvent?(.failed(String(localized: "The microphone could not be started."), .retry))
        }
    }

    /// Sample-accurate silence detection built on top of the adaptive `noiseFloor` estimate.
    /// Waits for >= 0.30 s of speech before arming, shows countdown progress after 0.45 s of
    /// silence, and stops automatically once `autoStopSilenceSeconds` is reached (or after 8 s
    /// if no speech is detected at all).
    private func updateSilenceDetection(db: Float, floor: Float, addedSamples: Int) {
        guard let limitSec = autoStopSilenceSeconds, addedSamples > 0, !autoStoppedOnSilence else { return }
        // Ignore the first ~250 ms while WebKit mic AGC settles so mic-open pops don't arm speech.
        guard samples.count > 4_000 else { return }
        let isSpeech = db > -55 && (db - floor) > 7.0
        if !hasHeardSpeech {
            if isSpeech {
                speechSamples += addedSamples
                if speechSamples >= Int(0.30 * 16_000) {
                    hasHeardSpeech = true
                    silenceSamples = 0
                }
            } else {
                // Allow brief dips without losing speech onset, otherwise reset slowly.
                speechSamples = max(0, speechSamples - addedSamples / 2)
                idleSamples += addedSamples
                if idleSamples >= Int(8.0 * 16_000) {
                    Dictation.log("keyboard auto-stop: no speech for 8s")
                    autoStoppedOnSilence = true
                    Feedback.voiceStop(playSound: Dictation.soundFeedback)
                    stop()
                }
            }
            return
        }

        if isSpeech {
            silenceSamples = 0
            if lastSilenceProgress > 0 {
                lastSilenceProgress = 0
                onEvent?(.silenceProgress(0))
            }
            return
        }

        silenceSamples += addedSamples
        let silenceSec = Double(silenceSamples) / 16_000.0
        let leadIn = 0.45
        if silenceSec >= limitSec {
            autoStoppedOnSilence = true
            lastSilenceProgress = 1
            onEvent?(.silenceProgress(1))
            Dictation.log(String(format: "keyboard auto-stop after %.2f s silence", silenceSec))
            Feedback.voiceStop(playSound: Dictation.soundFeedback)
            stop()
        } else if silenceSec > leadIn {
            let p = Float(min(max((silenceSec - leadIn) / max(0.2, limitSec - leadIn), 0), 1))
            if abs(p - lastSilenceProgress) >= 0.02 {
                lastSilenceProgress = p
                onEvent?(.silenceProgress(p))
            }
        }
    }

    private func finish(job current: Int) {
        guard recording else { return }
        recording = false
        Self.releaseAudioSession()
        var audio = samples
        samples = []
        audio.append(contentsOf: resampler?.flush() ?? [])
        resampler = nil
        if audio.count > Self.maxSamples { audio.removeLast(audio.count - Self.maxSamples) }
        // When auto-stopped on silence, trim excess trailing silence (keep 0.35 s tail so final
        // consonants are preserved while speeding up transcription and avoiding end hallucinations).
        if autoStoppedOnSilence && hasHeardSpeech {
            let keepTail = Int(0.35 * 16_000)
            let trim = max(0, silenceSamples - keepTail)
            if trim > 0 && audio.count > trim + Int(0.30 * 16_000) {
                audio.removeLast(trim)
            }
        }
        let noSpeechAtAll = autoStoppedOnSilence && !hasHeardSpeech
        Dictation.log("keyboard stopped: \(String(format: "%.1f", Double(audio.count) / 16_000)) s, level \(String(format: "%.0f…%.0f dB", minDB, maxDB))")
        minDB = 0; maxDB = -100
        guard !noSpeechAtAll, Double(audio.count) / 16_000 > 0.25 else {
            onEvent?(.done(""))
            return
        }
        transcribe(audio, job: current)
    }

    /// `audio`: 16 kHz mono.
    private func transcribe(_ audio: [Float], job current: Int) {
        pending = audio
        let load: ModelLoad? = SpeechModel.shared.isLoaded ? nil
            : Dictation.preparedBuild == Dictation.currentBuild ? .cached : .firstTime
        onEvent?(.transcribing(loading: load))
        let language = Language(rawValue: String((Dictation.defaults.string(forKey: Dictation.Key.language.rawValue) ?? "").prefix(2)))
        Task { [weak self] in
            do {
                // Off the main thread: up to 5 minutes of samples are copied here.
                let audio = await Task.detached(priority: .userInitiated) { () -> [Float] in
                    var audio = audio
                    let target = 16_000
                    audio.append(contentsOf: [Float](repeating: 0, count: max(target / 2, target * 3 / 2 - audio.count)))
                    return audio
                }.value
                let waited = Date()
                let manager = try await SpeechModel.shared.manager()
                let wait = Date().timeIntervalSince(waited)
                if wait > 0.05 { Dictation.log("keyboard waited \(String(format: "%.1f", wait)) s for the model after stopping") }
                var decoder = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                let t0 = Date()
                let result = try await manager.transcribe(audio, decoderState: &decoder, language: language)
                Dictation.log("keyboard transcribed in \(String(format: "%.2f", Date().timeIntervalSince(t0))) s")
                SpeechModel.shared.noteUse()
                guard let self, current == self.job else { return }
                self.pending = nil
                self.onEvent?(.done(result.text.trimmingCharacters(in: .whitespacesAndNewlines)))
            } catch {
                Dictation.log("keyboard transcription failed: \(error.localizedDescription)")
                guard let self, current == self.job else { return }
                self.onEvent?(.failed(String(localized: "Transcription failed."), .retry))
            }
        }
    }

    /// RMS in dBFS.
    private static func decibels(_ chunk: [Float]) -> Float {
        guard !chunk.isEmpty else { return -100 }
        var sum: Float = 0
        for x in chunk { sum += x * x }
        return 10 * log10(max(sum / Float(chunk.count), 1e-10))
    }

    /// The iPhone's own microphone, mixed with other audio, so music in the car keeps playing.
    private static func preferBuiltInMicrophone() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker])
        if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            try? session.setPreferredInput(builtIn)
        }
    }

    private static func releaseAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// To 16 kHz mono for Parakeet, chunk by chunk as the audio arrives (one converter per
/// recording keeps the filter state between chunks).
private final class Resampler {
    private let converter: AVAudioConverter?
    private let inFormat: AVAudioFormat?
    private let outFormat: AVAudioFormat?
    private let ratio: Double

    init(from rate: Double) {
        ratio = 16_000 / rate
        inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
        outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        if rate != 16_000, let inFormat, let outFormat {
            converter = AVAudioConverter(from: inFormat, to: outFormat)
        } else {
            converter = nil
        }
    }

    func convert(_ chunk: [Float]) -> [Float] {
        guard let converter, let inFormat, !chunk.isEmpty,
              let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(chunk.count))
        else { return converter == nil ? chunk : [] }
        inBuffer.frameLength = AVAudioFrameCount(chunk.count)
        chunk.withUnsafeBufferPointer { src in
            inBuffer.floatChannelData?[0].update(from: src.baseAddress!, count: chunk.count)
        }
        var fed = false
        return run(converter, capacity: Double(chunk.count) * ratio) { status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return inBuffer
        }
    }

    /// The samples still held in the converter's filter.
    func flush() -> [Float] {
        guard let converter else { return [] }
        return run(converter, capacity: 0) { status in
            status.pointee = .endOfStream
            return nil
        }
    }

    private func run(_ converter: AVAudioConverter, capacity: Double,
                     input: @escaping (UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer?) -> [Float] {
        guard let outFormat,
              let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(capacity) + 256)
        else { return [] }
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in input(status) }
        guard let data = out.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(out.frameLength)))
    }
}

/// Parakeet TDT v3 loaded once per keyboard process.
@MainActor
final class SpeechModel {
    static let shared = SpeechModel()
    private var loaded: (model: Dictation.Model, manager: AsrManager)?
    private var loading: (model: Dictation.Model, task: Task<AsrManager, Error>)?

    /// Whether the chosen model is loaded (else `manager()` has to wait).
    var isLoaded: Bool { loaded != nil && loaded?.model == Dictation.activeModel }

    /// Unused this long, the model is dropped (reloading from iOS's cache takes ~0.1 s).
    private static let idleUnload: TimeInterval = 60
    private var lastUse = Date()
    private var idleTimer: Timer?

    /// Core ML keeps what it prepared for each installed build in the keyboard's caches and never
    /// removes the entries of older builds: about 36 MB per update on the iPhone, 1.2 GB per build
    /// in the simulator (CPU). After an install they are useless, so the first load clears them.
    nonisolated private static func removeStaleModelCache() {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let bundle = Bundle.main.bundleIdentifier else { return }
        let dir = caches.appendingPathComponent(bundle).appendingPathComponent("com.apple.e5rt.e5bundlecache")
        guard FileManager.default.fileExists(atPath: dir.path) else { return }
        do {
            try FileManager.default.removeItem(at: dir)
            Dictation.log("keyboard removed the model cache of older builds")
        } catch {
            Dictation.log("keyboard could not remove the old model cache: \(error.localizedDescription)")
        }
    }

    /// The model chosen in the app (`Dictation.activeModel`), loaded once and kept while used.
    func manager() async throws -> AsrManager {
        guard let model = Dictation.activeModel, let dir = model.directory else { throw CocoaError(.fileNoSuchFile) }
        noteUse()
        if let loaded, loaded.model == model { return loaded.manager }
        if let loading, loading.model == model { return try await loading.task.value }
        loaded = nil
        let task = Task<AsrManager, Error>.detached {
            let t0 = Date()
            Dictation.log("keyboard model load start (\(model.rawValue), \(Dictation.deviceInfo))")
            if Dictation.preparedBuild != Dictation.currentBuild {
                Self.removeStaleModelCache()
                if !Dictation.loadInProgress { Dictation.interruptedLoads = 0 }
            }
            if Dictation.loadInProgress {
                Dictation.interruptedLoads += 1
                Dictation.log("keyboard previous model load was interrupted (\(Dictation.interruptedLoads)x)")
            }
            Dictation.loadInProgress = true
            defer { Dictation.loadInProgress = false }
            let models = try await Self.load(dir)
            let manager = AsrManager(config: .default, models: models)
            Dictation.preparedBuild = Dictation.currentBuild
            Dictation.interruptedLoads = 0
            Dictation.log("keyboard model loaded in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
            return manager
        }
        loading = (model, task)
        defer { if loading?.model == model { loading = nil } }
        let m = try await task.value
        loaded = (model, m)
        noteUse()
        return m
    }

    /// Recording or transcribing: keeps the model for another `idleUnload` seconds.
    func noteUse() {
        lastUse = Date()
        guard idleTimer == nil else { return }
        scheduleIdleCheck(after: Self.idleUnload)
    }

    private func scheduleIdleCheck(after delay: TimeInterval) {
        idleTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.idleCheck() }
        }
    }

    private func idleCheck() {
        idleTimer = nil
        let idle = Date().timeIntervalSince(lastUse)
        // A load in progress (the first one after an install takes ~20 s) is never thrown away.
        if idle < Self.idleUnload || loading != nil {
            scheduleIdleCheck(after: max(Self.idleUnload - idle, 5))
            return
        }
        guard loaded != nil else { return }
        Dictation.log("keyboard model unloaded after \(Int(idle)) s unused")
        loaded = nil
    }

    nonisolated private static func loadPart(_ dir: URL, _ name: String, _ units: MLComputeUnits) async throws -> MLModel {
        let t0 = Date()
        let config = MLModelConfiguration()
        config.computeUnits = units
        let m = try await MLModel.load(contentsOf: dir.appendingPathComponent(name), configuration: config)
        Dictation.log("keyboard   \(name) loaded in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
        return m
    }

    /// Loads Parakeet TDT v3's four compiled parts sequentially to keep peak Neural Engine
    /// compilation RAM well below the keyboard extension's 176 MB Jetsam limit (cached loads
    /// take ~100 ms total; first-time ANE compilation avoids 4x simultaneous scratch buffers).
    nonisolated private static func load(_ dir: URL) async throws -> AsrModels {
        let preprocessor = try await loadPart(dir, "Preprocessor.mlmodelc", .cpuOnly)
        let decoder = try await loadPart(dir, "Decoder.mlmodelc", .cpuAndNeuralEngine)
        let joint = try await loadPart(dir, "JointDecisionv3.mlmodelc", .cpuAndNeuralEngine)
        let encoder = try await loadPart(dir, "Encoder.mlmodelc", .cpuAndNeuralEngine)
        let vocabulary = try vocabulary(dir)
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        return AsrModels(encoder: encoder, preprocessor: preprocessor, decoder: decoder, joint: joint,
                         configuration: config, vocabulary: vocabulary, version: .v3)
    }

    nonisolated private static func vocabulary(_ dir: URL) throws -> [Int: String] {
        let url = ["parakeet_vocab.json", "parakeet_v3_vocab.json"].map { dir.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        guard let url, let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: String] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Dictionary(uniqueKeysWithValues: json.compactMap { k, v in Int(k).map { ($0, v) } })
    }

    /// Frees the model (memory warning, keyboard hidden). A load in progress finishes and is
    /// kept until it has been unused for `idleUnload`.
    func unload() {
        loaded = nil
    }
}

/// Microphone capture in a hidden web view: 16-bit PCM chunks posted from the page.
@MainActor
private final class WebCapture: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    enum Event {
        case started(rate: Double)
        case samples([Float])
        case stopped
        case failed(String)
        case processTerminated
    }

    var onEvent: ((Event) -> Void)?
    private let webView: WKWebView
    private var isLoaded = false
    private var startWhenLoaded = false

    init(host: UIView) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: configuration)
        super.init()
        configuration.userContentController.add(WeakHandler(self), name: "mic")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isUserInteractionEnabled = false
        webView.alpha = 0.02
        host.addSubview(webView)
        webView.loadHTMLString(Self.page, baseURL: URL(string: "https://keyboard.tippwerk.local/"))
    }

    func start() {
        guard isLoaded else { startWhenLoaded = true; return }
        webView.evaluateJavaScript("micStart()")
    }

    func stop(immediate: Bool) {
        startWhenLoaded = false
        webView.evaluateJavaScript(immediate ? "micStop(true)" : "micStop(false)")
    }

    func tearDown() {
        onEvent = nil
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "mic")
        webView.removeFromSuperview()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
        if startWhenLoaded { startWhenLoaded = false; start() }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isLoaded = false
        onEvent?(.processTerminated)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "started": onEvent?(.started(rate: (body["rate"] as? Double) ?? 48_000))
        case "pcm":
            guard let encoded = body["data"] as? String, let data = Data(base64Encoded: encoded) else { return }
            let floats = data.withUnsafeBytes { raw in
                raw.bindMemory(to: Int16.self).map { Float($0) / 32768 }
            }
            onEvent?(.samples(floats))
        case "stopped": onEvent?(.stopped)
        case "error": onEvent?(.failed((body["message"] as? String) ?? "unknown"))
        default: break
        }
    }

    private static let page = """
    <!doctype html><meta charset="utf-8"><script>
    let ctx, stream, source, node, running = false, stopTimer = null;
    const post = (m) => webkit.messageHandlers.mic.postMessage(m);
    const base = { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false };
    async function micStart() {
      if (stopTimer) { clearTimeout(stopTimer); stopTimer = null; }
      if (running) return;
      running = true;
      try {
        const inputs = (await navigator.mediaDevices.enumerateDevices()).filter((d) => d.kind === "audioinput");
        const builtIn = inputs.find((d) => /iphone|ipad|built-in/i.test(d.label));
        stream = await navigator.mediaDevices.getUserMedia({ audio: builtIn ? { ...base, deviceId: { exact: builtIn.deviceId } } : base });
        ctx = new AudioContext();
        await ctx.resume();
        source = ctx.createMediaStreamSource(stream);
        node = ctx.createScriptProcessor(4096, 1, 1);
        node.onaudioprocess = (event) => {
          if (!running) return;
          const input = event.inputBuffer.getChannelData(0);
          const pcm = new Int16Array(input.length);
          for (let i = 0; i < input.length; i++) {
            const s = Math.max(-1, Math.min(1, input[i]));
            pcm[i] = s < 0 ? s * 0x8000 : s * 0x7fff;
          }
          const bytes = new Uint8Array(pcm.buffer);
          let binary = "";
          for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
          post({ type: "pcm", data: btoa(binary) });
        };
        source.connect(node);
        node.connect(ctx.destination);
        post({ type: "started", rate: ctx.sampleRate });
      } catch (error) {
        running = false;
        post({ type: "error", message: (error && (error.name + ": " + error.message)) || String(error) });
      }
    }
    async function finishStop(wasRunning) {
      running = false;
      try { node && node.disconnect(); source && source.disconnect(); } catch (e) {}
      if (stream) stream.getTracks().forEach((t) => t.stop());
      if (ctx) { try { await ctx.close(); } catch (e) {} }
      ctx = stream = source = node = null;
      if (wasRunning) post({ type: "stopped" });
    }
    async function micStop(immediate) {
      if (stopTimer) { clearTimeout(stopTimer); stopTimer = null; }
      const wasRunning = running;
      if (!wasRunning) return;
      if (immediate) {
        await finishStop(true);
      } else {
        // Keep capturing for 120 ms so trailing syllables right as Done is tapped are never clipped.
        stopTimer = setTimeout(() => { stopTimer = null; finishStop(true); }, 120);
      }
    }
    </script>
    """
}

private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(c, didReceive: message)
    }
}
