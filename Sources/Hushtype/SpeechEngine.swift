@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import HushtypeCore
import os

/// Which model turns speech into text. Polishing runs after either one.
enum SpeechEngine: String, CaseIterable, Identifiable {
    /// Apple's SpeechAnalyzer: built into macOS. Stands in while Parakeet downloads and for
    /// languages Parakeet doesn't know.
    case apple
    /// NVIDIA Parakeet TDT v3 on the Neural Engine: a one-time download, more accurate, and the
    /// default wherever it can run.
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

    /// Parakeet needs Apple silicon's Neural Engine.
    static var preferred: SpeechEngine {
        #if arch(arm64)
        return .parakeet
        #else
        return .apple
        #endif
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

/// The Parakeet model on disk and in memory. Downloads on demand, loads when it's needed, and
/// lets go of its memory after a while unused.
///
/// Alongside it sits a small CTC model (Parakeet CTC 110M) that checks the transcript against the
/// Dictionary: when a dictionary word fits the audio better than what was heard, it replaces it.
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
    /// The v3 int8 download (FluidAudio 0.18), shown before and during the download. The real
    /// size is shown once it's on disk.
    nonisolated static let approximateDownloadBytes: Int64 = 483_000_000
    /// Let go of the model's memory after this long without a dictation. It loads again in a second
    /// or two when the key goes down, while you're already talking.
    nonisolated static let idleUnload: Duration = .seconds(10 * 60)
    /// The dictionary check considers at most this many words, newest last.
    nonisolated static let maxBoostTerms = 400

    @Published private(set) var state: State = .notInstalled
    /// Bytes on disk once installed, both models.
    @Published private(set) var installedBytes: Int64 = 0
    /// Whether the model is in memory right now. It unloads itself when unused for a while.
    @Published private(set) var isLoaded = false
    /// Whether the dictionary check is ready.
    @Published private(set) var dictionaryReady = false

    private let log = Logger(subsystem: "app.hushtype.Hushtype", category: "parakeet")
    private var loadTask: Task<AsrManager, Error>?
    private var manager: AsrManager?
    private var ctcTask: Task<CtcModels?, Never>?
    private var ctcModels: CtcModels?
    private var boosting: (terms: [String], session: Task<VocabularyBoostingSession?, Never>)?
    private var idleTask: Task<Void, Never>?

    private init() {
        refresh()
    }

    nonisolated static var directory: URL {
        AsrModels.defaultCacheDirectory(for: version)
    }

    nonisolated static var ctcDirectory: URL {
        CtcModels.defaultCacheDirectory(for: .ctc110m)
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
            installedBytes = Self.size(of: Self.directory) + Self.size(of: Self.ctcDirectory)
            // A failed load keeps its message and Try Again until the user retries.
            if case .failed = state { return }
            if state != .preparing { state = .ready }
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

        // Loading again after an idle unload keeps showing Ready; only a first load shows progress.
        if !Self.isOnDisk {
            state = .downloading(0)
        } else if state != .ready {
            state = .preparing
        }
        let task = Task<AsrManager, Error> { [log, weak self] in
            let started = Date()
            let models = try await AsrModels.downloadAndLoad(version: Self.version) { progress in
                Task { @MainActor in self?.apply(progress) }
            }
            let asr = AsrManager(config: .default)
            try await asr.loadModels(models)
            log.info("Parakeet ready in \(Date().timeIntervalSince(started), format: .fixed(precision: 1))s")
            return asr
        }
        loadTask = task
        defer { loadTask = nil }
        do {
            let asr = try await task.value
            manager = asr
            isLoaded = true
            state = .ready
            installedBytes = Self.size(of: Self.directory) + Self.size(of: Self.ctcDirectory)
            loadDictionaryModel()
            scheduleUnload()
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

    /// The model for one dictation: right away when it's loaded, otherwise loaded from disk while
    /// the user talks. Nil when it isn't downloaded, so Apple's engine has to take this one.
    func managerForDictation() -> (@Sendable () async throws -> AsrManager)? {
        noteUse()
        if let manager { return { manager } }
        guard Self.isOnDisk else { return nil }
        if case .failed = state { return nil }
        return { try await ParakeetModel.shared.prepare() }
    }

    /// The dictionary check for these words, built once per word list and reused. Nil until the
    /// small CTC model is ready, or when there are no words to check.
    func dictionaryCheck(for terms: [String]) -> Task<VocabularyBoostingSession?, Never>? {
        let usable = Array(terms.filter { $0.count >= 3 }.suffix(Self.maxBoostTerms))
        guard !usable.isEmpty else { return nil }
        guard let ctcModels else {
            loadDictionaryModel()
            return nil
        }
        if let boosting, boosting.terms == usable { return boosting.session }
        let log = log
        let task = Task<VocabularyBoostingSession?, Never>.detached(priority: .userInitiated) {
            let vocabulary = CustomVocabularyContext(terms: usable.map { CustomVocabularyTerm(text: $0) })
            do {
                // Dictation is better served by leaving a correctly heard word alone than by a
                // dictionary word that only sounds a bit like it.
                return try await VocabularyBoostingSession(
                    vocabulary: vocabulary, ctcModels: ctcModels,
                    thresholds: .init(cbw: 0, minSimilarity: 0.7))
            } catch {
                log.error("Dictionary check unavailable: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        boosting = (usable, task)
        return task
    }

    /// Downloads (about 100 MB, once) and loads the model behind the dictionary check.
    private func loadDictionaryModel() {
        guard ctcModels == nil, ctcTask == nil, manager != nil || loadTask != nil else { return }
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
            let models = await task.value
            ctcTask = nil
            // Removed or unloaded meanwhile.
            guard manager != nil else { return }
            ctcModels = models
            dictionaryReady = models != nil
            if models != nil { log.info("Dictionary check ready") }
            installedBytes = Self.size(of: Self.directory) + Self.size(of: Self.ctcDirectory)
        }
    }

    /// A dictation is starting: keep the model in memory a while longer.
    private func noteUse() {
        if manager != nil { scheduleUnload() }
    }

    private func scheduleUnload() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleUnload)
            guard !Task.isCancelled else { return }
            self?.unload()
        }
    }

    /// Frees the model's memory. It stays on disk and loads again on the next dictation.
    func unload() {
        guard manager != nil, loadTask == nil else { return }
        let old = manager
        manager = nil
        ctcModels = nil
        boosting = nil
        isLoaded = false
        dictionaryReady = false
        idleTask?.cancel()
        Task { await old?.cleanup() }
        log.info("Parakeet unloaded after being unused")
    }

    /// Deletes both models from disk and memory.
    func remove() {
        loadTask?.cancel()
        loadTask = nil
        ctcTask?.cancel()
        ctcTask = nil
        idleTask?.cancel()
        let old = manager
        manager = nil
        ctcModels = nil
        boosting = nil
        isLoaded = false
        dictionaryReady = false
        Task { await old?.cleanup() }
        try? FileManager.default.removeItem(at: Self.directory)
        try? FileManager.default.removeItem(at: Self.ctcDirectory)
        installedBytes = 0
        state = .notInstalled
    }

    /// FluidAudio reports the download as the first half of its progress (bytes across every
    /// file), then compiles each model for the Neural Engine, starting over for each one. The bar
    /// shows only the download; compiling shows as "Getting ready".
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

/// One dictation on Parakeet. Audio is converted to 16 kHz mono as it arrives. While the key is
/// held, the recording so far is transcribed again every half second or so for the live words in
/// the pill; at release the whole recording is transcribed once more for the final text. Windows
/// of audio already decoded for a preview are reused, so a long dictation only decodes its last
/// stretch after release. The final text then goes through the dictionary check.
final class ParakeetTranscriber: LiveTranscription, @unchecked Sendable {
    private static let sampleRate = 16_000.0
    private static let log = Logger(subsystem: "app.hushtype.Hushtype", category: "parakeet")
    private let audio: AsyncStream<AVAudioPCMBuffer>
    private let audioInput: AsyncStream<AVAudioPCMBuffer>.Continuation
    private let samples = SampleStore()
    private let reuse = BatchWindowReuseContext()
    private let manager: Task<AsrManager, Error>
    private let dictionaryCheck: Task<VocabularyBoostingSession?, Never>
    private var collecting: Task<Void, Error>!
    private var previews: Task<Void, Never>?
    /// The final text's word pieces with their times from the start of the audio, after `finish`.
    private(set) var tokenTimes: [(text: String, start: Double, end: Double)] = []

    /// - Parameters:
    ///   - manager: the loaded model, or a load that finishes while the user talks.
    ///   - dictionaryCheck: the dictionary check for this dictation, if there is one.
    ///   - onPartial: the words so far, while the key is held. Called off the main thread.
    init(manager: @escaping @Sendable () async throws -> AsrManager,
         dictionaryCheck: @escaping @Sendable () async -> VocabularyBoostingSession?,
         onPartial: (@Sendable (String) -> Void)? = nil) {
        (audio, audioInput) = AsyncStream.makeStream(of: AVAudioPCMBuffer.self)
        self.manager = Task(priority: .userInitiated) { try await manager() }
        self.dictionaryCheck = Task(priority: .userInitiated) { await dictionaryCheck() }
        let audio = self.audio
        let samples = self.samples
        collecting = Task { try await Self.collect(audio, into: samples) }
        if let onPartial {
            let manager = self.manager
            let reuse = self.reuse
            previews = Task(priority: .userInitiated) {
                await Self.preview(samples: samples, manager: manager, reuse: reuse, onPartial: onPartial)
            }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        audioInput.yield(buffer)
    }

    func finish() async throws -> String {
        audioInput.finish()
        try await collecting.value
        // An in-flight preview still finishes, so its decoded windows can be reused below.
        previews?.cancel()
        await previews?.value
        var audio = samples.snapshot
        guard !audio.isEmpty else { return "" }
        let started = Date()
        let asr = try await manager.value
        // A little silence after the last word gives the model the context to write it out.
        audio.append(contentsOf: repeatElement(0, count: Int(StreamingTranscriber.trailingSilenceSeconds * Self.sampleRate)))
        Self.padToMinimum(&audio)
        var decoderState = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        let result = try await asr.transcribe(audio, decoderState: &decoderState, reuse: reuse)
        var text = result.text
        tokenTimes = (result.tokenTimings ?? []).map {
            (text: $0.token.replacingOccurrences(of: "\u{2581}", with: " "), start: Double($0.startTime), end: Double($0.endTime))
        }
        let decoded = Date()
        if let check = await dictionaryCheck.value, let timings = result.tokenTimings, !timings.isEmpty,
           let output = await check.rescore(text: text, tokenTimings: timings, audioSamples: audio),
           output.wasModified {
            text = output.text
            Self.log.info("Dictionary check made \(output.replacements.count) replacement(s): \(output.replacements.map { "\($0.originalWord)→\($0.replacementWord ?? "")" }.joined(separator: ", "), privacy: .private)")
        }
        let seconds = Double(audio.count) / Self.sampleRate
        Self.log.info("Final pass: \(seconds, format: .fixed(precision: 1))s of audio decoded in \(decoded.timeIntervalSince(started), format: .fixed(precision: 2))s, dictionary check \(Date().timeIntervalSince(decoded), format: .fixed(precision: 2))s")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cancel() {
        audioInput.finish()
        collecting.cancel()
        previews?.cancel()
        manager.cancel()
        dictionaryCheck.cancel()
    }

    /// Converts microphone buffers to 16 kHz mono as they arrive.
    private static func collect(_ audio: AsyncStream<AVAudioPCMBuffer>, into samples: SampleStore) async throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: 1, interleaved: false) else {
            throw HushtypeError.speechUnavailable("Parakeet couldn't set up its audio format.")
        }
        var converter: AVAudioConverter?
        for await buffer in audio {
            if Task.isCancelled { break }
            if converter == nil || converter?.inputFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: format)
            }
            guard let converted = convert(buffer, to: format, with: converter),
                  let channel = converted.floatChannelData?[0] else { continue }
            samples.append(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
        }
        try Task.checkCancellation()
    }

    /// Transcribes the recording so far whenever there's a little more of it, until cancelled.
    private static func preview(samples: SampleStore, manager: Task<AsrManager, Error>,
                                reuse: BatchWindowReuseContext,
                                onPartial: @Sendable (String) -> Void) async {
        guard let asr = try? await manager.value else { return }
        var previewed = 0
        var lastText = ""
        while !Task.isCancelled {
            let count = samples.count
            // Long dictations preview less often: each pass covers more audio.
            let interval: Duration = count > Int(sampleRate) * 60 ? .milliseconds(1200) : .milliseconds(450)
            if count - previewed >= Int(sampleRate * 0.3) {
                previewed = count
                var audio = samples.snapshot
                padToMinimum(&audio)
                var decoderState = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
                if let result = try? await asr.transcribe(audio, decoderState: &decoderState, reuse: reuse),
                   !Task.isCancelled {
                    let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if text != lastText {
                        lastText = text
                        onPartial(text)
                    }
                }
            }
            try? await Task.sleep(for: interval)
        }
    }

    /// The model wants at least a second; a short word gets quiet padding instead of an error.
    private static func padToMinimum(_ audio: inout [Float]) {
        let minimum = Int(sampleRate)
        if audio.count < minimum { audio.append(contentsOf: repeatElement(0, count: minimum - audio.count)) }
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

/// The 16 kHz samples of one dictation, written by the audio side and read by the previews.
private final class SampleStore: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []

    init() {
        samples.reserveCapacity(16_000 * 30)
    }

    func append(_ new: UnsafeBufferPointer<Float>) {
        lock.withLock { samples.append(contentsOf: new) }
    }

    var count: Int { lock.withLock { samples.count } }

    var snapshot: [Float] { lock.withLock { samples } }
}
