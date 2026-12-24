import AVFoundation
import FluidAudio
import os
import SwiftUI

private let log = Logger(subsystem: "app.tippwerk", category: "dictation")

/// The app half of voice input (see `Dictation`): downloads the Parakeet speech model into the
/// App Group and asks for microphone permission. The keyboard records and transcribes locally.
@MainActor
final class DictationService: ObservableObject {
    static let shared = DictationService()
    typealias Model = Dictation.Model

    struct Transfer: Equatable {
        var fraction: Double
        var received: Int64?
        var total: Int64?
    }

    enum ModelStatus: Equatable {
        case missing
        case downloading(Transfer)
        case preparing
        case ready
        case failed(String)
    }

    @Published private(set) var status: [Model: ModelStatus] = [:]
    @Published private(set) var sizes: [Model: Int64] = [:]
    private var downloads: [Model: Task<Void, Never>] = [:]
    @Published var selected: Model {
        didSet { Dictation.defaults.set(selected.rawValue, forKey: Dictation.Key.selectedModel.rawValue) }
    }

    private init() {
        selected = .parakeet
        refreshModelStatus()
        Dictation.microphoneAllowed = AVAudioApplication.shared.recordPermission == .granted
    }

    func status(of model: Model) -> ModelStatus { status[model] ?? .missing }

    private static func exists(_ model: Model) -> Bool {
        guard let dir = model.directory else { return false }
        return AsrModels.modelsExist(at: dir, version: .v3)
    }

    func refreshModelStatus() {
        for model in Model.allCases {
            switch status(of: model) {
            case .downloading, .preparing: continue
            default: break
            }
            let ready = Self.exists(model)
            status[model] = ready ? .ready : .missing
            Dictation.defaults.set(ready, forKey: model.readyKey)
        }
        measureSizes()
    }

    private func measureSizes() {
        let ready = Model.allCases.filter { status(of: $0) == .ready }
        Task {
            let measured = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: ready.map { ($0, Self.sizeOnDisk($0)) })
            }.value
            sizes = measured
        }
    }

    func download(_ model: Model) {
        switch status(of: model) {
        case .downloading, .preparing, .ready: return
        default: break
        }
        status[model] = .downloading(Transfer(fraction: 0))
        downloads[model] = Task {
            defer { downloads[model] = nil }
            do {
                try await downloadParakeet()
                status[model] = .ready
                Dictation.defaults.set(true, forKey: model.readyKey)
                measureSizes()
                selected = model
            } catch {
                if Task.isCancelled {
                    if let dir = model.directory { try? FileManager.default.removeItem(at: dir) }
                    status[model] = .missing
                    return
                }
                log.error("download of \(model.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                status[model] = .failed(Self.readable(error))
            }
        }
    }

    func cancelDownload(_ model: Model) {
        downloads[model]?.cancel()
    }

    private static func readable(_ error: Error) -> String {
        var underlying: Error? = error
        while let e = underlying {
            if let url = e as? URLError {
                switch url.code {
                case .notConnectedToInternet, .dataNotAllowed:
                    return String(localized: "No internet connection. Connect and try again.")
                case .networkConnectionLost, .timedOut, .cannotConnectToHost, .cannotFindHost:
                    return String(localized: "The connection was lost. Try again to continue the download.")
                default: break
                }
            }
            let ns = e as NSError
            if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError {
                return String(localized: "Not enough free space on this iPhone.")
            }
            underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error
        }
        return String(localized: "The download failed. Try again.")
    }

    private func setProgress(_ model: Model, _ transfer: Transfer) {
        if case .downloading = status(of: model) { status[model] = .downloading(transfer) }
    }

    private func downloadParakeet() async throws {
        guard let dir = Model.parakeet.directory else { throw CocoaError(.fileNoSuchFile) }
        // AsrModels.download fetches 4 components sequentially (Preprocessor, Encoder, Decoder, Joint);
        // map per-file progress onto one monotonic 0…1 bar weighted by approximate file sizes.
        let weights: [Double] = [0.02, 0.86, 0.06, 0.06]
        let state = OSAllocatedUnfairLock(initialState: (stage: 0, prevFileFraction: 0.0, reported: -1.0))
        _ = try await AsrModels.download(to: dir, version: .v3) { p in
            let f = min(max(p.fractionCompleted, 0), 1)
            let overall: Double? = state.withLock { s in
                if f + 0.05 < s.prevFileFraction && s.stage + 1 < weights.count {
                    s.stage += 1
                }
                s.prevFileFraction = f
                let doneBefore = weights.prefix(s.stage).reduce(0, +)
                let combined = min(doneBefore + f * weights[s.stage], 0.99)
                guard combined - s.reported >= 0.01 else { return nil }
                s.reported = combined
                return combined
            }
            guard let overall else { return }
            Task { @MainActor in DictationService.shared.setProgress(.parakeet, Transfer(fraction: overall)) }
        }
        Dictation.preparedBuild = nil
        Dictation.interruptedLoads = 0
    }

    func delete(_ model: Model) {
        if let dir = model.directory { try? FileManager.default.removeItem(at: dir) }
        Dictation.preparedBuild = nil
        Dictation.interruptedLoads = 0
        refreshModelStatus()
    }

    private nonisolated static func sizeOnDisk(_ model: Model) -> Int64 {
        guard let dir = model.directory,
              let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in e {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    func requestMicrophoneAccess() async -> Bool {
        let allowed: Bool
        switch AVAudioApplication.shared.recordPermission {
        case .granted: allowed = true
        case .denied: allowed = false
        default: allowed = await AVAudioApplication.requestRecordPermission()
        }
        Dictation.microphoneAllowed = allowed
        return allowed
    }
}
