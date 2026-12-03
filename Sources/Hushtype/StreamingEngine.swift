@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import HushtypeCore
import os

// MARK: - Streaming model

/// Parakeet Unified, NVIDIA's English model that writes while you talk. Instead of transcribing
/// the whole recording again and again for the live words, and once more after the key comes up,
/// it decodes each new stretch of audio once, as it arrives. When the key comes up only the last
/// fraction of a second is left to decode, so the text is ready almost at once. It also
/// punctuates and capitalizes on its own, and scores better than Parakeet v3 on English.
///
/// English only. Other languages stay on Parakeet v3 (or Apple's engine). It's a second, separate
/// download, made in the background once Parakeet v3 is in place; until it's ready, v3 takes the
/// English dictations as before.
@MainActor
final class StreamingModel: ObservableObject {
    static let shared = StreamingModel()

    enum State: Equatable {
        case notInstalled
        case downloading(Double)
        case preparing
        case ready
        case failed(String)
    }

    /// 0.64 s look-ahead: the same accuracy as the 0.32 s tier at about a third of the work, and
    /// the key release only waits for the last chunk either way.
    nonisolated static let variant = StreamingModelVariant.parakeetUnified640ms
    nonisolated static var config: UnifiedConfig { variant.unifiedConfig! }
    nonisolated static let idleUnload: Duration = .seconds(10 * 60)
    /// Shown before the download; the real size is shown once it's on disk.
    nonisolated static let approximateDownloadBytes: Int64 = 700_000_000
    /// The dictionary check considers at most this many words, newest last.
    nonisolated static let maxBoostTerms = 400

    @Published private(set) var state: State = .notInstalled
    @Published private(set) var installedBytes: Int64 = 0

    private let log = Logger(subsystem: "app.hushtype.Hushtype", category: "parakeet")
    private var manager: StreamingUnifiedAsrManager?
    private var loadTask: Task<StreamingUnifiedAsrManager, Error>?
    private var idleTask: Task<Void, Never>?
    /// The dictation before this one. Sessions share one model, so each waits for the last to end.
    private var lastSession: Task<Void, Never>?
    private var ctcModels: CtcModels?
    private var ctcTask: Task<CtcModels?, Never>?
    /// The dictionary words the model is set up to check, so it's only redone when they change.
    private var boostedTerms: [String] = []

    private init() {
        refresh()
    }

    nonisolated static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
            .appendingPathComponent(config.family.repo.folderName, isDirectory: true)
    }

    nonisolated static var isOnDisk: Bool {
        let family = config.family
        let files = [
            family.streamingEncoderFile(precision: .int8, contextSuffix: config.contextSuffix),
            family.decoderFile, family.jointDecisionFile, family.vocab,
        ]
        return files.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    /// Whether dictation in `language` ("auto" or nil means the Mac's language) is English.
    nonisolated static func covers(language: String?) -> Bool {
        let code = (language == nil || language == "auto")
            ? Locale.current.language.languageCode?.identifier
            : language
        return code == "en"
    }

    func refresh() {
        guard loadTask == nil else { return }
        if Self.isOnDisk {
            installedBytes = ParakeetModel.size(of: Self.directory)
            if case .failed = state { return }
            state = .ready
        } else {
            installedBytes = 0
            if case .failed = state { return }
            state = .notInstalled
        }
    }

    /// Downloads the model if needed and loads it. Safe to call again while it's running.
    @discardableResult
    func prepare() async throws -> StreamingUnifiedAsrManager {
        if let manager { return manager }
        if let loadTask { return try await loadTask.value }
        if !Self.isOnDisk {
            state = .downloading(0)
        } else if state != .ready {
            state = .preparing
        }
        let task = Task<StreamingUnifiedAsrManager, Error> { [log, weak self] in
            let started = Date()
            let asr = StreamingUnifiedAsrManager(config: Self.config)
            try await asr.loadModels(progressHandler: { progress in
                Task { @MainActor in self?.apply(progress) }
            })
            log.info("Streaming English model ready in \(Date().timeIntervalSince(started), format: .fixed(precision: 1))s")
            return asr
        }
        loadTask = task
        defer { loadTask = nil }
        do {
            let asr = try await task.value
            manager = asr
            boostedTerms = []
            state = .ready
            installedBytes = ParakeetModel.size(of: Self.directory)
            loadDictionaryModel()
            scheduleUnload()
            return asr
        } catch {
            log.error("Streaming English model failed to load: \(error.localizedDescription, privacy: .public)")
            state = Self.isOnDisk ? .failed("The streaming model couldn't start: \(error.localizedDescription)")
                                  : .failed("The download didn't finish. Check your connection and try again.")
            throw error
        }
    }

    func install() {
        Task { try? await self.prepare() }
    }

    /// Loads the model in the background when it's on disk, so the first dictation doesn't wait.
    func warmUp() {
        guard manager == nil, loadTask == nil, Self.isOnDisk else { return }
        if case .failed = state { return }
        install()
    }

    /// Starts one dictation's session: waits for the previous one to end, loads the model if it
    /// was unloaded, points the dictionary check at `terms` and clears what the last one heard.
    /// Nil when the model isn't downloaded, so another engine has to take this one.
    func session(terms: [String]) -> (@Sendable () async throws -> StreamingUnifiedAsrManager)? {
        guard Self.isOnDisk || manager != nil else { return nil }
        if case .failed = state { return nil }
        if manager != nil { scheduleUnload() }
        let usable = Array(terms.filter { $0.count >= 3 }.suffix(Self.maxBoostTerms))
        let previous = lastSession
        return { @MainActor [weak self] in
            await previous?.value
            guard let self else { throw CancellationError() }
            let asr = try await self.prepare()
            await self.configureDictionary(on: asr, terms: usable)
            try await asr.reset()
            return asr
        }
    }

    /// Registers a session's work, so the next one waits for it.
    func track(_ work: Task<Void, Never>) {
        lastSession = work
    }

    private func configureDictionary(on asr: StreamingUnifiedAsrManager, terms: [String]) async {
        guard terms != boostedTerms, !terms.isEmpty, let ctcModels else {
            if ctcModels == nil, !terms.isEmpty { loadDictionaryModel() }
            return
        }
        let vocabulary = CustomVocabularyContext(terms: terms.map { CustomVocabularyTerm(text: $0) })
        do {
            // As with Parakeet v3, a correctly heard word stays rather than a dictionary word
            // that only sounds a bit like it.
            try await asr.configureVocabularyBoosting(vocabulary: vocabulary, ctcModels: ctcModels,
                                                      thresholds: .init(cbw: 0, minSimilarity: 0.7))
            boostedTerms = terms
            log.info("Streaming dictionary check set up with \(terms.count) word(s)")
        } catch {
            log.error("Streaming dictionary check unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func loadDictionaryModel() {
        guard ctcModels == nil, ctcTask == nil else { return }
        let log = log
        let task = Task<CtcModels?, Never>.detached(priority: .utility) {
            do {
                return try await CtcModels.downloadAndLoad(variant: .ctc110m)
            } catch {
                log.error("Dictionary check model failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        ctcTask = task
        Task {
            ctcModels = await task.value
            ctcTask = nil
        }
    }

    private func scheduleUnload() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleUnload)
            guard !Task.isCancelled else { return }
            await self?.unload()
        }
    }

    /// Frees the model's memory once no dictation is using it. It stays on disk.
    func unload() async {
        await lastSession?.value
        guard let old = manager, loadTask == nil else { return }
        manager = nil
        ctcModels = nil
        boostedTerms = []
        await old.cleanup()
        log.info("Streaming English model unloaded after being unused")
    }

    /// Deletes the model from disk and memory.
    func remove() {
        loadTask?.cancel()
        loadTask = nil
        idleTask?.cancel()
        let old = manager
        manager = nil
        ctcModels = nil
        boostedTerms = []
        Task { await old?.cleanup() }
        try? FileManager.default.removeItem(at: Self.directory)
        installedBytes = 0
        state = .notInstalled
    }

    private func apply(_ progress: DownloadProgress) {
        guard loadTask != nil else { return }
        switch progress.phase {
        case .downloading(_, let totalFiles) where totalFiles > 0:
            guard case .downloading(let shown) = state else { return }
            let fraction = min(0.99, max(0, progress.fractionCompleted / 0.5))
            if fraction > shown { state = .downloading(fraction) }
        case .compiling:
            if case .downloading = state { state = .preparing }
        default:
            break
        }
    }
}

// MARK: - Streaming dictation

/// One dictation on the streaming model. Each buffer from the mic goes straight to the model,
/// which decodes it as soon as it has its look-ahead, and reports the words so far for the pill.
/// At release, a little silence goes in after the last word so the model has the context to write
/// it and its full stop, and the final text comes back after decoding just that last stretch.
final class StreamingTranscriber: LiveTranscription, @unchecked Sendable {
    /// Silence added after the recording: enough context for the last word and its punctuation.
    static let trailingSilenceSeconds = 0.4
    private static let log = Logger(subsystem: "app.hushtype.Hushtype", category: "parakeet")

    private let audioInput: AsyncStream<AVAudioPCMBuffer>.Continuation
    private let work: Task<String, Error>
    private let box: CancelBox

    /// - Parameters:
    ///   - session: readies the shared model for this dictation (see `StreamingModel.session`).
    ///   - onPartial: the words so far, while the key is held. Called off the main thread.
    @MainActor
    init(session: @escaping @Sendable () async throws -> StreamingUnifiedAsrManager,
         onPartial: (@Sendable (String) -> Void)? = nil) {
        let (audio, input) = AsyncStream.makeStream(of: AVAudioPCMBuffer.self)
        audioInput = input
        let box = CancelBox()
        self.box = box
        let cancelledCheck: @Sendable () -> Bool = { box.isCancelled }
        work = Task(priority: .userInitiated) {
            let asr = try await session()
            if let onPartial { await asr.setPartialTranscriptCallback(onPartial) }
            var fed = 0
            for await buffer in audio {
                if cancelledCheck() { break }
                try await asr.appendAudio(buffer)
                try await asr.processBufferedAudio()
                fed += Int(buffer.frameLength)
            }
            await asr.setPartialTranscriptCallback { _ in }
            guard !cancelledCheck() else { throw CancellationError() }
            guard fed > 0 else { return "" }
            if let silence = Self.silence(seconds: Self.trailingSilenceSeconds) {
                try await asr.appendAudio(silence)
            }
            let started = Date()
            let text = try await asr.finish()
            Self.log.info("Streaming final pass: \(Double(fed) / 16_000, format: .fixed(precision: 1))s of audio, last stretch decoded in \(Date().timeIntervalSince(started), format: .fixed(precision: 2))s")
            return text
        }
        let work = self.work
        StreamingModel.shared.track(Task { _ = try? await work.value })
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        audioInput.yield(buffer)
    }

    func finish() async throws -> String {
        audioInput.finish()
        return try await work.value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cancel() {
        box.cancel()
        audioInput.finish()
    }

    private static func silence(seconds: Double) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1,
                                         interleaved: false) else { return nil }
        let frames = AVAudioFrameCount(seconds * 16_000)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        if let channel = buffer.floatChannelData?[0] { channel.initialize(repeating: 0, count: Int(frames)) }
        return buffer
    }
}

/// Whether a dictation was thrown away, shared between the mic side and the model side.
private final class CancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() { lock.withLock { cancelled = true } }
}
