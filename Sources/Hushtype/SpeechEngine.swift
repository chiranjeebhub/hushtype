@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import HushtypeCore
import os

/// Which model turns speech into text. Polishing runs after either one.
enum SpeechEngine: String, CaseIterable, Identifiable {
    /// Apple's SpeechAnalyzer: built into macOS, transcribes while you talk.
    case apple
    /// NVIDIA Parakeet TDT v3 on the Neural Engine: a separate download, more accurate, and
    /// transcribes the whole recording at once when you let go.
    case parakeet

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apple: return "Apple"
        case .parakeet: return "Parakeet"
        }
    }

    var tagline: String {
        switch self {
        case .apple: return "Built into macOS. Nothing to download."
        case .parakeet: return "Higher accuracy. A one-time download."
        }
    }

    var symbol: String {
        switch self {
        case .apple: return "macwindow"
        case .parakeet: return "wand.and.stars"
        }
    }
}

/// One dictation in progress: fed microphone audio while the key is held, finished at release.
protocol LiveTranscription: AnyObject, Sendable {
    func append(_ buffer: AVAudioPCMBuffer)
    func finish() async throws -> String
    func cancel()
}

extension AppleSpeechTranscriber: LiveTranscription {}

// MARK: - Parakeet model

/// The Parakeet model on disk and in memory. Downloads on demand, loads once, and is shared by
/// every dictation.
@MainActor
final class ParakeetModel: ObservableObject {
    static let shared = ParakeetModel()

    enum State: Equatable {
        case notInstalled
        /// 0...1 of the download.
        case downloading(Double)
        /// Downloaded; compiling for the Neural Engine and loading. Takes a while the first time.
        case preparing
        case ready
        case failed(String)
    }

    /// Multilingual: the 25 European languages Parakeet v3 covers, detected automatically.
    nonisolated static let version: AsrModelVersion = .v3
    /// Language codes Parakeet v3 understands. Anything else stays on Apple's engine.
    nonisolated static let languages: Set<String> = [
        "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it", "lv", "lt",
        "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk",
    ]
    /// Shown before the download starts. The real size is shown once it's on disk.
    nonisolated static let approximateDownloadBytes: Int64 = 480_000_000

    @Published private(set) var state: State = .notInstalled
    /// Bytes on disk once installed.
    @Published private(set) var installedBytes: Int64 = 0

    private let log = Logger(subsystem: "app.hushtype.Hushtype", category: "parakeet")
    private var loadTask: Task<AsrManager, Error>?
    private var manager: AsrManager?

    private init() {
        refresh()
    }

    nonisolated static var directory: URL {
        AsrModels.defaultCacheDirectory(for: version)
    }

    nonisolated static var isOnDisk: Bool {
        AsrModels.modelsExist(at: directory, version: version)
    }

    /// Whether Parakeet can transcribe `language` ("auto" or nil means the system language).
    nonisolated static func supports(language: String?) -> Bool {
        let code = (language == nil || language == "auto")
            ? Locale.current.language.languageCode?.identifier
            : language
        return code.map { languages.contains($0) } ?? false
    }

    var isInstalled: Bool {
        switch state {
        case .preparing, .ready: return true
        default: return false
        }
    }

    func refresh() {
        guard loadTask == nil, !isDownloading else { return }
        if Self.isOnDisk {
            installedBytes = Self.size(of: Self.directory)
            if manager == nil, state != .preparing { state = .ready }
        } else {
            installedBytes = 0
            if case .failed = state { return }
            state = .notInstalled
        }
    }

    private var isDownloading: Bool {
        if case .downloading = state { return true }
        return false
    }

    /// Downloads the model if needed and loads it. Safe to call again while it's running.
    @discardableResult
    func prepare() async throws -> AsrManager {
        if let manager { return manager }
        if let loadTask { return try await loadTask.value }

        let needsDownload = !Self.isOnDisk
        state = needsDownload ? .downloading(0) : .preparing
        let progressWatch = needsDownload ? watchDownloadProgress() : nil
        let task = Task<AsrManager, Error> { [log] in
            let started = Date()
            let models = try await AsrModels.downloadAndLoad(version: Self.version)
            let asr = AsrManager(config: .default)
            try await asr.loadModels(models)
            log.info("Parakeet ready in \(Date().timeIntervalSince(started), format: .fixed(precision: 1))s")
            return asr
        }
        loadTask = task
        defer {
            loadTask = nil
            progressWatch?.cancel()
        }
        do {
            let asr = try await task.value
            manager = asr
            installedBytes = Self.size(of: Self.directory)
            state = .ready
            return asr
        } catch {
            log.error("Parakeet failed to load: \(error.localizedDescription, privacy: .public)")
            state = Self.isOnDisk ? .failed("Parakeet couldn't start: \(error.localizedDescription)")
                                  : .failed("The download didn't finish. Check your connection and try again.")
            throw error
        }
    }

    /// Starts the download (or the load, when it's already on disk) without waiting for it.
    func install() {
        Task { try? await self.prepare() }
    }

    /// Loads the model in the background when it's on disk, so the first dictation doesn't wait.
    func warmUp() {
        guard manager == nil, loadTask == nil, Self.isOnDisk else { return }
        install()
    }

    /// The loaded model, or nil while it's still downloading or loading.
    var loaded: AsrManager? { manager }

    /// Deletes the model from disk and memory.
    func remove() {
        loadTask?.cancel()
        loadTask = nil
        manager = nil
        try? FileManager.default.removeItem(at: Self.directory)
        installedBytes = 0
        state = .notInstalled
    }

    /// FluidAudio doesn't report download progress, so it's read from the bytes landing on disk.
    private func watchDownloadProgress() -> Task<Void, Never> {
        Task { [weak self] in
            let parent = Self.directory.deletingLastPathComponent()
            let baseline = Self.size(of: parent)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, case .downloading = self.state else { return }
                let bytes = await Task.detached(priority: .utility) { Self.size(of: parent) }.value - baseline
                let fraction = min(0.99, max(0, Double(bytes) / Double(Self.approximateDownloadBytes)))
                // Compiling starts once everything is down; the bytes stop growing near the end.
                self.state = .downloading(max(fraction, self.downloadFraction))
            }
        }
    }

    private var downloadFraction: Double {
        if case .downloading(let value) = state { return value }
        return 0
    }

    nonisolated static func size(of url: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let file as URL in walker {
            total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return total
    }
}

// MARK: - Parakeet dictation

/// One dictation on Parakeet. Audio is converted to 16 kHz mono as it arrives and transcribed in
/// one pass at release, which on the Neural Engine takes a fraction of a second.
final class ParakeetTranscriber: LiveTranscription, @unchecked Sendable {
    private static let sampleRate = 16_000.0
    private let audio: AsyncStream<AVAudioPCMBuffer>
    private let audioInput: AsyncStream<AVAudioPCMBuffer>.Continuation
    private var work: Task<String, Error>!

    init(manager: AsrManager) {
        (audio, audioInput) = AsyncStream.makeStream(of: AVAudioPCMBuffer.self)
        let audio = self.audio
        work = Task { try await Self.run(audio: audio, manager: manager) }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        audioInput.yield(buffer)
    }

    func finish() async throws -> String {
        audioInput.finish()
        return try await work.value
    }

    func cancel() {
        audioInput.finish()
        work.cancel()
    }

    private static func run(audio: AsyncStream<AVAudioPCMBuffer>, manager: AsrManager) async throws -> String {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: 1, interleaved: false) else {
            throw HushtypeError.speechUnavailable("Parakeet couldn't set up its audio format.")
        }
        var samples: [Float] = []
        samples.reserveCapacity(Int(sampleRate) * 30)
        var converter: AVAudioConverter?
        for await buffer in audio {
            if Task.isCancelled { break }
            if converter == nil || converter?.inputFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: format)
            }
            guard let converted = convert(buffer, to: format, with: converter),
                  let channel = converted.floatChannelData?[0] else { continue }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
        }
        try Task.checkCancellation()
        guard !samples.isEmpty else { return "" }
        // The model wants at least a second; a short word gets quiet padding instead of an error.
        if samples.count < Int(sampleRate) {
            samples.append(contentsOf: repeatElement(0, count: Int(sampleRate) - samples.count))
        }
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(samples, decoderState: &decoderState)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat,
                                with converter: AVAudioConverter?) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        guard let converter else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }

        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil ? output : nil
    }
}
