@preconcurrency import AVFoundation
import AppKit
import Combine
import HushtypeCore
import os

// Meeting recording: the microphone (you) and the Mac's sound (everyone else) recorded as two
// tracks, transcribed on this Mac while the meeting is still going, so the transcript is ready a
// few seconds after you stop.

// MARK: - Storage

/// Meetings on disk: one folder each in Application Support, with `meeting.json` and the two
/// audio tracks.
enum MeetingStore {
    static let micName = "me.caf"
    static let systemName = "them.caf"
    private static let queue = DispatchQueue(label: "app.hushtype.meetings", qos: .utility)

    static var directory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Hushtype", isDirectory: true)
            .appendingPathComponent("Meetings", isDirectory: true)
    }

    static func folder(for id: UUID) -> URL? {
        directory?.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func file(_ name: String, of id: UUID) -> URL? {
        folder(for: id)?.appendingPathComponent(name)
    }

    static func loadAll() -> [Meeting] {
        guard let directory,
              let folders = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return [] }
        let decoder = JSONDecoder()
        return folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("meeting.json")) else { return nil }
            return try? decoder.decode(Meeting.self, from: data)
        }
        .sorted { $0.startedAt > $1.startedAt }
    }

    static func save(_ meeting: Meeting) {
        guard let folder = folder(for: meeting.id) else { return }
        queue.async {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard let data = try? JSONEncoder().encode(meeting) else { return }
            try? data.write(to: folder.appendingPathComponent("meeting.json"), options: [.atomic, .completeFileProtection])
        }
    }

    static func delete(_ id: UUID) {
        guard let folder = folder(for: id) else { return }
        queue.async { try? FileManager.default.removeItem(at: folder) }
    }

    static func deleteAudio(of id: UUID) {
        queue.async {
            for name in [micName, systemName] {
                if let url = file(name, of: id) { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    /// Bytes of audio kept for this meeting.
    static func audioBytes(of meeting: Meeting) -> Int64 {
        [meeting.micFile, meeting.systemFile].compactMap { $0 }.reduce(0) { total, name in
            guard let url = file(name, of: meeting.id),
                  let size = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize
            else { return total }
            return total + Int64(size)
        }
    }
}

// MARK: - Audio

/// Mixes any float buffer down to mono and resamples it to 16 kHz, the rate the speech models want.
final class MonoResampler {
    private static let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1,
                                              interleaved: false)!
    private var mono: AVAudioFormat?
    private var converter: AVAudioConverter?

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, buffer.format.commonFormat == .pcmFormatFloat32,
              let data = buffer.floatChannelData else { return [] }
        let rate = buffer.format.sampleRate
        if mono?.sampleRate != rate {
            mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
            converter = mono.flatMap { AVAudioConverter(from: $0, to: Self.target) }
        }
        guard let mono, let mixed = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(frames)),
              let out = mixed.floatChannelData?[0] else { return [] }
        mixed.frameLength = AVAudioFrameCount(frames)
        let scale = 1 / Float(channels)
        if buffer.format.isInterleaved {
            let samples = data[0]
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels { sum += samples[frame * channels + channel] }
                out[frame] = sum * scale
            }
        } else {
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels { sum += data[channel][frame] }
                out[frame] = sum * scale
            }
        }
        if rate == Self.target.sampleRate {
            return Array(UnsafeBufferPointer(start: out, count: frames))
        }
        guard let converter else { return [] }
        let capacity = AVAudioFrameCount(Double(frames) * Self.target.sampleRate / rate) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.target, frameCapacity: capacity) else { return [] }
        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return mixed
        }
        guard error == nil, let result = output.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: result, count: Int(output.frameLength)))
    }
}

/// One side of the meeting as it records: 16 kHz mono samples on a timeline that starts with the
/// meeting, written to disk as they arrive and queued for transcription. A stretch with no audio
/// (the mic restarting, the output device changing) is filled with silence, so both tracks stay in
/// step with the clock.
final class MeetingTrack: @unchecked Sendable {
    static let sampleRate = 16_000.0
    private static let fileFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                                  channels: 1, interleaved: false)!

    let speaker: MeetingSpeaker
    private let startUptime: TimeInterval
    private let lock = NSLock()
    private let resampler = MonoResampler()
    private let writeQueue: DispatchQueue
    private var file: AVAudioFile?
    private var pending: [Float] = []
    private var total = 0
    private var currentLevel: Float = 0
    private var heardSound = false
    private var muted = false
    private let log = Logger(subsystem: "app.hushtype.Hushtype", category: "meetings")

    init(speaker: MeetingSpeaker, fileURL: URL?, startUptime: TimeInterval) {
        self.speaker = speaker
        self.startUptime = startUptime
        writeQueue = DispatchQueue(label: "app.hushtype.meeting.\(speaker.rawValue)", qos: .utility)
        if let fileURL {
            let settings: [String: Any] = [
                // Uncompressed 16-bit, so transcribing again hears exactly what the live pass heard.
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: Self.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            do {
                file = try AVAudioFile(forWriting: fileURL, settings: settings, commonFormat: .pcmFormatFloat32,
                                       interleaved: false)
            } catch {
                log.error("Couldn't create \(fileURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    var isMuted: Bool {
        get { lock.withLock { muted } }
        set { lock.withLock { muted = newValue } }
    }

    /// 0...1, for the meters.
    var level: Float { lock.withLock { currentLevel } }

    /// Whether anything louder than digital silence has arrived. The system track stays silent
    /// when macOS hasn't allowed system audio recording.
    var hasHeardSound: Bool { lock.withLock { heardSound } }

    var recordedSeconds: Double { Double(lock.withLock { total }) / Self.sampleRate }

    /// Takes a buffer from the mic or the tap. Called on their audio threads.
    func receive(_ buffer: AVAudioPCMBuffer) {
        var samples = resampler.convert(buffer)
        guard !samples.isEmpty else { return }
        var peak: Float = 0
        var sum: Float = 0
        for sample in samples {
            sum += sample * sample
            peak = max(peak, abs(sample))
        }
        let rms = (sum / Float(samples.count)).squareRoot()
        lock.lock()
        if muted { samples = [Float](repeating: 0, count: samples.count) }
        let expected = Int((ProcessInfo.processInfo.systemUptime - startUptime) * Self.sampleRate)
        let gap = expected - (total + samples.count)
        var toWrite = samples
        if gap > Int(Self.sampleRate * 0.3) {
            toWrite = [Float](repeating: 0, count: gap) + samples
        }
        pending.append(contentsOf: toWrite)
        total += toWrite.count
        currentLevel = muted ? 0 : min(1, rms * 9)
        if peak > 0.0005 { heardSound = true }
        lock.unlock()
        write(toWrite)
    }

    /// The samples that arrived since the last call.
    func drain() -> [Float] {
        lock.withLock {
            defer { pending.removeAll(keepingCapacity: true) }
            return pending
        }
    }

    /// Finishes the file. Waits for the writes still queued.
    func close() {
        writeQueue.sync { file = nil }
    }

    private func write(_ samples: [Float]) {
        writeQueue.async { [self] in
            guard let file, let buffer = Self.buffer(samples) else { return }
            do { try file.write(from: buffer) } catch {
                log.error("Writing meeting audio failed: \(error.localizedDescription, privacy: .public)")
                self.file = nil
            }
        }
    }

    static func buffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

}

/// Reads a saved track back as 16 kHz mono, about ten seconds at a time.
final class MeetingTrackReader {
    private let file: AVAudioFile
    private let resampler = MonoResampler()
    private static let chunk: AVAudioFrameCount = 160_000

    init(_ url: URL) throws {
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    /// How far through the file reading has got, 0...1.
    var fraction: Double { Double(file.framePosition) / max(1, Double(file.length)) }

    /// The next piece, or nil at the end.
    func next() throws -> [Float]? {
        guard file.framePosition < file.length,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: Self.chunk) else { return nil }
        try file.read(into: buffer, frameCount: Self.chunk)
        guard buffer.frameLength > 0 else { return nil }
        return resampler.convert(buffer)
    }
}

/// The microphone, for meetings. Separate from dictation's recorder, which opens and closes the
/// mic around each dictation; this one stays open for the whole meeting.
///
/// It picks the mic the way dictation does: with AirPods or another Bluetooth headset as the
/// input, the Mac's own microphone is used instead. Recording from the headset would switch it to
/// its low-quality call mode, which muffles the voice the speech model hears and the call you hear.
/// When the input device changes mid-meeting, the mic is picked again.
final class MeetingMicrophone {
    private var engine = AVAudioEngine()
    private var observer: NSObjectProtocol?
    private var inputListener: AudioObjectPropertyListenerBlock?
    private let choice: InputDevices.Choice
    private let log = Logger(subsystem: "app.hushtype.Hushtype", category: "meetings")
    private var reopenPending = false
    /// When the mic last delivered audio. AVAudioEngine can quietly move its input to another
    /// device (seen when AirPods switch modes mid-meeting) and stop calling the tap without posting
    /// a configuration change, so a watchdog reopens the mic when it goes quiet.
    private let lastBuffer = OSAllocatedUnfairLock(initialState: ProcessInfo.processInfo.systemUptime)
    private var watchdog: Timer?
    var onBuffer: (AVAudioPCMBuffer) -> Void = { _ in }
    /// The name of the mic in use, for the meeting's details.
    private(set) var deviceName: String?

    init(choice: InputDevices.Choice) {
        self.choice = choice
    }

    func start() throws {
        try open()
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil,
                                                          queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? AVAudioEngine) === self.engine else { return }
                self.log.info("Mic configuration changed; reopening for the meeting")
                self.reopen()
            }
        }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.log.info("Default input changed; picking the meeting mic again")
            self?.reopen()
        }
        inputListener = listener
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.reopenPending else { return }
                let quiet = ProcessInfo.processInfo.systemUptime - self.lastBuffer.withLock { $0 }
                guard quiet > 2 else { return }
                self.log.error("Meeting mic stopped delivering audio for \(Int(quiet))s; reopening")
                self.reopen()
            }
        }
    }

    func stop() {
        watchdog?.invalidate()
        watchdog = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let inputListener {
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, inputListener)
        }
        inputListener = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    private func open() throws {
        let input = engine.inputNode
        deviceName = InputDevices.all().first { $0.id == InputDevices.systemDefault() }?.name
        // A new engine opens the default input when its input node is first used, unless it's
        // bound to another device before it starts.
        if let target = InputDevices.resolve(choice), let unit = input.audioUnit {
            var id = target.id
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status == noErr {
                deviceName = target.name
            } else {
                log.error("Couldn't switch the meeting mic to \(target.name, privacy: .public) (\(status))")
            }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw HushtypeError.speechUnavailable("No microphone is available.")
        }
        let lastBuffer = self.lastBuffer
        lastBuffer.withLock { $0 = ProcessInfo.processInfo.systemUptime }
        input.installTap(onBus: 0, bufferSize: 4_096, format: format) { [weak self] buffer, _ in
            lastBuffer.withLock { $0 = ProcessInfo.processInfo.systemUptime }
            self?.onBuffer(buffer)
        }
        engine.prepare()
        try engine.start()
        log.info("Meeting mic: \(self.deviceName ?? "system input", privacy: .public), \(format.sampleRate, format: .fixed(precision: 0)) Hz")
    }

    private func reopen() {
        guard observer != nil, !reopenPending else { return }
        reopenPending = true
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine = AVAudioEngine()
        // Give the new device a moment to settle, as dictation's recorder does.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.reopenPending = false
            guard self.observer != nil else { return }
            do { try self.open() } catch {
                self.log.error("Reopening the mic failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

// MARK: - Controller

/// Starts and stops meetings, transcribes them as they record, and keeps the list of past ones.
@MainActor
final class MeetingController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case recording(id: UUID, startedAt: Date)
        /// Recording ended; the last stretches of speech are being written out.
        case finishing(id: UUID, remaining: Int)
        /// Shown in the pill for a few seconds after a meeting is done.
        case done(id: UUID)
        case failed(String)
    }

    /// The choices for how long meeting audio is kept, in days. 0 deletes it once the transcript is
    /// written; -1 keeps it until the meeting is deleted.
    static let keepAudioChoices = [0, 7, 30, -1]

    @Published private(set) var meetings: [Meeting] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var systemLevel: Float = 0
    @Published var micMuted = false {
        didSet { micTrack?.isMuted = micMuted }
    }
    /// Meetings being transcribed again, with how far along each one is (0...1).
    @Published private(set) var retranscribing: [UUID: Double] = [:]
    /// The meeting the Meetings page should open, set by the pill's Open button.
    @Published var requestedMeeting: UUID?
    @Published private(set) var systemAudioStatus: SystemAudioPermission.Status = SystemAudioPermission.status

    /// Opens the Meetings page in Settings; set by the app delegate.
    var showMeetings: () -> Void = {}

    private let settings: SettingsStore
    private let log = Logger(subsystem: "app.hushtype.Hushtype", category: "meetings")
    private lazy var panel = MeetingPanel(controller: self)
    private var micTrack: MeetingTrack?
    private var systemTrack: MeetingTrack?
    private var microphone: MeetingMicrophone?
    private var tap: SystemAudioTap?
    private var cutters: [MeetingSpeaker: SpeechRegionCutter] = [:]
    private var queue: [(speaker: MeetingSpeaker, region: SpeechRegionCutter.Region)] = []
    private var worker: Task<Void, Never>?
    private var pump: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var retranscribeTasks: [UUID: Task<Void, Never>] = [:]
    private var lastSave = Date.distantPast
    private let awake = AwakeGuard()
    private var sleepObserver: NSObjectProtocol?
    /// The engine and language this meeting started with.
    private var engine: SpeechEngine = .parakeet
    private var usedEngines: Set<String> = []

    init(settings: SettingsStore) {
        self.settings = settings
        meetings = MeetingStore.loadAll()
        recoverInterrupted()
        pruneAudio()
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { if self?.isRecording == true { self?.stop() } }
        }
    }

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    var currentID: UUID? {
        switch phase {
        case .recording(let id, _), .finishing(let id, _): return id
        default: return nil
        }
    }

    func meeting(_ id: UUID) -> Meeting? {
        meetings.first { $0.id == id }
    }

    func refreshPermission() {
        systemAudioStatus = SystemAudioPermission.status
    }

    func toggle() {
        isRecording ? stop() : start()
    }

    // MARK: Recording

    func start() {
        guard currentID == nil else { return }
        guard Permission.microphone.isGranted else {
            Permission.microphone.request()
            fail("Hushtype needs the microphone to record a meeting.")
            return
        }
        refreshPermission()
        if systemAudioStatus == .unknown {
            // Ask first, so the prompt doesn't land in the middle of the call.
            SystemAudioPermission.request { [weak self] _ in
                self?.refreshPermission()
                self?.begin()
            }
        } else {
            begin()
        }
    }

    private func begin() {
        guard currentID == nil else { return }
        let id = UUID()
        let startedAt = Date()
        guard let folder = MeetingStore.folder(for: id) else { return fail("Couldn't create a folder for the meeting.") }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let uptime = ProcessInfo.processInfo.systemUptime
        let mic = MeetingTrack(speaker: .me, fileURL: folder.appendingPathComponent(MeetingStore.micName), startUptime: uptime)
        let system = MeetingTrack(speaker: .them, fileURL: folder.appendingPathComponent(MeetingStore.systemName), startUptime: uptime)
        mic.isMuted = micMuted

        let microphone = MeetingMicrophone(choice: settings.microphoneChoice)
        microphone.onBuffer = { mic.receive($0) }
        do {
            try microphone.start()
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return fail("Couldn't open the microphone: \(error.localizedDescription)")
        }
        let tap = SystemAudioTap()
        tap.onBuffer = { system.receive($0) }
        var note: String?
        do {
            try tap.start()
        } catch {
            log.error("System audio tap failed: \(error.localizedDescription, privacy: .public)")
            note = "Only your microphone was recorded: macOS didn't let Hushtype record the Mac's sound."
        }

        micTrack = mic
        systemTrack = system
        self.microphone = microphone
        self.tap = tap
        cutters = [.me: SpeechRegionCutter(), .them: SpeechRegionCutter()]
        queue = []
        usedEngines = []
        engine = settings.speechEngine
        prepareAppleModel()
        var meeting = Meeting(id: id, title: Meeting.defaultTitle(for: startedAt), startedAt: startedAt,
                              micFile: MeetingStore.micName, systemFile: note == nil ? MeetingStore.systemName : nil,
                              note: note)
        meeting.status = .recording
        meetings.insert(meeting, at: 0)
        MeetingStore.save(meeting)
        hideTask?.cancel()
        phase = .recording(id: id, startedAt: startedAt)
        awake.hold()
        panel.show()
        startPump()
        log.info("Meeting recording started")
    }

    func stop() {
        guard case .recording(let id, let startedAt) = phase else { return }
        microphone?.stop()
        tap?.stop()
        microphone = nil
        tap = nil
        awake.release()
        pump?.cancel()
        pump = nil
        micLevel = 0
        systemLevel = 0
        let duration = Date().timeIntervalSince(startedAt)
        // Whatever arrived last, then the stretch each side was in the middle of.
        drainTracks()
        for speaker in MeetingSpeaker.allCases {
            if var cutter = cutters[speaker] {
                for region in cutter.flush() { queue.append((speaker, region)) }
                cutters[speaker] = cutter
            }
        }
        let systemSilent = systemTrack.map { !$0.hasHeardSound } ?? true
        let tracks = [micTrack, systemTrack].compactMap { $0 }
        micTrack = nil
        systemTrack = nil
        Task.detached { tracks.forEach { $0.close() } }

        update(id) { meeting in
            meeting.duration = duration
            meeting.status = .transcribing
            if systemSilent, meeting.systemFile != nil, meeting.note == nil {
                meeting.note = SystemAudioPermission.status == .denied
                    ? "The other people on the call weren't recorded: System Audio Recording is off for Hushtype."
                    : "Nothing was playing on the Mac, so only your microphone has words."
            }
        }
        phase = .finishing(id: id, remaining: queue.count)
        ensureWorker()
        log.info("Meeting recording stopped after \(Int(duration))s")
    }

    /// Stops and throws the recording away.
    func discard() {
        guard let id = currentID else { return }
        if isRecording { stop() }
        worker?.cancel()
        worker = nil
        queue = []
        meetings.removeAll { $0.id == id }
        MeetingStore.delete(id)
        phase = .idle
        panel.hide()
    }

    private func startPump() {
        pump = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self else { return }
                self.micLevel = self.micTrack?.level ?? 0
                self.systemLevel = self.systemTrack?.level ?? 0
                tick += 1
                if tick % 5 == 0 {
                    self.drainTracks()
                    self.ensureWorker()
                }
                if tick % 50 == 0, case .recording(let id, let startedAt) = self.phase {
                    self.update(id, save: true) { $0.duration = Date().timeIntervalSince(startedAt) }
                }
            }
        }
    }

    private func drainTracks() {
        for track in [micTrack, systemTrack].compactMap({ $0 }) {
            let samples = track.drain()
            guard !samples.isEmpty, var cutter = cutters[track.speaker] else { continue }
            for region in cutter.push(samples) { queue.append((track.speaker, region)) }
            cutters[track.speaker] = cutter
        }
    }

    /// Transcribes the queued stretches one at a time, in the order they ended.
    private func ensureWorker() {
        guard worker == nil else { return }
        if queue.isEmpty {
            if case .finishing(let id, _) = phase { finish(id) }
            return
        }
        worker = Task { [weak self] in
            while let self, !Task.isCancelled {
                guard let id = self.currentID else { break }
                guard !self.queue.isEmpty else { break }
                let next = self.queue.removeFirst()
                if case .finishing = self.phase { self.phase = .finishing(id: id, remaining: self.queue.count + 1) }
                let (session, engine) = self.makeSession(engine: self.engine, language: nil)
                let text = await Self.transcribe(next.region.samples, with: session)
                guard !Task.isCancelled, self.currentID == id else { break }
                self.usedEngines.insert(engine.title)
                if !text.isEmpty {
                    let segment = MeetingSegment(speaker: next.speaker, start: next.region.startSeconds,
                                                 end: next.region.endSeconds, text: text)
                    self.update(id) { meeting in
                        meeting.segments = MeetingTranscript.merged(meeting.segments + [segment])
                        meeting.engineName = self.usedEngines.sorted().joined(separator: " + ")
                    }
                }
            }
            guard let self else { return }
            self.worker = nil
            if case .finishing(let id, _) = self.phase {
                if self.queue.isEmpty { self.finish(id) } else { self.ensureWorker() }
            }
        }
    }

    private var isFinishing: Bool {
        if case .finishing = phase { return true }
        return false
    }

    private func finish(_ id: UUID) {
        update(id, save: true) { meeting in
            meeting.status = .ready
            if meeting.engineName == nil { meeting.engineName = self.engine.title }
        }
        if settings.meetingAudioDays == 0 { removeAudio(id) }
        phase = .done(id: id)
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, case .done = self.phase else { return }
            self.phase = .idle
            self.panel.hide()
        }
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        panel.show()
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, case .failed = self.phase else { return }
            self.phase = .idle
            self.panel.hide()
        }
    }

    /// Hides the pill after a meeting, from its close button.
    func dismissPill() {
        hideTask?.cancel()
        if case .done = phase { phase = .idle }
        if case .failed = phase { phase = .idle }
        if !isRecording && !isFinishing { panel.hide() }
    }

    func open(_ id: UUID) {
        requestedMeeting = id
        showMeetings()
        dismissPill()
    }

    // MARK: Transcribing

    /// A session for one stretch of speech: Parakeet when it's chosen, downloaded and knows the
    /// language, Apple's engine otherwise.
    private func makeSession(engine: SpeechEngine, language: String?) -> (any LiveTranscription, SpeechEngine) {
        let options = settings.meetingTranscriptionOptions
        if engine == .parakeet, language == nil, ParakeetModel.supports(language: options.language),
           let manager = ParakeetModel.shared.managerForDictation() {
            let check = ParakeetModel.shared.dictionaryCheck(for: settings.vocabulary)
            return (ParakeetTranscriber(manager: manager, dictionaryCheck: { await check?.value }), .parakeet)
        }
        let chosen = language ?? options.language
        return (AppleSpeechTranscriber(options: TranscriptionOptions(language: chosen, vocabulary: settings.vocabulary)), .apple)
    }

    /// Apple's engine needs its model for the meeting language; it downloads once per language.
    private func prepareAppleModel() {
        let language = settings.meetingTranscriptionOptions.language
        guard !(engine == .parakeet && ParakeetModel.supports(language: language)) else { return }
        Task.detached {
            if await AppleSpeechModel.status(language: language) == .notInstalled {
                try? await AppleSpeechModel.install(language: language)
            }
        }
    }

    nonisolated private static func transcribe(_ samples: [Float], with session: any LiveTranscription) async -> String {
        guard let buffer = MeetingTrack.buffer(samples) else {
            session.cancel()
            return ""
        }
        session.append(buffer)
        do {
            return try await session.finish().trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            session.cancel()
            return ""
        }
    }

    /// Transcribes a meeting again from its saved audio, with `engine` and (for Apple's engine)
    /// `language`. The old transcript stays until the new one is done.
    func transcribeAgain(_ id: UUID, engine: SpeechEngine, language: String?) {
        guard let meeting = meeting(id), meeting.hasAudio, retranscribing[id] == nil, currentID != id else { return }
        retranscribing[id] = 0
        let files: [(MeetingSpeaker, URL)] = [
            meeting.micFile.flatMap { MeetingStore.file($0, of: id) }.map { (.me, $0) },
            meeting.systemFile.flatMap { MeetingStore.file($0, of: id) }.map { (.them, $0) },
        ].compactMap { $0 }
        retranscribeTasks[id] = Task { [weak self] in
            var segments: [MeetingSegment] = []
            var used: Set<String> = []
            var failure: String?
            for (index, (speaker, url)) in files.enumerated() {
                do {
                    let reader = try MeetingTrackReader(url)
                    var cutter = SpeechRegionCutter()
                    var finished = false
                    while !finished {
                        try Task.checkCancellation()
                        let regions: [SpeechRegionCutter.Region]
                        if let samples = try reader.next() {
                            regions = cutter.push(samples)
                        } else {
                            regions = cutter.flush()
                            finished = true
                        }
                        for region in regions {
                            guard let self else { return }
                            try Task.checkCancellation()
                            let (session, usedEngine) = self.makeSession(engine: engine, language: language)
                            used.insert(usedEngine.title)
                            let text = await Self.transcribe(region.samples, with: session)
                            if !text.isEmpty {
                                segments.append(MeetingSegment(speaker: speaker, start: region.startSeconds,
                                                               end: region.endSeconds, text: text))
                            }
                        }
                        self?.retranscribing[id] = (Double(index) + reader.fraction) / Double(files.count)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    failure = "Couldn't read the recording: \(error.localizedDescription)"
                }
            }
            guard let self else { return }
            self.retranscribing[id] = nil
            self.retranscribeTasks[id] = nil
            guard !Task.isCancelled else { return }
            self.update(id, save: true) { meeting in
                if segments.isEmpty, let failure {
                    meeting.note = failure
                    if meeting.segments.isEmpty { meeting.status = .failed }
                    return
                }
                meeting.segments = MeetingTranscript.merged(segments)
                meeting.engineName = used.sorted().joined(separator: " + ")
                meeting.language = engine == .apple ? language : nil
                meeting.status = .ready
                if meeting.note?.hasPrefix("Hushtype quit") == true { meeting.note = nil }
            }
        }
    }

    // MARK: Library

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update(id, save: true) { $0.title = trimmed }
    }

    func delete(_ id: UUID) {
        if currentID == id { return discard() }
        retranscribeTasks[id]?.cancel()
        retranscribeTasks[id] = nil
        retranscribing[id] = nil
        meetings.removeAll { $0.id == id }
        MeetingStore.delete(id)
    }

    func removeAudio(_ id: UUID) {
        MeetingStore.deleteAudio(of: id)
        update(id, save: true) { meeting in
            meeting.micFile = nil
            meeting.systemFile = nil
        }
    }

    func revealAudio(_ id: UUID) {
        guard let meeting = meeting(id) else { return }
        let files = [meeting.micFile, meeting.systemFile].compactMap { $0 }.compactMap { MeetingStore.file($0, of: id) }
        if files.isEmpty, let folder = MeetingStore.folder(for: id) {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(files)
        }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Deletes audio older than the setting allows. Transcripts stay.
    func pruneAudio() {
        let days = settings.meetingAudioDays
        guard days >= 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(max(days, 0)) * 86_400)
        for meeting in meetings where meeting.hasAudio && meeting.id != currentID && retranscribing[meeting.id] == nil {
            let finished = meeting.status == .ready
            if (days == 0 && finished) || (days > 0 && meeting.startedAt < cutoff) {
                removeAudio(meeting.id)
            }
        }
    }

    /// A meeting still marked as recording at launch was cut short by a quit or crash.
    private func recoverInterrupted() {
        for index in meetings.indices where meetings[index].status == .recording || meetings[index].status == .transcribing {
            meetings[index].status = meetings[index].segments.isEmpty ? .failed : .ready
            meetings[index].note = "Hushtype quit while this meeting was recording."
                + (meetings[index].hasAudio ? " Transcribe it again to include everything that was recorded." : "")
            if meetings[index].duration == 0 {
                meetings[index].duration = meetings[index].segments.last?.end ?? 0
            }
            MeetingStore.save(meetings[index])
        }
    }

    private func update(_ id: UUID, save: Bool = false, _ change: (inout Meeting) -> Void) {
        guard let index = meetings.firstIndex(where: { $0.id == id }) else { return }
        change(&meetings[index])
        // Saved at most every few seconds while recording; always when asked.
        if save || Date().timeIntervalSince(lastSave) > 5 {
            lastSave = Date()
            MeetingStore.save(meetings[index])
        }
    }
}
