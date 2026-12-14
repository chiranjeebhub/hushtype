import AVFoundation
import CoreAudio
import os

/// Captures the microphone, converts it to 16 kHz mono, and hands each buffer to the
/// live transcriber as it arrives.
///
/// The engine can stay running between dictations ("warm"), so a key press only flips a flag
/// instead of waking the audio hardware. While warm, the last ~300 ms is kept in memory and
/// replayed at the start of each recording, so a word started just before the press isn't
/// clipped. At the other end, `tailSeconds` says how long to keep listening after the key is let
/// go, so the buffer the mic was still filling makes it into the recording. Idle audio is never stored beyond that window and never leaves this object.
///
/// macOS can stop the input stream without telling us (a mic switch, sleep, another app taking
/// the device), and an engine can stay tied to a mic that has gone away. So the recorder checks
/// that buffers are really arriving, and when they aren't it throws the engine away and opens
/// the current default mic on a new one.
///
/// Normally the engine follows the system's input and isn't tied to a device. Only when the
/// microphone choice calls for another mic (the Mac's own mic while AirPods are the input, or one
/// picked in Settings) is the input bound to that device; if a bound mic stays silent, the
/// recording falls back to the system input.
///
/// Engine control (`prepare`, `warmUp`, `start`, `stop`, `coolDown`, `rebuild`) happens on the
/// main thread; buffers arrive on the audio thread and shared state is guarded by `lock`.
final class AudioRecorder: @unchecked Sendable {
    static let sampleRate: Double = 16_000
    /// How much idle audio to keep for the start of the next recording.
    static let preRollSeconds: Double = 0.45
    /// A running tap delivers a buffer every ~20 ms; this long without one means the stream died.
    static let stallSeconds: Double = 0.5
    /// How many times a silent recording rebuilds the engine before giving up.
    static let maxRecoveries = 2
    /// How long the audio setup must be quiet after a device change before the mic is reopened.
    static let deviceSettleSeconds: Double = 0.4
    /// How long a reopened mic gets to deliver its first buffer; Bluetooth mics can be slow.
    static let firstBufferSeconds: Double = 1.5
    /// How many times a device change retries opening the mic when it fails or stays silent.
    static let maxDeviceRetries = 4

    /// Called on the audio thread with a 0...1 loudness value for the overlay meter.
    var onLevel: (Float) -> Void = { _ in }
    /// Called on the main thread when the mic stops delivering audio during a recording and
    /// rebuilding the engine doesn't bring it back, with the seconds recorded before it stopped.
    var onNoAudio: (_ recordedSeconds: Double) -> Void = { _ in }
    /// Which microphone to record from. Change it with `setInputChoice(_:)`.
    private(set) var inputChoice: InputDevices.Choice = .automatic

    private var engine = AVAudioEngine()
    private let lock = NSLock()
    private var frames = 0
    private var capturing = false
    private var onBuffer: (AVAudioPCMBuffer) -> Void = { _ in }
    private var preRoll: [AVAudioPCMBuffer] = []
    private var preRollFrames = 0
    private var converter: AVAudioConverter?
    /// Uptime of the last buffer from the mic, or of opening it if none has come yet.
    private var lastBufferAt: TimeInterval = 0
    private var configObserver: NSObjectProtocol?
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var deviceListListener: AudioObjectPropertyListenerBlock?
    /// Whether the open mic was bound to a device rather than following the system input.
    private var boundToDevice = false
    /// A bound mic went silent during this recording, so follow the system input until it ends.
    private var avoidBinding = false
    /// Whether the current engine's input unit has been set up, after which it can't be rebound.
    private var engineTouched = false
    /// Whether the current engine's input was ever bound to a device. Such an engine stays on
    /// that device, so it's replaced before following the system input again.
    private var engineBound = false
    private var pendingDeviceChange: DispatchWorkItem?
    private var reopenCheck: DispatchWorkItem?
    /// The input device that was the default when the mic opened.
    private var openDevice: AudioDeviceID?
    /// Whether any buffer has come from the mic since it was last opened.
    private var heardSinceOpen = false
    private var watchdog: DispatchWorkItem?
    /// Gaps between recent buffers and their lengths, to know how long the last one takes to arrive.
    private var recentGaps: [Double] = []
    private var recentLengths: [Double] = []
    private let log = Logger(subsystem: "app.hushtype.Hushtype", category: "audio")
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: AudioRecorder.sampleRate,
                                             channels: 1, interleaved: false)!

    /// True while the engine is running, whether or not a recording is in progress.
    private(set) var isWarm = false
    private(set) var isRecording = false

    init() {
        observeConfigurationChanges()
        observeDefaultInput()
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        if let defaultInputListener {
            var address = Self.defaultInputAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main,
                                                   defaultInputListener)
        }
        if let deviceListListener {
            var address = Self.deviceListAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main,
                                                   deviceListListener)
        }
    }

    /// Switches microphones. An open mic moves to the new one right away; a recording in progress
    /// keeps its mic until it ends.
    func setInputChoice(_ choice: InputDevices.Choice) {
        guard choice != inputChoice else { return }
        inputChoice = choice
        guard !isRecording else { return }
        let wasWarm = isWarm
        rebuild()
        if wasWarm {
            do { try warmUp() } catch { log.error("Mic didn't reopen on the new microphone") }
        }
    }

    /// The device the next recording should bind to, or nil to follow the system input.
    private var wantedDevice: InputDevices.Device? {
        avoidBinding ? nil : InputDevices.resolve(inputChoice)
    }

    /// Readies the audio graph without opening the mic, so a cold start is faster.
    func prepare() {
        // A mic that will be bound to a device is set up at open time instead, since a prepared
        // input can't be moved to another device.
        guard !isWarm, wantedDevice == nil else { return }
        if engineBound { replaceEngine() }
        _ = engine.inputNode
        engineTouched = true
        engine.prepare()
    }

    /// Opens the mic and keeps it running between recordings. If it was already open but has
    /// stopped delivering audio, it is reopened on a new engine.
    func warmUp() throws {
        let target = wantedDevice
        if isWarm {
            // An unbound engine that happens to be on the wanted mic still has to be bound, or it
            // would follow the system input to the headset.
            let moved = (target?.id ?? Self.defaultInputDevice()) != openDevice || (target != nil) != boundToDevice
            guard isStalled || moved else { return }
            log.notice("Mic needs reopening (engine running: \(self.engine.isRunning), input changed: \(moved))")
            rebuild()
            if isWarm { return }
        }
        if engineTouched, target != nil || engineBound { replaceEngine() }
        // A new engine opens whatever is the default input when its input node is first used,
        // unless it's bound to another device first.
        let input = engine.inputNode
        engineTouched = true
        var device = Self.defaultInputDevice()
        var bound = false
        if let target, let unit = input.audioUnit {
            var id = target.id
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status == noErr {
                device = target.id
                bound = true
                engineBound = true
            } else {
                log.error("Couldn't switch to \(target.name, privacy: .public) (\(status)); using the system input")
            }
        }
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            log.error("No usable input device")
            throw RecorderError.noInputDevice
        }
        let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        lock.withLock {
            self.converter = converter
            lastBufferAt = ProcessInfo.processInfo.systemUptime
            heardSinceOpen = false
            recentGaps.removeAll()
            recentLengths.removeAll()
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            log.error("Couldn't start the mic: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        isWarm = true
        openDevice = device
        boundToDevice = bound
        let name = device.map(Self.deviceName) ?? "unknown"
        let deviceRate = device.flatMap(Self.nominalSampleRate)
        log.info("Mic open on \(name, privacy: .public)\(bound ? " (chosen)" : "", privacy: .public): \(inputFormat.sampleRate) Hz, \(inputFormat.channelCount) ch (device at \(deviceRate ?? 0) Hz)")
    }

    /// Closes the mic and drops any buffered idle audio.
    func coolDown() {
        guard isWarm, !isRecording else { return }
        closeMic()
    }

    /// Replaces the audio engine with a new one bound to the current default mic. Use after the
    /// Mac wakes, when the old engine may still point at hardware that's gone. A recording in
    /// progress carries on with the new engine.
    func rebuild() {
        if isWarm { closeMic() }
        replaceEngine()
        if isRecording {
            do { try warmUp() } catch { log.error("Mic didn't reopen after rebuild") }
        }
    }

    private func replaceEngine() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        engine = AVAudioEngine()
        engineTouched = false
        engineBound = false
        observeConfigurationChanges()
    }

    /// Starts a recording, opening the mic first if it isn't warm.
    /// - Parameter onBuffer: called on the audio thread with each converted buffer.
    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        guard !isRecording else { return }
        avoidBinding = false
        try warmUp()
        lock.withLock {
            // Hand over the look-back first so the transcriber hears it before live audio. It
            // doesn't count toward the length, so short accidental taps are still discarded.
            frames = 0
            preRoll.forEach(onBuffer)
            preRoll.removeAll()
            preRollFrames = 0
            self.onBuffer = onBuffer
            capturing = true
        }
        isRecording = true
        scheduleWatchdog(recoveriesLeft: Self.maxRecoveries)
    }

    /// Ends the recording and returns its length in seconds. The mic stays warm until
    /// `coolDown()`.
    func stop() -> Double {
        guard isRecording else { return 0 }
        isRecording = false
        watchdog?.cancel()
        watchdog = nil
        if avoidBinding {
            // Give the chosen mic another chance next time.
            avoidBinding = false
            DispatchQueue.main.async { [weak self] in self?.reopenIfIdle() }
        }
        let count = lock.withLock {
            capturing = false
            onBuffer = { _ in }
            return frames
        }
        return Double(count) / Self.sampleRate
    }

    /// How long to wait after the key is let go before calling `stop()`: one buffer's worth of
    /// time (as measured on this mic) plus a little margin, so the last syllable isn't cut off.
    var tailSeconds: Double {
        lock.withLock {
            let cadence = max(recentGaps.max() ?? 0, recentLengths.max() ?? 0)
            guard cadence > 0 else { return 0.05 }
            return min(max(cadence + 0.008, 0.02), 0.12)
        }
    }

    /// Moves an open, idle mic back to the chosen device after a recording fell back to the
    /// system input.
    private func reopenIfIdle() {
        guard isWarm, !isRecording, wantedDevice != nil, !boundToDevice else { return }
        rebuild()
        do { try warmUp() } catch { log.error("Mic didn't reopen on the chosen microphone") }
    }

    /// Seconds recorded so far.
    private var recordedSeconds: Double {
        Double(lock.withLock { frames }) / Self.sampleRate
    }

    private var isStalled: Bool {
        let last = lock.withLock { lastBufferAt }
        return !engine.isRunning || ProcessInfo.processInfo.systemUptime - last > Self.stallSeconds
    }

    private func closeMic() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isWarm = false
        openDevice = nil
        boundToDevice = false
        lock.withLock {
            preRoll.removeAll()
            preRollFrames = 0
        }
    }

    /// Checks every half second of a recording that audio is still arriving, and rebuilds the
    /// engine when it isn't, so a mic that drops out partway through comes back. A bound mic that
    /// goes silent is swapped for the system input.
    private func scheduleWatchdog(recoveriesLeft: Int) {
        watchdog?.cancel()
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.isRecording else { return }
            guard self.isStalled else {
                self.scheduleWatchdog(recoveriesLeft: recoveriesLeft)
                return
            }
            guard recoveriesLeft > 0 else {
                self.log.error("Still no audio after rebuilding the engine")
                self.onNoAudio(self.recordedSeconds)
                return
            }
            if self.boundToDevice {
                self.log.notice("The chosen mic went silent; switching to the system input")
                self.avoidBinding = true
            } else {
                self.log.notice("No audio coming in; rebuilding the engine")
            }
            self.rebuild()
            self.scheduleWatchdog(recoveriesLeft: recoveriesLeft - 1)
        }
        watchdog = check
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stallSeconds, execute: check)
    }

    private func observeConfigurationChanges() {
        // A new input device (AirPods connecting, a USB mic) stops the engine. Bring it back on a
        // new engine, since the old one can stay bound to the previous device.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.handleDeviceChange()
        }
    }

    private func handleDeviceChange() {
        // Changes come in bursts while a device connects, and Bluetooth mics change format as
        // they settle. Act once things have been quiet for a moment.
        scheduleDeviceChange(attempt: 0, reopen: isWarm, force: false)
    }

    /// - Parameter reopen: whether the mic was open when the change began, so it should end up open.
    /// - Parameter force: reopen even if the mic looks fine (it was found silent).
    private func scheduleDeviceChange(attempt: Int, reopen: Bool, force: Bool) {
        pendingDeviceChange?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.applyDeviceChange(attempt: attempt, reopen: reopen, force: force)
        }
        pendingDeviceChange = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.deviceSettleSeconds, execute: work)
    }

    private func applyDeviceChange(attempt: Int, reopen: Bool, force: Bool) {
        pendingDeviceChange = nil
        let reopen = reopen || isWarm
        let wanted = wantedDevice
        let current = wanted?.id ?? Self.defaultInputDevice()
        let sameDevice = isWarm && current != nil && current == openDevice && (wanted != nil) == boundToDevice
        if sameDevice, engine.isRunning, !force {
            // Usually the echo of opening the mic ourselves. Nothing to do. (A Bluetooth mic can take
            // a moment to deliver its first buffer, so don't treat that as a stall here; a press
            // and the recording watchdog catch real stalls.)
            return
        }
        log.notice("Audio configuration changed (warm: \(self.isWarm), recording: \(self.isRecording), same device: \(sameDevice), attempt: \(attempt))")
        reopenCheck?.cancel()
        rebuild()
        if reopen, !isWarm {
            do {
                try warmUp()
            } catch {
                log.error("Mic didn't reopen after the device change")
            }
        }
        guard reopen else { return }
        if isWarm {
            // Opened, but a mic opened mid-switch can stay silent. Check that audio comes through.
            // (During a recording the recording's own watchdog does this.)
            let check = DispatchWorkItem { [weak self] in
                guard let self, self.isWarm, !self.isRecording,
                      !self.lock.withLock({ self.heardSinceOpen }) else { return }
                self.log.notice("No audio after reopening the mic")
                self.retryDeviceChange(attempt: attempt)
            }
            reopenCheck = check
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstBufferSeconds, execute: check)
        } else {
            retryDeviceChange(attempt: attempt)
        }
    }

    private func retryDeviceChange(attempt: Int) {
        guard attempt < Self.maxDeviceRetries else {
            // No usable input right now. The next press tries again.
            log.error("Gave up reopening the mic after the device change")
            if isRecording, !isWarm { _ = stop() }
            return
        }
        scheduleDeviceChange(attempt: attempt + 1, reopen: true, force: true)
    }

    /// The engine doesn't always report the system default moving to another device (AirPods
    /// connecting, or the open mic going away), so watch the default directly.
    private func observeDefaultInput() {
        var address = Self.defaultInputAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.handleDeviceChange() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main,
                                               listener) == noErr {
            defaultInputListener = listener
        } else {
            log.error("Couldn't watch the default input device")
        }
        // A chosen mic being plugged in or unplugged doesn't always move the default.
        var devicesAddress = Self.deviceListAddress
        let devicesListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.inputChoice != .system else { return }
            self.handleDeviceChange()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, .main,
                                               devicesListener) == noErr {
            deviceListListener = devicesListener
        }
    }

    private static let deviceListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private static let defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private static func defaultInputDevice() -> AudioDeviceID? {
        var address = defaultInputAddress
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private static func nominalSampleRate(_ device: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        return status == noErr && rate > 0 ? rate : nil
    }

    private static func deviceName(_ device: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr,
              let name else { return "device \(device)" }
        return name.takeRetainedValue() as String
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        let converter = lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            if heardSinceOpen { Self.keepRecent(now - lastBufferAt, in: &recentGaps) }
            Self.keepRecent(Double(buffer.frameLength) / buffer.format.sampleRate, in: &recentLengths)
            lastBufferAt = now
            heardSinceOpen = true
            return self.converter
        }
        guard let converter, converter.inputFormat == buffer.format else { return }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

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
        guard error == nil, output.frameLength > 0, let channel = output.floatChannelData?[0] else { return }

        let count = Int(output.frameLength)
        let isCapturing = lock.withLock {
            if capturing {
                frames += count
                onBuffer(output)
            } else {
                preRoll.append(output)
                preRollFrames += count
                let limit = Int(Self.preRollSeconds * Self.sampleRate)
                while preRollFrames - Int(preRoll[0].frameLength) >= limit {
                    preRollFrames -= Int(preRoll.removeFirst().frameLength)
                }
            }
            return capturing
        }
        guard isCapturing else { return }

        let chunk = UnsafeBufferPointer(start: channel, count: count)
        let rms = sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(max(count, 1)))
        onLevel(min(1, rms * 8))
    }

    private static func keepRecent(_ value: Double, in values: inout [Double]) {
        guard value.isFinite, value > 0, value < 1 else { return }
        values.append(value)
        if values.count > 8 { values.removeFirst(values.count - 8) }
    }

    enum RecorderError: LocalizedError {
        case noInputDevice
        var errorDescription: String? { "No microphone available." }
    }
}
